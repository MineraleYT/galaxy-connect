import SwiftUI
import AppKit

@main
struct GalaxyConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Galaxy Connect", id: WindowID.main) {
            MainWindow()
                .environment(model)
                .frame(minWidth: 720, minHeight: 520)
                .onAppear { AppDelegate.windowVisible(true) }
                .onDisappear { AppDelegate.windowVisible(false) }
        }
        .defaultSize(width: 880, height: 640)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appSettings) {
                OpenMainWindowButton(page: .general)
                    .environment(model)
                    .keyboardShortcut(",", modifiers: .command)
            }
        }

        MenuBarExtra {
            MenuBarMenu()
                .environment(model)
        } label: {
            MenuBarLabel()
                .environment(model)
        }
        .menuBarExtraStyle(.window)
    }
}

enum WindowID {
    static let main = "main"
}

extension Notification.Name {
    static let showMainWindow = Notification.Name("GalaxyConnect.showMainWindow")
}

/// Menu bar apps are easy to lose: the menu bar may be full or the item hidden.
/// So the app shows its window at launch and when opened again from Finder or
/// Spotlight, and has a Dock icon while that window is open.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        ThemeSwitcher.applySaved()
        DebugLog.shared.start()
        guard UserDefaults.standard.object(forKey: Prefs.openWindowAtLaunch) as? Bool ?? true else {
            // SwiftUI may still restore the window; close it so only the menu bar item stays.
            DispatchQueue.main.async { NSApp.windows.filter { $0.identifier?.rawValue == WindowID.main }.forEach { $0.close() } }
            return
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .showMainWindow, object: nil) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NotificationCenter.default.post(name: .showMainWindow, object: nil)
        return true
    }

    static func windowVisible(_ visible: Bool) {
        NSApp.setActivationPolicy(visible ? .regular : .accessory)
        if visible { NSApp.activate() }
    }
}

/// The menu bar icon. It lives for the whole session, so it also handles
/// requests to show the main window.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Image(nsImage: model.preferredDevice != nil ? MenuBarIcon.connected : MenuBarIcon.idle)
            .onReceive(NotificationCenter.default.publisher(for: .showMainWindow)) { _ in
                openWindow(id: WindowID.main)
                NSApp.activate()
            }
    }
}

/// Opens (or focuses) the main window on a given page.
struct OpenMainWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    @Environment(AppModel.self) private var model
    var page: Page
    var title: LocalizedStringKey = "Impostazioni…"

    var body: some View {
        Button(title) {
            model.page = page
            openWindow(id: WindowID.main)
            NSApp.activate()
        }
    }
}
