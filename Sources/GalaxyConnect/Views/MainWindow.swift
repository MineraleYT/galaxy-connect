import SwiftUI

struct MainWindow: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.appearance) private var appearance = Appearance.system

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            Sidebar(selection: $model.page)
                .navigationSplitViewColumnWidth(min: 224, ideal: 232, max: 280)
        } detail: {
            PageContainer(page: model.page)
        }
        .background(Theme.ground)
        .preferredColorScheme(appearance.colorScheme)
    }
}

// MARK: Sidebar

struct Sidebar: View {
    @Environment(AppModel.self) private var model
    @Binding var selection: Page

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(spacing: 1) {
                NavRow(page: .devices, selection: $selection)
                NavRow(page: .general, selection: $selection)
            }
            .padding(.top, 30) // clears the traffic lights in the hidden title bar
            VStack(alignment: .leading, spacing: 1) {
                Text("Funzioni")
                    .font(.groupLabel)
                    .foregroundStyle(Theme.faint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                ForEach(Page.features) { NavRow(page: $0, selection: $selection) }
            }
            Spacer(minLength: 0)
            NavRow(page: .about, selection: $selection)
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.sidebar)
    }
}

private struct NavRow: View {
    let page: Page
    @Binding var selection: Page
    @State private var hovering = false

    private var selected: Bool { selection == page }

    var body: some View {
        Button { selection = page } label: {
            HStack(spacing: 8) {
                Image(systemName: page.symbol)
                    .font(.system(size: 13))
                    .frame(width: 16)
                    .foregroundStyle(selected ? Theme.foreground : Theme.faint)
                Text(page.title)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if let badge = page.badge { Badge(badge) }
            }
            .font(.system(size: 13, weight: selected ? .medium : .regular))
            .foregroundStyle(selected || hovering ? Theme.foreground : Theme.mutedForeground)
            .padding(.horizontal, 8)
            .frame(height: Theme.rowHeight)
            .background(background, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var background: Color {
        if selected { return Theme.rowSelected }
        return hovering ? Theme.hover : .clear
    }
}

// MARK: Detail

struct PageContainer: View {
    let page: Page

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Impostazioni").foregroundStyle(Theme.mutedForeground)
                Text("/").foregroundStyle(Theme.faint)
                Text(page.title).foregroundStyle(Theme.foreground).fontWeight(.medium)
                Spacer()
            }
            .font(.system(size: 12.5))
            .padding(.horizontal, 20)
            .frame(height: 44)
            .overlay(alignment: .bottom) { Rectangle().fill(Theme.border).frame(height: 1) }

            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    PageContent(page: page)
                }
                // Grows with the window up to a comfortable reading width, then stays centred.
                .frame(maxWidth: 860, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, alignment: .center)
            }
            .scrollContentBackground(.hidden)
        }
        .background(Theme.ground)
    }
}

private struct PageContent: View {
    let page: Page

    var body: some View {
        switch page {
        case .general: GeneralPage()
        case .devices: DevicesPage()
        case .clipboard: ClipboardPage()
        case .buds: BudsPage()
        case .calls: CallsPage()
        case .about: AboutPage()
        }
    }
}
