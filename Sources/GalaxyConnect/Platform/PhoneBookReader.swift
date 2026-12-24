import Foundation
import IOBluetooth
import GalaxyCore

/// Reads the contacts of a phone paired with this Mac, once: finds the phone's PBAP server, opens an RFCOMM
/// channel to it, runs a `PhoneBookSession` and closes everything. The phone may ask its owner first.
///
/// Uses Bluetooth classic: only while the continuity link is up, or it could not open (see Research/README.md,
/// "Classic link blocks the continuity link").
@MainActor
final class PhoneBookReader: NSObject, IOBluetoothRFCOMMChannelDelegate {
    enum Failure: Error {
        case notPaired
        /// The phone offers no contacts over Bluetooth.
        case unsupported
        /// Nothing came back, or the channel closed halfway.
        case noAnswer
    }

    private static let service = BluetoothSDPUUID16(kBluetoothSDPUUID16ServiceClassPhonebookAccess_PSE.rawValue)
    /// The phone gives its owner 30 s to answer the request for contacts.
    private static let patience: Duration = .seconds(45)

    private let device: IOBluetoothDevice
    private var channel: IOBluetoothRFCOMMChannel?
    private var session = PhoneBookSession()
    private var waiting: CheckedContinuation<Data, Error>?
    private var timeout: Task<Void, Never>?
    private var over = false
    /// Keeps this object for IOBluetooth, which calls it back even after a timeout.
    private var searching: PhoneBookReader?
    /// The classic link was already up for something else: it isn't this reader's to close.
    private let foundLink: Bool

    init(address: String) throws {
        guard let device = IOBluetoothDevice(addressString: address), device.isPaired() else { throw Failure.notPaired }
        self.device = device
        foundLink = device.isConnected()
    }

    /// The contacts as vCards. `keepsLink` tells at the end whether something else has come to need the classic link.
    func read(keepsLink: () -> Bool) async throws -> Data {
        defer {
            if let channel {
                _ = channel.setDelegate(nil)
                _ = channel.close()
            }
            channel = nil
            if !foundLink, !keepsLink(), device.isConnected() { _ = device.closeConnection() }
        }
        return try await withCheckedThrowingContinuation { continuation in
            waiting = continuation
            waitForPhone()
            // Always asked anew: the channel's number changes when the phone's Bluetooth restarts.
            guard let uuid = IOBluetoothSDPUUID(uuid16: Self.service), device.performSDPQuery(self, uuids: [uuid]) == kIOReturnSuccess else {
                return end(.failure(Failure.noAnswer))
            }
            searching = self
        }
    }

    func cancel() { end(.failure(CancellationError())) }

    private func end(_ result: Result<Data, Error>) {
        over = true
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
            guard channel.writeSync(&bytes, length: UInt16(bytes.count)) == kIOReturnSuccess else { return end(.failure(Failure.noAnswer)) }
        }
    }

    @objc nonisolated func sdpQueryComplete(_ device: IOBluetoothDevice!, status: IOReturn) {
        MainActor.assumeIsolated {
            searching = nil
            guard !over, channel == nil else { return }
            guard status == kIOReturnSuccess else {
                Log.link.info("Phone book: service search failed \(String(format: "0x%x", status), privacy: .public)")
                return end(.failure(Failure.noAnswer))
            }
            var number: BluetoothRFCOMMChannelID = 0
            guard let record = self.device.getServiceRecord(for: IOBluetoothSDPUUID(uuid16: Self.service)),
                  record.getRFCOMMChannelID(&number) == kIOReturnSuccess else { return end(.failure(Failure.unsupported)) }
            let result = self.device.openRFCOMMChannelAsync(&channel, withChannelID: number, delegate: self)
            if result != kIOReturnSuccess { end(.failure(Failure.noAnswer)) }
        }
    }

    nonisolated func rfcommChannelOpenComplete(_ rfcommChannel: IOBluetoothRFCOMMChannel!, status error: IOReturn) {
        MainActor.assumeIsolated {
            guard !over else { return }
            guard error == kIOReturnSuccess else {
                Log.link.info("Phone book: channel refused \(String(format: "0x%x", error), privacy: .public)")
                return end(.failure(Failure.noAnswer))
            }
            waitForPhone()
            send(session.start())
        }
    }

    nonisolated func rfcommChannelData(_ rfcommChannel: IOBluetoothRFCOMMChannel!, data dataPointer: UnsafeMutableRawPointer!, length dataLength: Int) {
        guard let dataPointer, dataLength > 0 else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        MainActor.assumeIsolated {
            guard !over else { return }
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
            if !over { end(.failure(Failure.noAnswer)) }
        }
    }
}
