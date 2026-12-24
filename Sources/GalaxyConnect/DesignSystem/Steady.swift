import SwiftUI

/// Rows whose text or controls change with a state (an update, a connection, a switch) must not change
/// height: everything below would jump. `Steady` shows one state in the room the tallest of them needs.

/// Shows `current` in as much height as the tallest of `states` takes at this width and in this language.
///
/// `states` lists what the row can become, with the longest texts it may have. What can't be known
/// beforehand (an error) gets a sample as long as the room it should have, such as `blankLines(2)`; a
/// longer one is cut there, with a button that shows all of it (`FittedText`).
struct Steady<State, Content: View>: View {
    let current: State
    let states: [State]
    @ViewBuilder let content: (State) -> Content

    init(_ current: State, among states: [State], @ViewBuilder content: @escaping (State) -> Content) {
        self.current = current
        self.states = states
        self.content = content
    }

    var body: some View {
        SteadyLayout {
            ForEach(states.indices, id: \.self) { index in
                content(states[index])
                    .disabled(true)
                    .hidden()
                    .accessibilityHidden(true)
            }
            // Always the same view, whatever the state: its switches keep animating.
            content(current)
                .environment(\.isSteady, true)
                .layoutValue(key: SteadyLayout.IsShown.self, value: true)
        }
    }
}

/// A text of so many lines, to keep room for one that isn't known.
func blankLines(_ count: Int) -> String { Array(repeating: " ", count: count).joined(separator: "\n") }

extension EnvironmentValues {
    /// The row has a height given by `Steady`: it fills it, with its text in the middle.
    @Entry var isSteady = false
}

/// As tall as the tallest of the views that are only measured; the shown one gets all of that room.
private struct SteadyLayout: Layout {
    struct IsShown: LayoutValueKey { static let defaultValue = false }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let sizes = subviews.filter { !$0[IsShown.self] }.map { $0.sizeThatFits(.init(width: proposal.width, height: nil)) }
        return CGSize(width: proposal.replacingUnspecifiedDimensions(by: CGSize(width: sizes.map(\.width).max() ?? 0, height: 0)).width,
                      height: sizes.map(\.height).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews { subview.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }
}

/// A text that takes the lines it needs. In a room too small for it, it shows what fits and a button with the
/// whole text: a long error neither moves what is around it nor loses its end.
struct FittedText: View {
    let text: Text

    init(_ text: Text) { self.text = text }

    var body: some View {
        ViewThatFits(in: .vertical) {
            text.fixedSize(horizontal: false, vertical: true)
            CutText(text: text)
        }
    }

    private struct CutText: View {
        let text: Text
        @State private var showsAll = false

        var body: some View {
            HStack(alignment: .lastTextBaseline, spacing: 4) {
                text.truncationMode(.tail)
                Button { showsAll.toggle() } label: {
                    Image(systemName: "ellipsis.circle").foregroundStyle(Theme.foreground)
                }
                .buttonStyle(.plain)
                .help("Mostra tutto il messaggio")
                .accessibilityLabel(Text("Mostra tutto il messaggio"))
                .popover(isPresented: $showsAll, arrowEdge: .bottom) {
                    text
                        .font(.rowDetail)
                        .foregroundStyle(Theme.foreground)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(width: 280, alignment: .leading)
                        .padding(14)
                }
            }
        }
    }
}

extension Text {
    /// Why something didn't work, as given: never read as Markdown.
    static func failure(_ reason: String) -> Text { Text(verbatim: reason).foregroundStyle(Theme.destructive) }
}

/// A row's title with a line about it below.
struct RowText<Detail: View>: View {
    let title: Text
    var spacing: CGFloat = 1
    @ViewBuilder var detail: Detail
    @Environment(\.isSteady) private var isSteady

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            title.font(.rowTitle).foregroundStyle(Theme.foreground)
                .fixedSize(horizontal: false, vertical: true)
            detail.font(.rowDetail).foregroundStyle(Theme.mutedForeground)
        }
        .frame(maxWidth: .infinity, maxHeight: isSteady ? .infinity : nil, alignment: .leading)
    }
}

extension View {
    /// The margins and the height of a settings row.
    func settingsRow() -> some View { modifier(SettingsRowFrame()) }
}

private struct SettingsRowFrame: ViewModifier {
    @Environment(\.isSteady) private var isSteady

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 52, maxHeight: isSteady ? .infinity : nil)
    }
}
