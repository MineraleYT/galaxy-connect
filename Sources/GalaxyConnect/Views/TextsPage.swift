import SwiftUI
import AppKit
import GalaxyCore

/// Texts (SMS) through the phone: the switch, the conversations, and one conversation open with a field
/// to answer. Numbers and texts come from outside the app: always `Text(verbatim:)`, never Markdown.
struct TextsPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.notifyTexts) private var notify = true

    var body: some View {
        let texts = model.textsController
        VStack(alignment: .leading, spacing: 20) {
            SettingsSection(title: "Messaggi") {
                SettingsGroup {
                    SettingsRow("Messaggi su questo Mac",
                                detail: "Leggi e invia gli SMS del telefono da qui: il telefono li manda e li riceve per il Mac. Mentre l'app è aperta il Mac controlla i nuovi messaggi ogni pochi secondi. I messaggi restano solo in memoria.") {
                        HStack(spacing: 10) {
                            if texts.phase == .stopping || (texts.isRunning && !texts.isOn) {
                                ProgressView().controlSize(.small)
                            }
                            Toggle("Messaggi su questo Mac", isOn: Binding(
                                get: { texts.isOn || texts.isRunning },
                                set: { $0 ? texts.turnOn() : texts.cancel() }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .tint(Theme.primary)
                            .disabled(texts.phase == .stopping || (!model.isSignedIn && !texts.isOn && !texts.isRunning))
                        }
                    }
                    if texts.isRunning {
                        TextsStatusRow(isOn: texts.isOn, lastSync: texts.lastSync, error: texts.syncError)
                    }
                    SettingsToggleRow("Notifica i nuovi messaggi", detail: "Una notifica per ogni SMS che arriva mentre i messaggi sono attivi.",
                                      isOn: $notify)
                        .onChange(of: notify) { _, enabled in if enabled { Notifier.requestPermission() } }
                }
                if model.account == .signedOut {
                    Text("Accedi con Samsung in Generale per usare i messaggi.")
                        .font(.rowDetail).foregroundStyle(Theme.mutedForeground).padding(.horizontal, 12)
                } else if !texts.isOn {
                    Text("Sul telefono devono essere attivi i messaggi in Impostazioni > Dispositivi connessi > Chiamate e messaggi su altri dispositivi.")
                        .font(.rowDetail).foregroundStyle(Theme.mutedForeground).padding(.horizontal, 12)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if texts.isOn {
                if let party = texts.openParty {
                    ConversationView(party: party)
                } else {
                    ConversationList()
                }
            }

            if case .failed(let message) = texts.phase {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.rowDetail)
                    .foregroundStyle(Theme.destructive)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
            }
        }
    }
}

/// Whether the Mac is still connecting, reading the store, or can't reach it for now.
private struct TextsStatusRow: View {
    let isOn: Bool
    let lastSync: Date?
    let error: String?

    var body: some View {
        if !isOn {
            SettingsRow(title: "Collegamento a Samsung…", detail: "Può volerci qualche secondo.") {
                IconTile(systemName: "message")
            } accessory: { ProgressView().controlSize(.small) }
        } else if error != nil {
            SettingsRow(title: "Non riesco a leggere i messaggi, riprovo…",
                        detail: "Finché non torna la connessione i nuovi messaggi non arrivano qui. Il Mac riprova da solo.") {
                IconTile(systemName: "exclamationmark.bubble")
            } accessory: { ProgressView().controlSize(.small) }
        } else {
            SettingsRow(title: "Messaggi attivi",
                        detail: LocalizedStringKey("Ultimo controllo: \((lastSync ?? .now).formatted(date: .omitted, time: .shortened))")) {
                IconTile(systemName: "checkmark")
            } accessory: { EmptyView() }
        }
    }
}

/// Every conversation, newest first, and a field to write to a new number or to find a contact by name.
private struct ConversationList: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""

    var body: some View {
        let texts = model.textsController
        let matches = matches
        SettingsSection(title: "Conversazioni") {
            SettingsGroup {
                HStack(spacing: 10) {
                    TextField("Nome o numero di telefono", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { open(matches) }
                    Button("Scrivi") { open(matches) }
                        .buttonStyle(OutlineButtonStyle())
                        .disabled(target(matches) == nil)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                if isName {
                    if matches.isEmpty {
                        Text(model.callsController.hasContacts
                             ? "Nessun contatto con questo nome."
                             : "Per cercare per nome, attiva i nomi della rubrica nella pagina Chiamate.")
                            .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 14)
                    }
                    ForEach(matches) { match in
                        if match != matches.first { Rectangle().fill(Theme.borderSoft).frame(height: 1) }
                        ContactRow(match: match) { open(match.number) }
                    }
                } else if texts.inbox.conversations.isEmpty {
                    Text("Nessun messaggio nelle ultime due settimane.")
                        .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 14)
                } else {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        VStack(spacing: 0) {
                            ForEach(Array(texts.inbox.conversations.enumerated()), id: \.element.id) { index, conversation in
                                if index > 0 { Rectangle().fill(Theme.borderSoft).frame(height: 1) }
                                ConversationRow(conversation: conversation, title: texts.title(for: conversation.party), now: context.date) { texts.open(conversation.party) }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A name is being typed: its contacts take the place of the conversations.
    private var isName: Bool { PhoneNumber.normalized(query) == nil && query.contains(where: \.isLetter) }

    private var matches: [ContactDirectory.Match] {
        guard isName else { return [] }
        return model.callsController.search(query).filter { PhoneNumber.normalized($0.number) != nil }
    }

    /// The number typed, or the only one found: among several the user picks.
    private func target(_ matches: [ContactDirectory.Match]) -> String? {
        PhoneNumber.normalized(query) ?? (matches.count == 1 ? matches[0].number : nil)
    }

    private func open(_ matches: [ContactDirectory.Match]) {
        if let number = target(matches) { open(number) }
    }

    private func open(_ number: String) {
        guard let normalized = PhoneNumber.normalized(number) else { return }
        model.textsController.open(normalized)
        query = ""
    }
}

/// A contact found by name: one row for each of its numbers.
private struct ContactRow: View {
    let match: ContactDirectory.Match
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                IconTile(systemName: "person")
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: match.name)
                        .font(.rowTitle)
                        .foregroundStyle(Theme.foreground)
                        .lineLimit(1)
                    Text(verbatim: match.number)
                        .font(.rowDetail)
                        .foregroundStyle(Theme.mutedForeground)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .background(hovering ? Theme.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

/// One conversation in the list: the name or number, the last text and when.
private struct ConversationRow: View {
    let conversation: TextInbox.Conversation
    let title: String
    let now: Date
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                IconTile(systemName: "person")
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(conversation.unread > 0 ? .rowTitle.weight(.semibold) : .rowTitle)
                        .foregroundStyle(Theme.foreground)
                        .lineLimit(1)
                    Text(verbatim: preview)
                        .font(.rowDetail)
                        .foregroundStyle(Theme.mutedForeground)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let date = conversation.last?.date {
                    Text(verbatim: TextsFormat.when(date, now: now))
                        .font(.rowDetail)
                        .foregroundStyle(Theme.mutedForeground)
                        .monospacedDigit()
                }
                if conversation.unread > 0 {
                    Circle().fill(Theme.primary).frame(width: 8, height: 8)
                        .accessibilityLabel(Text("Non letto"))
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.faint)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 52)
            .background(hovering ? Theme.hover : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }

    private var preview: String {
        guard let last = conversation.last else { return "" }
        let body = last.body.isEmpty && last.isMultimedia ? "MMS" : last.body.replacingOccurrences(of: "\n", with: " ")
        return last.incoming ? body : String(localized: "Tu: \(body)")
    }
}

/// One conversation: its texts, oldest first, and a field to answer.
private struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let party: String
    @State private var draft = ""
    @State private var showsAll = false
    @FocusState private var focused: Bool

    /// Only the latest texts at first: a long conversation would make the page very tall.
    private static let shown = 40

    var body: some View {
        let texts = model.textsController
        let all = texts.inbox.conversations.first { $0.party == party }?.texts ?? []
        let visible = showsAll ? all : Array(all.suffix(Self.shown))
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Button {
                    texts.closeConversation()
                } label: {
                    Label("Conversazioni", systemImage: "chevron.left")
                }
                .buttonStyle(OutlineButtonStyle())
                let title = texts.title(for: party)
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: title)
                        .font(.sectionTitle)
                        .foregroundStyle(Theme.foreground)
                    if title != party {
                        Text(verbatim: party)
                            .font(.rowDetail)
                            .foregroundStyle(Theme.mutedForeground)
                    }
                }
                .textSelection(.enabled)
                Spacer(minLength: 12)
                CopyButton(help: "Copia il numero") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(party, forType: .string)
                }
                .labelStyle(.iconOnly)
                .buttonStyle(OutlineButtonStyle(iconOnly: true))
            }
            .padding(.horizontal, 12)

            if all.count > visible.count {
                Button("Mostra i messaggi precedenti") { showsAll = true }
                    .buttonStyle(OutlineButtonStyle())
                    .frame(maxWidth: .infinity)
            }
            if all.isEmpty {
                Text("Ancora nessun messaggio con questo numero.")
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                    .padding(.horizontal, 12)
            }
            VStack(spacing: 6) {
                ForEach(visible) { text in
                    TextBubble(text: text)
                }
            }
            .padding(.horizontal, 12)

            if PhoneNumber.normalized(party) == nil {
                Text("Questo mittente usa un nome al posto del numero: non si può rispondere.")
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                    .padding(.horizontal, 12)
            } else {
                composer
            }
        }
        .onAppear { focused = true; texts.conversationShown(true) }
        .onDisappear { texts.conversationShown(false) }
        // The field keeps its text when the same conversation moves under the number with its country code.
        .onChange(of: party) { old, new in
            showsAll = false
            if texts.inbox.conversation(for: old) != new { draft = "" }
        }
    }

    @ViewBuilder private var composer: some View {
        let texts = model.textsController
        Group {
            HStack(alignment: .bottom, spacing: 10) {
                TextField("Messaggio", text: $draft, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...6)
                    .focused($focused)
                    .disabled(texts.sending)
                    .onSubmit(send)
                Button(action: send) {
                    if texts.sending { ProgressView().controlSize(.small) } else { Text("Invia") }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(texts.sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 12)
            if let error = texts.sendError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.rowDetail)
                    .foregroundStyle(Theme.destructive)
                    .textSelection(.enabled)
                    .padding(.horizontal, 12)
            }
        }
    }

    private func send() {
        let body = draft
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !model.textsController.sending else { return }
        // The text stays in the field unless Samsung took it, to try again without writing it twice.
        Task {
            if await model.textsController.send(body, to: party) { draft = "" }
            focused = true
        }
    }
}

/// A text: incoming on the left, sent on the right with whether the phone delivered it yet.
private struct TextBubble: View {
    let text: StoredText
    /// A text usually goes out within seconds. After this long without news, say so.
    private static let patience: TimeInterval = 5 * 60

    var body: some View {
        VStack(alignment: text.incoming ? .leading : .trailing, spacing: 3) {
            Group {
                if text.isMultimedia {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("MMS: aprilo sul telefono", systemImage: "photo")
                        if !text.body.isEmpty { Text(verbatim: text.body) }
                    }
                } else {
                    Text(verbatim: text.body)
                }
            }
                .font(.system(size: 13))
                .foregroundStyle(text.incoming ? Theme.foreground : .white)
                .textSelection(.enabled)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(text.incoming ? Theme.hover : Theme.primary,
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .frame(maxWidth: 420, alignment: text.incoming ? .leading : .trailing)
            Text(verbatim: status)
                .font(.system(size: 11))
                .foregroundStyle(Theme.faint)
                .monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: text.incoming ? .leading : .trailing)
    }

    private var status: String {
        let time = TextsFormat.when(text.date, now: .now)
        guard !text.incoming else { return time }
        if text.isPending, Date.now.timeIntervalSince(text.date) > Self.patience {
            return String(localized: "\(time) · Nessuna conferma dal telefono")
        }
        if text.isPending { return String(localized: "\(time) · Invio dal telefono…") }
        if text.isDelivered { return String(localized: "\(time) · Consegnato") }
        return time
    }
}

enum TextsFormat {
    /// The time today, otherwise the day and the time.
    static func when(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
