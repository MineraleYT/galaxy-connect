import Foundation
import Testing
@testable import GalaxyConnect

/// `Updater.run` comes back whatever the tool does, and leaves no log file behind.
@Suite(.serialized) struct UpdaterToolTests {
    /// Every tool here prints it, a new one for each test: other processes keep their logs in the same folder.
    /// The tests expect it in the output too: without it a log left behind would not be recognised.
    private let marker = UUID().uuidString

    /// One process that ignores SIGTERM (an ignored signal stays ignored across exec) and prints its pid, then the marker.
    private var stubborn: [String] { ["-c", "trap '' TERM; echo $$ \(marker); exec sleep 30"] }

    private func leftLogs() throws -> [String] {
        let folder = FileManager.default.temporaryDirectory
        return try FileManager.default.contentsOfDirectory(atPath: folder.path).filter {
            guard $0.hasPrefix("galaxy-update-"), $0.hasSuffix(".log") else { return false }
            // Not readable: another process has just deleted its own.
            let text = try? String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8)
            return text?.contains(marker) == true
        }
    }

    @Test func toolThatEndsReportsItsStatusAndOutput() async throws {
        let good = await Updater.run("/bin/sh", ["-c", "echo fatto \(marker)"], timeout: 20)
        #expect(good.ok && good.output == "fatto \(marker)")
        let bad = await Updater.run("/bin/sh", ["-c", "echo rotto \(marker) >&2; exit 3"], timeout: 20)
        #expect(!bad.ok && bad.output == "rotto \(marker)")
        #expect(try leftLogs().isEmpty)
    }

    @Test func toolThatEndsOnSIGTERMIsWaitedFor() async throws {
        // Not a shell with a sleep: SIGTERM reaches the sleep too, and the shell reports that first.
        let result = await Updater.run("/usr/bin/perl", ["-e", #"$SIG{TERM} = sub { print "annullato \#(marker)\n"; exit 1 }; sleep 30"#], timeout: 1, grace: 10)
        #expect(!result.ok && result.output == "annullato \(marker)")
        #expect(try leftLogs().isEmpty)
    }

    @Test func toolThatIgnoresSIGTERMIsKilledWhenThatIsSafe() async throws {
        let start = ContinuousClock.now
        let result = await Updater.run("/bin/sh", stubborn, timeout: 1, canKill: true, grace: 1)
        #expect(!result.ok)
        #expect(start.duration(to: .now) < .seconds(15))
        let pid = try #require(pid_t(result.output.dropLast(marker.count + 1)))
        #expect(kill(pid, 0) == -1)
        #expect(try leftLogs().isEmpty)
    }

    @Test func toolThatMustNotBeKilledIsLeftRunning() async throws {
        let start = ContinuousClock.now
        let result = await Updater.run("/bin/sh", stubborn, timeout: 1, grace: 0.5)
        #expect(!result.ok)
        #expect(start.duration(to: .now) < .seconds(15))
        #expect(try leftLogs().isEmpty)
        let pid = try #require(pid_t(result.output.dropLast(marker.count + 1)))
        #expect(kill(pid, 0) == 0)
        // It ends after the caller went on: a second resume of the continuation would trap here.
        kill(pid, SIGKILL)
        try await Task.sleep(for: .seconds(1))
        #expect(kill(pid, 0) == -1)
    }
}
