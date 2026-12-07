import Foundation

/// A SIP dialog the dispatcher can hand messages to (the call itself, once it exists).
@MainActor public protocol SIPDialogHandling: AnyObject {
    var callID: String { get }
    func handle(_ message: SIPMessage)
    func transportLost()
}

/// One receive loop and one ordered send queue per SIP connection.
/// - Responses are matched to client transactions by Via branch and CSeq method.
/// - Messages whose Call-ID belongs to a registered dialog go to that dialog, so duplicate 2xx, BYE,
///   CANCEL and INFO are never dropped.
/// - OPTIONS is answered here. Any other new request (INVITE, NOTIFY, MESSAGE) goes to `onRequest`.
/// Nothing is silently consumed while waiting for a reply: a server request that arrives during a
/// re-REGISTER still reaches its handler.
@MainActor public final class SIPDispatcher {
    private struct Pending {
        var provisional: ((SIPMessage) -> Void)?
        var continuation: CheckedContinuation<SIPMessage, Error>
        var timeout: Task<Void, Never>?
    }

    private var pending: [String: Pending] = [:]
    private var dialogs: [String: SIPDialogHandling] = [:]
    private var outbox: AsyncStream<Data>.Continuation?
    private var pump: Task<Void, Never>?
    public private(set) var closed = false
    public var onRequest: ((SIPMessage) -> Void)?
    public var onClosed: ((Error?) -> Void)?
    public private(set) var stats = (requests: 0, responses: 0, unmatched: 0)

    /// `transport` sends one datagram's worth of bytes and returns when they are written.
    public init(transport: @escaping @Sendable (Data) async throws -> Void) {
        let (stream, continuation) = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        outbox = continuation
        pump = Task { [weak self] in
            for await data in stream {
                do { try await transport(data) } catch { self?.shutdown(error); return }
            }
        }
    }

    public func send(_ data: Data) {
        guard !closed else { return }
        outbox?.yield(data)
    }

    public func register(dialog: SIPDialogHandling) { dialogs[dialog.callID] = dialog }
    public func unregister(dialog: SIPDialogHandling) { if dialogs[dialog.callID] === dialog { dialogs[dialog.callID] = nil } }
    public var activeDialogCount: Int { dialogs.count }

    /// A non-INVITE client transaction: resolves with the final response, or throws on timeout or close.
    public func request(_ start: String, headers: [(String, String)], branch: String, method: String,
                        body: Data = Data(), timeout: TimeInterval = 20,
                        provisional: ((SIPMessage) -> Void)? = nil) async throws -> SIPMessage {
        guard !closed else { throw GalaxyError.rejected("La connessione alle chiamate è chiusa.") }
        let data = try SIPMessage.encode(start, headers: headers, body: body)
        let key = branch + "|" + method
        return try await withCheckedThrowingContinuation { continuation in
            let waiter = Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                if !Task.isCancelled {
                    self?.finish(key, .failure(GalaxyError.rejected("Il server delle chiamate non ha risposto a \(method).")))
                }
            }
            pending[key] = Pending(provisional: provisional, continuation: continuation, timeout: waiter)
            send(data)
        }
    }

    private func finish(_ key: String, _ result: Result<SIPMessage, Error>) {
        guard let entry = pending.removeValue(forKey: key) else { return }
        entry.timeout?.cancel()
        entry.continuation.resume(with: result)
    }

    public func handle(_ message: SIPMessage) {
        if !message.isRequest {
            stats.responses += 1
            if let id = message.callID, let dialog = dialogs[id] { dialog.handle(message); return }
            guard let branch = message.branch, let method = message.cseq?.method, let code = message.status else {
                stats.unmatched += 1
                return
            }
            let key = branch + "|" + method
            guard let entry = pending[key] else { stats.unmatched += 1; return }
            if code < 200 { entry.provisional?(message) } else { finish(key, .success(message)) }
            return
        }
        stats.requests += 1
        if let id = message.callID, let dialog = dialogs[id] { dialog.handle(message); return }
        guard let method = message.method else { return }
        switch method {
        case "OPTIONS":
            reply(message, 200, "OK", extra: [
                ("Allow", "INVITE, ACK, CANCEL, BYE, OPTIONS, UPDATE, INFO, NOTIFY, PRACK"), ("Accept", "application/sdp"),
            ])
        case "ACK":
            break
        case "CANCEL", "BYE":
            reply(message, 481, "Call/Transaction Does Not Exist")
        default:
            if let onRequest {
                onRequest(message)
            } else if method != "INVITE" {
                reply(message, 200, "OK")
            } else {
                reply(message, 486, "Busy Here", toTag: SIPBuild.token(8))
            }
        }
    }

    public func reply(_ request: SIPMessage, _ code: Int, _ reason: String, toTag: String? = nil, extra: [(String, String)] = []) {
        if let data = try? SIPBuild.response(to: request, code: code, reason: reason, toTag: toTag, extra: extra) { send(data) }
    }

    public func shutdown(_ error: Error? = nil) {
        guard !closed else { return }
        closed = true
        outbox?.finish()
        outbox = nil
        pump?.cancel()
        for key in Array(pending.keys) { finish(key, .failure(error ?? GalaxyError.rejected("La connessione alle chiamate si è chiusa."))) }
        let active = dialogs.values
        dialogs = [:]
        for dialog in active { dialog.transportLost() }
        onClosed?(error)
    }
}
