import AppKit
import CryptoKit
import Foundation
import GalaxyCore
import Observation
import os

/// Looks for a newer Galaxy Connect on GitHub and, for a release build, installs it.
///
/// The releases come from the GitHub API (UpdateFeed). A release build (Info.plist
/// GalaxyConnectInstallsUpdates, set by .github/workflows/release.yml) in a folder the user can
/// write to installs an update when asked: it downloads the release's GalaxyConnect.dmg, checks
/// its size and SHA-256 against what GitHub reports and its Ed25519 signature (UpdateSignature)
/// against the key built into the app, opens it, checks the app's identifier and code signature,
/// and copies it next to itself as ".Galaxy Connect.app.new". Then it quits by itself, unless
/// something is in use (isInUse): in that case it waits for "Riavvia ora" or for the user to quit.
/// When Galaxy Connect quits a small script waits for it to end, puts the new bundle in place and,
/// unless the user quit, opens it with its window.
/// Anything else (a build from source) only says that an update exists, with a link to it.
@MainActor @Observable
final class Updater {
    static let shared = Updater()
    private nonisolated static let log = Logger(subsystem: DebugLog.subsystem, category: "update")
    static let bundleIdentifier = "io.github.mineraleyt.galaxyconnect"

    enum Status: Equatable {
        case idle
        case checking
        case upToDate
        case available(UpdateOffer)
        case downloading(UpdateOffer, progress: Double)
        case installing(UpdateOffer)
        /// The new version waits next to this one and takes its place when the app quits.
        case ready(UpdateOffer)
        case failed(String)
    }

    private(set) var status: Status = .idle
    private(set) var lastCheck: Date?

    /// The full version ("0.2.0-beta"): GalaxyConnectVersion, else CFBundleShortVersionString.
    let currentVersionString = Updater.installedVersionString
    static let installedVersionString: String = {
        let info = Bundle.main.infoDictionary ?? [:]
        return (info["GalaxyConnectVersion"] as? String) ?? (info["CFBundleShortVersionString"] as? String) ?? "0.0.0"
    }()
    let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
    /// A build of a published release (not one made from source).
    let isReleaseBuild = Bundle.main.object(forInfoDictionaryKey: "GalaxyConnectInstallsUpdates") as? Bool ?? false

    var currentVersion: AppVersion { AppVersion(currentVersionString) ?? AppVersion("0.0.0")! }

    /// This copy can replace itself: a release build, as an .app, in a folder the user can write to.
    var canInstall: Bool {
        let bundle = Bundle.main.bundleURL
        return isReleaseBuild && bundle.pathExtension == "app"
            && FileManager.default.isWritableFile(atPath: bundle.deletingLastPathComponent().path)
    }

    var autoCheck = UserDefaults.standard.object(forKey: Prefs.autoUpdateCheck) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(autoCheck, forKey: Prefs.autoUpdateCheck)
            schedule()
        }
    }

    /// Offer betas too: a build of every change on main. Off by default on a final release, on for
    /// a beta. Switching looks again, so the row shows what the new choice offers.
    var receiveBetas = UserDefaults.standard.object(forKey: Prefs.updateBetas) as? Bool
        ?? (AppVersion(Updater.installedVersionString)?.isPreRelease ?? false) {
        didSet {
            guard receiveBetas != oldValue else { return }
            UserDefaults.standard.set(receiveBetas, forKey: Prefs.updateBetas)
            check()
        }
    }

    private var timer: Timer?
    private var checkTask: Task<Void, Never>?
    private var restartAfterQuit = false
    /// Whether a restart would interrupt something, like a call. Set by AppModel.
    @ObservationIgnored var isInUse: () -> Bool = { false }
    /// Set when the app quits to open the new version, which then shows its window.
    private static let updatedKey = "update.restarted"
    private static let firstCheckDelay: TimeInterval = 60
    private static let checkInterval: TimeInterval = 6 * 60 * 60

    private var bundleURL: URL { Bundle.main.bundleURL }
    private var newBundleURL: URL {
        bundleURL.deletingLastPathComponent().appendingPathComponent(".\(bundleURL.lastPathComponent).new")
    }

    private init() {}

    /// At launch: removes what an interrupted update left, and starts the automatic checks.
    func start() {
        if FileManager.default.fileExists(atPath: newBundleURL.path) {
            try? FileManager.default.removeItem(at: newBundleURL)
        }
        schedule()
    }

    /// Release builds look by themselves a minute after launch and every six hours; builds from
    /// source only when asked.
    private func schedule() {
        timer?.invalidate()
        timer = nil
        guard autoCheck, isReleaseBuild else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.firstCheckDelay, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.automaticCheck() }
        }
    }

    private func automaticCheck() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.checkInterval, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.automaticCheck() }
        }
        check(quietly: true)
    }

    /// Looks for a newer release, unless a check or an install is under way. `quietly`: an automatic
    /// check, which never shows an error and posts a notification (once per version) when it finds one.
    func check(quietly: Bool = false) {
        switch status {
        case .checking, .downloading, .installing, .ready: return
        default: break
        }
        let previous = status
        if !quietly { status = .checking }
        // An automatic check may still be running: only the newest check reports.
        checkTask?.cancel()
        checkTask = Task {
            do {
                var request = URLRequest(url: UpdateFeed.releasesAPI, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("GalaxyConnect/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else {
                    throw UpdateError(code == 403 || code == 429
                                      ? String(localized: "GitHub ha limitato le richieste: riprova tra un po'.")
                                      : String(localized: "GitHub ha risposto con l'errore \(code)."))
                }
                // Cancelled by a newer check or by install(): the status is no longer ours.
                guard !Task.isCancelled else { return }
                let offer = try UpdateFeed.newest(in: data, newerThan: currentVersion, betas: receiveBetas)
                lastCheck = Date()
                if let offer {
                    Self.log.notice("Update available: \(offer.version.description, privacy: .public)")
                    status = .available(offer)
                    if quietly { notifyOnce(offer) }
                } else {
                    Self.log.info("Up to date (\(self.currentVersionString, privacy: .public))")
                    status = .upToDate
                }
            } catch {
                guard !Task.isCancelled else { return }
                let message = (error as? UpdateError)?.message ?? error.localizedDescription
                Self.log.error("Update check failed: \(message, privacy: .public)")
                // An automatic check that fails keeps what was shown before.
                status = quietly ? previous : .failed(message)
            }
        }
    }

    private func notifyOnce(_ offer: UpdateOffer) {
        let key = "update.notifiedVersion"
        guard UserDefaults.standard.string(forKey: key) != offer.version.description else { return }
        UserDefaults.standard.set(offer.version.description, forKey: key)
        Notifier.post(title: String(localized: "Aggiornamento disponibile"),
                      body: String(localized: "Galaxy Connect \(offer.version.description) è disponibile. Installalo da Informazioni."))
    }

    // MARK: Install

    func install() {
        guard case .available(let offer) = status, let download = offer.download, canInstall else { return }
        // An automatic check that finished now would put the status back to .available while
        // this downloads, and a second click would start another install over the same bundle.
        checkTask?.cancel()
        checkTask = nil
        status = .downloading(offer, progress: 0)
        Task {
            let work = FileManager.default.temporaryDirectory.appendingPathComponent("galaxy-update-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: work) }
            do {
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let dmg = try await self.download(download, offer: offer, into: work)
                status = .installing(offer)
                try await put(dmg, mountingIn: work.appendingPathComponent("mount"))
                Self.log.notice("Update \(offer.version.description, privacy: .public) ready; it takes over when the app quits")
                status = .ready(offer)
                if isInUse() {
                    Self.log.notice("Not restarting by itself: something is in use")
                } else {
                    // Quitting ends the process before the defer above gets to run.
                    try? FileManager.default.removeItem(at: work)
                    restart()
                }
            } catch {
                let message = (error as? UpdateError)?.message ?? error.localizedDescription
                Self.log.error("Update failed: \(message, privacy: .public)")
                try? FileManager.default.removeItem(at: newBundleURL)
                status = .failed(message)
            }
        }
    }

    private func download(_ download: UpdateOffer.Download, offer: UpdateOffer, into work: URL) async throws -> URL {
        let destination = work.appendingPathComponent(UpdateFeed.diskImageName)
        var observation: NSKeyValueObservation?
        defer { observation?.invalidate() }
        let file: URL = try await withCheckedThrowingContinuation { continuation in
            let task = URLSession.shared.downloadTask(with: download.url) { location, response, error in
                if let error { return continuation.resume(throwing: UpdateError(String(localized: "Download non riuscito: \(error.localizedDescription)"))) }
                guard let location, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    return continuation.resume(throwing: UpdateError(String(localized: "Download non riuscito: risposta inattesa da GitHub.")))
                }
                do {
                    try FileManager.default.moveItem(at: location, to: destination)
                    continuation.resume(returning: destination)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
            observation = task.progress.observe(\.fractionCompleted) { progress, _ in
                let fraction = progress.fractionCompleted
                Task { @MainActor in
                    if case .downloading(let current, _) = self.status, current == offer {
                        self.status = .downloading(offer, progress: fraction)
                    }
                }
            }
            task.resume()
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? -1
        guard size == download.size, try Self.sha256(of: file) == download.sha256 else {
            throw UpdateError(String(localized: "L'aggiornamento scaricato è danneggiato e non è stato installato."))
        }
        try await verifySignature(of: download, version: offer.version)
        return file
    }

    /// The image's hash (checked above against the file) must carry the release key's signature
    /// for this version: GitHub's checksum alone comes from the same place as the file.
    private func verifySignature(of download: UpdateOffer.Download, version: AppVersion) async throws {
        var request = URLRequest(url: download.signature, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue("GalaxyConnect/\(currentVersionString)", forHTTPHeaderField: "User-Agent")
        let signature: Data
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            signature = data
        } catch {
            throw UpdateError(String(localized: "Impossibile scaricare la firma dell'aggiornamento: \(error.localizedDescription)"))
        }
        guard UpdateSignature.isValid(signature, version: version.description, sha256: download.sha256) else {
            Self.log.error("Update \(version.description, privacy: .public): signature does not match the release key")
            throw UpdateError(String(localized: "L'aggiornamento non è firmato da Galaxy Connect e non è stato installato."))
        }
    }

    private nonisolated static func sha256(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().hexString
    }

    /// Opens the disk image, checks its app and copies it next to this one.
    private func put(_ dmg: URL, mountingIn mount: URL) async throws {
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        let attach = await Self.run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path], timeout: 120)
        guard attach.ok else {
            _ = await Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"], timeout: 30)
            throw UpdateError(String(localized: "Impossibile aprire l'immagine disco scaricata: \(attach.output)"))
        }
        do {
            let app = mount.appendingPathComponent("Galaxy Connect.app")
            guard Bundle(url: app)?.bundleIdentifier == Self.bundleIdentifier else {
                throw UpdateError(String(localized: "L'immagine disco scaricata non contiene Galaxy Connect."))
            }
            try? FileManager.default.removeItem(at: newBundleURL)
            // Extended attributes are not part of the signature, but Finder metadata the
            // disk image puts on the app (com.apple.FinderInfo) makes `codesign --strict`
            // fail, so copy without them and verify the copy that will be installed.
            let copy = await Self.run("/usr/bin/ditto", ["--noextattr", "--noqtn", app.path, newBundleURL.path], timeout: 300, canKill: true)
            guard copy.ok, FileManager.default.fileExists(atPath: newBundleURL.appendingPathComponent("Contents/Info.plist").path) else {
                throw UpdateError(String(localized: "Impossibile copiare l'aggiornamento accanto all'app: \(copy.output)"))
            }
            _ = await Self.run("/usr/bin/xattr", ["-cr", newBundleURL.path], timeout: 60, canKill: true)
            let verify = await Self.run("/usr/bin/codesign",
                                        ["--verify", "--deep", "--strict", "-R=identifier \"\(Self.bundleIdentifier)\"", newBundleURL.path], timeout: 120, canKill: true)
            guard verify.ok else {
                try? FileManager.default.removeItem(at: newBundleURL)
                throw UpdateError(String(localized: "La firma del Galaxy Connect scaricato non è valida: \(verify.output)"))
            }
        } catch {
            await detach(mount)
            throw error
        }
        await detach(mount)
    }

    private func detach(_ mount: URL) async {
        if await !Self.run("/usr/bin/hdiutil", ["detach", mount.path], timeout: 30).ok {
            _ = await Self.run("/usr/bin/hdiutil", ["detach", mount.path, "-force"], timeout: 30)
        }
    }

    /// Quits and opens the new version.
    func restart() {
        guard case .ready = status else { return }
        restartAfterQuit = true
        NSApp.terminate(nil)
    }

    /// True once, at the first start after restart().
    static func takeRestarted(from defaults: UserDefaults = .standard) -> Bool {
        defer { defaults.removeObject(forKey: updatedKey) }
        return defaults.bool(forKey: updatedKey)
    }

    static func markRestarted(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: updatedKey)
    }

    /// Quits and opens the app again, e.g. for a new language. With an update ready, the new version opens.
    func relaunch() {
        if case .ready = status { return restart() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; open "$2""#, "galaxy-relaunch",
                             String(ProcessInfo.processInfo.processIdentifier), bundleURL.path]
        do {
            try process.run()
        } catch {
            Self.log.error("Could not start the relaunch script: \(error.localizedDescription, privacy: .public)")
        }
        NSApp.terminate(nil)
    }

    /// Called when the app quits: with an update ready, a script waits for this process to end,
    /// puts the new bundle in place (the old one comes back if that fails) and, after
    /// restart(), opens it.
    ///
    /// Only after restart() do the Keychain items first go to a file the new version stores again
    /// as its own (KeychainHandoff), so macOS does not ask for the password after the update; if
    /// the new bundle does not get in place, this build takes them back at its next start. The file
    /// holds the account's tokens unencrypted, so it must not wait on disk for days: after a plain
    /// quit the items stay in the Keychain, and macOS asks for the password once at the next start.
    func finishOnQuit() {
        guard case .ready = status, FileManager.default.fileExists(atPath: newBundleURL.path) else { return }
        if restartAfterQuit {
            KeychainHandoffSupport.handOver()
            Self.markRestarted()
        }
        let script = """
        pid="$1"; app="$2"; new="$3"; relaunch="$4"
        while kill -0 "$pid" 2>/dev/null; do sleep 0.2; done
        old="$(dirname "$app")/.$(basename "$app").old"
        rm -rf "$old"
        if mv "$app" "$old"; then
          if mv "$new" "$app"; then rm -rf "$old"; else mv "$old" "$app"; fi
        fi
        [ "$relaunch" = 1 ] && open "$app"
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "galaxy-update", String(ProcessInfo.processInfo.processIdentifier),
                             bundleURL.path, newBundleURL.path, restartAfterQuit ? "1" : "0"]
        do {
            try process.run()
            Self.log.notice("Installing the update after quit")
        } catch {
            Self.log.error("Could not start the update script: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: Helpers

    /// Runs a tool and always returns: past `timeout` the tool gets SIGTERM, one `grace` later SIGKILL
    /// if `canKill`, and after another `grace` the caller gets a failure even if the tool still runs.
    /// `canKill` is for tools that only touch the copy a failed update deletes. Not for hdiutil: on
    /// SIGTERM it cancels and cleans up by itself, and killed halfway it could leave the image attached.
    /// Left alone it does no harm: the folder it would mount on is gone by the time it goes on.
    nonisolated static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval, canKill: Bool = false,
                                grace: TimeInterval = 5) async -> (ok: Bool, output: String) {
        // The output goes to a file, not a pipe: a pipe read only after the tool ends would fill up
        // (64 KB) and block the tool until the timeout killed it.
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("galaxy-update-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: log.path, contents: nil),
              let output = try? FileHandle(forWritingTo: log) else {
            return (false, String(localized: "Impossibile creare un file temporaneo."))
        }
        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tool)
            process.arguments = arguments
            process.standardOutput = output
            process.standardError = output
            let finished = OneShot()
            process.terminationHandler = { process in
                guard finished.set() else { return }
                try? output.close()
                let data = (try? Data(contentsOf: log)) ?? Data()
                try? FileManager.default.removeItem(at: log)
                let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                // hdiutil warns that its commands are deprecated: not the reason anything failed.
                let firstLine = text.split(separator: "\n").first { !$0.contains("WARNING:") }.map(String.init) ?? ""
                // Still running: given up below, and there is no terminationStatus to read yet.
                continuation.resume(returning: (!process.isRunning && process.terminationStatus == 0, firstLine))
            }
            do {
                try process.run()
            } catch {
                _ = finished.set()
                try? output.close()
                try? FileManager.default.removeItem(at: log)
                return continuation.resume(returning: (false, error.localizedDescription))
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if process.isRunning { process.terminate() }
            }
            if canKill {
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout + grace) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout + 2 * grace) {
                guard process.isRunning else { return }
                Self.log.error("\(tool, privacy: .public) did not end after its timeout: going on without it")
                process.terminationHandler?(process)
            }
        }
    }
}

private struct UpdateError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
