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

    init(address: String) {
        self.address = address
    }

    /// Opens the channel, and opens it again whenever it closes, until `stop()`.
    func start() {
        guard !wanted else { return }
        wanted = true
        failures = 0
        open()
    }

    func stop() {
        wanted = false
        retry?.cancel()
        retry = nil
        close()
        state = .off
    }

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
            state = .failed(String(localized: "Il telefono non risponde via Bluetooth. Riprovo tra poco."))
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
                guard let channel else { return }
                var bytes = [UInt8](data)
                let result = channel.writeSync(&bytes, length: UInt16(bytes.count))
                if result != kIOReturnSuccess { Log.link.info("Phone media: write failed \(String(format: "0x%x", result), privacy: .public)") }
            case .changed(let nowPlaying):
                onNowPlaying?(nowPlaying)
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
