import SwiftUI
import GalaxyCore

/// What plays on a phone, with play/pause, previous, next and volume.
/// Shown in the menu bar and in the phone's device panel.
struct NowPlayingView: View {
    @Environment(AppModel.self) private var model
    let device: Device

    var body: some View {
        let value = model.nowPlaying[device.id] ?? NowPlaying()
        let duration = value.isEmpty ? 0 : value.duration ?? 0
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Theme.hover)
                    .overlay(Image(systemName: "music.note").font(.system(size: 14)).foregroundStyle(Theme.mutedForeground))
                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Theme.border))
                    .frame(width: Self.artwork, height: Self.artwork)
                VStack(alignment: .leading, spacing: 2) {
                    Text(value.isEmpty ? String(localized: "Niente in riproduzione") : value.title)
                        .font(.rowTitle).foregroundStyle(Theme.foreground).lineLimit(1)
                    if let error {
                        FittedText(.failure(error)).font(.system(size: 11))
                    } else {
                        Text(subtitle(value)).font(.rowDetail).foregroundStyle(Theme.mutedForeground).lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: Self.artwork)
            // Its room stays while nothing plays or the length isn't known: the buttons don't move between songs.
            TimelineView(.periodic(from: .now, by: 1)) { context in
                ProgressLine(position: value.position(at: context.date) ?? 0, duration: max(duration, 1))
            }
            .opacity(duration > 0 ? 1 : 0)
            .accessibilityHidden(duration <= 0)
            HStack(spacing: 4) {
                MediaButton(symbol: "backward.fill", label: "Precedente") { model.pressMedia(.previous, on: device) }
                MediaButton(symbol: value.isPlaying ? "pause.fill" : "play.fill", label: value.isPlaying ? "Pausa" : "Riproduci", prominent: true) {
                    model.pressMedia(.playPause, on: device)
                }
                MediaButton(symbol: "forward.fill", label: "Successivo") { model.pressMedia(.next, on: device) }
                Spacer(minLength: 8)
                MediaButton(symbol: "speaker.wave.1.fill", label: "Abbassa volume") { model.pressMedia(.volumeDown, on: device) }
                MediaButton(symbol: "speaker.wave.3.fill", label: "Alza volume") { model.pressMedia(.volumeUp, on: device) }
            }
            .disabled(!device.connected)
        }
    }

    /// Tall enough for a title and two lines about what went wrong.
    private static let artwork: CGFloat = 46

    /// Why the last button didn't work, or why the phone doesn't say what it plays.
    private var error: String? {
        if let error = model.mediaKeysError { return error }
        if case .failed(let reason) = model.phoneMediaState[device.id] { return reason }
        return nil
    }

    private func subtitle(_ value: NowPlaying) -> String {
        if !value.isEmpty {
            // YouTube puts the channel in both fields.
            let album = value.album == value.artist ? "" : value.album
            let text = [value.artist, album].filter { !$0.isEmpty }.joined(separator: " · ")
            return text.isEmpty ? device.name : text
        }
        switch model.phoneMediaState[device.id] {
        case .connecting: return String(localized: "Collegamento a \(device.name)…")
        default: return device.name
        }
    }
}

/// Elapsed and total time around a thin bar.
private struct ProgressLine: View {
    let position: TimeInterval
    let duration: TimeInterval

    var body: some View {
        HStack(spacing: 8) {
            Text(Self.time(position)).frame(minWidth: 32, alignment: .leading)
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(Theme.border)
                    Capsule().fill(Theme.mutedForeground)
                        .frame(width: geometry.size.width * min(1, max(0, position / duration)))
                }
            }
            .frame(height: 3)
            Text(Self.time(duration)).frame(minWidth: 32, alignment: .trailing)
        }
        .font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.mutedForeground)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("\(Self.time(position)) di \(Self.time(duration))"))
    }

    static func time(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        return total >= 3600
            ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
            : String(format: "%d:%02d", total / 60, total % 60)
    }
}

private struct MediaButton: View {
    let symbol: String
    let label: LocalizedStringKey
    var prominent = false
    let action: () -> Void
    @State private var hovering = false
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: prominent ? 15 : 12))
                .foregroundStyle(prominent ? Theme.foreground : Theme.mutedForeground)
                .frame(width: prominent ? 34 : 28, height: 28)
                .background(hovering && enabled ? Theme.hover : .clear, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.5)
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(Text(label))
    }
}
