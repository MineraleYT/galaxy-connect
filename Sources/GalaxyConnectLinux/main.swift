import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GalaxyCore

let usage = """
Uso: galaxy-connect <comando>
  (nessuno)         icona nell'area di notifica, con il menu di Galaxy Connect
  signin            accedi con l'account Samsung e registra questo computer
  run [dispositivo] collegati al telefono e condividi gli appunti, senza icona
  devices           elenca i dispositivi dell'account
  scan              conta per 15 s le pubblicità Bluetooth Samsung (diagnostica)
  signout           elimina l'accesso salvato
"""

/// The GTK app ID, also the name of the desktop entry and icon: desktops match windows and notifications by it.
let appID = "io.github.mineraleyt.galaxyconnect"

/// The executable that handles the ms-app:// sign-in callback: the AppImage when run from one.
let executable = ProcessInfo.processInfo.environment["APPIMAGE"] ?? URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().path

func samsungAccount() -> SamsungAccount {
    SamsungAccount(http: URLSessionHTTPClient(), store: KeyringCredentialStore(),
                   // Just the computer's name, as the Mac registers itself (`MacName.current`).
                   deviceName: { Settings.load().deviceName.isEmpty ? ProcessInfo.processInfo.hostName : Settings.load().deviceName })
}

/// Makes this executable the handler of Samsung's ms-app:// redirect, so the browser hands it back.
/// The entry is <app ID>.desktop, hidden from menus, so notifications and windows find their name and
/// icon even when the AppImage's own entry was installed under another name (AppImageLauncher).
func registerCallbackHandler() throws {
    let data = URL(fileURLWithPath: ProcessInfo.processInfo.environment["XDG_DATA_HOME"] ?? NSHomeDirectory() + "/.local/share")
    let applications = data.appendingPathComponent("applications")
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    if let appDir = ProcessInfo.processInfo.environment["APPDIR"] {
        let icons = data.appendingPathComponent("icons/hicolor/256x256/apps")
        try? FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: icons.appendingPathComponent("\(appID).png"))
        try? FileManager.default.copyItem(atPath: appDir + "/usr/share/icons/hicolor/256x256/apps/\(appID).png",
                                          toPath: icons.appendingPathComponent("\(appID).png").path)
    }
    let entry = """
    [Desktop Entry]
    Type=Application
    Name=Galaxy Connect
    Exec="\(executable)" %u
    Icon=\(appID)
    StartupWMClass=\(appID)
    NoDisplay=true
    MimeType=x-scheme-handler/ms-app;

    """
    try entry.write(to: applications.appendingPathComponent("\(appID).desktop"), atomically: true, encoding: .utf8)
    try? FileManager.default.removeItem(at: applications.appendingPathComponent("galaxy-connect-signin.desktop")) // before the rename
    let mime = Process()
    mime.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    mime.arguments = ["xdg-mime", "default", "\(appID).desktop", "x-scheme-handler/ms-app"]
    try mime.run()
    mime.waitUntilExit()
}

/// Opens Samsung's login page in the default browser and waits for the ms-app:// callback,
/// from the registered handler or pasted on standard input.
@Sendable func browser(_ url: URL) async throws -> URL {
    try? Files.remove(Files.callback)
    print("\nApro la pagina di accesso Samsung nel browser. Se non si apre, visita:\n\(url.absoluteString)\n")
    print("Se dopo l'accesso il browser non torna qui, incolla l'indirizzo ms-app://… e premi Invio.")
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    open.arguments = ["xdg-open", url.absoluteString]
    try? open.run()
    Thread.detachNewThread {
        while let line = readLine() {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("ms-app://") { try? Files.write(Data(text.utf8), to: Files.callback); return }
        }
    }
    for _ in 0..<1200 {
        if let data = try? Data(contentsOf: Files.callback), let text = String(data: data, encoding: .utf8), let callback = URL(string: text) {
            try? Files.remove(Files.callback)
            return callback
        }
        try await Task.sleep(for: .milliseconds(500))
    }
    throw GalaxyError.rejected("L'accesso Samsung non è stato completato entro 10 minuti.")
}

func printDevices(_ profile: AccountProfile) {
    for peer in profile.peers {
        print("  \(peer.name)\(peer.deviceType.map { " (\($0))" } ?? "")")
    }
}

/// Keeps the command-line process alive: the main queue serves the link's callbacks.
var keptAlive: [Any] = []

/// The command-line commands. Runs in a Task while the main thread serves the main queue.
func command(_ arguments: [String]) async throws {
    switch arguments.first {
    case "signin":
        let profile = try await signIn()
        print("Accesso riuscito. Dispositivi dell'account:")
        printDevices(profile)
        print("Ora avvia: galaxy-connect")
    // The handler passes the address alone: AppImageLauncher 3 fails to start an AppImage given two or more arguments.
    case let url? where url.hasPrefix("ms-app://") && arguments.count == 1:
        try Files.write(Data(url.utf8), to: Files.callback)
    case "callback":
        guard arguments.count == 2, arguments[1].hasPrefix("ms-app://") else { throw GalaxyError.rejected(usage) }
        try Files.write(Data(arguments[1].utf8), to: Files.callback)
    case "devices":
        guard let profile = Files.loadProfile() else { throw GalaxyError.rejected("Prima accedi: galaxy-connect signin") }
        printDevices(profile)
    case "scan":
        let bluez = try BlueZ()
        print("Adattatore \(bluez.adapter). Scansione per 15 s…")
        let fingerprint = Files.loadProfile()?.accountFingerprint
        let counts = NSLock()
        var samsung = 0, account = 0
        try bluez.scan { sighting in
            let mine = fingerprint.map { Advertisement.decode(sighting.data, fingerprint: $0) != nil } ?? false
            counts.withLock { samsung += 1; if mine { account += 1 } }
        }
        try await Task.sleep(for: .seconds(15))
        counts.withLock { print("Pubblicità Samsung: \(samsung); del tuo account: \(fingerprint == nil ? "? (non hai ancora fatto l'accesso)" : String(account))") }
    case "signout":
        try KeyringCredentialStore().delete()
        try Files.remove(Files.profile)
        print("Accesso eliminato.")
    case "run":
        try takeLock()
        let link = try await Link(device: arguments.dropFirst().first)
        DispatchQueue.main.async { keptAlive = [link, exitOnSignals { link }] }
        return
    default:
        print(usage)
        exit(2)
    }
    exit(0)
}

// Synchronous top level, so this is the main thread: GTK's loop must run here, and
// dispatchMain() may only be called from here (from a worker thread libdispatch crashes).
let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.isEmpty {
    App.run()
}
Task {
    do { try await command(arguments) } catch {
        log(String(describing: error))
        exit(1)
    }
}
dispatchMain()
