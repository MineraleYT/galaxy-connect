import AppKit
import CoreLocation
import IOKit.ps
import GalaxyCore

/// Keeps this Mac findable in Samsung Find while Galaxy Connect runs (Beta).
///
/// Samsung would push each request over WNS; the Mac polls instead. Polling is slow while nobody
/// looks and fast for a few minutes after a request, because the device page's battery check
/// expires within seconds. "Search nearby" needs a BLE beacon macOS cannot send (Research/README.md),
/// so the Mac rings instead.
@MainActor
final class FindController: NSObject, CLLocationManagerDelegate {
    enum State: Equatable {
        case off
        case starting
        case active
        /// Still trying; the text says why the last attempt failed.
        case failed(String)
    }

    private(set) var state: State = .off { didSet { if state != oldValue { onChange?(state) } } }
    var onChange: ((State) -> Void)?
    /// Called when the Location permission changes, e.g. answered in the prompt or in System Settings.
    var onLocationChange: (() -> Void)?

    static let idleInterval: Duration = .seconds(10)
    static let busyInterval: Duration = .seconds(2)
    /// How long polling stays fast after a request.
    static let busyWindow: TimeInterval = 180
    static let ringDuration: TimeInterval = 30

    private let account: SamsungAccount
    private var loop: Task<Void, Never>?
    /// Counts the loops: a stopped loop that is still finishing must not write `state`.
    private var loopID: UInt64 = 0
    /// The last removal from Samsung Find, which a new loop waits for before it registers again.
    private var removal: Task<Void, Never>?
    private var location: CLLocationManager?
    private var fixWaiters: [CheckedContinuation<CLLocation?, Never>] = []
    /// Counts the location requests: a timeout only ends the request it was started for.
    private var fixRequest: UInt64 = 0
    private var ringing: Task<Void, Never>?
    /// Counts the rings: a ring that ends clears `ringing` only if no newer ring has started since.
    private var ringID: UInt64 = 0

    init(account: SamsungAccount) {
        self.account = account
    }

    var isRunning: Bool { loop != nil }

    func start() {
        guard loop == nil else { return }
        state = .starting
        loopID &+= 1
        let id = loopID
        let removal = removal
        loop = Task { [weak self] in
            // Turned off and on again: the removal must not land after the registration below.
            await removal?.value
            await self?.run(id)
        }
    }

    /// Whether the location request can be answered (Location allowed in System Settings).
    /// Not yet decided counts as allowed: the prompt is showing.
    var locationAllowed: Bool {
        guard let status = location?.authorizationStatus else { return true }
        return status == .authorizedAlways || status == .notDetermined
    }

    /// Stops answering; this Mac stays listed in Samsung Find.
    func stop() {
        loop?.cancel()
        loop = nil
        loopID &+= 1
        stopRinging()
        state = .off
    }

    /// Stops answering and removes this Mac from Samsung Find. At sign-out pass the credentials
    /// read before the Keychain was cleared.
    func stopAndRemove(credentials: SamsungCredentials? = nil) {
        stop()
        let account = account
        let previous = removal
        removal = Task {
            await previous?.value
            do { try await account.unregisterFromFind(credentials: credentials) } catch {
                Log.account.error("Removing this Mac from Samsung Find failed: \(LoggableError.describe(error), privacy: .public)")
            }
        }
    }

    private func run(_ id: UInt64) async {
        askLocationPermission()
        await account.setFindTrace { Log.account.info("Find \($0, privacy: .public)") }
        var registered = false
        var busyUntil = Date.distantPast
        // Stopped, or a newer loop runs: this one no longer reports.
        var current: Bool { !Task.isCancelled && loopID == id }
        while current {
            do {
                if !registered {
                    do { try await account.registerFindPush(channel: Self.pushChannel) } catch let error where !(error is CancellationError) {
                        // Not fatal: the device registration below still lists this Mac.
                        Log.account.error("Find push registration failed: \(LoggableError.describe(error), privacy: .public)")
                    }
                    try await account.registerForFind(appVersion: Self.appVersion)
                    registered = true
                }
                let operations = try await account.pendingFindOperations()
                if !operations.isEmpty { busyUntil = Date().addingTimeInterval(Self.busyWindow) }
                for operation in operations where current {
                    try await account.answerFind(operation, with: await reply(to: operation))
                }
                guard current else { return }
                state = .active
            } catch {
                // Stopping cancels the request in flight, which may fail with a network error
                // rather than CancellationError: not a failure to show.
                guard current, !(error is CancellationError) else { return }
                Log.account.error("Samsung Find: \(LoggableError.describe(error), privacy: .public)")
                state = .failed(Self.message(for: error))
                try? await Task.sleep(for: .seconds(30))
                continue
            }
            try? await Task.sleep(for: Date() < busyUntil ? Self.busyInterval : Self.idleInterval)
        }
    }

    /// Stable per install: a new one each time would register a new channel at every launch.
    private static var pushChannel: String {
        let key = "find.pushChannel"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty { return saved }
        let made = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        UserDefaults.standard.set(made, forKey: key)
        return made
    }

    private func reply(to operation: FindOperation) async -> FindReply {
        switch operation.kind {
        case .location:
            guard let fix = await currentLocation() else { return .failed }
            return .location(FindLocation(latitude: fix.coordinate.latitude, longitude: fix.coordinate.longitude,
                                          accuracy: max(fix.horizontalAccuracy, 0), timestamp: fix.timestamp))
        case .connectionCheck:
            return .online(battery: Self.batteryPercent())
        case .searchNearby:
            ring()
            // Ringing is not the BLE beacon Samsung asked for.
            return .failed
        case .stopSearchNearby:
            stopRinging()
            return .done
        case .other:
            return .failed
        }
    }

    /// The reason shown under "Samsung Find non risponde". Samsung's and our own errors carry a
    /// readable text; anything else (the network) uses the system's localized description.
    static func message(for error: Error) -> String {
        switch error {
        case let error as GalaxyError: error.description
        case let error as SamsungHTTPError: error.description
        default: error.localizedDescription
        }
    }

    // MARK: Ring

    private func ring() {
        guard ringing == nil else { return }
        Notifier.post(title: String(localized: "Samsung Find sta cercando questo Mac"),
                      body: String(localized: "Il suono si ferma da solo dopo 30 secondi."))
        ringID &+= 1
        let id = ringID
        ringing = Task { [weak self] in
            let end = Date().addingTimeInterval(Self.ringDuration)
            while Date() < end, !Task.isCancelled {
                NSSound(named: "Sosumi")?.play()
                try? await Task.sleep(for: .milliseconds(1500))
            }
            // A stopped ring still gets here, maybe after a new one started: that one stays stoppable.
            guard let self, self.ringID == id else { return }
            self.ringing = nil
        }
    }

    private func stopRinging() {
        ringing?.cancel()
        ringing = nil
    }

    // MARK: Battery

    /// Charge of the internal battery, nil on a Mac without one.
    static func batteryPercent() -> Int? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            return min(100, max(0, current * 100 / maximum))
        }
        return nil
    }

    static var appVersion: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return (info["GalaxyConnectVersion"] as? String) ?? (info["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }

    // MARK: Location

    private func manager() -> CLLocationManager {
        if let location { return location }
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        location = manager
        return manager
    }

    /// Shown when the switch is turned on, not later while nobody is looking at the Mac. Not
    /// waited for: the Mac registers and reports its battery even if the prompt stays unanswered.
    private func askLocationPermission() {
        let manager = manager()
        guard manager.authorizationStatus == .notDetermined else { return }
        manager.requestWhenInUseAuthorization()
    }

    private func currentLocation() async -> CLLocation? {
        let manager = manager()
        guard manager.authorizationStatus == .authorizedAlways else { return nil }
        if let last = manager.location, last.timestamp.timeIntervalSinceNow > -60 { return last }
        return await withCheckedContinuation { continuation in
            fixWaiters.append(continuation)
            guard fixWaiters.count == 1 else { return }
            fixRequest &+= 1
            let request = fixRequest
            manager.requestLocation()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                // An earlier request's timeout must not end a newer one early.
                guard let self, self.fixRequest == request else { return }
                self.finishFix(nil)
            }
        }
    }

    private func finishFix(_ fix: CLLocation?) {
        let waiters = fixWaiters
        fixWaiters = []
        waiters.forEach { $0.resume(returning: fix) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fix = locations.last
        MainActor.assumeIsolated { finishFix(fix) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        MainActor.assumeIsolated { finishFix(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        MainActor.assumeIsolated { onLocationChange?() }
    }
}
