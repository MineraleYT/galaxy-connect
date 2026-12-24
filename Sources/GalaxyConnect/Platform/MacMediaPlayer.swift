import Foundation
import GalaxyCore

/// The Mac's own "Now Playing" app (browser, Music, Spotify…), through the private MediaRemote framework.
/// Any app may send it commands, but since macOS 15.4 only Apple's own processes can read what plays,
/// so the state is read by `osascript`, part of macOS. If either stops working, calls just ring without pausing.
@MainActor final class MacMediaPlayer: MediaPlayer {
    private typealias SendCommand = @convention(c) (UInt32, CFDictionary?) -> Bool

    private enum Command: UInt32 {
        case play = 0
        case pause = 1
    }

    private static let framework = "/System/Library/PrivateFrameworks/MediaRemote.framework"

    private lazy var sendCommand: SendCommand? = {
        guard let handle = dlopen(Self.framework + "/MediaRemote", RTLD_NOW),
              let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommand.self)
    }()

    func pause() { send(.pause) }

    func play() { send(.play) }

    private func send(_ command: Command) {
        let sent = sendCommand?(command.rawValue, nil) ?? false
        Log.calls.info("Mac media \(command == .play ? "play" : "pause", privacy: .public): \(sent ? "sent" : "failed", privacy: .public)")
    }

    func state() async -> MediaPlayerState? {
        let state = await Self.readState()
        if state == nil { Log.calls.error("Mac media state can't be read") }
        return state
    }

    private struct Reading: Decodable {
        var playing: Bool
        var app: String?
    }

    /// Prints `{"playing": Bool, "app": String?}`; fails if the class is gone.
    private static let script = """
    ObjC.import('Foundation');
    $.NSBundle.bundleWithPath('\(framework)').load;
    const request = $.NSClassFromString('MRNowPlayingRequest');
    const path = request.localNowPlayingPlayerPath;
    const app = path.isNil() ? undefined : ObjC.unwrap(path.client.bundleIdentifier);
    JSON.stringify({playing: Boolean(request.localIsPlaying), app: app});
    """

    private nonisolated static func readState() async -> MediaPlayerState? {
        let script = await script
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let output = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-l", "JavaScript", "-e", script]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = output
                process.standardError = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: nil)
                    return
                }
                // It takes well under 0.1 s: one that hangs must not hold the call's pause and resume.
                let timeout = DispatchWorkItem { process.terminate() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timeout.cancel()
                let reading = process.terminationStatus == 0 ? try? JSONDecoder().decode(Reading.self, from: data) : nil
                continuation.resume(returning: reading.map { MediaPlayerState(isPlaying: $0.playing, app: $0.app) })
            }
        }
    }
}
