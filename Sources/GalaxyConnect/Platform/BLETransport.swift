import Foundation
import CoreBluetooth
import GalaxyCore

/// Finds the account's phone by its BLE advertisement and opens a
/// credit-based L2CAP channel to it. Everything runs on the main queue.
/// Payloads and addresses are never logged.
final class BLETransport: NSObject {
    enum Event {
        case state(String)
        /// Listening for the phone.
        case scanning
        /// The account's phone was found and a connection to it started.
        case connecting
        case opened
        case frame(Data)
        /// A fresh account advertisement seen while connected (clipboard copy events).
        case advertisement(Data)
        /// Bluetooth can't be used (access denied, or no suitable hardware). The transport
        /// stays open and carries on by itself once it can: don't start over.
        case unavailable(String)
        case closed(String)
    }

    /// What one transport passes on to the next one for the same device.
    struct Memory {
        var backoff = ConnectBackoff()
        /// The device's identity for CoreBluetooth, once it has authenticated.
        var peripheral: UUID?
        /// When the last authenticated link ended.
        var downSince: ContinuousClock.Instant?
    }

    var onEvent: ((Event) -> Void)?
    private(set) var memory: Memory

    private let fingerprint: Data
    private let target: BluetoothAddress?
    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var channel: CBL2CAPChannel?
    private var psm: CBL2CAPPSM = 0
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var outgoing = Data()
    private var closed = false
    /// The phone has authenticated on this transport.
    private var linked = false
    // Scan counters for diagnostics (no payloads, no addresses).
    private var seenSamsung = 0
    private var seenMCF = 0
    private var matchedAccount = 0
    private var matchedTarget = 0
    /// Counts by the first 3 bytes after the company id (frame type, not identity).
    private var headers: [String: Int] = [:]
    /// Account frames that don't say which device they are from, or say it is ours but offer no channel.
    private var withoutHint = 0
    private var withoutPSM = 0
    /// Advertisements ignored because it was too early to connect again.
    private var heldBack = 0
    /// Everything heard from the device we were connected to, whatever it sent: tells a silent
    /// phone from one we hear but don't recognize.
    private var known = (any: 0, samsung: 0, account: 0)
    /// Reports so far; only the 1st, 2nd, 4th, 8th... are kept by the system log.
    private var reports = 0
    // When each step of this attempt was reached.
    private var scanningAt: ContinuousClock.Instant?
    private var foundAt: ContinuousClock.Instant?
    private var connectedAt: ContinuousClock.Instant?
    private var openedAt: ContinuousClock.Instant?
    private var statsTimer: Timer?
    /// Gives up on a device that does not answer.
    private var connectTimer: Timer?
    /// While access is denied: watches the authorization, which may not reach the delegate.
    private var accessTimer: Timer?

    init(fingerprint: Data, target: BluetoothAddress?, memory: Memory = Memory()) {
        self.memory = memory
        self.fingerprint = fingerprint
        self.target = target
        super.init()
    }

    func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        manager = CBCentralManager(delegate: self, queue: .main, options: [CBCentralManagerOptionShowPowerAlertKey: true])
        startStats()
    }

    private func startStats() {
        guard statsTimer == nil else { return }
        statsTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            guard let self, self.channel == nil else { return }
            self.reports += 1
            // The phone may be away for hours: keep fewer and fewer lines.
            self.reportScan(keep: self.reports & (self.reports - 1) == 0)
        }
    }

    /// What was heard while looking for the phone. `keep`: also store it in the system log.
    private func reportScan(keep: Bool) {
        let kinds = headers.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key):\($0.value)" }.joined(separator: " ")
        let last = memory.peripheral == nil ? "not known yet"
            : "adverts=\(known.any) samsung=\(known.samsung) account=\(known.account)"
        Log.link.log(level: keep ? .default : .info, "Scan \(Self.seconds(self.scanningAt, .now), privacy: .public): samsung=\(self.seenSamsung, privacy: .public) mcf=\(self.seenMCF, privacy: .public) account=\(self.matchedAccount, privacy: .public) target=\(self.matchedTarget, privacy: .public) noHint=\(self.withoutHint, privacy: .public) noPSM=\(self.withoutPSM, privacy: .public) held=\(self.heldBack, privacy: .public) headers=\(kinds, privacy: .public) | our device: \(last, privacy: .public)")
    }

    private static func seconds(_ from: ContinuousClock.Instant?, _ to: ContinuousClock.Instant?) -> String {
        guard let from, let to else { return "-" }
        return String(format: "%.2f s", from.duration(to: to) / .seconds(1))
    }

    /// The phone has authenticated: from now on it may send frames of any allowed size.
    func authenticated() {
        reader.maximumFrame = ProtoWire.maximumMessage
        let now = ContinuousClock.now
        Log.link.notice("Bluetooth link ready: scan \(Self.seconds(self.scanningAt, self.foundAt), privacy: .public), connect \(Self.seconds(self.foundAt, self.connectedAt), privacy: .public), channel \(Self.seconds(self.connectedAt, self.openedAt), privacy: .public), handshake \(Self.seconds(self.openedAt, now), privacy: .public), down for \(Self.seconds(self.memory.downSince, now), privacy: .public)")
        memory.backoff.authenticated(now: now)
        memory.peripheral = peripheral?.identifier
        memory.downSince = nil
        linked = true
    }

    func send(_ data: Data) {
        guard !closed, channel != nil else { return }
        outgoing.append(data)
        flush()
    }

    func close(_ reason: String = String(localized: "Connessione chiusa.")) {
        guard !closed else { return }
        closed = true
        statsTimer?.invalidate()
        statsTimer = nil
        connectTimer?.invalidate()
        connectTimer = nil
        accessTimer?.invalidate()
        accessTimer = nil
        Log.link.notice("BLE closed: \(reason, privacy: .public)")
        if peripheral != nil { memory.backoff.ended() }
        if linked { memory.downSince = .now }
        if manager?.state == .poweredOn { manager?.stopScan() }
        if let channel {
            for stream in [channel.inputStream as Stream, channel.outputStream as Stream] {
                stream.delegate = nil
                stream.close()
                stream.remove(from: .main, forMode: .common)
            }
        }
        if let peripheral { manager?.cancelPeripheralConnection(peripheral) }
        channel = nil
        peripheral = nil
        manager?.delegate = nil
        manager = nil
        onEvent?(.closed(reason))
    }

    private func flush() {
        guard let stream = channel?.outputStream else { return }
        while !outgoing.isEmpty && stream.hasSpaceAvailable {
            let written = outgoing.withUnsafeBytes { buffer in
                stream.write(buffer.bindMemory(to: UInt8.self).baseAddress!, maxLength: buffer.count)
            }
            if written < 0 { close(String(localized: "Scrittura Bluetooth non riuscita.")); return }
            if written == 0 { return }
            // `removeFirst` only moves the start: the bytes already sent stay in memory until the storage goes.
            if written == outgoing.count { outgoing = Data() } else { outgoing.removeFirst(written) }
        }
    }

    private func readAvailable(_ stream: InputStream) {
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { close(String(localized: "Lettura Bluetooth non riuscita.")); return }
            if count == 0 { break }
            reader.append(Data(buffer.prefix(count)))
        }
        do {
            while !closed, let frame = try reader.next() { onEvent?(.frame(frame)) }
        } catch {
            close(String(localized: "Il telefono ha inviato dati non validi."))
        }
    }
}

extension BLETransport: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard !closed else { return }
        Log.link.info("Bluetooth state \(central.state.rawValue, privacy: .public)")
        if central.state != .unauthorized {
            accessTimer?.invalidate()
            accessTimer = nil
        }
        switch central.state {
        case .poweredOn:
            startStats()
            if scanningAt == nil { scanningAt = .now }
            onEvent?(.scanning)
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
        case .poweredOff:
            // A powered-off radio drops the link; start over once it is back.
            if peripheral != nil { close(String(localized: "Il Bluetooth è spento.")); return }
            onEvent?(.state(String(localized: "Il Bluetooth è spento.")))
        case .unauthorized:
            unavailable(String(localized: "Consenti il Bluetooth a Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Bluetooth."))
            watchAccess()
        case .unsupported:
            unavailable(String(localized: "Questo Mac non supporta il Bluetooth necessario."))
        default:
            break
        }
    }

    /// Bluetooth can't be used for now. A new manager would only report the same state, so this
    /// one is kept: it tells the delegate when the state changes.
    private func unavailable(_ reason: String) {
        // A link that was up is gone: start over, and the new manager reports the same state.
        if peripheral != nil { close(reason); return }
        statsTimer?.invalidate()
        statsTimer = nil
        Log.link.info("Bluetooth unavailable: \(reason, privacy: .public)")
        onEvent?(.unavailable(reason))
    }

    /// Once access is granted in System Settings, starts over with a new manager in case this
    /// one never reports the change.
    private func watchAccess() {
        guard accessTimer == nil else { return }
        accessTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, CBManager.authorization == .allowedAlways, self.manager?.state == .unauthorized else { return }
            Log.link.info("Bluetooth access granted, starting over")
            self.close(String(localized: "Accesso al Bluetooth consentito."))
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        guard !closed else { return }
        let isKnown = peripheral.identifier == memory.peripheral
        if isKnown { known.any += 1 }
        guard let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              bytes.count >= 4, bytes[bytes.startIndex] == 0x75, bytes[bytes.startIndex + 1] == 0x00 else { return }
        seenSamsung += 1
        if isKnown { known.samsung += 1 }
        let header = bytes.dropFirst(2).prefix(3).map { String(format: "%02x", $0) }.joined()
        headers[header, default: 0] += 1
        if bytes.dropFirst(2).starts(with: [0x02, 0x18]) { seenMCF += 1 }
        if let any = Advertisement.decode(bytes, fingerprint: fingerprint) {
            matchedAccount += 1
            if isKnown { known.account += 1 }
            if !any.hasAddressHint { withoutHint += 1 }
        }
        guard let context = Advertisement.decode(bytes, fingerprint: fingerprint, target: target) else { return }
        matchedTarget += 1
        if self.peripheral != nil {
            // Already connected: keep listening for copy events.
            if channel != nil {
                onEvent?(.advertisement(Data(context.raw)))
            } else if connectedAt == nil, peripheral.identifier == self.peripheral?.identifier, let psm = context.cocPSM {
                // Still connecting: the phone may have moved to another channel meanwhile.
                self.psm = CBL2CAPPSM(psm)
            }
            return
        }
        guard let psm = context.cocPSM else {
            withoutPSM += 1
            if DebugLog.verbose { Log.link.info("Account advertisement without CoC PSM") }
            return
        }
        guard memory.backoff.allows(psm: psm) else { heldBack += 1; return }
        foundAt = .now
        reportScan(keep: true)
        Log.link.info("Account device found, PSM \(psm, privacy: .public), connecting")
        self.peripheral = peripheral
        self.psm = CBL2CAPPSM(psm)
        memory.backoff.started(psm: psm)
        peripheral.delegate = self
        onEvent?(.connecting)
        central.connect(peripheral)
        guard let timeout = memory.backoff.connectTimeout else { return }
        connectTimer = Timer.scheduledTimer(withTimeInterval: timeout / .seconds(1), repeats: false) { [weak self] _ in
            guard let self, self.connectedAt == nil else { return }
            Log.link.notice("The device did not answer, looking for it again")
            self.close(String(localized: "Il telefono non ha completato il collegamento in tempo."))
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Log.link.info("BLE connected, opening L2CAP")
        connectTimer?.invalidate()
        connectedAt = .now
        memory.backoff.started(psm: psm)
        peripheral.openL2CAPChannel(psm)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        if let error = error as? CBError, error.code == .connectionLimitReached {
            close(String(localized: "macOS ha raggiunto il limite di connessioni Bluetooth."))
        } else {
            close(String(localized: "Collegamento Bluetooth non riuscito."))
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        close(String(localized: "Il telefono si è disconnesso."))
    }
}

extension BLETransport: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didOpen channel: CBL2CAPChannel?, error: Error?) {
        guard let channel, error == nil else {
            Log.link.error("L2CAP open failed: \(LoggableError.describe(error), privacy: .public)")
            memory.backoff.refused()
            close(String(localized: "Il telefono non ha aperto il canale."))
            return
        }
        Log.link.info("L2CAP channel open")
        self.channel = channel
        openedAt = .now
        for stream in [channel.inputStream as Stream, channel.outputStream as Stream] {
            stream.delegate = self
            stream.schedule(in: .main, forMode: .common)
            stream.open()
        }
        onEvent?(.opened)
    }
}

extension BLETransport: StreamDelegate {
    func stream(_ stream: Stream, handle event: Stream.Event) {
        if event.contains(.errorOccurred) || event.contains(.endEncountered) {
            close(String(localized: "Il canale Bluetooth si è chiuso."))
            return
        }
        if event.contains(.hasSpaceAvailable) { flush() }
        if event.contains(.hasBytesAvailable), let input = stream as? InputStream { readAvailable(input) }
    }
}
