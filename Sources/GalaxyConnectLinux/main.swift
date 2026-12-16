import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import GalaxyCore

let usage = """
Uso: galaxy-connect <comando>
  signin            accedi con l'account Samsung e registra questo computer
  run [dispositivo] collegati al telefono e condividi gli appunti (predefinito)
  devices           elenca i dispositivi dell'account
  scan              conta per 15 s le pubblicità Bluetooth Samsung (diagnostica)
  signout           elimina l'accesso salvato
"""

/// The executable that handles the ms-app:// sign-in callback: the AppImage when run from one.
let executable = ProcessInfo.processInfo.environment["APPIMAGE"] ?? URL(fileURLWithPath: "/proc/self/exe").resolvingSymlinksInPath().path

func samsungAccount() -> SamsungAccount {
    SamsungAccount(http: URLSessionHTTPClient(), store: FileCredentialStore(),
                   deviceName: { "Galaxy Connect (\(ProcessInfo.processInfo.hostName))" })
}

/// Makes this executable the handler of Samsung's ms-app:// redirect, so the browser hands it back.
func registerCallbackHandler() throws {
    let applications = URL(fileURLWithPath: NSHomeDirectory() + "/.local/share/applications")
    try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
    let entry = """
    [Desktop Entry]
    Type=Application
    Name=Galaxy Connect (accesso Samsung)
    Exec="\(executable)" callback %u
    NoDisplay=true
    MimeType=x-scheme-handler/ms-app;

    """
    try entry.write(to: applications.appendingPathComponent("galaxy-connect-signin.desktop"), atomically: true, encoding: .utf8)
    let mime = Process()
    mime.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    mime.arguments = ["xdg-mime", "default", "galaxy-connect-signin.desktop", "x-scheme-handler/ms-app"]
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

func run(device: String?) async throws {
    // The phone keeps one session per computer: a second instance would keep knocking the first off.
    // Opened in place, never rewritten: a replaced file would be a new lock.
    let lock = open(Files.lock.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw GalaxyError.rejected("Galaxy Connect è già in esecuzione.") }
    guard var profile = Files.loadProfile() else { throw GalaxyError.rejected("Prima accedi: galaxy-connect signin") }
    let bluez = try BlueZ()
    // Keys expire: renew them and the device list, as the Mac app does at launch.
    do {
        profile = try await samsungAccount().refresh(bluetoothAddress: try bluez.address())
        try Files.write(try JSONEncoder().encode(profile), to: Files.profile)
    } catch {
        log("Aggiornamento dell'account non riuscito (\(error)); uso le chiavi salvate.")
    }
    try profile.validate()
    // Only phones and tablets run the continuity service; computers and monitors in the account don't.
    let kind = { (peer: AccountProfile.Peer) in ["phone", "tablet", "tab"].firstIndex(of: peer.deviceType?.lowercased() ?? "") }
    let peers = profile.peers.filter { kind($0) != nil && device.map($0.name.localizedCaseInsensitiveContains) != false }
    guard let target = peers.min(by: { kind($0)! < kind($1)! }) else { throw GalaxyError.rejected("Nessun dispositivo con questo nome. Elencali con: galaxy-connect devices") }
    let phone = try Phone(profile: profile, target: target)
    for stale in bluez.linked where Advertisement.decode(stale.data, fingerprint: profile.accountFingerprint ?? Data()) != nil {
        bluez.disconnect(stale.address)
    }
    phone.onUnlinked = bluez.disconnect
    // Before ignoring the signals: children inherit ignored signals.
    phone.onClip = Clipboard.set
    phone.onImage = Clipboard.set(image:name:)
    let watcher = Clipboard.watch { copy in
        switch copy {
        case .text(let text): phone.copied(text)
        case .image(let data, let name): phone.copied(image: data, name: name)
        }
    }
    // Ctrl+C or a stop from the system: close the link cleanly, so the next run finds the phone free.
    signal(SIGINT, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let stops = [SIGINT, SIGTERM].map { number in
        let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
        source.setEventHandler { if let watcher { kill(watcher.processIdentifier, SIGKILL) }; phone.stop(); exit(0) }
        source.resume()
        return source
    }
    try bluez.scan { sighting in DispatchQueue.main.async { phone.sighted(sighting) } }
    log("Cerco \(target.name)…")
    // Not dispatchMain(): this async code runs on a worker thread, which dispatchMain() would exit
    // (libdispatch then crashes). The async main already serves the main queue; just wait here.
    while true {
        try await Task.sleep(for: .seconds(3600))
        withExtendedLifetime((phone, watcher, bluez, stops)) {}
    }
}

do {
    let arguments = Array(CommandLine.arguments.dropFirst())
    switch arguments.first {
    case "signin":
        let address = try BlueZ().address()
        try registerCallbackHandler()
        let profile = try await samsungAccount().signIn(bluetoothAddress: address, browser: browser, status: { log($0) })
        try Files.write(try JSONEncoder().encode(profile), to: Files.profile)
        print("Accesso riuscito. Dispositivi dell'account:")
        printDevices(profile)
        print("Ora avvia: galaxy-connect run")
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
        try FileCredentialStore().delete()
        try Files.remove(Files.profile)
        print("Accesso eliminato.")
    case "run", nil:
        try await run(device: arguments.dropFirst().first)
    default:
        print(usage)
        exit(2)
    }
} catch {
    log(String(describing: error))
    exit(1)
}
