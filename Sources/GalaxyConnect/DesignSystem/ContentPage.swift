import SwiftUI

/// The pages with something to look at (Messages, Calls, Clipboard): the content sits in one box that fills the page and keeps
/// its size, on or off; what sets it up is behind the gear, always in the same place. Pages that are only settings
/// use `SettingsSection` and scroll whole.

/// Sizes shared by everything in the box, so that bars, fields and rows line up from page to page.
enum ContentLayout {
    static let bar: CGFloat = 52
    static let inset: CGFloat = 12
}

struct ContentPage<Settings: View, Content: View>: View {
    let title: LocalizedStringKey
    /// What the gear is called by VoiceOver and its tooltip.
    let settingsLabel: LocalizedStringKey
    /// How the page is doing, beside the gear; nil when it is off or has nothing to say.
    var status: PageStatus?
    /// Something in the box can't wait (a ringing call): the settings close, not to cover it, and stay closed meanwhile.
    var interrupted = false
    @ViewBuilder var settings: Settings
    @ViewBuilder var content: Content
    @State private var showsSettings = false

    var body: some View {
        SettingsSection(title: title) {
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Theme.groupFill)
                .clipShape(RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous).strokeBorder(Theme.border))
        } accessory: {
            HStack(spacing: 10) {
                if let status { PageStatusLabel(status: status) }
                Button { showsSettings.toggle() } label: { Label(settingsLabel, systemImage: "gearshape") }
                    .labelStyle(.iconOnly)
                    .buttonStyle(OutlineButtonStyle(iconOnly: true))
                    .help(settingsLabel)
                    .disabled(interrupted)
                    .opacity(interrupted ? 0.5 : 1)
                    .popover(isPresented: $showsSettings, arrowEdge: .bottom) {
                        SettingsGroup { settings }
                            .frame(width: 420)
                            // Without it the popover cuts the last lines of the longer texts.
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                    }
            }
        }
        .onChange(of: interrupted) { _, interrupted in if interrupted { showsSettings = false } }
    }
}

/// What a page says about its connection: always in the page, never only behind the gear.
struct PageStatus {
    enum Kind { case ready, busy, problem }

    let kind: Kind
    let text: Text
    /// More about it, in the tooltip.
    var detail: Text?

    static func ready(_ text: LocalizedStringKey, detail: LocalizedStringKey? = nil) -> PageStatus { .init(kind: .ready, text: Text(text), detail: detail.map { Text($0) }) }
    static func busy(_ text: LocalizedStringKey, detail: LocalizedStringKey? = nil) -> PageStatus { .init(kind: .busy, text: Text(text), detail: detail.map { Text($0) }) }
    static func problem(_ text: LocalizedStringKey, detail: LocalizedStringKey? = nil) -> PageStatus { .init(kind: .problem, text: Text(text), detail: detail.map { Text($0) }) }
}

struct PageStatusLabel: View {
    let status: PageStatus

    var body: some View {
        HStack(spacing: 6) {
            // One size for the three, so the text stays put when the state changes.
            Group {
                switch status.kind {
                case .ready: Circle().fill(Theme.success).frame(width: 7, height: 7)
                case .busy: ProgressView().controlSize(.mini)
                case .problem: Image(systemName: "exclamationmark.triangle").font(.system(size: 12)).foregroundStyle(Theme.warning)
                }
            }
            .frame(width: 14, height: 14)
            .accessibilityHidden(true)
            status.text
                .font(.rowDetail)
                .foregroundStyle(status.kind == .problem ? Theme.warning : Theme.mutedForeground)
                .monospacedDigit()
        }
        .lineLimit(1)
        .accessibilityElement(children: .combine)
        .help(status.detail ?? status.text)
    }
}

/// The box while its feature is off: a sentence and the switch that turns it on.
struct ContentOff: View {
    let icon: String
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @Binding var isOn: Bool
    var disabled = false
    /// Turning on or off.
    var progress: LocalizedStringKey?
    /// Why it stopped or didn't start, as given: never read as Markdown.
    var error: String?
    /// What it needs, when there is nothing else to say.
    var hint: LocalizedStringKey?

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Theme.faint).frame(height: 28).accessibilityHidden(true)
            VStack(spacing: 4) {
                Text(title).font(.sectionTitle).foregroundStyle(Theme.foreground)
                Text(detail).font(.rowDetail).foregroundStyle(Theme.mutedForeground)
            }
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .tint(Theme.primary)
                .disabled(disabled)
            // Three lines, whatever it says: nothing moves when it comes, goes or changes.
            Text(verbatim: blankLines(3))
                .accessibilityHidden(true)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .top) {
                    if let progress {
                        PageStatusLabel(status: .busy(progress))
                    } else if let error {
                        FittedText(.failure(error)).textSelection(.enabled)
                    } else if let hint {
                        FittedText(Text(hint)).foregroundStyle(Theme.mutedForeground)
                    }
                }
                .font(.rowDetail)
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        // The same from page to page.
        .frame(minHeight: 230, alignment: .top)
        .frame(maxWidth: 380)
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A line in the middle of an empty box, or of an empty half of it.
struct ContentPlaceholder: View {
    let icon: String
    let text: LocalizedStringKey

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 22)).foregroundStyle(Theme.faint).accessibilityHidden(true)
            Text(text)
                .font(.rowDetail)
                .foregroundStyle(Theme.mutedForeground)
                .multilineTextAlignment(.center)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// What happened, newest first, under a bar with a button that forgets it all. The rows' times follow the clock.
struct HistoryList<Item: Identifiable, Row: View>: View {
    let items: [Item]
    let emptyIcon: String
    let emptyText: LocalizedStringKey
    let clear: () -> Void
    @ViewBuilder let row: (Item, Date) -> Row

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Cronologia").font(.rowTitle).foregroundStyle(Theme.foreground)
                Spacer(minLength: 12)
                Button("Svuota", action: clear)
                    .buttonStyle(OutlineButtonStyle())
                    .disabled(items.isEmpty)
                    .opacity(items.isEmpty ? 0.5 : 1)
            }
            .contentBar()
            Hairline()
            if items.isEmpty {
                ContentPlaceholder(icon: emptyIcon, text: emptyText)
            } else {
                ScrollView {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        LazyVStack(spacing: 0) {
                            ForEach(items) { item in
                                row(item, context.date)
                                Hairline()
                            }
                        }
                    }
                }
                .contentScroll()
            }
        }
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Theme.borderSoft).frame(height: 1) }
}

extension View {
    /// A bar across the box: every one is as tall and as far from the edges.
    func contentBar() -> some View {
        padding(.horizontal, ContentLayout.inset)
            .frame(maxWidth: .infinity)
            .frame(height: ContentLayout.bar)
    }

    /// With a mouse the scroll bar takes width: it would push the content aside when it comes.
    func contentScroll() -> some View { scrollIndicators(.never) }

    /// The box around a text field: as tall as the buttons, so they line up.
    func contentField() -> some View {
        textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(minHeight: Theme.rowHeight)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.input))
    }
}
