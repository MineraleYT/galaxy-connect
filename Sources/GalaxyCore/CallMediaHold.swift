import Foundation

/// What plays on this Mac, as `CallMediaHold` needs it.
@MainActor public protocol MediaPlayer: AnyObject {
    /// The app macOS sends media keys to and whether it is playing. Nil when that can't be read.
    func state() async -> MediaPlayerState?
    /// Pauses that app. Must never start playback.
    func pause()
    func play()
}

public struct MediaPlayerState: Equatable, Sendable {
    public var isPlaying: Bool
    /// Bundle id of the app; nil when there is none.
    public var app: String?

    public init(isPlaying: Bool, app: String?) {
        self.isPlaying = isPlaying
        self.app = app
    }
}

/// Pauses what plays on this Mac when a call starts ringing, and resumes it once the line is free.
/// Only what was paused here is resumed, and only if it is still the current player and still paused.
@MainActor public final class CallMediaHold {
    /// macOS names one player at a time: once it is paused, another one may take its place.
    static let maximumPauses = 5

    private let player: MediaPlayer
    private let settle: Duration
    private let grace: Duration
    private let shouldPause: () -> Bool
    private let shouldResume: () -> Bool
    private var ringing = false
    private var busy = false
    private var paused: Set<String> = []
    private(set) var task: Task<Void, Never>?

    /// - settle: how long a player takes to report that it paused.
    /// - grace: how long the line must stay free before resuming. A call answered on the phone stops
    ///   ringing here a moment before the network announces it as connected.
    public init(player: MediaPlayer, settle: Duration = .milliseconds(400), grace: Duration = .milliseconds(2500),
                shouldPause: @escaping () -> Bool, shouldResume: @escaping () -> Bool) {
        self.player = player
        self.settle = settle
        self.grace = grace
        self.shouldPause = shouldPause
        self.shouldResume = shouldResume
    }

    /// Call on every change. `ringing`: a call is coming in; `busy`: any call, on this Mac or on the phone.
    public func update(ringing: Bool, busy: Bool) {
        let started = ringing && !self.ringing
        let freed = !busy && self.busy
        self.ringing = ringing
        self.busy = busy
        if started {
            run { await $0.pauseAll() }
        } else if freed {
            run { await $0.resume() }
        }
    }

    /// The line can no longer be followed (connection lost, calls turned off): what is paused stays
    /// paused, as the call may still be going on the phone.
    public func abandon() {
        task?.cancel()
        ringing = false
        busy = false
        paused = []
    }

    /// One job at a time: the new one replaces the old one, once that has stopped.
    private func run(_ job: @escaping @MainActor (CallMediaHold) async -> Void) {
        let previous = task
        previous?.cancel()
        task = Task { [weak self] in
            await previous?.value
            guard let self, !Task.isCancelled else { return }
            await job(self)
        }
    }

    private func pauseAll() async {
        guard shouldPause() else { return }
        for _ in 0..<Self.maximumPauses {
            let state = await player.state()
            guard !Task.isCancelled else { return }
            guard let state else {
                // Pausing is harmless when nothing plays, but there is no telling what to resume later.
                player.pause()
                return
            }
            guard state.isPlaying else { return }
            if let app = state.app { paused.insert(app) }
            player.pause()
            try? await Task.sleep(for: settle)
            guard !Task.isCancelled else { return }
        }
    }

    private func resume() async {
        guard !paused.isEmpty else { return }
        try? await Task.sleep(for: grace)
        guard !Task.isCancelled, !busy else { return }
        let state = await player.state()
        guard !Task.isCancelled, !busy else { return }
        let ours = paused
        paused = []
        guard shouldResume(), let state, !state.isPlaying, let app = state.app, ours.contains(app) else { return }
        player.play()
    }
}
