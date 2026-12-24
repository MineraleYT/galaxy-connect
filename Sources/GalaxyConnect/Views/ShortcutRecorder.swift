import AppKit
import GalaxyCore
import SwiftUI

/// The row in General that sets Multi Control's global shortcut: click, press the keys.
struct MultiControlShortcutRow: View {
    @Environment(AppModel.self) private var model
    @State private var monitor: Any?
    @State private var problem: LocalizedStringKey?

    private var recording: Bool { monitor != nil }

    var body: some View {
        SettingsRow("Scorciatoia per Multi Control", detail: detail) {
            HStack(spacing: 10) {
                if let shortcut = model.multiControlShortcut, !recording {
                    Button("Togli") { model.multiControlShortcut = nil }
                        .buttonStyle(OutlineButtonStyle())
                    Button(shortcut.label) { start() }
                        .buttonStyle(OutlineButtonStyle())
                        .accessibilityLabel(Text("Cambia la scorciatoia \(shortcut.label)"))
                } else {
                    Button(recording ? "Premi i tasti…" : "Imposta…") { recording ? stop() : start() }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
        }
        .onDisappear { stop() }
        // Another app in front gets the keys: stop waiting for them.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    }

    private var detail: LocalizedStringKey {
        if let problem { return problem }
        if recording { return "Usa almeno due tasti fra ⌃ ⌥ ⇧ ⌘, con ⌃ o ⌘, più un altro tasto. Esc per annullare." }
        if model.multiControlShortcutRefused { return "macOS non ha accettato questa scorciatoia: scegline un'altra." }
        return "Passa al dispositivo e torna al Mac da qualsiasi app. Se Multi Control è spento, lo attiva con il dispositivo predefinito."
    }

    private func start() {
        guard monitor == nil else { return }
        problem = nil
        // Or pressing the current shortcut again would use it instead of recording it.
        model.recordingShortcut = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { record(event) }
            return nil
        }
    }

    private func record(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
        if event.keyCode == 0x35, flags.isEmpty { return stop() }
        guard let shortcut = MultiControlShortcut(keyCode: event.keyCode, flags: UInt64(flags.rawValue)) else {
            problem = "Servono almeno due tasti fra ⌃ ⌥ ⇧ ⌘, con ⌃ o ⌘, più un altro tasto."
            return
        }
        guard !shortcut.usedByMacOS else {
            problem = "macOS usa già \(shortcut.label): scegline un'altra."
            return
        }
        model.multiControlShortcut = shortcut
        stop()
    }

    private func stop() {
        guard let monitor else { return }
        NSEvent.removeMonitor(monitor)
        self.monitor = nil
        problem = nil
        model.recordingShortcut = false
    }
}
