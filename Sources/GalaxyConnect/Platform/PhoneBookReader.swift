import Foundation
import IOBluetooth
import GalaxyCore

/// Reads the contacts of a phone paired with this Mac, once: asks the phone for the channel of its PBAP server
/// (`PhoneBookSearch`), opens it, runs a `PhoneBookSession` and closes everything. The phone may ask its owner first.
///
/// Uses Bluetooth classic: only while the continuity link is up, or it could not open (see Research/README.md,
/// "Classic link blocks the continuity link"). Without channels macOS drops the classic link by itself in a few seconds.
/// `closeConnection()` isn't for here: `isConnected()` counts the BLE link too, so it can't tell which one is up.
@MainActor
final class PhoneBookReader: NSObject, IOBluetoothL2CAPChannelDelegate, IOBluetoothRFCOMMChannelDelegate {
    enum Failure: Error {
        case notPaired
        /// The phone offers no contacts over Bluetooth.
        case unsupported
        /// Nothing came back, or the channel closed halfway.
        case noAnswer
    }

    /// The phone gives its owner 30 s to answer the request for contacts.
    private static let patience: Duration = .seconds(45)

    private let device: IOBluetoothDevice
    private var searchChannel: IOBluetoothL2CAPChannel?
    private var search = PhoneBookSearch()
    private var channel: IOBluetoothRFCOMMChannel?
    private var session = PhoneBookSession()
    /// Set for as long as the reading lasts: what the channels report after its end is ignored.
    private var waiting: CheckedContinuation<Data, Error>?
    private var timeout: Task<Void, Never>?

    init(address: String) throws {
        guard let device = IOBluetoothDevice(addressString: address), device.isPaired() else { throw Failure.notPaired }
        self.device = device
    }

    /// The contacts as vCards.
    func read() async throws -> Data {
        defer {
            closeSearch()
            if let channel {
                _ = channel.setDelegate(nil)
                _ = channel.close()
            }
            channel = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            waitForPhone()
            // Always asked anew: the channel's number changes when the phone's Bluetooth restarts.
            var newChannel: IOBluetoothL2CAPChannel?
            let result = device.openL2CAPChannelAsync(&newChannel, withPSM: BluetoothL2CAPPSM(PhoneBookSearch.psm), delegate: self)
            searchChannel = newChannel
            if result != kIOReturnSuccess { failed("service search", result) }
        }
    }

    private func closeSearch() {
        guard let searchChannel else { return }
        _ = searchChannel.setDelegate(nil)
        _ = searchChannel.close()
        self.searchChannel = nil
    }

    private func failed(_ step: StaticString, _ code: IOReturn) {
        Log.link.info("Phone book: \(step, privacy: .public) failed \(String(format: "0x%x", code), privacy: .public)")
        end(.failure(Failure.noAnswer))
    }

    func cancel() { end(.failure(CancellationError())) }

    private func end(_ result: Result<Data, Error>) {
        timeout?.cancel()
        waiting?.resume(with: result)
        waiting = nil
    }

    /// Gives up when the phone stays silent.
    private func waitForPhone() {
        timeout?.cancel()
        timeout = Task { [weak self] in
            try? await Task.sleep(for: Self.patience)
            if !Task.isCancelled { self?.end(.failure(Failure.noAnswer)) }
        }
    }

    private func send(_ data: Data) {
        guard let channel else { return }
        let size = max(1, Int(channel.getMTU()))
        for start in stride(from: 0, to: data.count, by: size) {
            var bytes = [UInt8](data.dropFirst(start).prefix(size))
            let result = channel.writeSync(&bytes, length: UInt16(bytes.count))
            guard result == kIOReturnSuccess else { return failed("write", result) }
        }
    }

    // MARK: Service search

    nonisolated func l2capChannelOpenComplete(_ l2capChannel: IOBluetoothL2CAPChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard waiting != nil, let searchChannel else { return }
            guard error == kIOReturnSuccess else { return failed("service search", error) }
            var bytes = [UInt8](PhoneBookSearch.request)
            let result = searchChannel.writeSync(&bytes, length: UInt16(bytes.count))
            if result != kIOReturnSuccess { failed("service search", result) }
        }
    }

    nonisolated func l2capChannelData(_ l2capChannel: IOBluetoothL2CAPChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        MainActor.assumeIsolated {
            guard waiting != nil, channel == nil, let answer = search.receive(data) else { return }
            guard case .channel(let number) = answer else { return end(.failure(Failure.unsupported)) }
            var newChannel: IOBluetoothRFCOMMChannel?
            let result = device.openRFCOMMChannelAsync(&newChannel, withChannelID: number, delegate: self)
            channel = newChannel
            if result != kIOReturnSuccess { failed("channel", result) }
        }
    }

    nonisolated func l2capChannelClosed(_ l2capChannel: IOBluetoothL2CAPChannel!) {
        MainActor.assumeIsolated {
            searchChannel = nil
            if waiting != nil, channel == nil { end(.failure(Failure.noAnswer)) }
        }
    }

    // MARK: Contacts

    nonisolated func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard waiting != nil else { return }
            guard error == kIOReturnSuccess else { return failed("channel", error) }
            closeSearch()
            waitForPhone()
            send(session.start())
        }
    }

    nonisolated func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        MainActor.assumeIsolated {
            guard waiting != nil else { return }
            waitForPhone()
            for output in session.receive(data) {
                switch output {
                case .send(let data): send(data)
                case .finished(let cards): end(.success(cards))
                case .failed(let failure): end(.failure(failure))
                }
            }
        }
    }

    nonisolated func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel!) {
        MainActor.assumeIsolated {
            if waiting != nil { end(.failure(Failure.noAnswer)) }
        }
    }
}
