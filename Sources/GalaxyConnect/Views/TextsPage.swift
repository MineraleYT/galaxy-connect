import SwiftUI
import AppKit
import GalaxyCore

/// Texts (SMS) through the phone: the conversations and the open one. Numbers and texts come from outside the app:
/// always `Text(verbatim:)`, never Markdown.
struct TextsPage: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.notifyTexts) private var notify = true

    private static let detail: LocalizedStringKey = "Leggi e invia gli SMS del telefono."

    var body: some View {
        let texts = model.textsController
        let isOn = Binding(get: { texts.isWanted }, set: { $0 ? texts.turnOn() : texts.cancel() })
        let disabled = texts.phase == .stopping || (!model.isSignedIn && !texts.isOn && !texts.isRunning)
        ContentPage(title: "Messaggi", settingsLabel: "Impostazioni dei messaggi", status: status(texts)) {
            SettingsToggleRow("Messaggi su questo Mac", detail: Self.detail, isOn: isOn, disabled: disabled)
            SettingsToggleRow("Notifica i nuovi messaggi",
                              isOn: $notify)
                .onChange(of: notify) { _, enabled in if enabled { Notifier.requestPermission() } }
        } content: {
            if texts.isOn {
                TextsChat()
            } else {
                ContentOff(icon: "message", title: "Messaggi su questo Mac", detail: Self.detail, isOn: isOn, disabled: disabled,
                           progress: texts.phase == .stopping ? "Spengo i messaggi…" : texts.isRunning ? "Collegamento a Samsung…" : nil,
                           error: failure(texts),
                           hint: model.account == .signedOut
                               ? "Accedi con Samsung in Generale per usare i messaggi."
                               : "Sul telefono devono essere attivi i messaggi in Impostazioni > Dispositivi connessi > Chiamate e messaggi su altri dispositivi.")
            }
        }
    }

    private func status(_ texts: TextsController) -> PageStatus? {
        guard texts.isOn else { return nil }
        guard texts.syncError == nil else {
            return .problem("Non riesco a leggere i messaggi, riprovo…",
                            detail: "Finché non torna la connessione i nuovi messaggi non arrivano qui. Il Mac riprova da solo.")
        }
        return .ready("Attivi", detail: "Ultimo controllo: \((texts.lastSync ?? .now).formatted(date: .omitted, time: .shortened))")
    }

    private func failure(_ texts: TextsController) -> String? {
        if case .failed(let message) = texts.phase { return message }
        return nil
    }
}

// MARK: Chat

/// The conversations and the open one, side by side.
private struct TextsChat: View {
    private static let listWidth: CGFloat = 250
    /// Narrower than this there is room for one half at a time.
    private static let bothFrom: CGFloat = 600

    @Environment(AppModel.self) private var model
    /// What is being written, by conversation.
    @State private var drafts: [String: String] = [:]

    var body: some View {
        let texts = model.textsController
        GeometryReader { box in
            let both = box.size.width >= Self.bothFrom
            HStack(spacing: 0) {
                if both || texts.openParty == nil {
                    ConversationList(selected: both ? texts.openParty : nil)
                        .frame(width: both ? Self.listWidth : nil)
                }
                if both { Rectangle().fill(Theme.borderSoft).frame(width: 1) }
                if let party = texts.openParty {
                    ConversationView(party: party, draft: draft(party), showsBack: !both)
                        .id(party)
                } else if both {
                    ContentPlaceholder(icon: "message", text: "Scegli una conversazione o cerca un contatto.")
                }
            }
        }
        // Here and not on the conversation: switching between two would report the old one's end last.
        .onAppear { texts.conversationShown(true) }
        .onDisappear { texts.conversationShown(false) }
        // The same conversation can move under the number with its country code: what is being written follows it.
        .onChange(of: texts.openParty) { old, new in
            guard let old, let new, texts.inbox.conversation(for: old) == new, let draft = drafts.removeValue(forKey: old) else { return }
            drafts[new] = draft
        }
    }

    private func draft(_ party: String) -> Binding<String> {
        Binding(get: { drafts[party] ?? "" }, set: { drafts[party] = $0.isEmpty ? nil : $0 })
    }
}

/// Every conversation, newest first. The field above takes a contact's name or a new number: what it finds takes
/// the place of the conversations.
private struct ConversationList: View {
    @Environment(AppModel.self) private var model
    let selected: String?
    @State private var query = ""

    var body: some View {
        let texts = model.textsController
        let results = results
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Theme.faint)
                TextField("Nome o numero", text: $query)
                    .onSubmit { if results.count == 1 { open(results[0].number) } }
                    .onExitCommand { query = "" }
            }
            .contentField()
            .contentBar()
            Hairline()
            if !isSearching, texts.inbox.conversations.isEmpty {
                ContentPlaceholder(icon: "tray", text: "Nessun messaggio nelle ultime due settimane.")
            } else if isSearching, results.isEmpty {
                ContentPlaceholder(icon: "person.slash", text: model.callsController.hasContacts
                    ? "Nessun contatto con questo nome."
                    : "Per cercare per nome, attiva i nomi della rubrica nelle impostazioni delle chiamate.")
            } else {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        LazyVStack(spacing: 2) {
                            if isSearching {
                                ForEach(results) { result in
                                    ChatRow(title: result.name, detail: result.number) { open(result.number) }
                                }
                            } else {
                                ForEach(texts.inbox.conversations) { conversation in
                                    ChatRow(title: texts.title(for: conversation.party), detail: preview(conversation),
                                            time: conversation.last.map { TextsFormat.short($0.date, now: context.date) } ?? "",
                                            unread: conversation.unread > 0, selected: conversation.party == selected) {
                                        texts.open(conversation.party)
                                    }
                                }
                            }
                        }
                        .padding(6)
                    }
                }
                .contentScroll()
            }
        }
    }

    private var isSearching: Bool { PhoneNumber.normalized(query) != nil || query.contains(where: \.isLetter) }

    /// The number typed, or the contacts with the name typed.
    private var results: [ContactDirectory.Match] {
        if let number = PhoneNumber.normalized(query) {
            let title = model.textsController.title(for: number)
            return [.init(name: title == number ? String(localized: "Nuovo messaggio") : title, number: number)]
        }
        guard isSearching else { return [] }
        return model.callsController.search(query).filter { PhoneNumber.normalized($0.number) != nil }
    }

    private func open(_ number: String) {
        guard let normalized = PhoneNumber.normalized(number) else { return }
        model.textsController.open(normalized)
        query = ""
    }

    private func preview(_ conversation: TextInbox.Conversation) -> String {
        guard let last = conversation.last else { return "" }
        let body = last.body.isEmpty && last.isMultimedia ? "MMS" : last.body.replacingOccurrences(of: "\n", with: " ")
        return last.incoming ? body : String(localized: "Tu: \(body)")
    }
}

/// A conversation, or a contact found: always the same height.
private struct ChatRow: View {
    let title: String
    let detail: String
    var time = ""
    var unread = false
    var selected = false
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                IconTile(systemName: "person")
                    // The tile has the color of the row under the pointer: the border keeps it visible.
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Theme.border))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(verbatim: title)
                            .font(unread ? .rowTitle.weight(.semibold) : .rowTitle)
                            .foregroundStyle(Theme.foreground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: time)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.mutedForeground)
                            .monospacedDigit()
                            .fixedSize()
                    }
                    HStack(spacing: 6) {
                        Text(verbatim: detail)
                            .font(.rowDetail)
                            .foregroundStyle(Theme.mutedForeground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if unread {
                            Circle().fill(Theme.primary).frame(width: 8, height: 8)
                                .accessibilityLabel(Text("Non letto"))
                        }
                    }
                }
                .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 48)
            .background(selected ? Theme.rowSelected : hovering ? Theme.hover : .clear,
                        in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// One conversation: who it is with, its texts and a field to answer. Only the texts scroll.
private struct ConversationView: View {
    @Environment(AppModel.self) private var model
    let party: String
    @Binding var draft: String
    /// The list isn't beside it: a button goes back to it.
    let showsBack: Bool
    @FocusState private var focused: Bool

    var body: some View {
        let texts = model.textsController
        let all = texts.inbox.conversations.first { $0.party == party }?.texts ?? []
        VStack(spacing: 0) {
            header
            Hairline()
            Group {
                if all.isEmpty {
                    ContentPlaceholder(icon: "message", text: "Ancora nessun messaggio con questo numero.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(ChatLine.lines(all)) { ChatLineView(line: $0) }
                        }
                        .padding(ContentLayout.inset)
                    }
                    // Opens at the latest text and stays there when one arrives.
                    .defaultScrollAnchor(.bottom)
                    .contentScroll()
                }
            }
            // Over the texts and not between them and the field: they stay where they are.
            .overlay(alignment: .bottom) {
                if let error = texts.sendError { SendErrorBar(error: error) { texts.forgetSendError() } }
            }
            Hairline()
            if PhoneNumber.normalized(party) == nil {
                Text("Questo mittente usa un nome al posto del numero: non si può rispondere.")
                    .font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                    .multilineTextAlignment(.center)
                    .contentBar()
            } else {
                composer
            }
        }
        .onAppear { focused = true }
    }

    private var header: some View {
        let title = model.textsController.title(for: party)
        return HStack(spacing: 10) {
            if showsBack {
                Button { model.textsController.closeConversation() } label: { Label("Conversazioni", systemImage: "chevron.left") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(OutlineButtonStyle(iconOnly: true))
                    .help("Conversazioni")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: title).font(.rowTitle).foregroundStyle(Theme.foreground)
                if title != party {
                    Text(verbatim: party).font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                }
            }
            .lineLimit(1)
            .textSelection(.enabled)
            Spacer(minLength: 12)
            CopyButton(help: "Copia il numero") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(party, forType: .string)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(OutlineButtonStyle(iconOnly: true))
        }
        .contentBar()
    }

    private var composer: some View {
        let texts = model.textsController
        let blocked = texts.sending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("Messaggio", text: $draft, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .disabled(texts.sending)
                .onSubmit(send)
                .contentField()
            Button(action: send) {
                // The button keeps its width while the text is going out.
                Text("Invia").opacity(texts.sending ? 0 : 1)
                    .overlay { if texts.sending { ProgressView().controlSize(.small) } }
            }
            .buttonStyle(PrimaryButtonStyle())
            .disabled(blocked)
            .opacity(blocked ? 0.5 : 1)
        }
        .padding(ContentLayout.inset)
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

/// Why a text didn't go out, just above the field, until it is closed or another one is sent.
private struct SendErrorBar: View {
    let error: String
    let close: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle").accessibilityHidden(true)
            Text(verbatim: error)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: close) { Label("Chiudi", systemImage: "xmark") }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(Theme.mutedForeground)
                .help("Chiudi")
        }
        .font(.rowDetail)
        .foregroundStyle(Theme.destructive)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.input))
        .padding(ContentLayout.inset)
    }
}

/// What a conversation shows from top to bottom: days, and texts in runs from the same side.
private struct ChatLine: Identifiable {
    enum Content {
        case day(Date)
        /// `first` and `last` of its run; `latest` is the last text sent, the one that tells if it was delivered.
        case text(StoredText, first: Bool, last: Bool, latest: Bool)
    }

    let id: String
    let content: Content

    /// Texts further apart than this are not one run.
    private static let pause: TimeInterval = 5 * 60

    static func lines(_ texts: [StoredText]) -> [ChatLine] {
        let latest = texts.last { !$0.incoming }?.id
        var lines: [ChatLine] = []
        for (index, text) in texts.enumerated() {
            let previous = index > 0 ? texts[index - 1] : nil
            let next = index + 1 < texts.count ? texts[index + 1] : nil
            if previous.map({ !Calendar.current.isDate($0.date, inSameDayAs: text.date) }) ?? true {
                lines.append(ChatLine(id: "day-\(text.id)", content: .day(text.date)))
            }
            lines.append(ChatLine(id: text.id, content: .text(text, first: !joined(previous, text), last: !joined(text, next), latest: text.id == latest)))
        }
        return lines
    }

    private static func joined(_ a: StoredText?, _ b: StoredText?) -> Bool {
        guard let a, let b else { return false }
        return a.incoming == b.incoming && b.date.timeIntervalSince(a.date) < pause && Calendar.current.isDate(a.date, inSameDayAs: b.date)
    }
}

private struct ChatLineView: View {
    let line: ChatLine

    var body: some View {
        switch line.content {
        case .day(let date):
            Text(verbatim: TextsFormat.day(date))
                .font(.groupLabel)
                .foregroundStyle(Theme.mutedForeground)
                .frame(maxWidth: .infinity)
                .padding(.top, 10)
                .padding(.bottom, 2)
        case .text(let text, let first, let last, let latest):
            TextBubble(text: text, showsStatus: last, tellsDelivery: latest)
                .padding(.top, first ? 10 : 2)
        }
    }
}

/// A text: incoming on the left, sent on the right. The time shows once, under the last text of a run.
private struct TextBubble: View {
    let text: StoredText
    let showsStatus: Bool
    let tellsDelivery: Bool
    /// A text usually goes out within seconds. After this long without news, say so.
    private static let patience: TimeInterval = 5 * 60

    var body: some View {
        let side: Alignment = text.incoming ? .leading : .trailing
        VStack(alignment: side.horizontal, spacing: 4) {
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
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(text.incoming ? Theme.rowSelected : Theme.primary,
                        in: RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous))
            .frame(maxWidth: 420, alignment: side)
            if showsStatus || isLate {
                Text(verbatim: status)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.mutedForeground)
                    .monospacedDigit()
                    .padding(.horizontal, 4)
            }
        }
        // Never the whole width: which side a long text is on stays clear.
        .padding(text.incoming ? .trailing : .leading, 48)
        .frame(maxWidth: .infinity, alignment: side)
    }

    private var isLate: Bool { !text.incoming && text.isPending && Date.now.timeIntervalSince(text.date) > Self.patience }

    private var status: String {
        let time = text.date.formatted(date: .omitted, time: .shortened)
        if text.incoming { return time }
        if isLate { return String(localized: "\(time) · Nessuna conferma dal telefono") }
        if text.isPending { return String(localized: "\(time) · Invio dal telefono…") }
        if text.isDelivered, tellsDelivery { return String(localized: "\(time) · Consegnato") }
        return time
    }
}

private enum TextsFormat {
    /// The time today, otherwise the day.
    static func short(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.day().month(.abbreviated))
    }

    static func day(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return String(localized: "Oggi") }
        if Calendar.current.isDateInYesterday(date) { return String(localized: "Ieri") }
        return date.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }
}
