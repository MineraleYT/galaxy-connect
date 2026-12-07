import Foundation
import Crypto
import _CryptoExtras

/// Symmetric primitives used by the MCF protocol.
public enum SessionCrypto {
    /// AES-256-GCM seal; returns ciphertext || 16-byte tag (no nonce prefix).
    public static func gcmSeal(_ plain: Data, key: Data, nonce: Data) throws -> Data {
        guard key.count == 32, nonce.count == 12 else { throw GalaxyError.crypto("Invalid AES-GCM parameters.") }
        let box = try AES.GCM.seal(plain, using: SymmetricKey(data: key), nonce: AES.GCM.Nonce(data: nonce))
        // Rebase to index 0: slices keep their parent's indices.
        return Data(box.ciphertext) + Data(box.tag)
    }

    public static func gcmOpen(_ sealed: Data, key: Data, nonce: Data) throws -> Data {
        guard key.count == 32, nonce.count == 12, sealed.count >= 16 else { throw GalaxyError.crypto("Invalid AES-GCM ciphertext.") }
        do {
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce), ciphertext: sealed.dropLast(16), tag: sealed.suffix(16))
            return Data(try AES.GCM.open(box, using: SymmetricKey(data: key)))
        } catch {
            throw GalaxyError.crypto("The message could not be authenticated.")
        }
    }

    /// AES-256-CBC with PKCS#7, random IV prepended to the output.
    public static func cbcEncrypt(_ plain: Data, key: Data, iv: Data? = nil) throws -> Data {
        guard key.count == 32 else { throw GalaxyError.crypto("Invalid session key.") }
        let ivBytes = iv ?? randomBytes(16)
        guard ivBytes.count == 16 else { throw GalaxyError.crypto("Invalid IV.") }
        let sealed = try AES._CBC.encrypt(plain, using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: ivBytes))
        return Data(ivBytes) + Data(sealed)
    }

    /// Reverses `cbcEncrypt`: expects IV || ciphertext.
    public static func cbcDecrypt(_ data: Data, key: Data) throws -> Data {
        guard key.count == 32, data.count >= 32, (data.count - 16) % 16 == 0 else { throw GalaxyError.crypto("Invalid session ciphertext.") }
        do {
            return Data(try AES._CBC.decrypt(data.dropFirst(16), using: SymmetricKey(data: key), iv: AES._CBC.IV(ivBytes: data.prefix(16))))
        } catch {
            throw GalaxyError.crypto("Session decryption failed.")
        }
    }

    public static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    public static func randomBytes(_ count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
    }
}
