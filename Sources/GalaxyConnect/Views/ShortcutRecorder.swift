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
        let shortcut = recording ? nil : model.multiControlShortcut?.label
        Steady(Face(detail: detail, recording: recording, shortcut: shortcut), among: Face.all) { face in
            row(face)
        }
        .onDisappear { stop() }
        // Another app in front gets the keys: stop waiting for them.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in stop() }
    }

    /// What the row can look like.
    private struct Face {
        /// Only while there is something to say about it.
        var detail: LocalizedStringKey?
        var recording = false
        /// The keys set, unless new ones are being recorded.
        var shortcut: String?

        static let howTo: LocalizedStringKey = "Due fra ⌃ ⌥ ⇧ ⌘ (con ⌃ o ⌘) e un tasto. Esc annulla."
        static let tooFew: LocalizedStringKey = "Servono due fra ⌃ ⌥ ⇧ ⌘ (con ⌃ o ⌘) e un tasto."
        static let refused: LocalizedStringKey = "macOS non l'ha accettata: scegline un'altra."
        static func taken(_ label: String) -> LocalizedStringKey { "macOS usa già \(label): scegline un'altra." }

        private static let widest = "⌃⌥⇧⌘M"
        static let all = [Face(), Face(shortcut: widest), Face(detail: refused, shortcut: widest),
                          Face(detail: howTo, recording: true), Face(detail: tooFew, recording: true), Face(detail: taken(widest), recording: true)]
    }

    private func row(_ face: Face) -> some View {
        SettingsRow("Scorciatoia per Multi Control", detail: face.detail) {
            HStack(spacing: 10) {
                if let shortcut = face.shortcut {
                    Button("Togli") { model.multiControlShortcut = nil }
                        .buttonStyle(OutlineButtonStyle())
                    Button(shortcut) { start() }
                        .buttonStyle(OutlineButtonStyle())
                        .accessibilityLabel(Text("Cambia la scorciatoia \(shortcut)"))
                } else {
                    Button(face.recording ? "Premi i tasti…" : "Imposta…") { recording ? stop() : start() }
                        .buttonStyle(OutlineButtonStyle())
                }
            }
        }
    }

    private var detail: LocalizedStringKey? {
        if let problem { return problem }
        if recording { return Face.howTo }
        if model.multiControlShortcutRefused { return Face.refused }
        return nil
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
            problem = Face.tooFew
            return
        }
        guard !shortcut.usedByMacOS else {
            problem = Face.taken(shortcut.label)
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
