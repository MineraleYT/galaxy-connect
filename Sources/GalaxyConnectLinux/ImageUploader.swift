import Foundation
import GalaxyCore

/// Sends one image archive to a data channel the phone opened for it: initiator handshake
/// with the channel name, then an `ImageUpload`. The Linux counterpart of the Mac's
/// UploadConnection. Callbacks run on the main queue.
final class ImageUploader {
    var onFinish: ((Result<Void, Error>) -> Void)?

    private let host: String
    private let port: UInt16
    private let channel: String
    private let profile: AccountProfile
    private var upload: ImageUpload
    private var link: SocketLink?
    private var initiator: Handshake.Initiator?
    private var reader = FrameReader(maximumFrame: FrameReader.handshakeLimit)
    private var key = Data()
    private var finished = false
    /// Chunks can add up to megabytes: write them off the main queue, in order.
    private let writes = DispatchQueue(label: "galaxy-connect.upload")

    init(host: String, port: UInt16, channel: String, profile: AccountProfile, sequence: UInt8, data: Data) {
        self.host = host
        self.port = port
        self.channel = channel
        self.profile = profile
        upload = ImageUpload(sequence: sequence, data: data)
    }

    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
            self?.finish(.failure(GalaxyError.rejected("Invio dell'immagine scaduto.")))
        }
        let host = host, port = port
        DispatchQueue.global().async {
            let result = Result { try SocketLink.tcp(host: host, port: port) }
            DispatchQueue.main.async { self.connected(result) }
        }
    }

    private func connected(_ result: Result<SocketLink, Error>) {
        guard !finished else { (try? result.get())?.close(); return }
        do {
            let link = try result.get()
            self.link = link
            link.start(
                onData: { data in DispatchQueue.main.async { self.received(data) } },
                onClose: { reason in DispatchQueue.main.async { self.finish(.failure(GalaxyError.rejected(reason))) } }
            )
            let initiator = try Handshake.Initiator(profile: profile)
            self.initiator = initiator
            write(try initiator.hello(channel: channel).framed)
        } catch {
            finish(.failure(error))
        }
    }

    private func received(_ data: Data) {
        guard !finished else { return }
        reader.append(data)
        do {
            while let frame = try reader.next() { try handle(frame) }
        } catch {
            finish(.failure(error))
        }
    }

    private func handle(_ frame: Data) throws {
        if let initiator {
            let (confirmation, result) = try initiator.finish(CommandPacket(decoding: frame))
            write(confirmation.framed)
            self.initiator = nil
            reader.maximumFrame = ProtoWire.maximumMessage
            key = result.sessionKey
            if verbose { log("Canale di invio autenticato, invio l'immagine.") }
            try perform(upload.start())
            return
        }
        for item in try ClipboardData.decode(frame, key: key) {
            guard !finished else { return }
            try perform(try upload.receive(item))
        }
    }

    private func perform(_ outputs: [ImageUpload.Output]) throws {
        for output in outputs {
            switch output {
            case .send(.command(let command)): write(FrameReader.frame(try ClipboardData.encode(command: command, key: key)))
            case .send(.chunk(let data)): write(FrameReader.frame(try ClipboardData.encode(chunk: data, key: key)))
            case .finished: finish(.success(()))
            }
        }
    }

    private func write(_ data: Data) {
        guard let link else { return }
        writes.async {
            if !link.send(data) { DispatchQueue.main.async { self.finish(.failure(GalaxyError.rejected("Invio TCP non riuscito."))) } }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard !finished else { return }
        finished = true
        onFinish?(result)
        // Let the final "done" reply leave before closing.
        let link = self.link
        writes.asyncAfter(deadline: .now() + 1) { link?.close() }
    }
}
