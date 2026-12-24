import Foundation
import Testing
@testable import GalaxyCore

@MainActor @Suite struct CallMediaHoldTests {
    /// Players in the order macOS picks them: the first one playing, else the last one it picked.
    private final class FakePlayer: MediaPlayer {
        var playing: [String]
        var current: String?
        var readable = true
        var log: [String] = []

        init(_ playing: [String]) { self.playing = playing; current = playing.first }

        func state() async -> MediaPlayerState? {
            await Task.yield()
            guard readable else { return nil }
            if let first = playing.first { current = first }
            return MediaPlayerState(isPlaying: !playing.isEmpty, app: current)
        }
        func pause() {
            log.append("pause")
            playing.removeAll { $0 == current }
        }
        func play() {
            log.append("play")
            if let current { playing.append(current) }
        }
    }

    private func hold(_ player: FakePlayer, grace: Duration = .zero, pause: Bool = true, resume: Bool = true) -> CallMediaHold {
        CallMediaHold(player: player, settle: .zero, grace: grace, shouldPause: { pause }, shouldResume: { resume })
    }

    @Test func pausesWhileRingingAndResumesAfterTheCall() async {
        let player = FakePlayer(["music"])
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        #expect(player.log == ["pause"])
        hold.update(ringing: false, busy: true) // answered
        await hold.task?.value
        #expect(player.log == ["pause"])
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log == ["pause", "play"])
    }

    @Test func neverStartsWhatWasNotPlaying() async {
        let player = FakePlayer([])
        player.current = "music"
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log.isEmpty)
    }

    @Test func pausesEveryPlayer() async {
        let player = FakePlayer(["browser", "music"])
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        #expect(player.playing.isEmpty)
        #expect(player.log == ["pause", "pause"])
    }

    @Test func answeredOnThePhoneStaysPausedUntilTheLineIsFree() async {
        let player = FakePlayer(["music"])
        let hold = hold(player, grace: .milliseconds(100))
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        hold.update(ringing: false, busy: false) // stopped ringing here…
        hold.update(ringing: false, busy: true) // …and connected on the phone
        await hold.task?.value
        #expect(player.log == ["pause"])
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log == ["pause", "play"])
    }

    @Test func aSecondCallKeepsItPaused() async {
        let player = FakePlayer(["music"])
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        hold.update(ringing: false, busy: false)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        #expect(player.log == ["pause"])
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log == ["pause", "play"])
    }

    @Test func leavesAloneWhatTheUserChangedMeanwhile() async {
        let resumed = FakePlayer(["music"])
        let first = hold(resumed)
        first.update(ringing: true, busy: true)
        await first.task?.value
        resumed.playing = ["music"]
        first.update(ringing: false, busy: false)
        await first.task?.value
        #expect(resumed.log == ["pause"])

        let switched = FakePlayer(["music"])
        let second = hold(switched)
        second.update(ringing: true, busy: true)
        await second.task?.value
        switched.current = "browser"
        second.update(ringing: false, busy: false)
        await second.task?.value
        #expect(switched.log == ["pause"])
    }

    @Test func followsTheSwitches() async {
        let off = FakePlayer(["music"])
        let first = hold(off, pause: false)
        first.update(ringing: true, busy: true)
        await first.task?.value
        #expect(off.log.isEmpty)

        let stay = FakePlayer(["music"])
        let second = hold(stay, resume: false)
        second.update(ringing: true, busy: true)
        await second.task?.value
        second.update(ringing: false, busy: false)
        await second.task?.value
        #expect(stay.log == ["pause"])
    }

    @Test func pausesOnceAndNeverResumesWhenTheStateIsUnreadable() async {
        let player = FakePlayer(["music"])
        player.readable = false
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        player.readable = true
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log == ["pause"])
    }

    @Test func abandonLeavesItPaused() async {
        let player = FakePlayer(["music"])
        let hold = hold(player)
        hold.update(ringing: true, busy: true)
        await hold.task?.value
        hold.update(ringing: false, busy: false)
        hold.abandon()
        await hold.task?.value
        hold.update(ringing: false, busy: false)
        await hold.task?.value
        #expect(player.log == ["pause"])
    }
}
