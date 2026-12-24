import Foundation
import IOBluetooth
import CoreAudio
import GalaxyCore

/// Paired Galaxy Buds: RFCOMM control channel plus macOS audio output.
/// Auto switch: when the Mac starts playing audio, ask the Buds to move to
/// the Mac and select them as output. Only playback state is read; no audio.
@MainActor
final class BudsController: NSObject, IOBluetoothRFCOMMChannelDelegate {
    struct Buds: Identifiable, Hashable {
        let id: String      // Bluetooth address
        let name: String
    }

    enum State: Equatable {
        case idle
        case switching
        case onMac
        case failed(String)
    }

    var onState: ((State) -> Void)?

    private static let services = ["F8620674-A1ED-41AB-A8B9-DE9AD655729D", "00001101-0000-1000-8000-00805F9B34FD", "00001101-0000-1000-8000-00805F9B34FB"]

    private var channel: IOBluetoothRFCOMMChannel?
    /// Address of the Buds `channel` is open to; it must match before the channel is reused.
    private var channelBuds: String?
    private var opening: CheckedContinuation<Void, Error>?
    private var querying: CheckedContinuation<Void, Error>?
    private var decoder = BudsDecoder()
    private var pollTimer: Timer?
    private var wasPlaying = false
    private var busy = false
    private(set) var autoSwitch: Buds?

    // MARK: Paired devices

    static func paired() -> [Buds] {
        let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        var seen = Set<String>()
        return devices.compactMap { device -> Buds? in
            guard let address = device.addressString, let name = device.name else { return nil }
            let hasSamsungService = services.prefix(2).contains { text in
                guard let id = uuid(text) else { return false }
                return device.getServiceRecord(for: id) != nil
            }
            guard name.localizedCaseInsensitiveContains("buds") || hasSamsungService, seen.insert(address).inserted else { return nil }
            return Buds(id: address, name: name)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func uuid(_ string: String) -> IOBluetoothSDPUUID? {
        guard var value = UUID(uuidString: string)?.uuid else { return nil }
        return withUnsafePointer(to: &value) { IOBluetoothSDPUUID(bytes: $0, length: 16) }
    }

    // MARK: Auto switch

    func setAutoSwitch(_ buds: Buds?) {
        autoSwitch = buds
        // Different Buds chosen: release the previous pair's control channel.
        // Not mid-switch; takeAudio checks the channel's Buds itself.
        if let buds, !busy, channel != nil, channelBuds != buds.id { closeChannel() }
        pollTimer?.invalidate()
        pollTimer = nil
        guard buds != nil else { return }
        wasPlaying = Self.defaultOutputIsPlaying()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard let buds = autoSwitch, !busy else { return }
        let playing = Self.defaultOutputIsPlaying()
        defer { wasPlaying = playing }
        guard playing, !wasPlaying, !Self.outputIsSelected(buds) else { return }
        Log.link.info("Mac audio started; moving Buds to the Mac")
        Task { await takeAudio(buds) }
    }

    /// Moves the Buds' audio to this Mac and selects them as output.
    func takeAudio(_ buds: Buds) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        onState?(.switching)
        do {
            if channel != nil, channelBuds != buds.id {
                Log.link.info("Buds control channel belongs to other Buds; reconnecting")
                closeChannel()
            }
            if channel == nil { try await connect(buds) }
            try send(.takeAudio)
            // The Buds need a moment to bring up the audio link to the Mac.
            for _ in 0..<20 {
                if try Self.selectOutput(buds) {
                    try? send(.output(selected: true))
                    onState?(.onMac)
                    return
                }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw GalaxyError.rejected(String(localized: "Le Buds non sono comparse tra le uscite audio del Mac."))
        } catch {
            // Never keep a channel that failed to open or to send: it would be reused as is.
            closeChannel()
            Log.link.error("Buds switch failed: \(LoggableError.describe(error), privacy: .public)")
            onState?(.failed(String(describing: error)))
        }
    }

    // MARK: RFCOMM

    private func connect(_ buds: Buds) async throws {
        guard let device = IOBluetoothDevice(addressString: buds.id), device.isPaired() else {
            throw GalaxyError.rejected(String(localized: "Abbina le Buds al Mac in Impostazioni di Sistema > Bluetooth."))
        }
        let timeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.fail(GalaxyError.rejected(String(localized: "Le Buds non rispondono. Tienile vicine e riprova.")))
        }
        defer { timeout.cancel() }

        if controlChannel(device) == nil {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                querying = continuation
                let result = device.performSDPQuery(self, uuids: Self.services.compactMap(Self.uuid))
                if result != kIOReturnSuccess { fail(GalaxyError.rejected(String(localized: "Ricerca dei servizi delle Buds non riuscita."))) }
            }
        }
        guard let number = controlChannel(device) else { throw GalaxyError.rejected(String(localized: "Queste cuffie non hanno il controllo Galaxy Buds.")) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            opening = continuation
            var newChannel: IOBluetoothRFCOMMChannel?
            let result = device.openRFCOMMChannelAsync(&newChannel, withChannelID: number, delegate: self)
            channel = newChannel
            channelBuds = newChannel == nil ? nil : buds.id
            if result != kIOReturnSuccess { fail(GalaxyError.rejected(String(localized: "Apertura del controllo Buds non riuscita."))) }
        }
        try send(.features)
        try send(.computerInfo)
        try send(.autoSwitchVersion(3))
    }

    private func controlChannel(_ device: IOBluetoothDevice) -> BluetoothRFCOMMChannelID? {
        for uuid in Self.services.compactMap(Self.uuid) {
            var id: BluetoothRFCOMMChannelID = 0
            if let record = device.getServiceRecord(for: uuid), record.getRFCOMMChannelID(&id) == kIOReturnSuccess, id != 0 { return id }
        }
        return nil
    }

    private func send(_ packet: BudsPacket) throws {
        guard let channel else { throw GalaxyError.rejected(String(localized: "Buds non collegate.")) }
        var bytes = try packet.encoded()
        let result = bytes.withUnsafeMutableBytes { channel.writeSync($0.baseAddress, length: UInt16($0.count)) }
        guard result == kIOReturnSuccess else { throw GalaxyError.rejected(String(localized: "Invio alle Buds non riuscito.")) }
    }

    func disconnect() {
        setAutoSwitch(nil)
        fail(GalaxyError.rejected("Disconnesso."))
    }

    private func fail(_ error: Error) {
        let q = querying; querying = nil; q?.resume(throwing: error)
        let o = opening; opening = nil; o?.resume(throwing: error)
        closeChannel()
    }

    private func closeChannel() {
        if let channel { _ = channel.setDelegate(nil); _ = channel.close() }
        channel = nil
        channelBuds = nil
        decoder = BudsDecoder()
    }

    @objc nonisolated func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        MainActor.assumeIsolated {
            let pending = querying
            querying = nil
            if status == kIOReturnSuccess { pending?.resume() } else { pending?.resume(throwing: GalaxyError.rejected(String(localized: "Ricerca dei servizi delle Buds non riuscita."))) }
        }
    }

    nonisolated func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            let pending = opening
            opening = nil
            if error == kIOReturnSuccess { pending?.resume() } else {
                if rfcommChannel === channel { channel = nil; channelBuds = nil }
                pending?.resume(throwing: GalaxyError.rejected(String(localized: "Le Buds hanno rifiutato il collegamento.")))
            }
        }
    }

    nonisolated func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0, dataLength <= 65_536 else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        MainActor.assumeIsolated {
            for packet in decoder.append(data) {
                if let status = packet.multipoint, DebugLog.verbose {
                    Log.link.info("Buds status: background \(status.background, privacy: .public) stream \(status.stream, privacy: .public)")
                }
            }
        }
    }

    nonisolated func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        MainActor.assumeIsolated {
            // A late close from a channel already replaced must not drop the current one.
            guard rfcommChannel === channel else { return }
            channel = nil
            channelBuds = nil
            decoder = BudsDecoder()
        }
    }

    // MARK: Core Audio

    private static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func defaultOutput() -> AudioDeviceID? {
        var key = address(kAudioHardwarePropertyDefaultOutputDevice)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var device: AudioDeviceID = 0
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key, 0, nil, &size, &device) == noErr, device != 0 else { return nil }
        return device
    }

    private static func uint32(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> UInt32 {
        var key = address(selector)
        var size = UInt32(MemoryLayout<UInt32>.size)
        var value: UInt32 = 0
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value) == noErr else { return 0 }
        return value
    }

    private static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String? {
        var key = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(device, &key, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }

    static func defaultOutputIsPlaying() -> Bool {
        guard let device = defaultOutput() else { return false }
        return uint32(device, kAudioDevicePropertyDeviceIsRunningSomewhere) != 0
    }

    private static func budsOutput(_ buds: Buds) -> AudioDeviceID? {
        var key = address(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &key, 0, nil, &size) == noErr, size > 0 else { return nil }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard devices.withUnsafeMutableBytes({ AudioObjectGetPropertyData(system, &key, 0, nil, &size, $0.baseAddress!) }) == noErr else { return nil }
        let wanted = buds.id.lowercased().filter { $0.isHexDigit }
        return devices.first { device in
            let transport = uint32(device, kAudioDevicePropertyTransportType)
            guard transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE else { return false }
            let uid = (string(device, kAudioDevicePropertyDeviceUID) ?? "").lowercased().filter { $0.isHexDigit }
            let name = string(device, kAudioObjectPropertyName) ?? ""
            guard uid.contains(wanted) || name.caseInsensitiveCompare(buds.name) == .orderedSame else { return false }
            var streams = address(kAudioDevicePropertyStreams, scope: kAudioDevicePropertyScopeOutput)
            var streamSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &streamSize) == noErr && streamSize > 0
        }
    }

    static func outputIsSelected(_ buds: Buds) -> Bool {
        guard let output = budsOutput(buds) else { return false }
        return defaultOutput() == output
    }

    /// Selects the Buds as macOS output. Returns false while they are not available yet.
    static func selectOutput(_ buds: Buds) throws -> Bool {
        guard var output = budsOutput(buds) else { return false }
        var key = address(kAudioHardwarePropertyDefaultOutputDevice)
        let status = AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &key, 0, nil, UInt32(MemoryLayout<AudioDeviceID>.size), &output)
        guard status == noErr else { throw GalaxyError.rejected(String(localized: "macOS non ha selezionato le Buds come uscita audio.")) }
        return defaultOutput() == output
    }
}
