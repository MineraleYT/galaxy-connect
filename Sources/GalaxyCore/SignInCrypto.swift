import Foundation
import Crypto
import _CryptoExtras

/// Cryptography used by Samsung's account SDK sign-in flow.
/// Format documented by galaxy-continuity-mac and samsung-re-health (MIT), see NOTICE.md.
public enum SignInCrypto {
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// PKCE S256 challenge for a verifier.
    public static func pkceChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    public static func randomURLSafe(bytes: Int) -> String { base64URL(SessionCrypto.randomBytes(bytes)) }

    /// Callback values are hex(AES-128-ECB(PKCS#7)) keyed by the first 16
    /// bytes of `key` (zero padded).
    public static func decryptCallback(_ hex: String, key: String) throws -> String {
        guard hex.count <= 32_768, hex.count % 32 == 0, !hex.isEmpty else { throw GalaxyError.malformed("Invalid sign-in callback.") }
        let bytes = try hexBytes(hex)
        var secret = Array(key.utf8.prefix(16))
        secret += [UInt8](repeating: 0, count: 16 - secret.count)
        let symmetric = SymmetricKey(data: secret)
        // ECB = independent single-block CBC decryptions with a zero IV.
        var plain: [UInt8] = []
        let zeroIV = try AES._CBC.IV(ivBytes: [UInt8](repeating: 0, count: 16))
        for start in stride(from: 0, to: bytes.count, by: 16) {
            plain += try AES._CBC.decrypt(bytes[start..<start + 16], using: symmetric, iv: zeroIV, noPadding: true)
        }
        guard let pad = plain.last, (1...16).contains(pad), plain.suffix(Int(pad)).allSatisfy({ $0 == pad }) else {
            throw GalaxyError.malformed("Invalid sign-in callback padding.")
        }
        guard let text = String(bytes: plain.dropLast(Int(pad)), encoding: .utf8) else { throw GalaxyError.malformed("Unreadable sign-in callback.") }
        return text
    }

    /// Test helper and documentation of the format: the inverse of `decryptCallback`.
    static func encryptCallback(_ text: String, key: String) throws -> String {
        var secret = Array(key.utf8.prefix(16))
        secret += [UInt8](repeating: 0, count: 16 - secret.count)
        var plain = Array(text.utf8)
        let pad = 16 - plain.count % 16
        plain += [UInt8](repeating: UInt8(pad), count: pad)
        let zeroIV = try AES._CBC.IV(ivBytes: [UInt8](repeating: 0, count: 16))
        var out: [UInt8] = []
        for start in stride(from: 0, to: plain.count, by: 16) {
            out += try AES._CBC.encrypt(plain[start..<start + 16], using: SymmetricKey(data: secret), iv: zeroIV, noPadding: true)
        }
        return out.hexString
    }

    /// The `svcParam` envelope: JSON payload AES-128-CBC encrypted with a
    /// PBKDF2 key, that key RSA(PKCS#1 v1.5)-encrypted to Samsung's public key.
    public static func envelope(_ payload: [String: String], iterations: Int, publicKeyBase64: String) throws -> String {
        guard (1...1_000_000).contains(iterations), let der = Data(base64Encoded: publicKeyBase64) else {
            throw GalaxyError.malformed("Samsung returned invalid sign-in key material.")
        }
        let password = Data(SHA256.hash(data: Data(String(iterations).utf8))).base64EncodedString()
        let salt = SessionCrypto.randomBytes(16)
        let key = try KDF.Insecure.PBKDF2.deriveKey(from: Data(password.utf8), salt: salt, using: .sha256,
                                                     outputByteCount: 16, unsafeUncheckedRounds: iterations)
        let keyBytes = key.withUnsafeBytes { Data($0) }
        let rsa = try _RSA.Encryption.PublicKey(unsafeDERRepresentation: der)
        let encryptedKey = try rsa.encrypt(Data(keyBytes.base64EncodedString().utf8), padding: ._WEAK_AND_INSECURE_PKCS_V1_5)
        let iv = SessionCrypto.randomBytes(16)
        let json = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        let encrypted = try AES._CBC.encrypt(json, using: key, iv: AES._CBC.IV(ivBytes: iv))
        let envelope = [
            "chkDoNum": String(iterations),
            "svcEncParam": encrypted.base64EncodedString(),
            "svcEncKY": encryptedKey.base64EncodedString(),
            "svcEncIV": iv.hexString,
        ]
        return try JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys]).base64EncodedString()
    }

    /// Installation identifiers sent to Samsung Cloud: PBKDF2-SHA1, salt "smcfcore", 30 rounds.
    public static func installationIdentifier(_ text: String) throws -> String {
        let key = try KDF.Insecure.PBKDF2.deriveKey(from: Data(text.utf8), salt: Data("smcfcore".utf8), using: .insecureSHA1,
                                                     outputByteCount: 16, unsafeUncheckedRounds: 30)
        return key.withUnsafeBytes { $0.hexString }
    }

    static func hexBytes(_ hex: String) throws -> [UInt8] {
        // Checked here because `UInt8(_:radix:)` also takes a sign: "+f" would be 15.
        guard hex.count % 2 == 0, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw GalaxyError.malformed("Invalid hex.") }
        var out: [UInt8] = []
        out.reserveCapacity(hex.count / 2)
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let byte = UInt8(hex[i..<j], radix: 16) else { throw GalaxyError.malformed("Invalid hex.") }
            out.append(byte)
            i = j
        }
        return out
    }
}

extension Sequence<UInt8> {
    /// Lower-case hex, two digits a byte. The SDK handshake and the LAN record use `uppercased()`.
    public var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

/// PKCS#10 certificate request in the subject layout Samsung expects.
public enum CertificateRequest {
    public static func make(commonName: String) throws -> (csr: Data, privateKey: Data) {
        guard !commonName.isEmpty, commonName.utf8.count < 256 else { throw GalaxyError.malformed("Invalid registration identifier.") }
        let key = try _RSA.Signing.PrivateKey(keySize: .bits2048)
        let rsaAlgorithm = der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 1, 1]) + der(0x05, []))
        let sha256WithRSA = der(0x30, der(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 1, 11]) + der(0x05, []))
        func attribute(_ oid: [UInt8], _ text: String, tag: UInt8 = 0x0C) -> [UInt8] {
            der(0x31, der(0x30, der(0x06, oid) + der(tag, Array(text.utf8))))
        }
        let subject = der(0x30,
            attribute([0x55, 4, 3], commonName)
            + attribute([0x55, 4, 10], "Samsung Electronics")
            + attribute([0x55, 4, 11], "CSP")
            + attribute([0x55, 4, 7], "")
            + attribute([0x55, 4, 8], "")
            + attribute([0x55, 4, 6], "KR", tag: 0x13)
            + attribute([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 1, 9, 1], "", tag: 0x16))
        let spki = der(0x30, rsaAlgorithm + der(0x03, [0] + Array(key.publicKey.pkcs1DERRepresentation)))
        let info = der(0x30, der(0x02, [0]) + subject + spki + der(0xA0, []))
        let signature = try key.signature(for: Data(info), padding: .insecurePKCS1v1_5)
        let csr = der(0x30, info + sha256WithRSA + der(0x03, [0] + Array(signature.rawRepresentation)))
        return (Data(csr), key.derRepresentation)
    }

    static func der(_ tag: UInt8, _ value: [UInt8]) -> [UInt8] {
        var length: [UInt8]
        if value.count < 128 {
            length = [UInt8(value.count)]
        } else {
            var n = value.count
            var bytes: [UInt8] = []
            while n > 0 { bytes.insert(UInt8(n & 0xFF), at: 0); n >>= 8 }
            length = [0x80 | UInt8(bytes.count)] + bytes
        }
        return [tag] + length + value
    }
}
