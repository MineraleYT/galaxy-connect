import Foundation
import CoreBluetooth
import GalaxyCore

/// Finds the account's phone by its BLE advertisement and opens a
/// credit-based L2CAP channel to it. Everything runs on the main queue.
/// Payloads and addresses are never logged.
final class BLETransport: NSObject {
    enum Event {
        case state(String)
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

    var onEvent: ((Event) -> Void)?

    private let fingerprint: Data
    private let target: BluetoothAddress?
    private var manager: CBCentralManager?
    private var peripheral: CBPeripheral?
    private var channel: CBL2CAPChannel?
    private var psm: CBL2CAPPSM = 0
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var outgoing = Data()
    private var closed = false
    // Scan counters for diagnostics (no payloads, no addresses).
    private var seenSamsung = 0
    private var seenMCF = 0
    private var matchedAccount = 0
    private var matchedTarget = 0
    /// Counts by the first 3 bytes after the company id (frame type, not identity).
    private var headers: [String: Int] = [:]
    private var statsTimer: Timer?
    /// While access is denied: watches the authorization, which may not reach the delegate.
    private var accessTimer: Timer?

    init(fingerprint: Data, target: BluetoothAddress?) {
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
            let kinds = self.headers.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key):\($0.value)" }.joined(separator: " ")
            Log.link.info("Scan: samsung=\(self.seenSamsung, privacy: .public) mcf=\(self.seenMCF, privacy: .public) account=\(self.matchedAccount, privacy: .public) target=\(self.matchedTarget, privacy: .public) headers=\(kinds, privacy: .public)")
        }
    }

    /// The phone has authenticated: from now on it may send frames of any allowed size.
    func authenticated() { reader.maximumFrame = ProtoWire.maximumMessage }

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
        accessTimer?.invalidate()
        accessTimer = nil
        Log.link.info("BLE closed: \(reason, privacy: .public)")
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
            outgoing.removeFirst(written)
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
            while let frame = try reader.next() { onEvent?(.frame(frame)) }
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
            onEvent?(.state(String(localized: "Cerco il telefono…")))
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
        guard !closed, let bytes = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              bytes.count >= 4, bytes[bytes.startIndex] == 0x75, bytes[bytes.startIndex + 1] == 0x00 else { return }
        seenSamsung += 1
        let header = bytes.dropFirst(2).prefix(3).map { String(format: "%02x", $0) }.joined()
        headers[header, default: 0] += 1
        if bytes.dropFirst(2).starts(with: [0x02, 0x18]) { seenMCF += 1 }
        if Advertisement.decode(bytes, fingerprint: fingerprint) != nil { matchedAccount += 1 }
        guard let context = Advertisement.decode(bytes, fingerprint: fingerprint, target: target) else { return }
        matchedTarget += 1
        if self.peripheral != nil {
            // Already connected: keep listening for copy events.
            if channel != nil { onEvent?(.advertisement(Data(context.raw))) }
            return
        }
        guard let psm = context.cocPSM else {
            if DebugLog.verbose { Log.link.info("Account advertisement without CoC PSM") }
            return
        }
        Log.link.info("Account device found, PSM \(psm, privacy: .public), connecting")
        self.peripheral = peripheral
        self.psm = CBL2CAPPSM(psm)
        peripheral.delegate = self
        onEvent?(.connecting)
        central.connect(peripheral)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Log.link.info("BLE connected, opening L2CAP")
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
            close(String(localized: "Il telefono non ha aperto il canale."))
            return
        }
        Log.link.info("L2CAP channel open")
        self.channel = channel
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
