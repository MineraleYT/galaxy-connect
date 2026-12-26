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
                .frame(minWidth: MainWindow.minWindowWidth, minHeight: 520)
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
        // Otherwise the window keeps the height it opened with, and a menu that gets shorter or taller
        // while open (a page to continue goes away) is centred in it, off the menu bar.
        .windowResizability(.contentSize)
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
        _ = AppLanguage.atLaunch
        DebugLog.shared.start()
        Updater.shared.start()
        Notifier.setUp()
        // After an update the window comes back even if it is off at launch: the user was using it.
        let updated = Updater.takeRestarted()
        guard updated || UserDefaults.standard.object(forKey: Prefs.openWindowAtLaunch) as? Bool ?? true else {
            // SwiftUI may still restore the window; close it so only the menu bar item stays.
            DispatchQueue.main.async { NSApp.windows.filter { $0.identifier?.rawValue == WindowID.main }.forEach { $0.close() } }
            return
        }
        DispatchQueue.main.async { NotificationCenter.default.post(name: .showMainWindow, object: nil) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Updater.shared.finishOnQuit()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        NotificationCenter.default.post(name: .showMainWindow, object: nil)
        return true
    }

    static func windowVisible(_ visible: Bool) {
        let inDock = visible && !UserDefaults.standard.bool(forKey: Prefs.hideDockIcon)
        NSApp.setActivationPolicy(inDock ? .regular : .accessory)
        if visible { NSApp.activate() }
    }

    /// Applies "Nascondi dal Dock" right away. Leaving the Dock makes macOS hide the
    /// app, window included, so once the change has gone through it is shown again.
    static func applyDockPreference() {
        guard let main = NSApp.windows.first(where: { $0.identifier?.rawValue == WindowID.main && $0.isVisible }) else {
            windowVisible(false)
            return
        }
        windowVisible(true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            NSApp.unhide(nil)
            NSApp.activate()
            main.makeKeyAndOrderFront(nil)
        }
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

    var body: some View {
        Button("Impostazioni…") {
            model.page = page
            openWindow(id: WindowID.main)
            NSApp.activate()
        }
    }
}
