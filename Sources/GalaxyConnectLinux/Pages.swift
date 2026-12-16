import Foundation
import CGtk
import GalaxyCore

// The Mac's SettingsSection / SettingsGroup / SettingsRow (DesignSystem/Settings.swift).

func section(_ title: String?, accessory: Widget? = nil, _ children: [Widget?]) -> Widget {
    let header = title.map { hbox(spacing: 12, [label($0, "sectiontitle").expand(h: true), accessory]) }
    return vbox(spacing: 10, [header] + children)
}

func group(_ rows: [Widget?]) -> Widget {
    vbox(rows.compactMap { $0 }).css("settingsgroup")
}

func row(_ title: String, detail: String? = nil, leading: Widget? = nil, dense: Bool = false, _ accessory: Widget? = nil) -> Widget {
    let text = vbox(spacing: 1, [label(title, "rowtitle", wrap: true), detail.map { label($0, "rowdetail", wrap: true) }])
    return hbox(spacing: 14, [leading, text.expand(h: true).align(v: GTK_ALIGN_CENTER), accessory?.align(v: GTK_ALIGN_CENTER)])
        .css("row", dense ? "dense" : "")
}

func toggleRow(_ title: String, detail: String? = nil, isOn: Bool, disabled: Bool = false, action: @escaping (Bool) -> Void) -> Widget {
    row(title, detail: detail, toggle(isOn, action: action).sensitive(!disabled))
}

func iconTile(_ name: String) -> Widget {
    icon(name, size: 13).css("icontile").align(h: GTK_ALIGN_CENTER, v: GTK_ALIGN_CENTER)
}

/// What plays on the phone, with volume buttons: the Mac's NowPlayingView, without play, pause and
/// track buttons (they need Multi Control). In the tray panel and the device panel.
func nowPlaying(_ store: Store, _ peer: AccountProfile.Peer) -> Widget {
    // One player at a time: another phone's is not this one's.
    let media = store.mediaPeer?.address == peer.address ? store.media : nil
    let value = media?.nowPlaying ?? NowPlaying()
    var subtitle = peer.name
    if !value.isEmpty {
        // YouTube puts the channel in both fields.
        let text = [value.artist, value.album == value.artist ? "" : value.album].filter { !$0.isEmpty }.joined(separator: " · ")
        if !text.isEmpty { subtitle = text }
    } else if media?.state == .connecting {
        subtitle = "Collegamento a \(peer.name)…"
    } else if case .failed(let reason) = media?.state {
        subtitle = reason
    }
    let text = vbox(spacing: 2, [label(value.isEmpty ? "Niente in riproduzione" : value.title, "rowtitle", lines: 1),
                                 label(subtitle, "rowdetail", wrap: value.isEmpty, lines: value.isEmpty ? 0 : 1)])
    let volume = hbox(spacing: 4, [
        button(icon("audio-volume-low-symbolic", size: 14), "iconbutton") { media?.press(.volumeDown) }.tooltip("Abbassa volume"),
        button(icon("audio-volume-high-symbolic", size: 14), "iconbutton") { media?.press(.volumeUp) }.tooltip("Alza volume"),
    ]).sensitive(media?.state == .ready)
    return hbox(spacing: 10, [iconTile("audio-x-generic-symbolic"), text.expand(h: true).align(v: GTK_ALIGN_CENTER),
                              volume.align(v: GTK_ALIGN_CENTER)])
}

/// The pages' content, built from the store each time it changes.
struct Pages {
    let store: Store

    func sections(_ page: Page) -> [Widget] {
        switch page {
        case .general: general()
        case .devices: noDevices()
        case .clipboard: clipboard()
        case .calls: calls()
        case .buds: buds()
        case .about: about()
        }
    }

    // MARK: Chiamate e Buds: the Mac's pages, switched off until they run on Linux.

    private func calls() -> [Widget] {
        [section("Chiamate", [
            group([
                toggleRow("Ricevi le chiamate su questo computer",
                          detail: "Resta collegato a Samsung: le chiamate in arrivo sul telefono squillano anche qui e puoi rispondere dal computer. Il computer non chiama mai da solo.",
                          isOn: false, disabled: true) { _ in },
                row("Avviso di chiamata in arrivo",
                    detail: "Come il computer ti mostra chi chiama. Il pop-up ha l'aspetto di una notifica, con Accetta e Rifiuta sempre visibili.",
                    dropdown(["Pop-up", "Notifica di sistema", "Apri la finestra"], selected: 0) { _ in }.sensitive(false)),
            ]),
            label("Le chiamate non sono ancora disponibili su Linux.", "note", wrap: true),
        ])]
    }

    private func buds() -> [Widget] {
        [section("Galaxy Buds", [
            group([
                toggleRow("Cambio automatico",
                          detail: "Quando il computer inizia a riprodurre audio, le Buds passano al computer. Il telefono le riprende quando riparte lì.",
                          isOn: false, disabled: true) { _ in },
            ]),
            label("Le Galaxy Buds non sono ancora disponibili su Linux.", "note", wrap: true),
        ])]
    }

    // MARK: Generale

    private func general() -> [Widget] {
        var out: [Widget] = []
        let accountRow: Widget = switch store.account {
        case .signedOut:
            row("Accedi con Samsung",
                detail: "Serve per riconoscere i tuoi dispositivi Galaxy. La password la inserisci solo sulla pagina di Samsung.",
                button("Accedi…", "primary") { store.signIn() })
        case .signingIn(let step):
            row("Accesso in corso", detail: step,
                hbox(spacing: 10, [spinner(), button("Annulla", "outline") { store.cancelSignIn() }]))
        case .signedIn(let login):
            row("Account Samsung collegato", detail: "Accesso come \(login)",
                button("Esci…", "outline") { confirm("Uscire dall'account Samsung?",
                                                     "Galaxy Connect rimuove chiavi e token da questo computer. Gli altri dispositivi non cambiano.",
                                                     "Esci") { store.signOut() } })
        case .unreadable(let error):
            row("Non riesco a leggere l'account", detail: error,
                button("Esci…", "outline") { store.signOut() })
        }
        out.append(section("Account Samsung", [group([accountRow]), store.accountError.map { label($0, "error", wrap: true) }]))

        out.append(section("Questo computer", [group([
            row("Nome del dispositivo",
                detail: "Come appare sui tuoi telefoni e tablet. Se lo lasci vuoto si usa il nome del computer. Nell'elenco dispositivi dell'account Samsung si aggiorna al prossimo accesso.",
                entry(store.settings.deviceName, placeholder: ProcessInfo.processInfo.hostName) { name in
                    store.update { $0.deviceName = name.trimmingCharacters(in: .whitespacesAndNewlines) }
                }),
        ])]))

        if !store.devices.isEmpty {
            let ids = store.devices.map { $0.address.description }
            out.append(section("Dispositivi", [group([
                row("Dispositivo predefinito",
                    detail: "Quello che usano Multi Control, File e le altre funzioni quando non scegli un dispositivo. Se non è collegato si usa il primo collegato, prima i telefoni.",
                    dropdown(["Automatico"] + store.devices.map(\.name),
                             selected: store.settings.defaultDeviceID.flatMap { ids.firstIndex(of: $0) }.map { $0 + 1 } ?? 0) { index in
                        store.update { $0.defaultDeviceID = index == 0 ? nil : ids[index - 1] }
                    }),
            ])]))
        }

        out.append(section("Avvio", [group([
            toggleRow("Apri all'accesso", detail: "Galaxy Connect parte quando accedi al computer.", isOn: Autostart.enabled) { on in
                Autostart.set(on)
            },
            toggleRow("Mostra la finestra all'avvio", detail: "Se è spento, Galaxy Connect parte solo nell'area di notifica.",
                      isOn: store.settings.openWindowAtLaunch) { on in store.update { $0.openWindowAtLaunch = on } },
        ])]))

        out.append(section("Aspetto", [group([
            row("Tema", detail: "Colori di Galaxy Connect. Sistema segue l'aspetto del desktop.",
                segmented(["Sistema", "Chiaro", "Scuro"], selected: store.settings.appearance) { index in
                    store.update { $0.appearance = index }
                }),
            row("Lingua", detail: "Su Linux Galaxy Connect è per ora solo in italiano.",
                dropdown(["Italiano"], selected: 0) { _ in }.sensitive(false)),
        ])]))

        out.append(section("Notifiche", [group([
            toggleRow("Dispositivo collegato o scollegato",
                      detail: "Avvisa quando un telefono o un tablet si collega a questo computer o si allontana.",
                      isOn: store.settings.notifyConnections) { on in store.update { $0.notifyConnections = on } },
            toggleRow("Immagine ricevuta",
                      detail: "Avvisa quando un'immagine copiata su un dispositivo arriva negli appunti del computer.",
                      isOn: store.settings.notifyImages) { on in store.update { $0.notifyImages = on } },
            toggleRow("Batteria bassa",
                      detail: "Avvisa quando la batteria di un telefono o di un tablet collegato scende al \(Store.batteryLow)%. Il telefono la invia solo con l'hotspot automatico attivo.",
                      isOn: store.settings.notifyBattery) { on in store.update { $0.notifyBattery = on } },
            toggleRow("Chiamata non risposta",
                      detail: "Non ancora disponibile su Linux: servono le chiamate.",
                      isOn: false, disabled: true) { _ in },
        ])]))

        out.append(section("Avanzate", [group([
            row("Presentazione", detail: "Rivedi il benvenuto e la prova di come si collega un dispositivo.",
                button("Mostra", "outline") { store.showOnboarding() }),
            row("Ripristina le impostazioni",
                detail: "Riporta interruttori e preferenze ai valori iniziali. Account e dispositivi restano.",
                button("Ripristina…", "outline", "destructive") {
                    confirm("Ripristinare le impostazioni?", "Appunti, notifiche, tema e cronologia tornano ai valori iniziali.",
                            "Ripristina") { store.resetSettings() }
                }),
        ])]))
        return out
    }

    // MARK: Appunti

    private func clipboard() -> [Widget] {
        let settings = store.settings
        let histories = [0, 3, 5, 10]
        var out = [section("Condivisione", [group([
            toggleRow("Appunti condivisi", detail: "Copia sul telefono, incolla sul computer. E viceversa.", isOn: settings.clipboard) { on in
                store.update { $0.clipboard = on }
            },
            toggleRow("Includi immagini", detail: "Le immagini passano via Wi‑Fi e usano più batteria sul telefono.",
                      isOn: settings.clipboardImages, disabled: !settings.clipboard) { on in store.update { $0.clipboardImages = on } },
            row("Cronologia", detail: "Elementi mostrati qui sotto e nel pannello dell'area di notifica.",
                dropdown(["Nessuno", "3 elementi", "5 elementi", "10 elementi"],
                         selected: histories.firstIndex(of: settings.clipboardHistory) ?? 2) { index in
                    store.update { $0.clipboardHistory = histories[index] }
                }.size(width: 130)),
        ])])]
        guard settings.clipboardHistory > 0 else { return out }
        let clips = Array(store.clips.prefix(settings.clipboardHistory))
        if clips.isEmpty {
            out.append(section("Cronologia", [label("Ancora niente: quello che copi sul computer o sui tuoi dispositivi compare qui.", "note", wrap: true)]))
        } else {
            out.append(section("Cronologia", accessory: button("Svuota", "outline") { store.clearClips() },
                               [group(clips.map(clipRow))]))
        }
        return out
    }

    private func clipRow(_ clip: ClipItem) -> Widget {
        let preview: Widget
        if case .image(let data, _) = clip.content, let thumbnail = Self.thumbnail(data) {
            preview = thumbnail
        } else {
            preview = iconTile(clip.content.isImage ? "image-x-generic-symbolic" : "format-justify-left-symbolic").size(width: 36)
        }
        let title = label(clip.title, "rowtitle", wrap: true, lines: 2)
        gtk_label_set_selectable(cast(title), 1)
        let text = vbox(spacing: 1, [title, label("\(clip.source ?? "Questo computer") · \(Self.when(clip.receivedAt))", "rowdetail")])
        let copy = button(icon("edit-copy-symbolic", size: 14), "iconbutton") { store.copyAgain(clip) }
            .tooltip("Copia di nuovo negli appunti del computer")
        let remove = button(icon("user-trash-symbolic", size: 14), "iconbutton") { store.removeClip(clip) }
            .tooltip("Togli dalla cronologia")
        return hbox(spacing: 14, [preview, text.expand(h: true).align(v: GTK_ALIGN_CENTER), hbox(spacing: 6, [copy, remove]).align(v: GTK_ALIGN_CENTER)])
            .css("row", "dense")
    }

    static func thumbnail(_ data: Data, size: Int32 = 36) -> Widget? {
        let bytes = data.withUnsafeBytes { g_bytes_new($0.baseAddress, gsize($0.count)) }
        defer { g_bytes_unref(bytes) }
        guard let texture = gdk_texture_new_from_bytes(bytes, nil) else { return nil }
        let picture = gtk_picture_new_for_paintable(texture)!
        g_object_unref(raw(texture))
        gtk_picture_set_content_fit(cast(picture), GTK_CONTENT_FIT_COVER)
        gtk_widget_set_overflow(picture, GTK_OVERFLOW_HIDDEN)
        return picture.size(width: size, height: size).css("thumb").align(v: GTK_ALIGN_CENTER)
    }

    static func when(_ date: Date) -> String {
        let seconds = Date().timeIntervalSince(date)
        if seconds < 60 { return "adesso" }
        if seconds < 3600 { return "\(Int(seconds / 60)) min fa" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) h fa" }
        return "\(Int(seconds / 86400)) g fa"
    }

    // MARK: Informazioni

    private func about() -> [Widget] {
        [section("Galaxy Connect", [
            group([
                row("Versione", detail: "\(Version.current) · compilata dal codice sorgente"),
                row("Architettura", detail: Version.architecture),
                row("Aggiornamenti", detail: "Gli aggiornamenti automatici non sono ancora disponibili su Linux."),
                row("Codice sorgente", detail: "Licenza MIT",
                    button("GitHub", "link") { openURL("https://github.com/MineraleYT/galaxy-connect") }),
            ]),
            label("Galaxy Connect non è affiliato a Samsung. Galaxy è un marchio di Samsung Electronics.", "note", wrap: true),
        ])]
    }

    // MARK: Dispositivi

    /// Signed out, or an account without phones or tablets (the Mac's NoDeviceView).
    private func noDevices() -> [Widget] {
        let text: String
        switch store.account {
        case .signedIn: text = "Il tuo account Samsung non ha telefoni o tablet. Aggiungine uno sul dispositivo, poi riapri Galaxy Connect."
        default: text = "Accedi con l'account Samsung in Generale: i tuoi telefoni e tablet compariranno qui."
        }
        return unavailable("phone-symbolic", "Nessun dispositivo", text)
    }

    private func unavailable(_ symbol: String, _ title: String, _ text: String) -> [Widget] {
        [vbox(spacing: 10, [icon(symbol, size: 40), label(title, "title").align(h: GTK_ALIGN_CENTER),
                            label(text, "rowdetail", wrap: true).align(h: GTK_ALIGN_CENTER)])
            .css("unavailable").align(h: GTK_ALIGN_CENTER)]
    }
}

extension Clipboard.Copy {
    var isImage: Bool { if case .image = self { true } else { false } }
}

enum Version {
    static let current = "0.1.0"
    static var architecture: String {
        #if arch(arm64)
        "ARM (arm64)"
        #else
        "Intel/AMD (x86_64)"
        #endif
    }
}

func openURL(_ url: String) {
    let launcher = gtk_uri_launcher_new(url)!
    gtk_uri_launcher_launch(launcher, nil, nil, nil, nil)
    g_object_unref(raw(launcher))
}

/// A confirmation dialog with a destructive button (the Mac's confirmationDialog).
func confirm(_ title: String, _ message: String, _ action: String, _ perform: @escaping () -> Void) {
    let dialog = gc_alert_new(title)!
    gtk_alert_dialog_set_detail(dialog, message)
    var buttons: [UnsafeMutablePointer<CChar>?] = [strdup("Annulla"), strdup(action), nil]
    defer { buttons.forEach { free($0) } }
    buttons.withUnsafeMutableBufferPointer { buffer in
        buffer.baseAddress!.withMemoryRebound(to: UnsafePointer<CChar>?.self, capacity: buffer.count) { gtk_alert_dialog_set_buttons(dialog, $0) }
    }
    gtk_alert_dialog_set_cancel_button(dialog, 0)
    gtk_alert_dialog_set_default_button(dialog, 1)
    final class Done { let run: (Int32) -> Void; init(_ run: @escaping (Int32) -> Void) { self.run = run } }
    let done = Unmanaged.passRetained(Done { if $0 == 1 { perform() } }).toOpaque()
    let parent = gtk_application_get_active_window(cast(g_application_get_default()))
    gtk_alert_dialog_choose(dialog, parent, nil, { source, result, context in
        let done = Unmanaged<Done>.fromOpaque(context!).takeRetainedValue()
        let choice = gtk_alert_dialog_choose_finish(OpaquePointer(source), result, nil)
        done.run(choice)
    }, done)
    g_object_unref(raw(dialog))
}

/// "Apri all'accesso": an XDG autostart entry starting this executable (the AppImage when run from one).
enum Autostart {
    private static let folder = (ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"] ?? NSHomeDirectory() + "/.config") + "/autostart/"
    private static let file = URL(fileURLWithPath: folder + "\(appID).desktop")
    /// The entry's name before it followed the app ID.
    private static let legacy = URL(fileURLWithPath: folder + "galaxy-connect.desktop")

    static var enabled: Bool { [file, legacy].contains { FileManager.default.fileExists(atPath: $0.path) } }

    static func set(_ on: Bool) {
        try? FileManager.default.removeItem(at: legacy)
        if !on { try? FileManager.default.removeItem(at: file); return }
        let entry = """
        [Desktop Entry]
        Type=Application
        Name=Galaxy Connect
        Exec="\(executable)"
        Icon=\(appID)
        X-GNOME-Autostart-enabled=true

        """
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? entry.write(to: file, atomically: true, encoding: .utf8)
    }
}
