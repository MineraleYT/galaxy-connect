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
                switch model.account {
                case .loading:
                    SettingsRow("Carico l'account…", detail: "Se macOS chiede la password del Portachiavi, consenti l'accesso a Galaxy Connect.") {
                        ProgressView().controlSize(.small)
                    }
                case .signedOut:
                    SettingsRow("Accedi con Samsung",
                                detail: "Serve per riconoscere i tuoi dispositivi Galaxy. La password la inserisci solo sulla pagina di Samsung.") {
                        Button("Accedi…") { model.signIn() }
                            .buttonStyle(PrimaryButtonStyle())
                    }
                case .unreadable(let error):
                    SettingsRow(title: Text("Non riesco a leggere l'account"), detail: Text(verbatim: error)) {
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
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Account Samsung collegato").font(.rowTitle).foregroundStyle(Theme.foreground)
                            HStack(spacing: 4) {
                                Text("Accesso come").font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                                RevealableText(text: login)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Esci…") { confirmSignOut = true }
                            .buttonStyle(OutlineButtonStyle())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(minHeight: 52)
                }
            }
            if let error = model.accountError {
                Text(error).font(.rowDetail).foregroundStyle(Theme.destructive).padding(.horizontal, 12)
            }
        }
        .confirmationDialog("Uscire dall'account Samsung?", isPresented: $confirmSignOut) {
            Button("Esci", role: .destructive) { model.signOut() }
        } message: {
            Text("Galaxy Connect rimuove chiavi e token da questo Mac. Gli altri dispositivi non cambiano.")
        }

        SettingsSection(title: "Questo Mac") {
            SettingsGroup {
                SettingsRow("Nome del dispositivo",
                            detail: "Come appare sui tuoi telefoni e tablet. Se lo lasci vuoto si usa il nome del Mac. Nell'elenco dispositivi dell'account Samsung si aggiorna al prossimo accesso.") {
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
                    SettingsRow("Dispositivo predefinito",
                                detail: "Quello che usano Multi Control, File e le altre funzioni quando non scegli un dispositivo. Se non è collegato si usa il primo collegato, prima i telefoni.") {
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
                }
            }
        }

        SettingsSection(title: "Avvio") {
            SettingsGroup {
                SettingsToggleRow("Apri all'accesso", detail: "Galaxy Connect parte quando accedi al Mac.", isOn: Binding(
                    // Waiting for approval counts as on: it is registered, and turning it off withdraws it.
                    get: { loginItem == .enabled || loginItem == .requiresApproval },
                    set: { setLaunchAtLogin($0) }
                ))
                if loginItem == .requiresApproval {
                    SettingsRow("Da consentire in Impostazioni di Sistema",
                                detail: "macOS apre Galaxy Connect all'accesso solo dopo che lo attivi in Generali > Elementi login ed estensioni.") {
                        Button("Apri Impostazioni…") { SMAppService.openSystemSettingsLoginItems() }
                            .buttonStyle(OutlineButtonStyle())
                    }
                }
                SettingsToggleRow("Mostra la finestra all'avvio",
                                  detail: "Se è spento, Galaxy Connect parte solo nella barra dei menu.", isOn: $openWindow)
                SettingsToggleRow("Nascondi dal Dock",
                                  detail: "Galaxy Connect resta solo nella barra dei menu, anche con la finestra aperta, e non compare con ⌘⇥.",
                                  isOn: $hideDockIcon)
                    .onChange(of: hideDockIcon) { AppDelegate.applyDockPreference() }
            }
            if let loginError {
                Text(loginError).font(.rowDetail).foregroundStyle(Theme.destructive).padding(.horizontal, 12)
            }
        }
        // Coming back from System Settings, where the login item may have been allowed or removed.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem = SMAppService.mainApp.status
        }

        SettingsSection(title: "Aspetto") {
            SettingsGroup {
                SettingsRow("Tema", detail: "Colori di Galaxy Connect. Sistema segue l'aspetto di macOS.") {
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
                SettingsRow("Lingua", detail: language == AppLanguage.atLaunch
                            ? "Sistema segue la lingua di macOS."
                            : "La nuova lingua si applica al riavvio di Galaxy Connect.") {
                    HStack(spacing: 10) {
                        if language != AppLanguage.atLaunch {
                            Button("Riavvia ora") { Updater.shared.relaunch() }
                                .buttonStyle(PrimaryButtonStyle())
                        }
                        Picker("Lingua", selection: Binding(
                            get: { language },
                            set: { language = $0; AppLanguage.save($0) }
                        )) {
                            ForEach(AppLanguage.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .fixedSize()
                    }
                }
            }
        }

        SettingsSection(title: "Notifiche") {
            SettingsGroup {
                SettingsToggleRow("Dispositivo collegato o scollegato",
                                  detail: "Avvisa quando un telefono o un tablet si collega a questo Mac o si allontana.",
                                  isOn: $notifyConnections)
                    .onChange(of: notifyConnections) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Immagine ricevuta",
                                  detail: "Avvisa quando un'immagine copiata su un dispositivo arriva negli appunti del Mac.",
                                  isOn: $notifyImages)
                    .onChange(of: notifyImages) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Batteria bassa",
                                  detail: "Avvisa quando la batteria di un telefono o di un tablet collegato scende al \(AppModel.batteryLow)%.",
                                  isOn: $notifyBattery)
                    .onChange(of: notifyBattery) { _, enabled in if enabled { Notifier.requestPermission() } }
                SettingsToggleRow("Chiamata non risposta",
                                  detail: "Avvisa quando una chiamata ha squillato sul Mac e non hai risposto qui. Serve che le chiamate siano attive.",
                                  isOn: $notifyMissedCalls)
                    .onChange(of: notifyMissedCalls) { _, enabled in if enabled { Notifier.requestPermission() } }
            }
        }

        SettingsSection(title: "Avanzate") {
            SettingsGroup {
                SettingsRow("Presentazione",
                            detail: "Rivedi il benvenuto e la prova di come si collega un dispositivo.") {
                    Button("Mostra") {
                        onboardingStarted = true
                        withAnimation(.easeInOut(duration: 0.35)) { onboardingDone = false }
                    }
                    .buttonStyle(OutlineButtonStyle())
                }
                SettingsRow("Ripristina le impostazioni",
                            detail: "Riporta interruttori e preferenze ai valori iniziali. Account e dispositivi restano.") {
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
                model.defaultDeviceID = nil
                model.findEnabled = false
                model.callsController.phoneBook.preferenceReset()
                model.callsController.contacts.preferenceReset()
                for device in model.devices where model.phoneMediaOn(device) { model.setPhoneMedia(false, for: device) }
            }
        } message: {
            Text("Appunti, Buds, notifiche, tema e cronologia tornano ai valori iniziali.")
        }

        // Last, after Avanzate: only needed when something goes wrong.
        DebugSection()
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginError = nil
        } catch {
            loginError = String(localized: "macOS non ha permesso di cambiare l'avvio automatico. Controlla Impostazioni di Sistema > Generali > Elementi login ed estensioni.")
        }
        loginItem = SMAppService.mainApp.status
    }
}

struct ClipboardPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.clipboard) private var clipboard = true
    @AppStorage(Prefs.clipboardImages) private var images = true
    @AppStorage(Prefs.clipboardHistory) private var history = 5

    var body: some View {
        SettingsSection(title: "Condivisione") {
            SettingsGroup {
                SettingsToggleRow("Appunti condivisi", detail: "Copia sul telefono, incolla sul Mac. E viceversa.", isOn: $clipboard)
                SettingsToggleRow("Includi immagini", detail: "Le immagini passano via Wi‑Fi e usano più batteria sul telefono.", isOn: $images)
                    .disabled(!clipboard)
                SettingsRow("Cronologia", detail: "Elementi mostrati qui sotto e nel menu della barra dei menu.") {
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
            }
        }

        if history > 0 {
            let clips = Array(model.recentClips.prefix(history))
            SettingsSection(title: "Cronologia") {
                if clips.isEmpty {
                    Text("Ancora niente: quello che copi sul Mac o sui tuoi dispositivi compare qui.")
                        .font(.rowDetail)
                        .foregroundStyle(Theme.mutedForeground)
                        .padding(.horizontal, 12)
                } else {
                    SettingsGroup {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            VStack(spacing: 0) {
                                ForEach(Array(clips.enumerated()), id: \.element.id) { index, clip in
                                    if index > 0 { Rectangle().fill(Theme.borderSoft).frame(height: 1) }
                                    ClipHistoryRow(clip: clip, now: context.date)
                                }
                            }
                        }
                    }
                }
            } accessory: {
                if !clips.isEmpty {
                    Button("Svuota") { model.clearClipHistory() }
                        .buttonStyle(OutlineButtonStyle())
                }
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
        HStack(spacing: 14) {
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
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
                .frame(width: 36, height: 36)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.border))
        } else {
            IconTile(systemName: clip.isImage ? "photo" : "text.alignleft")
                .frame(width: 36)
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
                                  detail: "Il Mac compare in Samsung Find sui tuoi telefoni e tablet Galaxy, con posizione e batteria.",
                                  isOn: Binding(get: { model.findEnabled }, set: { model.findEnabled = $0 }),
                                  disabled: !model.isSignedIn)
                if model.findEnabled, let status {
                    SettingsRow(title: status.title, detail: status.detail) {
                        if model.findState == .starting { ProgressView().controlSize(.small) }
                        // Signing in over the saved account keeps this Mac's ID: signing out first would
                        // leave this entry behind in Samsung Find.
                        if case .failed = model.findState { Button("Accedi…") { model.signIn() } }
                    }
                }
            }
            if !model.isSignedIn {
                Text("Accedi con Samsung in Generale per usare Samsung Find.")
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground).padding(.horizontal, 12)
            }
        }
        SettingsSection(title: "Come funziona") {
            SettingsGroup {
                SettingsRow("Posizione e batteria",
                            detail: "Aprendo il Mac in Samsung Find vedi dove si trova e quanta batteria ha. Il Mac risponde solo mentre è acceso e Galaxy Connect è aperto.") { EmptyView() }
                SettingsRow("Cerca nelle vicinanze",
                            detail: "Il Mac suona per 30 secondi. Samsung Find non mostra la distanza: macOS non permette di inviare il segnale Bluetooth che usa.") { EmptyView() }
                SettingsRow("Mac spento o in stop",
                            detail: "Non è trovabile: la ricerca offline richiede il firmware dei Galaxy Book.") { EmptyView() }
            }
        }
    }

    /// What is happening, or why it does not work.
    private var status: (title: Text, detail: Text)? {
        switch model.findState {
        case .off: return nil
        case .starting: return (Text("Registro questo Mac…"), Text("Samsung Find lo mostra tra pochi secondi."))
        // The reason comes from the server or the network: shown as is.
        case .failed(let reason): return (Text("Samsung Find non risponde, riprovo tra poco"), Text(verbatim: reason))
        case .active:
            return model.findLocationAllowed
                ? (Text("Attivo"), Text("Il Mac è visibile in Samsung Find."))
                : (Text("Posizione non consentita"), Text("Consenti la posizione a Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Localizzazione, altrimenti Samsung Find non vede dove si trova il Mac."))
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
                                      detail: "Quando il Mac inizia a riprodurre audio, le Buds passano al Mac. Il telefono le riprende quando riparte lì.",
                                      isOn: $model.budsAutoSwitch)
                    SettingsRow(title: Text(verbatim: model.selectedBuds?.name ?? ""), detail: budsDetail) {
                        switch model.budsState {
                        case .switching:
                            ProgressView().controlSize(.small)
                        default:
                            Button("Usa sul Mac") { model.moveAudioToMac() }
                                .buttonStyle(OutlineButtonStyle())
                        }
                    }
                }
            }
        }
    }

    private var budsDetail: Text? {
        switch model.budsState {
        case .idle: nil
        case .switching: Text("Sposto l'audio sul Mac…")
        case .onMac: Text("Audio sul Mac")
        case .failed(let reason): Text(verbatim: reason)
        }
    }
}

/// Calls are still being built. Everything here starts from an explicit click, and this Mac never dials.
struct CallsPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.callAlert) private var callAlert = CallsController.Alert.popup

    var body: some View {
        let calls = model.callsController
        VStack(alignment: .leading, spacing: 20) {
            if let call = calls.call {
                CallCard(call: call, revision: calls.callRevision)
            }

            SettingsSection(title: "Chiamate") {
                SettingsGroup {
                    SettingsRow("Ricevi le chiamate su questo Mac",
                                detail: "Resta collegato a Samsung: le chiamate in arrivo sul telefono squillano anche qui e puoi rispondere dal Mac. Il Mac non chiama mai da solo.") {
                        // The classic switch, as on the other pages. While it is still
                        // connecting it already shows on, with a spinner beside it, and
                        // switching it off cancels.
                        HStack(spacing: 10) {
                            if calls.isRunning && !calls.isOn {
                                ProgressView().controlSize(.small)
                            }
                            Toggle("Ricevi le chiamate su questo Mac", isOn: Binding(
                                get: { calls.isOn || calls.isRunning },
                                set: { $0 ? calls.turnOn() : calls.cancel() }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(Theme.primary)
                            .disabled(!model.isSignedIn && !calls.isOn && !calls.isRunning)
                        }
                    }
                    if calls.isOn {
                        CallsStatusRow(readySince: calls.readySince, reconnecting: calls.reconnecting)
                    }
                    PhoneBookRow(phoneBook: calls.phoneBook, busy: calls.call != nil)
                    // macOS's permission prompt must not cover a ringing call.
                    SettingsToggleRow("Usa anche i Contatti del Mac", detail: contactsDetail(calls.contacts),
                                      isOn: Binding(get: { calls.contacts.isOn }, set: { calls.contacts.setOn($0) }),
                                      disabled: calls.call?.isRinging == true)
                    SettingsRow("Avviso di chiamata in arrivo",
                                detail: "Come il Mac ti mostra chi chiama. Il pop-up ha l'aspetto di una notifica, con Accetta e Rifiuta sempre visibili; nella notifica di sistema macOS li mette sotto Opzioni.") {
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
                }
                if model.account == .signedOut {
                    Text("Accedi con Samsung in Generale per usare le chiamate.")
                        .font(.rowDetail).foregroundStyle(Theme.mutedForeground).padding(.horizontal, 12)
                }
            }

            if calls.isOn && !calls.lineCalls.isEmpty {
                SettingsSection(title: "Sulla linea adesso") {
                    SettingsGroup {
                        TimelineView(.periodic(from: .now, by: 1)) { context in
                            VStack(spacing: 0) {
                                ForEach(calls.lineCalls) { call in
                                    LineCallRow(call: call, now: context.date)
                                }
                            }
                        }
                    }
                }
            }

            if !calls.recentCalls.isEmpty {
                SettingsSection(title: "Cronologia") {
                    SettingsGroup {
                        TimelineView(.periodic(from: .now, by: 30)) { context in
                            VStack(spacing: 0) {
                                ForEach(Array(calls.recentCalls.enumerated()), id: \.element.id) { index, call in
                                    if index > 0 { Rectangle().fill(Theme.borderSoft).frame(height: 1) }
                                    RecentCallRow(call: call, caller: calls.identify(call.caller).label, now: context.date) {
                                        withAnimation(.smooth(duration: 0.25)) { calls.removeRecentCall(call) }
                                    }
                                }
                            }
                        }
                    }
                } accessory: {
                    Button("Svuota") { calls.clearRecentCalls() }
                        .buttonStyle(OutlineButtonStyle())
                }
            }

            if case .failed(let message) = calls.phase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.rowDetail)
                    .foregroundStyle(Theme.destructive)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
            }
        }
        .task {
            calls.recoverLeftover()
            calls.contacts.refreshAccess()
        }
    }

    private func contactsDetail(_ contacts: CallerContacts) -> LocalizedStringKey {
        contacts.isBlocked
            ? "Consenti l'accesso a Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Contatti."
            : "Per chi non è nella rubrica del telefono. I contatti restano sul Mac."
    }
}

/// Names from the phone's contacts: the switch, how the copy is doing, and a button to read it again.
private struct PhoneBookRow: View {
    let phoneBook: PhoneBook
    /// There is a call: Bluetooth is left alone.
    let busy: Bool

    var body: some View {
        SettingsRow("Mostra i nomi della rubrica del telefono", detail: detail) {
            HStack(spacing: 10) {
                if phoneBook.isReading {
                    ProgressView().controlSize(.small)
                } else if phoneBook.isOn, phoneBook.phone?.connected == true {
                    Button(phoneBook.problem == nil ? "Aggiorna" : "Riprova") { phoneBook.readNow() }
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

    private var detail: LocalizedStringKey {
        guard phoneBook.isOn else {
            return "Copia sul Mac nomi e numeri dal telefono, via Bluetooth. Il telefono ti chiede di consentirlo. La copia è cifrata e si cancella quando spegni."
        }
        if phoneBook.isReading { return "Leggo la rubrica… Se il telefono chiede l'accesso ai contatti, consentilo." }
        switch phoneBook.problem {
        case .notPaired: return "Il telefono non è associato a questo Mac via Bluetooth. Associalo in Impostazioni di Sistema > Bluetooth."
        case .refused: return "Il telefono non ha consentito l'accesso. Premi Riprova e consentilo sul telefono; se non chiede nulla, attiva i contatti per questo Mac nelle sue impostazioni Bluetooth."
        case .locked: return "Sblocca il telefono, poi premi Riprova."
        case .unsupported: return "Il telefono non offre la rubrica via Bluetooth."
        case .noAnswer where phoneBook.summary == nil: return "Il telefono non ha risposto. Tienilo vicino e premi Riprova."
        case .noAnswer, nil: break
        }
        guard let summary = phoneBook.summary else { return "La rubrica si legge appena il telefono è collegato." }
        return "\(summary.count) contatti, letti \(summary.readAt.formatted(date: .abbreviated, time: .shortened)). Si aggiornano una volta al giorno."
    }
}

/// Whether calls already ring here, or this Mac is still registering with Samsung (for the first time,
/// or again after the connection dropped).
private struct CallsStatusRow: View {
    let readySince: Date?
    let reconnecting: Bool

    var body: some View {
        if reconnecting {
            SettingsRow(title: "Connessione persa, mi ricollego…",
                        detail: "Finché non torna la connessione le chiamate non squillano qui. Il Mac riprova da solo.") {
                IconTile(systemName: "phone.connection")
            } accessory: { ProgressView().controlSize(.small) }
        } else if let readySince {
            SettingsRow(title: "Pronto a ricevere chiamate",
                        detail: LocalizedStringKey("Le chiamate in arrivo squillano anche qui · dalle \(readySince.formatted(date: .omitted, time: .shortened))")) {
                IconTile(systemName: "checkmark")
            } accessory: { EmptyView() }
        } else {
            SettingsRow(title: "Collegamento a Samsung…", detail: "Può volerci qualche secondo.") {
                IconTile(systemName: "phone.connection")
            } accessory: { ProgressView().controlSize(.small) }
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
        HStack(spacing: 14) {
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
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
    }

    private var detail: String {
        guard let duration = call.duration else {
            // The network doesn't say whether it was answered on the phone instead.
            return String(localized: "Non risposta su questo Mac")
        }
        let seconds = Int(duration)
        return String(localized: "Risposta su questo Mac · \(String(format: "%d:%02d", seconds / 60, seconds % 60))")
    }
}

/// The call on this Mac: answer or decline while it rings, then mute and hang up.
/// The caller is shown as given, never as Markdown.
private struct CallCard: View {
    @Environment(AppModel.self) private var model
    let call: IncomingCall
    /// Changes whenever the call does, so the card redraws.
    let revision: Int

    private var title: String {
        let caller = model.callsController.identify(call.caller).label
        return caller.isEmpty ? String(localized: "Numero sconosciuto") : caller
    }

    var body: some View {
        let calls = model.callsController
        SettingsSection(title: call.isRinging ? "Chiamata in arrivo" : "Chiamata") {
            SettingsGroup {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    SettingsRow(title: Text(verbatim: title), detail: Text(verbatim: status(at: context.date))) {
                        IconTile(systemName: call.isRinging ? "phone.arrow.down.left" : "phone.fill")
                    } accessory: {
                        controls(calls)
                    }
                }
                if let error = calls.callError {
                    Text(error).font(.rowDetail).foregroundStyle(Theme.destructive)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 10)
                }
            }
        }
        .id(revision)
    }

    @ViewBuilder private func controls(_ calls: CallsController) -> some View {
        switch call.state {
        case .ringing:
            HStack(spacing: 10) {
                Button("Rifiuta") { calls.decline() }.buttonStyle(OutlineButtonStyle(destructive: true))
                Button("Rispondi") { calls.answer() }.buttonStyle(PrimaryButtonStyle())
            }
        case .connecting, .active:
            HStack(spacing: 10) {
                Button(calls.muted ? "Riattiva microfono" : "Muto") { calls.toggleMute() }.buttonStyle(OutlineButtonStyle())
                Button("Riaggancia") { calls.hangUp() }.buttonStyle(OutlineButtonStyle(destructive: true))
            }
        case .ending:
            ProgressView().controlSize(.small)
        case .ended:
            EmptyView()
        }
    }

    private func status(at now: Date) -> String {
        switch call.state {
        case .ringing:
            return String(localized: "Squilla anche sul telefono")
        case .connecting:
            return String(localized: "Collegamento…")
        case .active:
            let seconds = max(0, Int(now.timeIntervalSince(call.connectedAt ?? now)))
            let time = String(format: "%d:%02d", seconds / 60, seconds % 60)
            return call.onHold ? String(localized: "In attesa · \(time)") : (calls(muted: true) ? String(localized: "Microfono disattivato · \(time)") : time)
        case .ending:
            return String(localized: "Chiusura…")
        case .ended:
            return ""
        }
    }

    private func calls(muted: Bool) -> Bool { model.callsController.muted == muted }
}

/// One call on the line: direction, state, and how long this Mac has seen it.
private struct LineCallRow: View {
    let call: LineCall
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

    private var elapsed: String {
        let seconds = max(0, Int(now.timeIntervalSince(call.since)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    var body: some View {
        SettingsRow(title: title, detail: detail) {
            IconTile(systemName: symbol)
        } accessory: {
            Text(elapsed).font(.rowDetail).monospacedDigit().foregroundStyle(Theme.mutedForeground)
        }
    }
}

struct NoDeviceView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.account == .loading {
            ContentUnavailableView {
                Label { Text("Carico l'account…") } icon: { ProgressView() }
            } description: {
                Text("Se macOS chiede la password del Portachiavi, consenti l'accesso a Galaxy Connect.")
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
        case .rosetta: "Intel (x86_64) con Rosetta. Senza Rosetta è più veloce: nel Finder apri le Informazioni dell'app e togli «Apri con Rosetta»."
        }
    }

    var body: some View {
        SettingsSection(title: "Galaxy Connect") {
            SettingsGroup {
                SettingsRow(title: Text("Versione"), detail: Text(verbatim: versionDetail)) { EmptyView() }
                SettingsRow("Architettura", detail: architectureDetail) { EmptyView() }
                UpdateRow(updater: updater)
                if updater.isReleaseBuild {
                    SettingsToggleRow("Controlla automaticamente",
                                      detail: "Cerca una nuova versione all'avvio e ogni sei ore e ti avvisa. La scarica solo quando premi Installa.",
                                      isOn: $updater.autoCheck)
                }
                SettingsToggleRow("Ricevi versioni beta",
                                  detail: "Una nuova versione a ogni modifica, prima della release stabile. Può avere qualche problema in più.",
                                  isOn: $updater.receiveBetas)
                SettingsRow("Codice sorgente", detail: "Licenza MIT") {
                    Link("GitHub", destination: URL(string: "https://github.com/MineraleYT/galaxy-connect")!)
                        .font(.system(size: 12.5))
                }
            }
            Text("Galaxy Connect non è affiliato a Samsung. Galaxy è un marchio di Samsung Electronics.")
                .font(.rowDetail)
                .foregroundStyle(Theme.mutedForeground)
                .padding(.horizontal, 12)
        }

    }
}

/// What the updates are doing, and the button for the next step.
private struct UpdateRow: View {
    let updater: Updater

    var body: some View {
        SettingsRow(title: Text("Aggiornamenti"), detail: Text(verbatim: detail)) {
            HStack(spacing: 8) {
                switch updater.status {
                case .idle, .upToDate, .failed:
                    Button("Controlla aggiornamenti") { updater.check() }
                        .buttonStyle(OutlineButtonStyle())
                case .checking:
                    ProgressView().controlSize(.small)
                case .available(let offer):
                    Link("Novità", destination: offer.page)
                        .font(.system(size: 12.5))
                    if offer.download != nil && updater.canInstall {
                        Button("Installa") { updater.install() }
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
                    Button("Riavvia ora") { updater.restart() }
                        .buttonStyle(PrimaryButtonStyle())
                }
            }
        }
    }

    private var detail: String {
        switch updater.status {
        case .idle:
            return updater.lastCheck == nil ? String(localized: "Cerca una nuova versione su GitHub.") : String(localized: "Nessun controllo recente.")
        case .checking:
            return String(localized: "Controllo in corso…")
        case .upToDate:
            return String(localized: "Hai già l'ultima versione.")
        case .available(let offer):
            if offer.download != nil && updater.canInstall {
                return String(localized: "È disponibile Galaxy Connect \(offer.version.description).")
            }
            if !updater.isReleaseBuild {
                return String(localized: "È disponibile Galaxy Connect \(offer.version.description). Questa copia è compilata dal codice sorgente: aggiornala da lì o scarica la release.")
            }
            if !updater.canInstall {
                return String(localized: "È disponibile Galaxy Connect \(offer.version.description). Galaxy Connect non può scrivere nella cartella dell'app: scaricalo da GitHub.")
            }
            return String(localized: "È disponibile Galaxy Connect \(offer.version.description). Scaricalo da GitHub.")
        case .downloading(let offer, let progress):
            return String(localized: "Scarico Galaxy Connect \(offer.version.description)… \(Int(progress * 100))%")
        case .installing(let offer):
            return String(localized: "Controllo e preparo Galaxy Connect \(offer.version.description)…")
        case .ready(let offer):
            return String(localized: "Galaxy Connect \(offer.version.description) è pronto: prende il posto di questa versione quando riavvii o chiudi l'app.")
        case .failed(let message):
            return String(localized: "Aggiornamento non riuscito: \(message)")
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
                                    : "Mostra qui sotto i messaggi di diagnostica di Galaxy Connect. Password, token e contenuti degli appunti non compaiono mai.",
                                  isOn: Binding(get: { debug.isEnabled }, set: { debug.enabledInSettings = $0 }),
                                  disabled: debug.fromEnvironment)
                if debug.isEnabled {
                    SettingsToggleRow("Log dettagliato",
                                      detail: DebugLog.verboseByEnvironment
                                        ? "Attivato per questa esecuzione da GALAXY_CONNECT_DEBUG=2."
                                        : "Registra anche ogni pacchetto scambiato con telefoni e tablet e lo stato delle Buds. Molte più righe: utile per i problemi di collegamento.",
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
            Text("\(shown.count) righe")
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
