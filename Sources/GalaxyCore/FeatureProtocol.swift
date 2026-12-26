import Foundation
import Crypto

/// Samsung SDK features (Multi Control = 1, Storage Share = 10) run on their
/// own TCP socket, set up over the command channel:
///
/// 1. handler 6 / command 1 request: `[app, 12, 30, 21]` + JSON with our networks
/// 2. response `[app, 12, 1]` + JSON `{IP, PT}`: connect there
/// 3. SDK handshake (types 3/4/5): nonces exchanged as AES-CBC JSON
/// 4. data packets: type 11, AES-CBC with the negotiated fixed IV
///
/// The app key is SHA-256 of the command session key with its first byte
/// increased by the app id. Documented by galaxy-continuity-mac (MIT).
public enum FeatureProtocol {
    public static let dataType: UInt64 = 11
    /// Streaming commands (Camera Share's RTSP negotiation) share the socket as type 10.
    public static let streamCommandType: UInt64 = 10

    public static func appKey(sessionKey: Data, appID: UInt8) throws -> Data {
        guard sessionKey.count == 32 else { throw GalaxyError.crypto("Invalid session key.") }
        var material = [UInt8](sessionKey)
        material[0] = material[0] &+ appID
        return Data(SHA256.hash(data: material))
    }

    public static func request(appID: UInt8, local: BluetoothAddress, networks: [ClipboardData.Network], sdkPort: UInt16, commandPort: UInt16) throws -> Command {
        let object: [String: Any] = ["ID": local.description, "IP": "", "PT": Int(sdkPort), "SKCF": false,
                                     "ARRAY": networks.map { $0.json(port: commandPort) }, "NET_ARRAY": [Any]()]
        return Command(id: 1, kind: .request, payload: Data([appID, 12, 30, 21]) + (try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])))
    }

    public enum Reply: Equatable, Sendable {
        case endpoint(ip: String, port: UInt16)
        case refused(String)
    }

    static let reasons: [UInt8: String] = [
        2: "servizio del telefono non disponibile", 3: "telefono occupato", 4: "sessione non disponibile",
        5: "rete non disponibile", 6: "dispositivi su reti diverse", 7: "dispositivo non trovato",
        8: "già connesso", 9: "un'altra connessione è attiva", 10: "rete limitata",
        12: "connessione non disponibile", 13: "serve il permesso di posizione sul telefono",
    ]

    /// Code 4 also means that the feature's app on the device has no listener,
    /// which happens when the user switched the feature off in its settings.
    static func reason(_ code: UInt8, appID: UInt8) -> String {
        if code == 4 {
            switch appID {
            case 10: return "attiva Condivisione archiviazione sul dispositivo (Impostazioni > Dispositivi connessi)"
            case 6: return "attiva Condivisione fotocamera sul telefono (Impostazioni > Dispositivi connessi)"
            default: break
            }
        }
        return reasons[code] ?? "codice \(code)"
    }

    /// Parses a handler 6 / command 1 response for `appID`; nil if it is for another app.
    public static func reply(_ command: Command, appID: UInt8) -> Reply? {
        let bytes = [UInt8](command.payload)
        guard command.id == 1, command.kind == Command.Kind.response.rawValue, bytes.count >= 3, bytes[0] == appID, bytes[1] == 12 else { return nil }
        guard bytes[2] == 1 else { return .refused(reason(bytes[2], appID: appID)) }
        guard let json = (try? JSONSerialization.jsonObject(with: Data(bytes.dropFirst(3)))) as? [String: Any],
              let ip = json["IP"] as? String, IPv4.isLocalNetwork(ip),
              let raw = json["PT"] as? Int, let port = UInt16(exactly: raw), port > 0 else {
            return .refused("indirizzo non valido")
        }
        return .endpoint(ip: ip, port: port)
    }

    /// The SDK handshake, Mac side as connector (the phone sends 3 first).
    public struct Handshake: Sendable {
        let key: Data
        let localNonce: Data

        public init(appKey: Data, nonce: Data = SessionCrypto.randomBytes(16)) {
            key = appKey
            localNonce = nonce
        }

        /// Reply to the phone's type-3 packet with our type-4 packet.
        public func answer(_ hello: CommandPacket) throws -> CommandPacket {
            let json = try open(hello, type: 3)
            guard let text = json["NE"] as? String, let nonce = try? SignInCrypto.hexBytes(text), nonce.count == 16 else {
                throw GalaxyError.rejected("Nonce della funzione non valido.")
            }
            return try seal(4, [
                "NE": hex(localNonce), "HNE": hex(Data(SHA256.hash(data: Data(nonce)))),
                "LUP": 0, "TT": 1102, "DT": 11, "ET": 0, "ST": 21,
            ])
        }

        /// Verify the phone's type-5 packet. The channel's IV is our own nonce.
        public func finish(_ packet: CommandPacket) throws -> Channel {
            let json = try open(packet, type: 5)
            guard let proof = json["HNE"] as? String, (try? SignInCrypto.hexBytes(proof)) == [UInt8](SHA256.hash(data: localNonce)) else {
                throw GalaxyError.rejected("La prova del telefono non corrisponde.")
            }
            guard json["TT"] as? Int == 1102, json["DT"] as? Int == 11, [0, 1].contains(json["ET"] as? Int ?? -1) else {
                throw GalaxyError.rejected("Modalità della funzione non supportata.")
            }
            return Channel(key: key, iv: localNonce)
        }

        func open(_ packet: CommandPacket, type: UInt64) throws -> [String: Any] {
            guard packet.handler == type,
                  let json = try JSONSerialization.jsonObject(with: SessionCrypto.cbcDecrypt(packet.body, key: key)) as? [String: Any] else {
                throw GalaxyError.malformed("Pacchetto di autenticazione non valido.")
            }
            return json
        }

        func seal(_ type: UInt64, _ object: [String: Any]) throws -> CommandPacket {
            CommandPacket(handler: type, body: try SessionCrypto.cbcEncrypt(JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), key: key))
        }

        func hex(_ data: Data) -> String { data.map { String(format: "%02X", $0) }.joined() }
    }

    /// The SDK handshake when the phone connects to us: we send 3, it answers 4, we finish with 5.
    public struct AcceptorHandshake: Sendable {
        let key: Data
        let localNonce: Data

        public init(appKey: Data, nonce: Data = SessionCrypto.randomBytes(16)) {
            key = appKey
            localNonce = nonce
        }

        public func hello() throws -> CommandPacket {
            try Handshake(appKey: key).seal(3, ["NE": localNonce.map { String(format: "%02X", $0) }.joined()])
        }

        /// Verify the phone's type-4 packet and make our type-5 one. The channel's IV is the phone's nonce.
        public func finish(_ ack: CommandPacket) throws -> (CommandPacket, Channel) {
            let helper = Handshake(appKey: key)
            let json = try helper.open(ack, type: 4)
            guard let text = json["NE"] as? String, let nonce = try? SignInCrypto.hexBytes(text), nonce.count == 16,
                  (try? SignInCrypto.hexBytes(json["HNE"] as? String ?? "")) == [UInt8](SHA256.hash(data: localNonce)),
                  let traffic = json["TT"] as? Int, [1100, 1101, 1102].contains(traffic),
                  json["DT"] as? Int == 11, [0, 1].contains(json["ET"] as? Int ?? -1) else {
                throw GalaxyError.rejected("Handshake della funzione rifiutato.")
            }
            let fin = try helper.seal(5, ["HNE": helper.hex(Data(SHA256.hash(data: Data(nonce)))), "LUP": 0, "TT": traffic, "DT": 11, "ET": 0, "ST": 21])
            return (fin, Channel(key: key, iv: Data(nonce)))
        }
    }

    /// Data packets after the handshake: CBC with the fixed negotiated IV, no IV prefix.
    public struct Channel: Sendable {
        let key: Data
        let iv: Data
        private var sequence: UInt64 = 0

        public init(key: Data, iv: Data) {
            self.key = key
            self.iv = iv
        }

        public mutating func seal(_ data: Data, type: UInt64 = FeatureProtocol.dataType) throws -> CommandPacket {
            guard data.count <= 1 << 20 else { throw GalaxyError.malformed("Messaggio troppo grande.") }
            let sealed = try SessionCrypto.cbcEncrypt(data, key: key, iv: iv)
            // Streaming commands go out with sequence 0, like the phone's.
            guard type == FeatureProtocol.dataType else { return CommandPacket(handler: type, sequence: 0, body: Data(sealed.dropFirst(16))) }
            // The phone tracks sequences 1...127 and drops anything else.
            sequence = sequence >= 127 ? 1 : sequence + 1
            return CommandPacket(handler: type, sequence: sequence, body: Data(sealed.dropFirst(16)))
        }

        /// Decrypts a data (11) or streaming command (10) packet.
        public func open(_ packet: CommandPacket) throws -> Data {
            guard packet.handler == FeatureProtocol.dataType || packet.handler == FeatureProtocol.streamCommandType else {
                throw GalaxyError.malformed("Pacchetto della funzione inatteso.")
            }
            return try SessionCrypto.cbcDecrypt(iv + packet.body, key: key)
        }
    }
}

/// Storage Share (app 10): `#`-separated text messages that ask the phone to
/// start its SMB server and hand out temporary credentials.
public struct StorageShareSession: Sendable {
    public static let appID: UInt8 = 10

    public struct Credentials: Decodable, Equatable, Sendable {
        public struct Login: Decodable, Equatable, Sendable { public let user: String; public let password: String }
        public let permissionStatus: String
        public let resource: String?
        public let ip: String?
        public let credentials: Login?
    }

    public enum Output: Equatable, Sendable {
        case send(String)
        case status(String)
        case mount(ip: String, share: String, user: String, password: String)
        case unmountRequested
        case retryStatusLater
    }

    let clientName: String
    let phoneIP: String
    private var requested = false
    private var mounting = false

    public init(clientName: String, phoneIP: String) {
        self.clientName = clientName
        self.phoneIP = phoneIP
    }

    public static let start = "smbServerStatusReq"
    public static let keepAlive = "sessionKeepAliveReq"

    public mutating func receive(_ data: Data) throws -> [Output] {
        guard data.count < 65_536, let text = String(data: data, encoding: .utf8) else { throw GalaxyError.malformed("Messaggio Storage Share non valido.") }
        let parts = text.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)
        let name = String(parts[0]), body = parts.count > 1 ? String(parts[1]) : ""
        switch name {
        case "sessionKeepAliveReq":
            return [.send("sessionKeepAliveResp")]
        case "smbServerStatusReq":
            // We never share Mac files with the phone.
            return [.send("smbServerStatusResp#stopped")]
        case "smbGetCredentialsReq":
            return [.send("smbGetCredentialsResp#" + #"{"permissionStatus":"permissionRejected"}"#)]
        case "smbServerStatusResp":
            if body == "stopping" { return [.status("Aspetto che il telefono chiuda la sessione precedente…"), .retryStatusLater] }
            guard !requested else { return [] }
            requested = true
            return [.send("smbGetCredentialsReq#" + clientName), .status("Consenti l'accesso sul telefono quando te lo chiede.")]
        case "smbGetCredentialsResp":
            let value = try JSONDecoder().decode(Credentials.self, from: Data(body.utf8))
            switch value.permissionStatus {
            case "permissionRequested":
                return [.status("Conferma l'accesso ai file sul telefono…")]
            case "permissionRejected":
                return [.status("Accesso ai file rifiutato sul telefono.")]
            case "permissionAllowed":
                guard !mounting else { return [] }   // phones can repeat the grant
                guard let ip = value.ip, ip == phoneIP,
                      let share = value.resource, !share.isEmpty, share.count <= 255,
                      !share.contains("/"), !share.contains("\\"), share != ".", share != "..",
                      let login = value.credentials, !login.user.isEmpty, login.user.count <= 255, login.password.count <= 1024 else {
                    throw GalaxyError.rejected("Il telefono ha inviato dati di accesso non validi.")
                }
                mounting = true
                return [.mount(ip: ip, share: share, user: login.user, password: login.password)]
            default:
                throw GalaxyError.rejected("Risposta Storage Share inattesa.")
            }
        case "smbUnmountReq":
            return [.unmountRequested]
        default:
            return []
        }
    }

    public mutating func mountFinished(success: Bool) -> [Output] {
        if !success { mounting = false }
        return success ? [.send("smbClientConnectionStatus#success"), .send("smbStorageCapacityReq")] : [.send("smbClientConnectionStatus#failed")]
    }
}
