import SwiftUI
import ServiceManagement
import GalaxyCore

struct GeneralPage: View {
    @Environment(AppModel.self) private var model
    /// What macOS says about Galaxy Connect as a login item. The switch reads it and never
    /// writes it back, so refreshing it can't register or unregister anything by itself.
    @State private var loginItem = SMAppService.mainApp.status
    @State private var loginError: String?
    @State private var confirmSignOut = false
    @State private var confirmReset = false
    @AppStorage(Prefs.openWindowAtLaunch) private var openWindow = true
    @AppStorage(Prefs.appearance) private var appearance = Appearance.system
    @AppStorage(Prefs.notifyConnections) private var notifyConnections = false
    @AppStorage(Prefs.notifyImages) private var notifyImages = false
    @AppStorage(Prefs.deviceName) private var deviceName = ""
    @AppStorage(Prefs.hideDockIcon) private var hideDockIcon = false
    @AppStorage(Prefs.notifyBattery) private var notifyBattery = false
    @AppStorage(Prefs.notifyMissedCalls) private var notifyMissedCalls = false
    @FocusState private var nameFocused: Bool
    @State private var language = AppLanguage.saved
    @AppStorage(Prefs.onboardingDone) private var onboardingDone = false
    @AppStorage(Prefs.onboardingStarted) private var onboardingStarted = false

    var body: some View {
        SettingsSection(title: "Account Samsung") {
            SettingsGroup {
                Steady(AccountFace(account: model.account, error: model.accountError), among: AccountFace.all) { accountRow($0) }
            }
        }
        .confirmationDialog("Uscire dall'account Samsung?", isPresented: $confirmSignOut) {
            Button("Esci", role: .destructive) { model.signOut() }
        } message: {
            Text("Galaxy Connect rimuove chiavi e token da questo Mac. Gli altri dispositivi non cambiano.")
        }

        SettingsSection(title: "Questo Mac") {
            SettingsGroup {
                SettingsRow("Nome del dispositivo") {
                    TextField("Nome", text: $deviceName, prompt: Text(MacName.system))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 200)
                        .focused($nameFocused)
                        // macOS puts the first text field in the window in focus when
                        // the window opens: the name is edited only when clicked.
                        .defaultFocus($nameFocused, false)
                        .onAppear { DispatchQueue.main.async { nameFocused = false } }
                        .onSubmit {
                            deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                }
            }
        }

        if !model.devices.isEmpty {
            SettingsSection(title: "Dispositivi") {
                SettingsGroup {
                    SettingsRow("Dispositivo predefinito") {
                        Picker("Dispositivo predefinito", selection: Binding(
                            get: { model.defaultDeviceID ?? "" },
                            set: { model.defaultDeviceID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("Automatico").tag("")
                            ForEach(model.devices) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                    MultiControlShortcutRow()
                }
            }
        }

        SettingsSection(title: "Avvio") {
            SettingsGroup {
                LoginItemRow(needsApproval: loginItem == .requiresApproval, error: loginError, isOn: Binding(
                    // Waiting for approval counts as on: it is registered, and turning it off withdraws it.
                    get: { loginItem == .enabled || loginItem == .requiresApproval },
                    set: { setLaunchAtLogin($0) }
                ))
                SettingsToggleRow("Mostra la finestra all'avvio",
                                  detail: "Se è spento, parte solo nella barra dei menu.", isOn: $openWindow)
                SettingsToggleRow("Nascondi dal Dock",
                                  isOn: $hideDockIcon)
                    .onChange(of: hideDockIcon) { AppDelegate.applyDockPreference() }
            }
        }
        // Coming back from System Settings, where the login item may have been allowed or removed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem = SMAppService.mainApp.status
            if loginItem == .enabled { loginError = nil }
        }

        SettingsSection(title: "Aspetto") {
            SettingsGroup {
                SettingsRow("Tema") {
                    Picker("Tema", selection: Binding(
                        get: { appearance },
                        set: { new in ThemeSwitcher.switchTo(new) { appearance = new } }
                    )) {
                        ForEach(Appearance.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                LanguageRow(changed: language != AppLanguage.atLaunch,
                            language: Binding(get: { language }, set: { language = $0; AppLanguage.save($0) }))
            }
        }

        SettingsSection(title: "Notifiche") {
            SettingsGroup {
                SettingsToggleRow("Dispositivo collegato o scollegato",
                                  isOn: $notifyConnections)
                    .onChange(of: notifyConnections) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Immagine ricevuta",
                                  isOn: $notifyImages)
                    .onChange(of: notifyImages) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Batteria bassa",
                                  detail: "Quando un dispositivo scende al \(AppModel.batteryLow)%.",
                                  isOn: $notifyBattery)
                    .onChange(of: notifyBattery) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Chiamata non risposta",
                                  isOn: $notifyMissedCalls)
                    .onChange(of: notifyMissedCalls) { _, enabled in if enabled { Notifier.requestPermission() } }
            }
        }

        SettingsSection(title: "Avanzate") {
            SettingsGroup {
                SettingsRow("Presentazione") {
                    Button("Mostra") {
                        onboardingStarted = true
                        withAnimation(.easeInOut(duration: 0.35)) { onboardingDone = false }
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
                SettingsRow("Ripristina le impostazioni",
                            detail: "Account e dispositivi restano.") {
                    Button("Ripristina…") { confirmReset = true }
                        .buttonStyle(OutlineButtonStyle(destructive: true))
                }
            }
        }
        .confirmationDialog("Ripristinare le impostazioni?", isPresented: $confirmReset) {
            Button("Ripristina", role: .destructive) {
                Prefs.reset()
                ThemeSwitcher.applySaved()
                AppDelegate.applyDockPreference()
                model.resetMultiControlSides()
                model.multiControlShortcut = nil
                model.defaultDeviceID = nil
                model.findEnabled = false
                model.turnOffCallsAndTexts()
                model.budsAutoSwitch = false
                model.budsID = nil
                model.callsController.phoneBook.preferenceReset()
                model.callsController.contacts.preferenceReset()
                for device in model.devices where model.phoneMediaOn(device) { model.setPhoneMedia(false, for: device) }
                for device in model.devices where !model.continueAppsEnabled(for: device) { model.setContinueApps(true, for: device) }
            }
        } message: {
            Text("Appunti, Buds, notifiche, tema e cronologia tornano ai valori iniziali.")
        }

        // Last, after Avanzate: only needed when something goes wrong.
        DebugSection()
    }

    /// The account's row: a sign-in that didn't work says why in the row itself.
    @ViewBuilder private func accountRow(_ face: AccountFace) -> some View {
        switch face.account {
        case .loading:
            SettingsRow("Carico l'account…", detail: "Se macOS chiede la password, consenti l'accesso.") {
                ProgressView().controlSize(.small)
            }
        case .signedOut:
            SettingsRow(title: Text("Accedi con Samsung"), detail: face.error.map { .failure($0) }
                        ?? Text("La password la inserisci solo sulla pagina di Samsung.")) {
                Button("Accedi…") { model.signIn() }
                    .buttonStyle(PrimaryButtonStyle())
            }
        case .unreadable(let error):
            SettingsRow(title: Text("Non riesco a leggere l'account"), detail: .failure(error)) {
                HStack(spacing: 10) {
                    Button("Esci…") { confirmSignOut = true }
                        .buttonStyle(OutlineButtonStyle())
                    Button("Riprova") { model.retryRestore() }
                        .buttonStyle(PrimaryButtonStyle())
                }
            }
        case .signingIn(let step):
            SettingsRow(title: Text("Accesso in corso"), detail: Text(verbatim: step)) {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Button("Annulla") { model.cancelSignIn() }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
        case .signedIn(let login):
            HStack(spacing: 14) {
                RowText(title: Text("Account Samsung collegato")) {
                    if let error = face.error {
                        FittedText(.failure(error))
                    } else {
                        HStack(spacing: 4) {
                            Text("Accesso come")
                            RevealableText(text: login)
                        }
                    }
                }
                Button("Esci…") { confirmSignOut = true }
                    .buttonStyle(OutlineButtonStyle())
            }
            .settingsRow()
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = String(localized: "macOS non l'ha permesso. Controlla Elementi login ed estensioni.")
        }
        loginItem = SMAppService.mainApp.status
    }
}

/// What the account's row can show, here and in the welcome screens.
struct AccountFace {
    let account: AppModel.Account
    var error: String?

    static let all = [AccountFace(account: .loading), AccountFace(account: .unreadable(blankLines(2))), AccountFace(account: .signedOut),
                      AccountFace(account: .signedOut, error: blankLines(2)), AccountFace(account: .signingIn(blankLines(2))),
                      AccountFace(account: .signedIn(login: " ")), AccountFace(account: .signedIn(login: " "), error: blankLines(2))]
}

/// The switch that opens the app at login, with what macOS still needs for it or why it said no.
struct LoginItemRow: View {
    var needsApproval = false
    var error: String?
    @Binding var isOn: Bool

    var body: some View {
        Steady((needsApproval, error), among: [(false, nil), (true, nil), (false, blankLines(2)), (true, blankLines(2))]) { needsApproval, error in
            SettingsRow(title: Text("Apri all'accesso"), detail: detail(needsApproval: needsApproval, error: error)) {
                HStack(spacing: 10) {
                    if needsApproval {
                        Button("Apri Impostazioni…") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(OutlineButtonStyle())
                    }
                    RowSwitch("Apri all'accesso", isOn: $isOn)
                }
            }
        }
    }

    private func detail(needsApproval: Bool, error: String?) -> Text? {
        if let error { return .failure(error) }
        return needsApproval ? Text("Consentilo in Elementi login ed estensioni.") : nil
    }
}

struct LanguageRow: View {
    /// Not the one the app was started with: it needs a restart.
    let changed: Bool
    @Binding var language: AppLanguage

    var body: some View {
        Steady(changed, among: [false, true]) { changed in
            SettingsRow("Lingua", detail: changed ? "Si applica al riavvio." : nil) {
                HStack(spacing: 10) {
                    if changed {
                        Button("Riavvia ora") { Updater.shared.relaunch() }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                    Picker("Lingua", selection: $language) {
                        ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                }
            }
        }
    }
}

struct ClipboardPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.clipboard) private var clipboard = true
    @AppStorage(Prefs.clipboardImages) private var images = true
    @AppStorage(Prefs.clipboardHistory) private var history = 5

    var body: some View {
        ContentPage(title: "Appunti", settingsLabel: "Impostazioni degli appunti") {
            SettingsToggleRow("Appunti condivisi", detail: "Copia sul telefono, incolla sul Mac. E viceversa.", isOn: $clipboard)
            SettingsToggleRow("Includi immagini", detail: "Via Wi‑Fi: usa più batteria sul telefono.", isOn: $images)
                .disabled(!clipboard)
            SettingsRow("Cronologia") {
                Picker("Cronologia", selection: $history) {
                    Text("Nessuno").tag(0)
                    Text("3 elementi").tag(3)
                    Text("5 elementi").tag(5)
                    Text("10 elementi").tag(10)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 130)
            }
        } content: {
            if !clipboard {
                ContentOff(icon: "doc.on.clipboard", title: "Appunti condivisi", detail: "Copia sul telefono, incolla sul Mac. E viceversa.",
                           isOn: $clipboard)
            } else {
                HistoryList(
                    items: Array(model.recentClips.prefix(history)),
                    emptyIcon: "doc.on.clipboard",
                    emptyText: history > 0
                        ? "Quello che copi sul Mac o sui tuoi dispositivi compare qui."
                        : "La cronologia è spenta: scegli quanti elementi tenere nelle impostazioni degli appunti.",
                    clear: model.clearClipHistory
                ) { clip, now in ClipHistoryRow(clip: clip, now: now) }
            }
        }
    }
}

/// One entry of the clipboard history: a preview, where and when it was copied,
/// and a button to copy it again. The text is shown as it is, never as Markdown.
private struct ClipHistoryRow: View {
    @Environment(AppModel.self) private var model
    let clip: ClipItem
    let now: Date

    var body: some View {
        HStack(spacing: 12) {
            preview
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: clip.title)
                    .font(.rowTitle)
                    .foregroundStyle(Theme.foreground)
                    .lineLimit(2)
                    .truncationMode(.tail)
                Text(verbatim: clip.subtitle(at: now))
                    .font(.rowDetail)
                    .foregroundStyle(Theme.mutedForeground)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) {
                CopyButton(help: "Copia di nuovo negli appunti del Mac") { model.copyAgain(clip) }
                share
                Button {
                    withAnimation(.smooth(duration: 0.25)) { model.removeClip(clip) }
                } label: {
                    Label("Elimina", systemImage: "trash")
                }
                .help("Togli dalla cronologia")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(OutlineButtonStyle(iconOnly: true))
        }
        .padding(.horizontal, ContentLayout.inset)
        .padding(.vertical, 8)
        .frame(minHeight: ContentLayout.bar)
        .textSelection(.enabled)
    }

    /// The system share menu (AirDrop, Messages, Notes…) with the text or the image itself.
    /// SwiftUI's ShareLink only offered a few services; AppKit's picker, given plain
    /// strings, URLs and files, lists every extension the user has turned on.
    private var share: some View {
        SharePickerButton {
            switch clip.content {
            case .text(let text, _):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
                   ["http", "https"].contains(scheme), !trimmed.contains(where: \.isWhitespace) {
                    return [url]
                }
                return [text as NSString]
            case .image(let data, let name):
                // A real file with its own name and format, as if shared from the Finder.
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("GalaxyConnect-share", isDirectory: true)
                    .appendingPathComponent(clip.id.uuidString, isDirectory: true)
                let file = folder.appendingPathComponent(name.isEmpty ? "Immagine.png" : name)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: file)
                    return [file]
                } catch {
                    return clip.thumbnail.map { [$0] } ?? []
                }
            }
        } label: {
            Label("Condividi", systemImage: "square.and.arrow.up")
        }
        .help("Condividi")
    }

    @ViewBuilder private var preview: some View {
        if let thumbnail = clip.thumbnail {
            Image(nsImage: thumbnail)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 28, height: 28)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.border))
        } else {
            IconTile(systemName: clip.isImage ? "photo" : "text.alignleft")
        }
    }
}

extension ClipItem {
    /// Where it was copied and how long ago.
    func subtitle(at now: Date) -> String { "\(source ?? String(localized: "Questo Mac")) · \(receivedAt.ago(at: now))" }
}

private extension Date {
    /// "adesso" in the first minute, then "5 min fa".
    func ago(at now: Date) -> String {
        now.timeIntervalSince(self) < 60
            ? String(localized: "adesso")
            : formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated))
    }
}

struct FindPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        SettingsSection(title: "Samsung Find") {
            SettingsGroup {
                SettingsToggleRow("Trova questo Mac",
                                  detail: "Compare in Samsung Find con posizione e batteria.",
                                  isOn: Binding(get: { model.findEnabled }, set: { model.findEnabled = $0 }),
                                  disabled: !model.isSignedIn)
                // Always there, also while it is off: turning it on moves nothing.
                Steady(status, among: FindStatus.all) { status in
                    SettingsRow(title: Text(status.title), detail: status.detail) {
                        switch status {
                        case .starting: ProgressView().controlSize(.small)
                        // Signing in over the saved account keeps this Mac's ID: signing out first would
                        // leave this entry behind in Samsung Find.
                        case .failed: Button("Accedi…") { model.signIn() }.buttonStyle(OutlineButtonStyle())
                        default: EmptyView()
                        }
                    }
                }
            }
        }
        SettingsSection(title: "Come funziona") {
            SettingsGroup {
                SettingsRow("Posizione e batteria",
                            detail: "Solo con il Mac acceso e Galaxy Connect aperto.") { EmptyView() }
                SettingsRow("Cerca nelle vicinanze",
                            detail: "Il Mac suona per 30 secondi. La distanza non si vede.") { EmptyView() }
                SettingsRow("Mac spento o in stop",
                            detail: "Non è trovabile.") { EmptyView() }
            }
        }
    }

    private var status: FindStatus {
        guard model.isSignedIn else { return .signedOut }
        guard model.findEnabled else { return .off }
        return switch model.findState {
        case .off: .off
        case .starting: .starting
        case .failed(let reason): .failed(reason)
        case .active: model.findLocationAllowed ? .active : .noLocation
        }
    }
}

/// What Samsung Find is doing, or why it does not work.
enum FindStatus {
    case signedOut, off, starting, active, noLocation
    /// The reason comes from the server or the network: shown as is.
    case failed(String)

    static let all: [FindStatus] = [.signedOut, .off, .starting, .active, .noLocation, .failed(blankLines(2))]

    var title: LocalizedStringKey {
        switch self {
        case .signedOut, .off: "Non attivo"
        case .starting: "Registro questo Mac…"
        case .active: "Attivo"
        case .noLocation: "Posizione non consentita"
        case .failed: "Samsung Find non risponde, riprovo tra poco"
        }
    }

    var detail: Text {
        switch self {
        case .signedOut: Text("Accedi con Samsung in Generale per usare Samsung Find.")
        case .off: Text("Il Mac non compare in Samsung Find.")
        case .starting: Text("Samsung Find lo mostra tra pochi secondi.")
        case .active: Text("Il Mac è visibile in Samsung Find.")
        case .noLocation: Text("Consentila in Privacy e sicurezza > Localizzazione.")
        case .failed(let reason): .failure(reason)
        }
    }
}

struct BudsPage: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        if model.pairedBuds.isEmpty {
            ContentUnavailableView {
                Label("Nessuna Buds abbinata", systemImage: "earbuds")
            } description: {
                Text("Abbina le Galaxy Buds al Mac in Impostazioni di Sistema > Bluetooth, poi torna qui.")
            } actions: {
                Button("Aggiorna") { model.refreshBuds() }
                    .buttonStyle(OutlineButtonStyle())
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            SettingsSection(title: "Galaxy Buds") {
                SettingsGroup {
                    if model.pairedBuds.count > 1 {
                        SettingsRow("Cuffie") {
                            Picker("Cuffie", selection: Binding(get: { model.selectedBuds?.id ?? "" }, set: { model.budsID = $0 })) {
                                ForEach(model.pairedBuds) { Text($0.name).tag($0.id) }
                            }
                            .labelsHidden().pickerStyle(.menu).fixedSize()
                        }
                    }
                    SettingsToggleRow("Cambio automatico",
                                      detail: "Le Buds passano al Mac quando riproduce audio.",
                                      isOn: $model.budsAutoSwitch)
                    BudsRow(name: model.selectedBuds?.name ?? "", state: model.budsState) { model.moveAudioToMac() }
                }
            }
        }
    }

}

/// The Buds in use, and a button that moves their audio here.
struct BudsRow: View {
    let name: String
    let state: BudsController.State
    let move: () -> Void

    var body: some View {
        Steady(state, among: [.idle, .switching, .onMac, .failed(blankLines(2))]) { state in
            SettingsRow(title: Text(verbatim: name), detail: detail(state)) {
                switch state {
                case .switching:
                    ProgressView().controlSize(.small)
                default:
                    Button("Usa sul Mac", action: move)
                        .buttonStyle(OutlineButtonStyle())
                }
            }
        }
    }

    private func detail(_ state: BudsController.State) -> Text {
        switch state {
        case .idle: Text("Sposta qui l'audio delle Buds.")
        case .switching: Text("Sposto l'audio sul Mac…")
        case .onMac: Text("Audio sul Mac")
        case .failed(let reason): .failure(reason)
        }
    }
}

/// Calls on this Mac: the call in progress, always at the top of the box, and the ones before. Everything here starts
/// from an explicit click, and this Mac never dials.
struct CallsPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.callAlert) private var callAlert = CallsController.Alert.popup
    @AppStorage(Prefs.callPauseMedia) private var pauseMedia = true
    @AppStorage(Prefs.callResumeMedia) private var resumeMedia = true

    private static let detail: LocalizedStringKey = "Le chiamate del telefono squillano anche qui."

    var body: some View {
        let calls = model.callsController
        let isOn = Binding(get: { calls.isWanted }, set: { $0 ? calls.turnOn() : calls.cancel() })
        let disabled = !model.isSignedIn && !calls.isOn && !calls.isRunning
        ContentPage(title: "Chiamate", settingsLabel: "Impostazioni delle chiamate", status: status(calls), interrupted: calls.call?.isRinging == true) {
            SettingsToggleRow("Ricevi le chiamate su questo Mac", detail: Self.detail, isOn: isOn, disabled: disabled)
            PhoneBookRow(phoneBook: calls.phoneBook, busy: calls.call != nil)
            // macOS's permission prompt must not cover a ringing call.
            Steady(calls.contacts.isBlocked, among: [false, true]) { blocked in
                SettingsToggleRow("Usa anche i Contatti del Mac", detail: blocked
                                    ? "Consentili in Privacy e sicurezza > Contatti."
                                    : "Per chi non è nella rubrica del telefono.",
                                  isOn: Binding(get: { calls.contacts.isOn }, set: { calls.contacts.setOn($0) }),
                                  disabled: calls.call?.isRinging == true)
            }
            SettingsRow("Avviso di chiamata in arrivo") {
                Picker("Avviso di chiamata in arrivo", selection: $callAlert) {
                    Text("Pop-up").tag(CallsController.Alert.popup)
                    Text("Notifica di sistema").tag(CallsController.Alert.notification)
                    Text("Apri la finestra").tag(CallsController.Alert.window)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .onChange(of: callAlert) { _, alert in if alert == .notification { Notifier.requestPermission() } }
            }
            SettingsToggleRow("Metti in pausa musica e video",
                              detail: "Quando arriva una chiamata.",
                              isOn: $pauseMedia)
            SettingsToggleRow("Riprendi al termine della chiamata",
                              detail: "Solo ciò che la chiamata ha messo in pausa.",
                              isOn: $resumeMedia, disabled: !pauseMedia)
        } content: {
            // As in Messages, the switch stays in view until calls are ready: it slides over and says it is connecting.
            if calls.isOn && (calls.readySince != nil || calls.reconnecting) || calls.call != nil {
                CurrentCallBar()
                Hairline()
                HistoryList(items: calls.recentCalls, emptyIcon: "phone", emptyText: "Le chiamate che arrivano su questo Mac compaiono qui.",
                            clear: calls.clearRecentCalls) { call, now in
                    RecentCallRow(call: call, caller: calls.identify(call.caller).label, now: now) {
                        withAnimation(.smooth(duration: 0.25)) { calls.removeRecentCall(call) }
                    }
                }
            } else {
                ContentOff(icon: "phone", title: "Ricevi le chiamate su questo Mac", detail: Self.detail, isOn: isOn, disabled: disabled,
                           progress: calls.isRunning ? (calls.isWanted ? "Collegamento a Samsung…" : "Spengo le chiamate…") : nil,
                           error: failure(calls),
                           hint: model.account == .signedOut ? "Accedi con Samsung in Generale per usare le chiamate." : nil)
            }
        }
        .task {
            calls.recoverLeftover()
            calls.contacts.refreshAccess()
        }
    }

    private func status(_ calls: CallsController) -> PageStatus? {
        guard calls.isOn else { return nil }
        if calls.reconnecting {
            return .busy("Connessione persa, mi ricollego…",
                         detail: "Finché non torna la connessione le chiamate non squillano qui. Il Mac riprova da solo.")
        }
        guard let readySince = calls.readySince else { return nil } // the page says it is connecting
        if calls.phoneBook.needsAttention {
            return .problem("Rubrica non letta", detail: "Apri le impostazioni delle chiamate per vedere cosa serve.")
        }
        return .ready("Attive", detail: "Le chiamate in arrivo squillano anche qui · dalle \(readySince.formatted(date: .omitted, time: .shortened))")
    }

    private func failure(_ calls: CallsController) -> String? {
        if case .failed(let message) = calls.phase { return message }
        return nil
    }
}

private extension PhoneBook {
    /// The user has something to do before names can show, and nothing else would tell them.
    var needsAttention: Bool { isOn && !isReading && problem != nil && (summary == nil || problem != .noAnswer) }
}

/// Names from the phone's contacts: the switch, how the copy is doing, and a button to read it again.
private struct PhoneBookRow: View {
    let phoneBook: PhoneBook
    /// There is a call: Bluetooth is left alone.
    let busy: Bool

    var body: some View {
        Steady(status, among: PhoneBookStatus.all) { row($0) }
    }

    private func row(_ status: PhoneBookStatus) -> some View {
        SettingsRow("Mostra i nomi della rubrica del telefono", detail: status.detail) {
            HStack(spacing: 10) {
                if case .reading = status {
                    ProgressView().controlSize(.small)
                } else if status.canRead(connected: phoneBook.phone?.connected == true) {
                    Button(status.isProblem ? "Riprova" : "Aggiorna") { phoneBook.readNow() }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(busy)
                }
                Toggle("Mostra i nomi della rubrica del telefono", isOn: Binding(get: { phoneBook.isOn }, set: { phoneBook.setOn($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .tint(Theme.primary)
                    .disabled(busy || (phoneBook.phone == nil && !phoneBook.isOn))
            }
        }
    }

    private var status: PhoneBookStatus {
        guard phoneBook.isOn else { return .off }
        if phoneBook.isReading { return .reading }
        if let problem = phoneBook.problem, problem != .noAnswer || phoneBook.summary == nil { return .problem(problem) }
        guard let summary = phoneBook.summary else { return .waiting }
        return .read(count: summary.count, at: summary.readAt, stale: phoneBook.problem != nil)
    }
}

/// How the copy of the phone's contacts is doing.
enum PhoneBookStatus {
    case off, waiting, reading
    /// `stale`: the phone didn't answer the last time, and this is the copy from before.
    case read(count: Int, at: Date, stale: Bool)
    case problem(PhoneBook.Problem)

    static let all: [PhoneBookStatus] = [.off, .waiting, .reading, .read(count: 10_000, at: .now, stale: false), .problem(.notPaired),
                                         .problem(.refused), .problem(.locked), .problem(.unsupported), .problem(.noAnswer)]

    var isProblem: Bool {
        switch self {
        case .problem, .read(_, _, stale: true): true
        default: false
        }
    }

    func canRead(connected: Bool) -> Bool {
        if case .off = self { false } else { connected }
    }

    var detail: LocalizedStringKey {
        switch self {
        case .off: "Copiati via Bluetooth, cifrati sul Mac."
        case .waiting: "Letta appena il telefono è collegato."
        case .reading: "Consentilo sul telefono, se lo chiede."
        case .read(let count, let date, _):
            "\(count) contatti · \(date.formatted(date: .abbreviated, time: .shortened))"
        case .problem(.notPaired): "Telefono non associato: fallo in Impostazioni di Sistema > Bluetooth."
        case .problem(.refused): "Accesso negato: attiva i contatti nelle impostazioni Bluetooth del telefono."
        case .problem(.locked): "Sblocca il telefono, poi premi Riprova."
        case .problem(.unsupported): "Il telefono non offre la rubrica via Bluetooth."
        case .problem(.noAnswer): "Non risponde. Avvicinalo e premi Riprova."
        }
    }
}

/// A call that rang on this Mac: who, when, and whether it was answered here.
/// The caller is shown as given, never as Markdown.
private struct RecentCallRow: View {
    let call: CallsController.RecentCall
    /// Name and number to show; empty when hidden.
    let caller: String
    let now: Date
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            IconTile(systemName: call.duration == nil ? "phone.down" : "phone.arrow.down.left")
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: caller.isEmpty ? String(localized: "Numero sconosciuto") : caller)
                    .font(.rowTitle)
                    .foregroundStyle(Theme.foreground)
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(.rowDetail)
                    .foregroundStyle(Theme.mutedForeground)
                    .monospacedDigit()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(verbatim: call.endedAt.ago(at: now))
                .font(.rowDetail)
                .foregroundStyle(Theme.mutedForeground)
                .monospacedDigit()
            // Same icon buttons as the clipboard history. Copy always takes the number
            // (also when a name is shown); a hidden number has nothing to copy.
            HStack(spacing: 6) {
                if !call.caller.number.isEmpty {
                    CopyButton(help: "Copia il numero") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(call.caller.number, forType: .string)
                    }
                }
                Button(action: remove) {
                    Label("Elimina", systemImage: "trash")
                }
                .help("Togli dalla cronologia")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(OutlineButtonStyle(iconOnly: true))
        }
        .contentBar()
    }

    private var detail: String {
        guard let duration = call.duration else {
            // The network doesn't say whether it was answered on the phone instead.
            return String(localized: "Non risposta su questo Mac")
        }
        return String(localized: "Risposta su questo Mac · \(CallTime.text(duration))")
    }
}

/// The top of the Calls box: the call on this Mac, else one on the phone's line, else that there is none. It is always
/// there and always as tall, so nothing moves under the pointer when a call comes.
private struct CurrentCallBar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let calls = model.callsController
        // The clock runs only during a call.
        Group {
            if let call = calls.call {
                TimelineView(.periodic(from: .now, by: 1)) { CallBar(call: call, now: $0.date) }
                    .background(Theme.primary.opacity(0.12))
            } else if let call = calls.lineCalls.first {
                TimelineView(.periodic(from: .now, by: 1)) { LineCallBar(call: call, others: calls.lineCalls.count - 1, now: $0.date) }
            } else {
                BarRow(icon: "phone", title: Text("Nessuna chiamata in corso"),
                       detail: calls.callError.map { Text(verbatim: $0) } ?? Text("Quando il telefono squilla, rispondi da qui."),
                       isError: calls.callError != nil) { EmptyView() }
            }
        }
        // `call` is not observable: its changes are counted.
        .id(calls.callRevision)
    }
}

private struct BarRow<Accessory: View>: View {
    let icon: String
    let title: Text
    let detail: Text
    var isError = false
    @ViewBuilder let accessory: Accessory

    var body: some View {
        HStack(spacing: 10) {
            IconTile(systemName: icon)
            VStack(alignment: .leading, spacing: 1) {
                title.font(.rowTitle).foregroundStyle(Theme.foreground)
                detail.font(.rowDetail)
                    .foregroundStyle(isError ? Theme.destructive : Theme.mutedForeground)
                    .monospacedDigit()
                    .help(detail)
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .contentBar()
    }
}

/// The call on this Mac: answer or decline while it rings, then mute and hang up.
/// The caller is shown as given, never as Markdown.
private struct CallBar: View {
    @Environment(AppModel.self) private var model
    let call: IncomingCall
    let now: Date

    private var title: String {
        let caller = model.callsController.identify(call.caller).label
        return caller.isEmpty ? String(localized: "Numero sconosciuto") : caller
    }

    var body: some View {
        let calls = model.callsController
        BarRow(icon: call.isRinging ? "phone.arrow.down.left" : "phone.fill", title: Text(verbatim: title),
               detail: Text(verbatim: calls.callError ?? status(muted: calls.muted)), isError: calls.callError != nil) {
            HStack(spacing: 8) { controls(calls) }
        }
    }

    @ViewBuilder private func controls(_ calls: CallsController) -> some View {
        switch call.state {
        case .ringing:
            Button("Rifiuta") { calls.decline() }.buttonStyle(OutlineButtonStyle(destructive: true))
            Button("Rispondi") { calls.answer() }.buttonStyle(PrimaryButtonStyle())
        case .connecting, .active:
            Button(calls.muted ? "Riattiva microfono" : "Muto") { calls.toggleMute() }.buttonStyle(OutlineButtonStyle())
            Button("Riaggancia") { calls.hangUp() }.buttonStyle(OutlineButtonStyle(destructive: true))
        case .ending:
            ProgressView().controlSize(.small)
        case .ended:
            EmptyView()
        }
    }

    private func status(muted: Bool) -> String {
        switch call.state {
        case .ringing:
            return String(localized: "In arrivo · anche sul telefono")
        case .connecting:
            return String(localized: "Collegamento…")
        case .active:
            let time = CallTime.text(now.timeIntervalSince(call.connectedAt ?? now))
            return call.onHold ? String(localized: "In attesa · \(time)") : (muted ? String(localized: "Microfono disattivato · \(time)") : time)
        case .ending:
            return String(localized: "Chiusura…")
        case .ended:
            return ""
        }
    }
}

/// A call on the line but not on this Mac: direction, state, and how long this Mac has seen it.
private struct LineCallBar: View {
    let call: LineCall
    /// How many more there are on the line.
    let others: Int
    let now: Date

    private var symbol: String {
        switch call.direction {
        case .incoming: "phone.arrow.down.left"
        case .outgoing: "phone.arrow.up.right"
        case .unknown: "phone"
        }
    }

    private var title: LocalizedStringKey {
        switch (call.direction, call.isRinging) {
        case (.incoming, true): "Chiamata in arrivo"
        case (.outgoing, true): "Chiamata in uscita"
        case (_, true): "Chiamata in corso di avvio"
        default: "Chiamata in corso"
        }
    }

    private var detail: LocalizedStringKey {
        if call.reachedThisMac { return "Squilla anche qui: rispondi sul telefono" }
        return call.isRinging ? "Sta squillando" : "In conversazione"
    }

    var body: some View {
        BarRow(icon: symbol, title: Text(title), detail: Text(detail)) {
            HStack(spacing: 8) {
                if others > 0 { Text(verbatim: "+\(others)") }
                Text(verbatim: CallTime.text(now.timeIntervalSince(call.since)))
            }
            .font(.rowDetail).monospacedDigit().foregroundStyle(Theme.mutedForeground)
        }
    }
}

private enum CallTime {
    static func text(_ duration: TimeInterval) -> String {
        let seconds = max(0, Int(duration))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

struct NoDeviceView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.account == .loading {
            ContentUnavailableView {
                Label { Text("Carico l'account…") } icon: { ProgressView() }
            } description: {
                Text("Se macOS chiede la password, consenti l'accesso.")
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if case .unreadable(let error) = model.account {
            ContentUnavailableView {
                Label("Non riesco a leggere l'account", systemImage: "lock")
            } description: {
                Text(verbatim: error)
            } actions: {
                Button("Riprova") { model.retryRestore() }
                    .buttonStyle(OutlineButtonStyle())
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else {
            noDevice
        }
    }

    private var noDevice: some View {
        ContentUnavailableView {
            Label("Nessun telefono", systemImage: "iphone.slash")
        } description: {
            if model.account == .signedOut {
                Text("Accedi con il tuo account Samsung in Generale per trovare i tuoi dispositivi Galaxy.")
            } else {
                Text("Nessun dispositivo Galaxy è registrato su questo account.")
            }
        } actions: {
            if model.account == .signedOut {
                Button("Vai a Generale") { model.page = .general }
                    .buttonStyle(OutlineButtonStyle())
            }
        }
        .frame(maxWidth: .infinity, minHeight: 320)
    }
}

struct AboutPage: View {
    @State private var updater = Updater.shared

    private var versionDetail: String {
        var text = updater.currentVersionString
        if let build = updater.buildNumber, updater.isReleaseBuild { text += " (build \(build))" }
        if !updater.isReleaseBuild { text = String(localized: "\(text) · compilata dal codice sorgente") }
        return text
    }

    private var architectureDetail: LocalizedStringKey {
        switch AppArchitecture.current {
        case .appleSilicon: "Apple Silicon (arm64)"
        case .intel: "Intel (x86_64)"
        case .rosetta: "Intel (x86_64) con Rosetta: è più lenta. Togli «Apri con Rosetta» nel Finder."
        }
    }

    var body: some View {
        SettingsSection(title: "Galaxy Connect") {
            SettingsGroup {
                SettingsRow(title: Text("Versione"), detail: Text(verbatim: versionDetail)) { EmptyView() }
                SettingsRow("Architettura", detail: architectureDetail) { EmptyView() }
                UpdateRow(status: updater.status, lastCheck: updater.lastCheck, isReleaseBuild: updater.isReleaseBuild,
                          canInstall: updater.canInstall, check: { updater.check() }, install: { updater.install() },
                          restart: { updater.restart() })
                if updater.isReleaseBuild {
                    SettingsToggleRow("Controlla automaticamente",
                                      detail: "All'avvio e ogni sei ore.",
                                      isOn: $updater.autoCheck)
                }
                SettingsToggleRow("Ricevi versioni beta",
                                  detail: "Più recenti, ma meno collaudate.",
                                  isOn: $updater.receiveBetas)
            }
            Text("Galaxy Connect non è affiliato a Samsung. Galaxy è un marchio di Samsung Electronics.")
                .font(.rowDetail)
                .foregroundStyle(Theme.mutedForeground)
                .padding(.horizontal, 12)
        } accessory: {
            Link(destination: URL(string: "https://github.com/MineraleYT/galaxy-connect")!) {
                HStack(spacing: 5) {
                    Text("GitHub")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(Theme.mutedForeground)
                        .accessibilityHidden(true)
                }
            }
            .buttonStyle(OutlineButtonStyle())
        }
    }
}

/// What the updates are doing, and the button for the next step.
struct UpdateRow: View {
    let status: Updater.Status
    var lastCheck: Date?
    let isReleaseBuild: Bool
    let canInstall: Bool
    let check: () -> Void
    let install: () -> Void
    let restart: () -> Void

    /// Everything an update goes through, with a version as long as they get.
    static let states: [Updater.Status] = {
        let page = URL(string: "https://github.com")!
        let offer = UpdateOffer(version: AppVersion("10.10.10-beta.100")!, page: page,
                                download: .init(url: page, sha256: "", size: 0, signature: page))
        let reportedOnly = UpdateOffer(version: offer.version, page: page, download: nil)
        return [.idle, .checking, .upToDate, .available(offer), .available(reportedOnly), .downloading(offer, progress: 1), .installing(offer),
                .ready(offer), .failed(blankLines(2))]
    }()

    var body: some View {
        Steady(status, among: Self.states) { row($0) }
    }

    private func row(_ status: Updater.Status) -> some View {
        SettingsRow(title: Text("Aggiornamenti"), detail: detail(status)) {
            HStack(spacing: 8) {
                switch status {
                case .idle, .upToDate, .failed:
                    Button("Controlla aggiornamenti") { check() }
                        .buttonStyle(OutlineButtonStyle())
                case .checking:
                    ProgressView().controlSize(.small)
                case .available(let offer):
                    Link("Novità", destination: offer.page)
                        .font(.system(size: 12.5))
                    if offer.download != nil && canInstall {
                        Button("Installa") { install() }
                            .buttonStyle(PrimaryButtonStyle())
                    } else {
                        Link("Scarica", destination: offer.page)
                            .buttonStyle(OutlineButtonStyle())
                    }
                case .downloading(_, let progress):
                    ProgressView(value: progress).frame(width: 90)
                case .installing:
                    ProgressView().controlSize(.small)
                case .ready:
                    Button("Riavvia ora") { restart() }
                        .buttonStyle(PrimaryButtonStyle())
                }
            }
        }
    }

    private func detail(_ status: Updater.Status) -> Text {
        switch status {
        case .idle:
            return lastCheck == nil ? Text("Cerca una nuova versione.") : Text("Nessun controllo recente.")
        case .checking:
            return Text("Controllo in corso…")
        case .upToDate:
            return Text("Hai già l'ultima versione.")
        case .available(let offer):
            // A build from source is never replaced: nothing to explain there.
            if isReleaseBuild && !canInstall {
                return Text("\(offer.version.description): scaricala, la cartella dell'app non è scrivibile.")
            }
            return Text("È disponibile la \(offer.version.description).")
        case .downloading(let offer, let progress):
            return Text("Scarico la \(offer.version.description)… \(Int(progress * 100))%")
        case .installing(let offer):
            return Text("Preparo la \(offer.version.description)…")
        case .ready(let offer):
            return Text("\(offer.version.description) pronta: riavvia per installarla.")
        case .failed(let message):
            return .failure(message)
        }
    }
}

/// Debug mode: a switch, and while it is on the app's log, live.
private struct DebugSection: View {
    @State private var debug = DebugLog.shared

    var body: some View {
        SettingsSection(title: "Debug") {
            SettingsGroup {
                SettingsToggleRow("Modalità debug",
                                  detail: debug.fromEnvironment
                                    ? "Attivata per questa esecuzione da GALAXY_CONNECT_DEBUG=1."
                                    : "Mostra la diagnostica, mai password o appunti.",
                                  isOn: Binding(get: { debug.isEnabled }, set: { debug.enabledInSettings = $0 }),
                                  disabled: debug.fromEnvironment)
                if debug.isEnabled {
                    SettingsToggleRow("Log dettagliato",
                                      detail: DebugLog.verboseByEnvironment
                                        ? "Attivato per questa esecuzione da GALAXY_CONNECT_DEBUG=2."
                                        : "Per i problemi di collegamento: molte più righe.",
                                      isOn: Binding(get: { DebugLog.verboseByEnvironment || debug.verboseInSettings },
                                                    set: { debug.verboseInSettings = $0 }),
                                      disabled: DebugLog.verboseByEnvironment)
                }
            }
            if debug.isEnabled {
                DebugLogView(debug: debug)
            }
        }
    }
}

private struct DebugLogView: View {
    let debug: DebugLog
    @State private var errorsOnly = false

    private var shown: [DebugLog.Entry] {
        errorsOnly ? debug.entries.filter { $0.level >= .error } : debug.entries
    }

    /// Which lines to show, and how many there are.
    private var filter: some View {
        HStack(spacing: 8) {
            Picker("Livello", selection: $errorsOnly) {
                Text("Tutto").tag(false)
                Text("Solo errori").tag(true)
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .fixedSize()
            // As wide as it gets: with more digits the buttons could go to a second row, and the log would move.
            Text("\(DebugLog.capacity) righe")
                .hidden()
                .overlay(alignment: .leading) { Text("\(shown.count) righe") }
                .font(.rowDetail)
                .foregroundStyle(Theme.mutedForeground)
                .monospacedDigit()
                .fixedSize()
        }
    }

    @ViewBuilder private var actions: some View {
        Button("Copia") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(debug.text(minimum: errorsOnly ? .error : .info), forType: .string)
        }
        .buttonStyle(OutlineButtonStyle())
        Button("Esporta…") { export() }
            .buttonStyle(OutlineButtonStyle())
        Button("Svuota") { debug.clear() }
            .buttonStyle(OutlineButtonStyle())
    }

    var body: some View {
        VStack(spacing: 0) {
            // One row when it fits; in a narrow window the buttons go on a second row
            // instead of being cut short.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    filter
                    Spacer()
                    actions
                }
                VStack(alignment: .leading, spacing: 8) {
                    filter
                    HStack(spacing: 8) { actions }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(shown) { entry in
                        Text(DebugLog.format(entry))
                            .foregroundStyle(color(entry.level))
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .frame(height: 380)
            .overlay {
                if shown.isEmpty {
                    Text(errorsOnly ? "Nessun errore." : "Ancora nessun messaggio.")
                        .font(.rowDetail)
                        .foregroundStyle(Theme.mutedForeground)
                }
            }
        }
        .background(Theme.groupFill, in: RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous).strokeBorder(Theme.border))
    }

    private func color(_ level: DebugLog.Level) -> Color {
        switch level {
        case .info: Theme.mutedForeground
        case .notice: Theme.foreground
        case .error, .fault: Theme.destructive
        }
    }

    private func export() {
        let panel = NSSavePanel()
        let stamp = Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "GalaxyConnect-log-\(stamp).txt"
        panel.allowedContentTypes = [.plainText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try? debug.text(minimum: errorsOnly ? .error : .info).write(to: url, atomically: true, encoding: .utf8)
    }
}
