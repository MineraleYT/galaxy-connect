import SwiftUI
import AppKit

/// Whether the window's ambient animations (the orb's circling light, the drifting
/// particles, the twinkling stars) move.
enum AmbientMotion {
    /// They move.
    case running
    /// They hold their current frame: the window is in the background, minimised or
    /// covered, so nobody sees them and they would only use the CPU and GPU.
    case paused
    /// Reduce Motion is on: they are drawn still, and brief effects like flares are left out.
    case reduced

    /// Whether a timeline driving the animation should stop ticking.
    var isPaused: Bool { self != .running }
}

/// The time the ambient animations run on. It only advances while they are being drawn,
/// so after a pause (window in the background, or another page open) they pick up from
/// the frame they stopped at instead of jumping to where they would have been by now.
@MainActor
final class AmbientClock {
    /// A longer gap than this between two frames is a pause, not a slow frame.
    private static let longestFrame: TimeInterval = 0.25

    /// For views outside any `ambientMotionGate()`.
    nonisolated static let ungated = AmbientClock()

    private var elapsed: TimeInterval = 0
    private var lastFrame: Date?

    nonisolated init() {}

    /// The animation time for the frame drawn at `date`. Views sharing the clock may
    /// all call it for the same frame: only the first one advances it.
    func time(at date: Date, motion: AmbientMotion) -> TimeInterval {
        guard let last = lastFrame else {
            lastFrame = date
            return elapsed
        }
        let step = date.timeIntervalSince(last)
        // Also moves on from a date left in the future by a change of the system clock.
        guard step > 0 || step < -Self.longestFrame else { return elapsed }
        lastFrame = date
        // A paused view can still be redrawn, when its data changes.
        if motion != .paused, step > 0, step <= Self.longestFrame { elapsed += step }
        return elapsed
    }
}

extension EnvironmentValues {
    @Entry var ambientMotion: AmbientMotion = .running
    @Entry var ambientClock = AmbientClock.ungated
}

extension View {
    /// Sets `ambientMotion` for this window from Reduce Motion, whether the window
    /// is active, and whether any of it is visible on screen, and gives the window
    /// its `ambientClock`.
    func ambientMotionGate() -> some View {
        modifier(AmbientMotionGate())
    }
}

private struct AmbientMotionGate: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appearsActive) private var appearsActive
    @State private var onScreen = true
    @State private var clock = AmbientClock()

    func body(content: Content) -> some View {
        content
            .environment(\.ambientMotion, reduceMotion ? .reduced : appearsActive && onScreen ? .running : .paused)
            .environment(\.ambientClock, clock)
            .background(WindowOcclusionReader(onScreen: $onScreen))
    }
}

/// Reports whether any part of the hosting window is visible (not minimised, on another
/// Space or fully covered by other windows).
private struct WindowOcclusionReader: NSViewRepresentable {
    @Binding var onScreen: Bool

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        view.report = { visible in onScreen = visible }
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        view.report = { visible in onScreen = visible }
    }

    final class ReaderView: NSView {
        var report: (Bool) -> Void = { _ in }
        private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
            update()
        }

        private func update() {
            guard let window else { return }
            let visible = window.occlusionState.contains(.visible)
            // Not during SwiftUI's own update of the view that hosts this one.
            DispatchQueue.main.async { [report] in report(visible) }
        }

        deinit {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
