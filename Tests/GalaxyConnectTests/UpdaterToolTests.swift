import Foundation
import Testing
@testable import GalaxyConnect

/// `Updater.run` comes back whatever the tool does, and leaves no log file behind.
@Suite(.serialized) struct UpdaterToolTests {
    /// One process that ignores SIGTERM (an ignored signal stays ignored across exec) and prints its pid.
    private static let stubborn = ["-c", "trap '' TERM; echo $$; exec sleep 30"]

    private func logs() throws -> Set<String> {
        let names = try FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)
        return Set(names.filter { $0.hasPrefix("galaxy-update-") && $0.hasSuffix(".log") })
    }

    @Test func toolThatEndsReportsItsStatusAndOutput() async throws {
        let before = try logs()
        let good = await Updater.run("/bin/sh", ["-c", "echo fatto"], timeout: 20)
        #expect(good.ok && good.output == "fatto")
        let bad = await Updater.run("/bin/sh", ["-c", "echo rotto >&2; exit 3"], timeout: 20)
        #expect(!bad.ok && bad.output == "rotto")
        #expect(try logs().subtracting(before).isEmpty)
    }

    @Test func toolThatEndsOnSIGTERMIsWaitedFor() async throws {
        let before = try logs()
        // Not a shell with a sleep: SIGTERM reaches the sleep too, and the shell reports that first.
        let result = await Updater.run("/usr/bin/perl", ["-e", #"$SIG{TERM} = sub { print "annullato\n"; exit 1 }; sleep 30"#], timeout: 1, grace: 10)
        #expect(!result.ok && result.output == "annullato")
        #expect(try logs().subtracting(before).isEmpty)
    }

    @Test func toolThatIgnoresSIGTERMIsKilledWhenThatIsSafe() async throws {
        let before = try logs()
        let start = ContinuousClock.now
        let result = await Updater.run("/bin/sh", Self.stubborn, timeout: 1, canKill: true, grace: 1)
        #expect(!result.ok)
        #expect(start.duration(to: .now) < .seconds(15))
        let pid = try #require(pid_t(result.output))
        #expect(kill(pid, 0) == -1)
        #expect(try logs().subtracting(before).isEmpty)
    }

    @Test func toolThatMustNotBeKilledIsLeftRunning() async throws {
        let before = try logs()
        let start = ContinuousClock.now
        let result = await Updater.run("/bin/sh", Self.stubborn, timeout: 1, grace: 0.5)
        #expect(!result.ok)
        #expect(start.duration(to: .now) < .seconds(15))
        #expect(try logs().subtracting(before).isEmpty)
        let pid = try #require(pid_t(result.output))
        #expect(kill(pid, 0) == 0)
        // It ends after the caller went on: a second resume of the continuation would trap here.
        kill(pid, SIGKILL)
        try await Task.sleep(for: .seconds(1))
        #expect(kill(pid, 0) == -1)
    }
}
