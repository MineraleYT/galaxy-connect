import Foundation
import GalaxyCore

/// What plays on the phone: an AVRCP controller channel (Bluetooth classic L2CAP PSM 0x17) to the
/// phone's media target, the Mac's PhoneMediaController. Reads the track and play status and sends
/// volume keys. One UI drops play, pause, next and previous from a device that is not its audio
/// output (see GalaxyCore's PhoneMedia.swift); the Mac sends those over Multi Control, not on Linux yet.
/// The phone must be paired with this computer over Bluetooth classic. Main queue; titles are never logged.
final class PhoneMediaController {
    enum State: Equatable {
        case connecting
        case ready
        case failed(String)
    }

    /// Main queue: the state or the track changed.
    var onChange: (() -> Void)?
    private(set) var state = State.connecting
    private(set) var nowPlaying = NowPlaying()

    private let address: BluetoothAddress
    private var link: SocketLink?
    private var session = PhoneMediaSession()
    private var stopped = false
    private var failures = 0
    private var refresh: DispatchSourceTimer?

    init(address: BluetoothAddress) {
        self.address = address
        open()
    }

    /// Closes the channel for good.
    func stop() {
        stopped = true
        close()
    }

    func press(_ key: AVRCP.Key) { perform(session.press(key)) }

    private func open() {
        guard !stopped, link == nil else { return }
        let address = self.address
        DispatchQueue.global().async {
            let result = Result { try SocketLink.l2cap(address: address, classic: true, psm: AVRCP.psm) }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.stopped else { _ = try? result.get().close(); return }
                self.opened(result)
            }
        }
    }

    private func opened(_ result: Result<SocketLink, Error>) {
        let link: SocketLink
        do { link = try result.get() } catch { return retry(String(describing: error)) }
        log("Controllo multimediale: canale AVRCP aperto.")
        self.link = link
        session = PhoneMediaSession()
        failures = 0
        // A SEQPACKET socket keeps frames apart, so no pacing as on the Mac's byte stream.
        link.start(
            onData: { data in DispatchQueue.main.async { [weak self, weak link] in
                guard let self, let link, link === self.link else { return }
                self.perform(self.session.receive(data))
            } },
            onClose: { reason in DispatchQueue.main.async { [weak self, weak link] in
                guard let self, let link, link === self.link else { return }
                self.close()
                self.retry(reason)
            } }
        )
        set(.ready)
        perform(session.start())
        // The phone sends no position updates while a track plays: ask now and then.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 15, repeating: 15)
        timer.setEventHandler { [weak self] in
            guard let self, self.nowPlaying.isPlaying else { return }
            self.perform(self.session.refresh())
        }
        timer.resume()
        refresh = timer
    }

    private func close() {
        refresh?.cancel()
        refresh = nil
        link?.close()
        link = nil
        if !nowPlaying.isEmpty || nowPlaying.isPlaying {
            nowPlaying = NowPlaying()
            onChange?()
        }
    }

    /// Tries again with a growing delay (5 s up to 2 min): the phone may be out of range.
    private func retry(_ reason: String) {
        guard !stopped else { return }
        failures += 1
        log("Controllo multimediale: canale AVRCP chiuso (\(reason)).")
        set(failures >= 3 ? .failed("\(reason) Se il telefono non è associato a questo computer, associalo nelle impostazioni Bluetooth.") : .connecting)
        DispatchQueue.main.asyncAfter(deadline: .now() + min(120, 5 * pow(2, Double(failures - 1)))) { [weak self] in self?.open() }
    }

    private func set(_ new: State) {
        guard new != state else { return }
        state = new
        onChange?()
    }

    private func perform(_ outputs: [PhoneMediaSession.Output]) {
        for output in outputs {
            switch output {
            case .send(let data):
                // Closing wakes the reader, which reports the close and retries.
                if link?.send(data) == false { link?.close() }
            case .changed(let value):
                nowPlaying = value
                onChange?()
            }
        }
    }
}
