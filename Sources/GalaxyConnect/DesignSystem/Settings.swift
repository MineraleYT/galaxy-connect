import SwiftUI

/// Port of T3 Code's SettingsSection / SettingsGroup / SettingsRow.

struct SettingsSection<Content: View, Accessory: View>: View {
    var title: LocalizedStringKey?
    @ViewBuilder var content: Content
    /// Shown at the right of the title, e.g. a button acting on the whole section.
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack {
                    Text(title)
                        .font(.sectionTitle)
                        .foregroundStyle(Theme.foreground)
                    Spacer(minLength: 12)
                    accessory
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 28)
            }
            content
        }
    }
}

extension SettingsSection where Accessory == EmptyView {
    init(title: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, content: content, accessory: { EmptyView() })
    }
}

/// Rounded, bordered container; draws a hairline between its children.
struct SettingsGroup<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(spacing: 0) {
            Group(subviews: content) { subviews in
                ForEach(Array(subviews.enumerated()), id: \.element.id) { index, subview in
                    if index > 0 {
                        Rectangle().fill(Theme.borderSoft).frame(height: 1)
                    }
                    subview
                }
            }
        }
        .background(Theme.groupFill, in: RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.groupRadius, style: .continuous).strokeBorder(Theme.border))
    }
}

/// Title and detail are looked up in the String Catalog and read as Markdown. Text that comes
/// from outside the app (a caller's name, a device name, an error) or is already translated goes
/// through the `Text` initializer as `Text(verbatim:)` instead: a name like `[x](https://…)` would
/// otherwise become a link, and one that matched a key would get "translated".
struct SettingsRow<Leading: View, Accessory: View>: View {
    let title: Text
    var detail: Text?
    var leading: Leading
    var accessory: Accessory

    init(title: Text, detail: Text? = nil, @ViewBuilder leading: () -> Leading, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.detail = detail
        self.leading = leading()
        self.accessory = accessory()
    }

    init(title: LocalizedStringKey, detail: LocalizedStringKey? = nil,
         @ViewBuilder leading: () -> Leading, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: Text(title), detail: detail.map { Text($0) }, leading: leading, accessory: accessory)
    }

    var body: some View {
        HStack(spacing: 14) {
            leading
            VStack(alignment: .leading, spacing: 1) {
                title.font(.rowTitle).foregroundStyle(Theme.foreground)
                if let detail {
                    detail.font(.rowDetail).foregroundStyle(Theme.mutedForeground)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            accessory
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(minHeight: 52)
    }
}

extension SettingsRow where Leading == EmptyView {
    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: title, detail: detail, leading: { EmptyView() }, accessory: accessory)
    }

    init(title: Text, detail: Text? = nil, @ViewBuilder accessory: () -> Accessory) {
        self.init(title: title, detail: detail, leading: { EmptyView() }, accessory: accessory)
    }
}

/// A row whose only control is a switch. The switch is the state: no extra label.
struct SettingsToggleRow: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    @Binding var isOn: Bool
    var disabled = false

    init(_ title: LocalizedStringKey, detail: LocalizedStringKey? = nil, isOn: Binding<Bool>, disabled: Bool = false) {
        self.title = title
        self.detail = detail
        self._isOn = isOn
        self.disabled = disabled
    }

    var body: some View {
        SettingsRow(title, detail: detail) {
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .tint(Theme.primary)
                .disabled(disabled)
        }
    }
}

/// Small leading icon tile used by device rows.
struct IconTile: View {
    let systemName: String
    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 13))
            .foregroundStyle(Theme.mutedForeground)
            .frame(width: 28, height: 28)
            .background(Theme.hover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
}

/// T3's Badge: outlined, small, muted.
struct Badge: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(Theme.mutedForeground)
            .padding(.horizontal, 6)
            .frame(height: 18)
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Theme.border))
    }
}

/// Battery glyph + percentage, in tabular digits.
struct BatteryLabel: View {
    let percent: Int
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .symbolRenderingMode(.palette)
                .foregroundStyle(percent <= 20 ? Theme.destructive : Theme.success, Theme.mutedForeground)
            Text("\(percent)%").monospacedDigit()
        }
        .font(.system(size: 12))
        .foregroundStyle(Theme.mutedForeground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Batteria \(percent)%"))
    }

    private var symbol: String {
        switch percent {
        case ..<13: return "battery.0percent"
        case ..<38: return "battery.25percent"
        case ..<63: return "battery.50percent"
        case ..<88: return "battery.75percent"
        default: return "battery.100percent"
        }
    }
}

/// Bordered button matching T3's default/destructive outline buttons (28 pt tall).
struct OutlineButtonStyle: ButtonStyle {
    var destructive = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(destructive ? Theme.destructive : Theme.foreground)
            .padding(.horizontal, 10)
            .frame(height: Theme.rowHeight)
            .background(configuration.isPressed ? Theme.hover : Theme.card,
                        in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.input))
            .contentShape(Rectangle())
    }
}

/// A square, bordered button for a single icon (its label stays for VoiceOver and the tooltip).
struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(Theme.foreground)
            .frame(width: Theme.rowHeight, height: Theme.rowHeight)
            .background(configuration.isPressed ? Theme.hover : Theme.card,
                        in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.radius, style: .continuous).strokeBorder(Theme.input))
            .contentShape(Rectangle())
    }
}

/// A copy button: after a click it shows a checkmark ("Copiato") for a moment, then
/// goes back to "Copia". Another click restarts the wait, so each copy gets its feedback.
struct CopyButton: View {
    let help: LocalizedStringKey
    let copy: () -> Void
    @State private var copied = false
    @State private var reset: Task<Void, Never>?

    var body: some View {
        Button {
            copy()
            copied = true
            reset?.cancel()
            reset = Task {
                try? await Task.sleep(for: .seconds(1.5))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            Label(copied ? "Copiato" : "Copia", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .help(help)
        .onDisappear { reset?.cancel() }
    }
}

struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: Theme.rowHeight)
            .background(Theme.primary.opacity(configuration.isPressed ? 0.85 : 1),
                        in: RoundedRectangle(cornerRadius: Theme.radius, style: .continuous))
            .contentShape(Rectangle())
    }
}

/// Text that stays blurred until clicked, for things like the account email
/// that should not show up in screenshots or screen shares by accident.
/// Hovering shows a hint; clicking again hides it.
struct RevealableText: View {
    let text: String
    var hint: LocalizedStringKey = "Clic per mostrare l'email"
    @State private var revealed = false
    @State private var hovering = false

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 12, weight: .medium, design: .monospaced))
            .foregroundStyle(revealed ? Theme.foreground : Theme.mutedForeground)
            .blur(radius: revealed ? 0 : 4)
            .opacity(revealed ? 1 : 0.75)
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeOut(duration: 0.25)) { revealed.toggle() }
            }
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
            }
            .pointerStyle(.link)
            .overlay(alignment: .top) {
                if hovering && !revealed {
                    Text(hint)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Theme.foreground)
                        .fixedSize()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.border))
                        .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                        .offset(y: -28)
                        .transition(.opacity.combined(with: .offset(y: 3)))
                        .allowsHitTesting(false)
                }
            }
            .zIndex(hovering ? 1 : 0)
            .accessibilityLabel(revealed ? Text(verbatim: text) : Text("Email nascosta"))
            .accessibilityHint(revealed ? Text("Nascondi l'email") : Text(hint))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { withAnimation { revealed.toggle() } }
    }
}

/// A button that opens macOS's share menu under itself, with the items `items`
/// returns when it is clicked (so files are only written when really shared).
struct SharePickerButton<Label: View>: View {
    let items: () -> [Any]
    @ViewBuilder let label: Label
    @State private var anchor = ShareAnchor()

    init(items: @escaping () -> [Any], @ViewBuilder label: () -> Label) {
        self.items = items
        self.label = label()
    }

    var body: some View {
        Button {
            guard let view = anchor.view else { return }
            let shared = items()
            guard !shared.isEmpty else { return }
            NSSharingServicePicker(items: shared).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } label: { label }
        .background(ShareAnchorView(anchor: anchor))
    }
}

/// Holds the AppKit view the share menu points at.
final class ShareAnchor {
    weak var view: NSView?
}

private struct ShareAnchorView: NSViewRepresentable {
    let anchor: ShareAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
