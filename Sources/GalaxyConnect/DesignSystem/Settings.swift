import SwiftUI

/// Port of T3 Code's SettingsSection / SettingsGroup / SettingsRow.

struct SettingsSection<Content: View>: View {
    var title: LocalizedStringKey?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                Text(title)
                    .font(.sectionTitle)
                    .foregroundStyle(Theme.foreground)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 28)
            }
            content
        }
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

struct SettingsRow<Leading: View, Accessory: View>: View {
    let title: LocalizedStringKey
    var detail: LocalizedStringKey?
    @ViewBuilder var leading: Leading
    @ViewBuilder var accessory: Accessory

    var body: some View {
        HStack(spacing: 14) {
            leading
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.rowTitle).foregroundStyle(Theme.foreground)
                if let detail {
                    Text(detail).font(.rowDetail).foregroundStyle(Theme.mutedForeground)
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
