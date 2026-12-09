import Foundation
import IOBluetooth
import GalaxyCore

/// What plays on the phone: an AVRCP controller channel (Bluetooth classic
/// L2CAP PSM 0x17, public IOBluetooth API) to the phone's media target.
/// Reads track and play status and sends volume keys; play, pause, next and
/// previous go over Multi Control (see `MultiControlController.pressMedia`),
/// because One UI ignores them from a device that is not its audio output.
///
/// The phone must be paired with this Mac (it is, once it connected to it
/// over Bluetooth). Track titles are never logged.
@MainActor
final class PhoneMediaController: NSObject, IOBluetoothL2CAPChannelDelegate {
    enum State: Equatable {
        case off
        case connecting
        case ready
        case failed(String)
    }

    var onState: ((State) -> Void)?
    var onNowPlaying: ((NowPlaying) -> Void)?
    private(set) var state: State = .off { didSet { if state != oldValue { onState?(state) } } }

    /// The phone's Bluetooth address (the device id).
    let address: String
    private var channel: IOBluetoothL2CAPChannel?
    private var session = PhoneMediaSession()
    private var wanted = false
    private var failures = 0
    private var retry: DispatchWorkItem?
    private var openTimeout: DispatchWorkItem?
    private var refresh: Timer?
    /// Frames waiting to be written, one at a time (see `perform`).
    private var outbox: [Data] = []
    private var pacing: Timer?
    /// Frames written back to back can reach the phone merged into one L2CAP packet
    /// (macOS hands the channel to bluetoothd as a byte stream): the phone then rejects
    /// the first ("Request packet is not valid") and never sees the rest.
    private static let frameGap: TimeInterval = 0.05

    init(address: String) {
        self.address = address
    }

    /// Opens the channel, and opens it again whenever it closes, until `stop()` or `pause()`.
    func start() {
        guard !wanted else { reconnectSoon(); return }
        wanted = true
        failures = 0
        open()
    }

    /// The phone's continuity link went down: close the channel and the Bluetooth classic
    /// link, and wait for `start()`. While a classic link to the phone is up, macOS cannot
    /// open the continuity BLE channel to it ("No such L2CAP connection"), so keeping
    /// this one would stop the phone from coming back.
    func pause() {
        wanted = false
        retry?.cancel()
        retry = nil
        let hadLink = channel != nil || IOBluetoothDevice(addressString: address)?.isConnected() == true
        close()
        if hadLink, let device = IOBluetoothDevice(addressString: address), device.isConnected() {
            Log.link.info("Phone media: closing the Bluetooth classic link for the continuity link")
            _ = device.closeConnection()
        }
        state = .off
    }

    /// Switch turned off: like `pause()`, the classic link must not outlive the channel.
    func stop() { pause() }

    /// Opens the channel again now (the phone came back in range).
    func reconnectSoon() {
        guard wanted, channel == nil else { return }
        retry?.cancel()
        failures = 0
        schedule(after: 1)
    }

    func press(_ key: AVRCP.Key) {
        perform(session.press(key))
    }

    // MARK: Channel

    private func open() {
        guard wanted, channel == nil else { return }
        guard let device = IOBluetoothDevice(addressString: address) else {
            state = .failed(String(localized: "Indirizzo Bluetooth del telefono non valido."))
            return
        }
        guard device.isPaired() else {
            state = .failed(String(localized: "Il telefono non è associato a questo Mac via Bluetooth. Associalo in Impostazioni di Sistema > Bluetooth."))
            return
        }
        state = .connecting
        var newChannel: IOBluetoothL2CAPChannel?
        let result = device.openL2CAPChannelAsync(&newChannel, withPSM: BluetoothL2CAPPSM(AVRCP.psm), delegate: self)
        guard result == kIOReturnSuccess, let newChannel else {
            Log.link.info("Phone media: open failed \(String(format: "0x%x", result), privacy: .public)")
            closedUnexpectedly()
            return
        }
        channel = newChannel
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.state == .connecting else { return }
            Log.link.info("Phone media: open timed out")
            self.close()
            self.closedUnexpectedly()
        }
        openTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }

    private func close() {
        openTimeout?.cancel()
        openTimeout = nil
        refresh?.invalidate()
        refresh = nil
        pacing?.invalidate()
        pacing = nil
        outbox = []
        if let channel {
            _ = channel.setDelegate(nil)
            _ = channel.close()
        }
        channel = nil
        session = PhoneMediaSession()
        onNowPlaying?(NowPlaying())
    }

    /// Retries with a growing delay (5 s up to 2 min): the phone may be out of range.
    private func closedUnexpectedly() {
        guard wanted else { return }
        failures += 1
        if failures >= 3 {
            state = .failed(String(localized: "Il telefono non risponde via Bluetooth. Riprovo tra poco; se continua, spegni e riaccendi il Bluetooth del telefono."))
        } else {
            state = .connecting
        }
        schedule(after: min(120, 5 * pow(2, Double(failures - 1))))
    }

    private func schedule(after seconds: TimeInterval) {
        retry?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.open() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func perform(_ outputs: [PhoneMediaSession.Output]) {
        for output in outputs {
            switch output {
            case .send(let data):
                outbox.append(data)
            case .changed(let nowPlaying):
                onNowPlaying?(nowPlaying)
            }
        }
        if pacing == nil { writeNext() }
    }

    /// Writes one frame, then the next after `frameGap`, until the outbox is empty.
    private func writeNext() {
        guard let channel, !outbox.isEmpty else {
            pacing?.invalidate()
            pacing = nil
            return
        }
        var bytes = [UInt8](outbox.removeFirst())
        let result = channel.writeSync(&bytes, length: UInt16(bytes.count))
        if result != kIOReturnSuccess { Log.link.info("Phone media: write failed \(String(format: "0x%x", result), privacy: .public)") }
        if pacing == nil {
            pacing = Timer.scheduledTimer(withTimeInterval: Self.frameGap, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.writeNext() }
            }
        }
    }

    // MARK: IOBluetoothL2CAPChannelDelegate

    nonisolated func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard l2capChannel === channel else { return }
            openTimeout?.cancel()
            guard error == kIOReturnSuccess else {
                Log.link.info("Phone media: channel refused \(String(format: "0x%x", error), privacy: .public)")
                channel = nil
                closedUnexpectedly()
                return
            }
            Log.link.info("Phone media: AVRCP channel open")
            failures = 0
            state = .ready
            perform(session.start())
            // The phone sends no position updates while a track plays; ask now and then.
            refresh = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.session.nowPlaying.isPlaying else { return }
                    self.perform(self.session.refresh())
                }
            }
        }
    }

    nonisolated func l2capChannelData(_ l2capChannel: IOBluetoothL2CAPChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0, dataLength <= 65_536 else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        MainActor.assumeIsolated {
            guard l2capChannel === channel else { return }
            perform(session.receive(data))
        }
    }

    nonisolated func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        MainActor.assumeIsolated {
            guard l2capChannel === channel else { return }
            Log.link.info("Phone media: AVRCP channel closed")
            channel = nil
            close()
            closedUnexpectedly()
        }
    }
}
