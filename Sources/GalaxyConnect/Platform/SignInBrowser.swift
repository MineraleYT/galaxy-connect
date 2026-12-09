import AppKit
import AuthenticationServices
import IOBluetooth
import GalaxyCore

/// Opens Samsung's login page in the system's secure web sheet.
@MainActor
final class SignInBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func open(_ url: URL) async throws -> URL {
        guard session == nil else { throw GalaxyError.rejected(String(localized: "C'è già un accesso Samsung aperto.")) }
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "ms-app") { [weak self] callback, error in
                Task { @MainActor in
                    guard !finished else { return }
                    finished = true
                    self?.session = nil
                    if let callback {
                        continuation.resume(returning: callback)
                    } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                        continuation.resume(throwing: CancellationError())
                    } else {
                        continuation.resume(throwing: GalaxyError.rejected(String(localized: "L'accesso Samsung non è stato completato.")))
                    }
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start(), !finished {
                finished = true
                self.session = nil
                continuation.resume(throwing: GalaxyError.rejected(String(localized: "macOS non ha aperto la pagina di accesso Samsung.")))
            }
        }
    }

    func cancel() {
        session?.cancel()
        session = nil
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
    }
}

enum MacBluetooth {
    /// This Mac's Bluetooth address; nil when Bluetooth is off or missing.
    static func address() -> BluetoothAddress? {
        guard let text = IOBluetoothHostController.default()?.addressAsString() else { return nil }
        return try? BluetoothAddress(text)
    }
}
