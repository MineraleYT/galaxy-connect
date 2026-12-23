import Foundation
import CoreWLAN
import CoreLocation
import GalaxyCore

/// Joins the phone's hotspot with the credentials it sent.
/// No system modification: plain CoreWLAN association. macOS requires
/// Location permission to scan for Wi-Fi networks by name.
@MainActor
final class HotspotJoiner: NSObject, CLLocationManagerDelegate {
    private var location: CLLocationManager?
    /// The Location prompt's answer. A second join while the prompt shows ends
    /// the first one's wait instead of leaving it hanging.
    private let permission = PendingAnswer()
    /// macOS can't stop an association half way: one the user cancelled is left again.
    private let association = UndoableWork()

    func join(_ credentials: AutoHotspot.Credentials) async throws {
        guard credentials.usable, let ssid = credentials.ssid, let password = credentials.password else {
            throw GalaxyError.rejected(Self.failureText(credentials.mhsfailed_reason))
        }
        try await requestLocation()
        guard let interface = CWWiFiClient.shared().interface() else {
            throw GalaxyError.rejected(String(localized: "Questo Mac non ha un'interfaccia Wi‑Fi disponibile."))
        }
        if !interface.powerOn() {
            // Turn Wi-Fi on for the user, then give it a moment to come up.
            try? interface.setPower(true)
            for _ in 0..<30 where !interface.powerOn() { try await Task.sleep(for: .milliseconds(200)) }
            guard interface.powerOn() else {
                throw GalaxyError.rejected(String(localized: "Non riesco ad accendere il Wi‑Fi del Mac. Accendilo dal Centro di controllo e riprova."))
            }
            try await Task.sleep(for: .seconds(1))
        }
        await association.settled()
        if interface.ssid() == ssid { return }
        // The phone just turned the hotspot on: give its radio a head start.
        try await Task.sleep(for: .milliseconds(600))
        var lastError: Error = GalaxyError.rejected(String(localized: "Non trovo la rete del telefono."))
        for _ in 0..<16 {
            try Task.checkCancellation()
            do {
                try await association.run({
                    try Self.associate(interface: interface, ssid: ssid, password: password)
                }, undo: { leave(ssid) })
                return
            } catch {
                try Task.checkCancellation()
                lastError = (error as NSError).domain == "com.apple.wifi.request.error"
                    ? GalaxyError.rejected(String(localized: "macOS non è riuscito a collegarsi alla rete del telefono. Riprova tra qualche secondo."))
                    : error
                try await Task.sleep(for: .milliseconds(450))
            }
        }
        throw lastError
    }

    /// Leaves `ssid` if this Mac is still on it; a network the user has since
    /// switched to is left alone.
    func leave(_ ssid: String) {
        guard let interface = CWWiFiClient.shared().interface(), interface.ssid() == ssid else { return }
        interface.disassociate()
    }

    nonisolated private static func associate(interface: CWInterface, ssid: String, password: String) throws {
        if interface.ssid() == ssid { return }
        let networks = try interface.scanForNetworks(withSSID: Data(ssid.utf8))
        guard let network = networks.filter({ $0.ssid == ssid }).max(by: { $0.rssiValue < $1.rssiValue }) else {
            throw GalaxyError.rejected(String(localized: "Il telefono ha acceso l'hotspot, ma il Mac non vede ancora la rete."))
        }
        try Task.checkCancellation()
        do {
            try interface.associate(to: network, password: password)
        } catch {
            // macOS auto-join may be associating at the same time.
            if waitFor(ssid, on: interface, seconds: 2) { return }
            throw GalaxyError.rejected(String(localized: "Collegamento all'hotspot non riuscito."))
        }
        guard waitFor(ssid, on: interface, seconds: 3) else { throw GalaxyError.rejected(String(localized: "Collegamento all'hotspot non completato.")) }
    }

    nonisolated private static func waitFor(_ ssid: String, on interface: CWInterface, seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while interface.ssid() != ssid && Date() < deadline { Thread.sleep(forTimeInterval: 0.1) }
        return interface.ssid() == ssid
    }

    static func failureText(_ reason: Int?) -> String {
        switch reason {
        case -6: String(localized: "Attiva \"Hotspot automatico\" sul telefono: Impostazioni > Connessioni > Hotspot mobile e tethering.")
        default: String(localized: "Il telefono non ha attivato l'hotspot.")
        }
    }

    // MARK: Location permission

    private func requestLocation() async throws {
        let manager = location ?? CLLocationManager()
        location = manager
        manager.delegate = self
        if manager.authorizationStatus == .notDetermined {
            try await permission.wait { manager.requestWhenInUseAuthorization() }
        }
        guard manager.authorizationStatus == .authorizedAlways else {
            throw GalaxyError.rejected(String(localized: "Consenti la posizione a Galaxy Connect in Impostazioni di Sistema > Privacy e sicurezza > Localizzazione. macOS la richiede per trovare le reti Wi‑Fi."))
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            guard status != .notDetermined else { return }
            permission.answer(status == .authorizedAlways ? .success(())
                : .failure(GalaxyError.rejected(String(localized: "Senza la posizione macOS non permette di cercare la rete del telefono."))))
        }
    }
}
