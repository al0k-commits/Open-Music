import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/**
 * Listen Together on iOS: one phone's part in a room that Android, the
 * desktop and the web player also sit in.
 *
 * The room is named by a 12-character code. Everything else comes from it:
 * the tag the messages are filed under, and the key the lobby is sealed with.
 * The host makes a separate room key and hands it, sealed for each phone's
 * own key, to the people it lets in, so knowing the code alone can knock but
 * not listen. Nothing here trusts a third-party relay with the contents: the
 * Supabase Realtime channel only moves ciphertext.
 *
 * This file mirrors `core/.../together/RoomSession.kt` message for message,
 * so an iPhone, an Android phone and a computer in the same room follow each
 * other exactly. Its crypto lives behind [TogetherCrypto] so the package
 * builds and its tests run on Linux, where CryptoKit doesn't exist.
 */

// MARK: - Hashing

/// SHA-256, so room tags and event ids are the same on every platform.
public enum TogetherHash {
    public static func sha256(_ data: Data) -> Data {
        var h: [UInt32] = [
            0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a,
            0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19,
        ]
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xff))
        }
        var w = [UInt32](repeating: 0, count: 64)
        var offset = 0
        while offset < message.count {
            for i in 0..<16 {
                let j = offset + i * 4
                w[i] = (UInt32(message[j]) << 24) | (UInt32(message[j + 1]) << 16)
                    | (UInt32(message[j + 2]) << 8) | UInt32(message[j + 3])
            }
            for i in 16..<64 {
                let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
                let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
                w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
            }
            var a = h[0], b = h[1], c = h[2], d = h[3]
            var e = h[4], f = h[5], g = h[6], hh = h[7]
            for i in 0..<64 {
                let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
                let ch = (e & f) ^ (~e & g)
                let temp1 = hh &+ s1 &+ ch &+ Self.k[i] &+ w[i]
                let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
                let maj = (a & b) ^ (a & c) ^ (b & c)
                let temp2 = s0 &+ maj
                hh = g; g = f; f = e; e = d &+ temp1
                d = c; c = b; b = a; a = temp1 &+ temp2
            }
            h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d
            h[4] = h[4] &+ e; h[5] = h[5] &+ f; h[6] = h[6] &+ g; h[7] = h[7] &+ hh
            offset += 64
        }
        var out = Data()
        for word in h {
            out.append(UInt8((word >> 24) & 0xff))
            out.append(UInt8((word >> 16) & 0xff))
            out.append(UInt8((word >> 8) & 0xff))
            out.append(UInt8(word & 0xff))
        }
        return out
    }

    public static func sha256(_ text: String) -> Data { sha256(Data(text.utf8)) }

    public static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    public static func data(hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0 else { return nil }
        var out = Data(capacity: clean.count / 2)
        var index = clean.startIndex
        while index < clean.endIndex {
            let next = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<next], radix: 16) else { return nil }
            out.append(byte)
            index = next
        }
        return out
    }

    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
    ]

    private static func rotr(_ value: UInt32, _ count: UInt32) -> UInt32 {
        (value >> count) | (value << (32 - count))
    }
}

// MARK: - Room code

/**
 * A room's 12-character code, like K7QX-M2PA-9DTE. Everything else comes
 * from it: the tag the room's messages are filed under, and the key the
 * lobby is sealed with. Same alphabet, length and derivation as Android.
 */
public struct TogetherCode: Hashable, Sendable {
    public static let alphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"
    public static let length = 12

    public let raw: String

    public init?(raw: String) {
        let cleaned = raw.uppercased().filter { $0.isLetter || $0.isNumber }
        guard cleaned.count == Self.length, cleaned.allSatisfy({ Self.alphabet.contains($0) }) else { return nil }
        self.raw = cleaned
    }

    /// "K7QX-M2PA-9DTE"
    public var pretty: String {
        stride(from: 0, to: raw.count, by: 4).map { offset in
            let start = raw.index(raw.startIndex, offsetBy: offset)
            let end = raw.index(start, offsetBy: min(4, raw.count - offset))
            return String(raw[start..<end])
        }.joined(separator: "-")
    }

    /// What the room's events are filed under; reveals nothing about the code.
    public var tag: String {
        String(TogetherHash.hex(TogetherHash.sha256("opentune/together/tag/\(raw)")).prefix(32))
    }

    /// A link that opens the room in OpenMusic on any platform.
    public var appLink: String { "openmusic://together?code=\(raw)" }
    public var link: String { "https://al0k-commits.github.io/Open-Music/together/#code=\(raw)" }

    /// A new random code, from the alphabet with no 0/O or 1/I to misread.
    public static func generate() -> TogetherCode {
        var generator = SystemRandomNumberGenerator()
        let alphabet = Array(Self.alphabet)
        let letters = (0..<length).map { _ in alphabet[Int.random(in: 0..<alphabet.count, using: &generator)] }
        return TogetherCode(raw: String(letters))!
    }

    /// A code typed or pasted in any form ("k7qx m2pa-9dte", or inside a link).
    public static func parse(_ text: String?) -> TogetherCode? {
        guard var value = text?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        if let url = URL(string: value), let scheme = url.scheme?.lowercased() {
            switch scheme {
            case "openmusic", "opentune":
                guard url.host == "together" else { return nil }
                if scheme == "openmusic",
                   let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                       .queryItems?.first(where: { $0.name == "code" })?.value {
                    value = code
                } else {
                    value = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                }
            case "https":
                guard url.host == "al0k-commits.github.io",
                      url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "Open-Music/together",
                      let fragment = url.fragment,
                      fragment.hasPrefix("code=")
                else { return nil }
                value = String(fragment.dropFirst("code=".count))
            default:
                return nil
            }
        }
        guard value.range(of: #"^[A-Za-z0-9\s-]+$"#, options: .regularExpression) != nil else { return nil }
        return TogetherCode(raw: value)
    }

    /// A valid invite link or printed code in a shared message.
    public static func find(_ text: String?) -> TogetherCode? {
        guard let text else { return nil }
        let pattern = #"(?:https://|opentune://|openmusic://)\S+"#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let range = Range(match.range, in: text) else { continue }
                let candidate = String(text[range])
                    .trimmingCharacters(in: CharacterSet(charactersIn: ".,)"))
                if let code = parse(candidate) { return code }
            }
        }
        let group = "[\(Self.alphabet)]{4}"
        let printed = #"\b\#(group)-\#(group)-\#(group)\b"#
        if let regex = try? NSRegularExpression(pattern: printed, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
           let range = Range(match.range, in: text) {
            return parse(String(text[range]))
        }
        return nil
    }
}

// MARK: - Crypto

/** A phone's own key in a room: P-256, so the key handoff works with Android. */
public struct TogetherIdentity: Sendable {
    public let secret: Data
    public let point: Data
    public let compressed: Data

    public init(secret: Data, point: Data, compressed: Data) {
        self.secret = secret
        self.point = point
        self.compressed = compressed
    }

    /// What the room knows this phone as, and what other phones seal to.
    public var id: String { TogetherHash.hex(compressed) }

    /// What goes in [TogetherMsg.hello]: the uncompressed point, base64.
    public var handoff: String { point.base64EncodedString() }
}

/**
 * The cipher the room needs. CryptoKit does it on Apple platforms; the
 * passthrough one (below) exists so this file's logic is testable on Linux.
 */
public protocol TogetherCrypto: Sendable {
    func newIdentity() -> TogetherIdentity
    /// PBKDF2-HMAC-SHA256 of the room code: 40,000 rounds, 32 bytes.
    func codeKey(_ raw: String) -> Data?
    func randomKey() -> Data
    /// AES-256-GCM: base64(iv || ciphertext || tag), with [aad] bound in.
    func seal(_ plain: String, key: Data, aad: String) -> String?
    func open(_ sealed: String, key: Data, aad: String) -> String?
    /// [key] sealed for [recipient]'s uncompressed P-256 point, with a throwaway pair.
    func wrap(key: Data, aad: String, to recipient: Data, identity: TogetherIdentity) -> (wrapped: String, ephemeral: Data)?
    func unwrap(_ wrapped: String, aad: String, ephemeral: Data, identity: TogetherIdentity) -> Data?
}

/// The marker a P-256-wrapped room key carries, as on Android.
public let togetherP256Header = "p256:"

#if canImport(CryptoKit)
import CryptoKit

/** CryptoKit: what the app itself uses. */
public struct AppleTogetherCrypto: TogetherCrypto {
    public init() {}

    public func newIdentity() -> TogetherIdentity {
        let key = P256.KeyAgreement.PrivateKey()
        return TogetherIdentity(
            secret: key.rawRepresentation,
            point: key.publicKey.x963Representation,
            compressed: key.publicKey.compressedRepresentation
        )
    }

    /// PBKDF2-HMAC-SHA256, as Android's `PBEKeySpec` derives it: 40,000 rounds.
    public func codeKey(_ raw: String) -> Data? {
        let password = SymmetricKey(data: Data(raw.utf8))
        var block = Data("opentune/together/key".utf8)
        block.append(contentsOf: [0, 0, 0, 1])
        var u = Data(HMAC<SHA256>.authenticationCode(for: block, using: password))
        var derived = u
        for _ in 1..<40_000 {
            u = Data(HMAC<SHA256>.authenticationCode(for: u, using: password))
            for i in derived.indices { derived[i] ^= u[i] }
        }
        return derived
    }

    public func randomKey() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    public func seal(_ plain: String, key: Data, aad: String) -> String? {
        guard let symmetric = try? SymmetricKey(data: key),
              let sealed = try? AES.GCM.seal(Data(plain.utf8), using: symmetric, authenticating: Data(aad.utf8))
        else { return nil }
        var out = Data(sealed.nonce)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out.base64EncodedString()
    }

    public func open(_ sealed: String, key: Data, aad: String) -> String? {
        guard let all = Data(base64Encoded: sealed), all.count > 12 + 16,
              let symmetric = try? SymmetricKey(data: key)
        else { return nil }
        let nonce = all.prefix(12)
        let body = all.dropFirst(12)
        let ciphertext = body.dropLast(16)
        let tag = body.suffix(16)
        guard let nonce = try? AES.GCM.Nonce(data: Data(nonce)),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: Data(ciphertext), tag: Data(tag)),
              let plain = try? AES.GCM.open(box, using: symmetric, authenticating: Data(aad.utf8))
        else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    public func wrap(key: Data, aad: String, to recipient: Data, identity: TogetherIdentity) -> (wrapped: String, ephemeral: Data)? {
        guard let publicKey = try? P256.KeyAgreement.PublicKey(x963Representation: recipient) else { return nil }
        let ephemeral = P256.KeyAgreement.PrivateKey()
        guard let shared = try? ephemeral.sharedSecretFromKeyAgreement(with: publicKey) else { return nil }
        let aes = sharedKey(shared)
        let body = key.base64EncodedString()
        guard let sealed = seal(body, key: aes, aad: aad) else { return nil }
        return (togetherP256Header + sealed, ephemeral.publicKey.x963Representation)
    }

    public func unwrap(_ wrapped: String, aad: String, ephemeral: Data, identity: TogetherIdentity) -> Data? {
        guard wrapped.hasPrefix(togetherP256Header),
              let privateKey = try? P256.KeyAgreement.PrivateKey(rawRepresentation: identity.secret),
              let point = try? P256.KeyAgreement.PublicKey(x963Representation: ephemeral),
              let shared = try? privateKey.sharedSecretFromKeyAgreement(with: point)
        else { return nil }
        let aes = sharedKey(shared)
        guard let body = open(String(wrapped.dropFirst(togetherP256Header.count)), key: aes, aad: aad),
              let key = Data(base64Encoded: body), key.count == 32
        else { return nil }
        return key
    }

    /// SHA-256("opentune/together/admit/p256" + shared X), as Android derives it.
    private func sharedKey(_ shared: SharedSecret) -> Data {
        let raw = shared.withUnsafeBytes { Data($0) }
        let digest = TogetherHash.sha256(Data("opentune/together/admit/p256".utf8) + raw)
        return digest
    }
}
#endif

/**
 * Stands in for the cipher where CryptoKit doesn't exist (Linux tests), and
 * in tests everywhere. It seals nothing: it exists so the room's logic can be
 * run against itself. Never used by the app on a phone.
 */
public struct PassthroughTogetherCrypto: TogetherCrypto {
    public init() {}

    public func newIdentity() -> TogetherIdentity {
        var generator = SystemRandomNumberGenerator()
        let secret = Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) })
        var point = Data([0x04])
        point.append(Data((0..<64).map { _ in UInt8.random(in: 0...255, using: &generator) }))
        var compressed = Data([0x02])
        compressed.append(Data((0..<32).map { _ in UInt8.random(in: 0...255, using: &generator) }))
        return TogetherIdentity(secret: secret, point: point, compressed: compressed)
    }

    public func codeKey(_ raw: String) -> Data? { TogetherHash.sha256("key/\(raw)") }

    public func randomKey() -> Data { newIdentity().secret }

    public func seal(_ plain: String, key: Data, aad: String) -> String? {
        let body = Data(plain.utf8)
        return "open:" + body.base64EncodedString()
    }

    public func open(_ sealed: String, key: Data, aad: String) -> String? {
        guard sealed.hasPrefix("open:") else { return nil }
        guard let body = Data(base64Encoded: String(sealed.dropFirst(5))) else { return nil }
        return String(data: body, encoding: .utf8)
    }

    public func wrap(key: Data, aad: String, to recipient: Data, identity: TogetherIdentity) -> (wrapped: String, ephemeral: Data)? {
        let ephemeral = newIdentity().point
        return (togetherP256Header + key.base64EncodedString(), ephemeral)
    }

    public func unwrap(_ wrapped: String, aad: String, ephemeral: Data, identity: TogetherIdentity) -> Data? {
        guard wrapped.hasPrefix(togetherP256Header) else { return nil }
        return Data(base64Encoded: String(wrapped.dropFirst(togetherP256Header.count)))
    }
}

/// The cipher the app runs with: CryptoKit on Apple platforms.
public enum TogetherCryptoFactory {
    public static func make() -> TogetherCrypto {
        #if canImport(CryptoKit)
        return AppleTogetherCrypto()
        #else
        return PassthroughTogetherCrypto()
        #endif
    }
}

// MARK: - Messages

/// A song as a room passes it around: enough for another phone to play it.
public struct TogetherTrack: Hashable, Sendable {
    public var id: String
    public var title: String
    public var artist: String
    public var thumb: String?
    public var length: String?
    public var album: String?

    public init(id: String, title: String, artist: String, thumb: String? = nil, length: String? = nil, album: String? = nil) {
        self.id = id
        self.title = title
        self.artist = artist
        self.thumb = thumb
        self.length = length
        self.album = album
    }

    init?(json: Any?) {
        guard let obj = json as? [String: Any], let id = obj["id"] as? String,
              let title = obj["title"] as? String else { return nil }
        self.init(
            id: id,
            title: title,
            artist: obj["artist"] as? String ?? "",
            thumb: obj["thumb"] as? String,
            length: obj["length"] as? String,
            album: obj["album"] as? String
        )
    }

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "title": title, "artist": artist]
        if let thumb { out["thumb"] = thumb }
        if let length { out["length"] = length }
        if let album { out["album"] = album }
        return out
    }
}

public struct TogetherMember: Hashable, Sendable {
    public var id: String
    public var name: String
    public var host: Bool

    public init(id: String, name: String, host: Bool = false) {
        self.id = id
        self.name = name
        self.host = host
    }

    init?(json: Any?) {
        guard let obj = json as? [String: Any], let id = obj["id"] as? String else { return nil }
        self.init(id: id, name: obj["name"] as? String ?? "", host: obj["host"] as? Bool ?? false)
    }

    var json: [String: Any] { ["id": id, "name": name, "host": host] }
}

/// The host's playback, sent on every change and every few seconds.
public struct TogetherHostState: Hashable, Sendable {
    public var seq: Int64
    public var host: String
    public var track: TogetherTrack?
    public var isPrivate: Bool
    public var playing: Bool
    public var pos: Int64
    public var at: Int64
    public var next: [TogetherTrack]
    public var members: [TogetherMember]
    public var open: Bool

    public init(
        seq: Int64, host: String, track: TogetherTrack? = nil, isPrivate: Bool = false,
        playing: Bool = false, pos: Int64 = 0, at: Int64 = 0,
        next: [TogetherTrack] = [], members: [TogetherMember] = [], open: Bool = false
    ) {
        self.seq = seq
        self.host = host
        self.track = track
        self.isPrivate = isPrivate
        self.playing = playing
        self.pos = pos
        self.at = at
        self.next = next
        self.members = members
        self.open = open
    }

    init?(json: [String: Any]) {
        guard let seq = json["seq"] as? Int64 ?? (json["seq"] as? Int).map(Int64.init),
              let host = json["host"] as? String,
              let pos = json["pos"] as? Int64 ?? (json["pos"] as? Int).map(Int64.init),
              let at = json["at"] as? Int64 ?? (json["at"] as? Int).map(Int64.init)
        else { return nil }
        self.init(
            seq: seq,
            host: host,
            track: TogetherTrack(json: json["track"]),
            isPrivate: json["private"] as? Bool ?? false,
            playing: json["playing"] as? Bool ?? false,
            pos: pos,
            at: at,
            next: (json["next"] as? [Any])?.compactMap { TogetherTrack(json: $0) } ?? [],
            members: (json["members"] as? [Any])?.compactMap { TogetherMember(json: $0) } ?? [],
            open: json["open"] as? Bool ?? false
        )
    }

    var json: [String: Any] {
        var out: [String: Any] = [
            "seq": seq, "host": host, "private": isPrivate, "playing": playing,
            "pos": pos, "at": at, "members": members.map(\.json), "open": open,
        ]
        if let track { out["track"] = track.json }
        out["next"] = next.map(\.json)
        return out
    }
}

/// Everything said in a room, sealed; the relay never sees any of it.
public enum TogetherMsg: Sendable {
    case hello(name: String, pk: String?)
    case here(name: String, pk: String?)
    case bye
    case state(TogetherHostState)
    case end
    case ping(c: Int64)
    case pong(c: Int64, h: Int64, to: String)
    case ask(action: String, pos: Int64, track: TogetherTrack?)
    case chat(text: String)
    case pending(to: String, host: String)
    case admit(to: String, key: String, epoch: Int, host: String, eph: String?)
    case deny(to: String, removed: Bool, host: String)

    /// Whether this travels in the lobby, under the room code, not the room key.
    public var isLobby: Bool {
        switch self {
        case .hello, .bye, .pending, .admit, .deny, .end: return true
        default: return false
        }
    }

    var json: [String: Any] {
        switch self {
        case let .hello(name, pk):
            var out: [String: Any] = ["t": "hello", "name": name]
            if let pk { out["pk"] = pk }
            return out
        case let .here(name, pk):
            var out: [String: Any] = ["t": "here", "name": name]
            if let pk { out["pk"] = pk }
            return out
        case .bye: return ["t": "bye"]
        case let .state(s): return ["t": "state"].merging(s.json) { a, _ in a }
        case .end: return ["t": "end"]
        case let .ping(c): return ["t": "ping", "c": c]
        case let .pong(c, h, to): return ["t": "pong", "c": c, "h": h, "to": to]
        case let .ask(action, pos, track):
            var out: [String: Any] = ["t": "ask", "action": action, "pos": pos]
            if let track { out["track"] = track.json }
            return out
        case let .chat(text): return ["t": "chat", "text": text]
        case let .pending(to, host): return ["t": "pending", "to": to, "host": host]
        case let .admit(to, key, epoch, host, eph):
            var out: [String: Any] = ["t": "admit", "to": to, "key": key, "epoch": epoch, "host": host]
            if let eph { out["eph"] = eph }
            return out
        case let .deny(to, removed, host): return ["t": "deny", "to": to, "removed": removed, "host": host]
        }
    }

    /// The text one of these is on the wire as, inside the sealed content.
    public var encoded: String {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return "{}" }
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    public static func decode(_ text: String) -> TogetherMsg? {
        guard let data = text.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let type = obj["t"] as? String
        else { return nil }
        func int(_ key: String) -> Int64? {
            (obj[key] as? Int64) ?? (obj[key] as? Int).map { Int64($0) } ?? (obj[key] as? Double).map { Int64($0) }
        }
        switch type {
        case "hello": return .hello(name: obj["name"] as? String ?? "Someone", pk: obj["pk"] as? String)
        case "here": return .here(name: obj["name"] as? String ?? "Someone", pk: obj["pk"] as? String)
        case "bye": return .bye
        case "state": return TogetherHostState(json: obj).map(TogetherMsg.state)
        case "end": return .end
        case "ping": return int("c").map { .ping(c: $0) }
        case "pong":
            guard let c = int("c"), let h = int("h") else { return nil }
            return .pong(c: c, h: h, to: obj["to"] as? String ?? "")
        case "ask":
            guard let action = obj["action"] as? String else { return nil }
            return .ask(action: action, pos: int("pos") ?? 0, track: TogetherTrack(json: obj["track"]))
        case "chat": return .chat(text: obj["text"] as? String ?? "")
        case "pending":
            guard let to = obj["to"] as? String else { return nil }
            return .pending(to: to, host: obj["host"] as? String ?? "")
        case "admit":
            guard let to = obj["to"] as? String, let key = obj["key"] as? String,
                  let epoch = obj["epoch"] as? Int ?? (obj["epoch"] as? Int64).map(Int.init)
            else { return nil }
            return .admit(to: to, key: key, epoch: epoch, host: obj["host"] as? String ?? "", eph: obj["eph"] as? String)
        case "deny":
            guard let to = obj["to"] as? String else { return nil }
            return .deny(to: to, removed: obj["removed"] as? Bool ?? false, host: obj["host"] as? String ?? "")
        default: return nil
        }
    }
}

// MARK: - Clock and drift

/**
 * The arithmetic the room runs on, kept pure so it can be tested without a
 * player, a socket or a real clock.
 */
public enum TogetherSync {
    /// Where a guest should be now, from the host's last state and the clock gap.
    public static func targetPosition(_ state: TogetherHostState, localNow: Int64, offsetMs: Int64) -> Int64 {
        guard state.playing else { return state.pos }
        return max(0, state.pos + (localNow + offsetMs - state.at))
    }

    /// The host clock's lead over ours from one ping: the answer came halfway
    /// through the round trip.
    public static func clockOffset(sentAt: Int64, hostAt: Int64, receivedAt: Int64) -> Int64 {
        hostAt - (sentAt + (receivedAt - sentAt) / 2)
    }

    /// How far off the guest is, positive when ahead of the host.
    public static func drift(currentMs: Int64, targetMs: Int64) -> Int64 { currentMs - targetMs }

    /// Drift this big is a seek, aimed slightly ahead to cover the seek itself.
    public static let seekThresholdMs: Int64 = 1_500
    /// Inside the seek threshold, drift up to this is left alone.
    public static let inStepMs: Int64 = 25
    /// The biggest speed change used to close a small drift: inaudible.
    public static let maxNudge: Float = 0.05
    /// A drift this size gets the whole nudge; smaller ones a share of it.
    public static let nudgeFullMs: Float = 120

    /// Whether the guest should seek back into step rather than nudge.
    public static func needsSeek(_ driftMs: Int64) -> Bool { abs(driftMs) > seekThresholdMs }

    /// The play rate to close [driftMs]: 1 when in step, else a touch faster
    /// or slower. Both try to converge rather than jitter around the target.
    public static func rate(forDrift driftMs: Int64) -> Float {
        if abs(driftMs) <= inStepMs { return 1 }
        let share = Float(driftMs) / nudgeFullMs
        let clamped = max(-1, min(1, share))
        return 1 - maxNudge * clamped
    }
}

// MARK: - Transport

/// One room message on the wire: the same shape as a Nostr event, so the
/// Supabase channel carries bytes the other platforms already understand.
public struct TogetherEvent: Sendable {
    public var id: String
    public var pubkey: String
    public var createdAt: Int64
    public var kind: Int
    public var tags: [[String]]
    public var content: String
    public var sig: String

    public init(id: String, pubkey: String, createdAt: Int64, kind: Int, tags: [[String]], content: String, sig: String = "") {
        self.id = id
        self.pubkey = pubkey
        self.createdAt = createdAt
        self.kind = kind
        self.tags = tags
        self.content = content
        self.sig = sig
    }

    public var json: [String: Any] {
        [
            "id": id, "pubkey": pubkey, "created_at": createdAt, "kind": kind,
            "tags": tags, "content": content, "sig": sig,
        ]
    }

    public init?(json: Any?) {
        guard let obj = json as? [String: Any], let id = obj["id"] as? String,
              let pubkey = obj["pubkey"] as? String, let content = obj["content"] as? String
        else { return nil }
        self.init(
            id: id,
            pubkey: pubkey,
            createdAt: (obj["created_at"] as? Int64) ?? (obj["created_at"] as? Int).map(Int64.init) ?? 0,
            kind: (obj["kind"] as? Int) ?? 0,
            tags: (obj["tags"] as? [[String]]) ?? [],
            content: content,
            sig: obj["sig"] as? String ?? ""
        )
    }
}

/// Where a room's events go and come from. The app's is Supabase Realtime;
/// tests use one that hands events straight to the other phone.
public protocol TogetherTransport: AnyObject {
    var onEvent: ((TogetherEvent) -> Void)? { get set }
    var onConnected: ((Int) -> Void)? { get set }
    func start()
    func publish(_ event: TogetherEvent) -> Bool
    func close()
    func wake()
}

/**
 * A room over Supabase Realtime Broadcast, the same Phoenix channel the
 * cloud sync uses: topic `realtime:together:<tag>`, every event wrapped in
 * the Nostr-shaped JSON Android and the desktop publish. No extra server.
 */
public final class SupabaseTogetherTransport: TogetherTransport, @unchecked Sendable {
    public var onEvent: ((TogetherEvent) -> Void)?
    public var onConnected: ((Int) -> Void)?

    private let config: SupabaseConfig
    private let tag: String
    private let presence = UUID().uuidString
    private let lock = NSLock()
    private var closed = false
    private var ref = 1

    #if canImport(Darwin)
    private let session = URLSession(configuration: .default)
    private var socket: URLSessionWebSocketTask?
    private var heartbeat: Task<Void, Never>?
    private var reconnecting: Task<Void, Never>?
    private var backoffMs: UInt64 = 1_000
    #endif

    public init(config: SupabaseConfig, tag: String) {
        self.config = config
        self.tag = tag
    }

    public func start() {
        closed = false
        #if canImport(Darwin)
        keepConnected()
        #else
        // Linux has no URLSessionWebSocketTask; the tests use their own transport.
        onConnected?(0)
        #endif
    }

    public func publish(_ event: TogetherEvent) -> Bool {
        #if canImport(Darwin)
        lock.lock()
        let socket = self.socket
        lock.unlock()
        guard let socket else { return false }
        let frame: [String: Any] = [
            "topic": topic,
            "event": "broadcast",
            "payload": ["type": "broadcast", "event": "together", "payload": event.json],
            "ref": nextRef(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return false }
        socket.send(.string(text)) { _ in }
        return true
        #else
        return false
        #endif
    }

    public func close() {
        closed = true
        #if canImport(Darwin)
        heartbeat?.cancel()
        reconnecting?.cancel()
        lock.lock()
        let socket = self.socket
        self.socket = nil
        lock.unlock()
        socket?.cancel(with: .normalClosure, reason: nil)
        #endif
        onConnected?(0)
    }

    public func wake() { reconnectNow() }

    private var topic: String { "realtime:together:\(tag)" }

    private func nextRef() -> String {
        lock.lock()
        defer { lock.unlock() }
        ref += 1
        return String(ref)
    }

    private func reconnectNow() {
        #if canImport(Darwin)
        socket?.cancel(with: .normalClosure, reason: nil)
        #endif
    }

    #if canImport(Darwin)
    private func keepConnected() {
        reconnecting?.cancel()
        reconnecting = Task { [weak self] in
            while let self, !self.closed, !Task.isCancelled {
                await self.connectOnce()
                guard !self.closed, !Task.isCancelled else { break }
                let wait = self.backoffMs
                self.backoffMs = min(self.backoffMs * 2, 30_000)
                try? await Task.sleep(nanoseconds: wait * 1_000_000)
            }
        }
    }

    private func connectOnce() async {
        let wsBase = config.normalizedUrl
            .replacingOccurrences(of: "https://", with: "wss://")
            .replacingOccurrences(of: "http://", with: "ws://")
        let encodedKey = config.anonKey.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.anonKey
        guard let url = URL(string: "\(wsBase)/realtime/v1/websocket?apikey=\(encodedKey)&vsn=1.0.0") else { return }
        var request = URLRequest(url: url)
        request.setValue(config.anonKey, forHTTPHeaderField: "apikey")
        let socket = session.webSocketTask(with: request)
        lock.lock()
        self.socket = socket
        lock.unlock()
        socket.resume()
        let join: [String: Any] = [
            "topic": topic,
            "event": "phx_join",
            "payload": ["config": ["broadcast": ["ack": false, "self": false], "presence": ["key": presence]]],
            "ref": nextRef(),
        ]
        send(socket, join)
        onConnected?(1)
        backoffMs = 1_000
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while let self, !Task.isCancelled, !self.closed {
                try? await Task.sleep(nanoseconds: 25_000_000_000)
                self.send(socket, ["topic": "phoenix", "event": "heartbeat", "payload": [:], "ref": self.nextRef()])
            }
        }
        while !Task.isCancelled {
            do {
                let message = try await socket.receive()
                if case let .string(text) = message { handle(text) }
            } catch {
                break
            }
        }
        heartbeat?.cancel()
        onConnected?(0)
    }

    private func send(_ socket: URLSessionWebSocketTask, _ frame: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: frame, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8)
        else { return }
        socket.send(.string(text)) { _ in }
    }
    #endif

    private func handle(_ text: String) {
        guard let data = text.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let event = root["event"] as? String
        else { return }
        guard event == "broadcast",
              let payload = root["payload"] as? [String: Any],
              payload["event"] as? String == "together",
              let inner = payload["payload"] as? [String: Any]
        else { return }
        if let received = TogetherEvent(json: inner) { onEvent?(received) }
    }
}

// MARK: - Player

/** What a room needs from the player. */
public protocol TogetherPlayer: AnyObject {
    var isReady: Bool { get }
    var currentVideoId: String? { get }
    var isPlaying: Bool { get }
    var isBuffering: Bool { get }
    var positionMs: Int64 { get }
    var nextVideoIds: [String] { get }
    /// The song playing now, with enough for another phone to play it. Nil
    /// for one only this phone can play (its own files, a private server).
    var currentTrack: TogetherTrack? { get }
    var upcomingTracks: [TogetherTrack] { get }
    func play()
    func pause()
    func seek(toMs: Int64)
    func setRate(_ rate: Float)
    func playAll(_ tracks: [TogetherTrack], atMs: Int64)
    func replaceUpcoming(_ tracks: [TogetherTrack])
    func addToQueue(_ track: TogetherTrack)
    func playNow(_ track: TogetherTrack)
    func skipNext()
    func skipPrevious()
}

public extension TogetherPlayer {
    /// Fallback for players that can only name songs by id.
    var currentTrack: TogetherTrack? {
        currentVideoId.map { TogetherTrack(id: $0, title: $0, artist: "") }
    }

    var upcomingTracks: [TogetherTrack] {
        nextVideoIds.map { TogetherTrack(id: $0, title: $0, artist: "") }
    }
}

// MARK: - State

public enum TogetherPhase: String, Sendable {
    case connecting, waiting, findingHost, live, lostHost, ended
}

public struct TogetherState: Sendable {
    public var code: TogetherCode
    public var phase: TogetherPhase
    public var hosting: Bool
    public var myId: String
    public var hostName: String?
    public var members: [TogetherMember]
    public var requests: [TogetherMember]
    public var open: Bool
    public var track: TogetherTrack?
    public var hostPrivate: Bool
    public var askToJoin: Bool
    public var endedReason: String?
    public var relays: Int
    public var holding: Bool
}

// MARK: - Session

/**
 * One phone's part in one room. The player, the transport, the cipher and
 * the clock come from outside, so a host and a guest can be run against each
 * other in a test with no network and no audio.
 */
public final class TogetherSession: @unchecked Sendable {
    public static let kind = 21_420

    public let code: TogetherCode
    public let myName: String
    public let hosting: Bool

    private let player: TogetherPlayer
    private let transport: TogetherTransport
    private let crypto: TogetherCrypto
    private let identity: TogetherIdentity
    private let now: () -> Int64
    private var askToJoin: Bool

    /** Room state, for the screen. */
    public var onState: ((TogetherState) -> Void)?
    public var onNotice: ((String) -> Void)?

    private let lock = NSLock()
    private var state: TogetherState
    private var roomKey: Data?
    private var roomKeyText: String?
    private var epoch = 0
    private var altKeys: [String: Data] = [:]
    private var requests: [String: (name: String, lastSeen: Int64)] = [:]
    private var members: [String: (name: String, lastSeen: Int64)] = [:]
    private var dropped: [String: String] = [:]
    private var chat: [(name: String, text: String)] = []

    private var seq: Int64 = 0
    private var open = false
    private var lastSent: TogetherHostState?
    private var lastSentLocal: Int64 = 0

    private var hostKey: String?
    private var last: TogetherHostState?
    private var lastAt: Int64 = 0
    private var offset: Int64 = 0
    private var bestRtt = Int64.max
    private var settleUntil: Int64 = 0
    private var holding = false
    private var rate: Float = 1
    private var seekLead: Int64 = 150
    private var measureSeek = false
    private var localUntil: Int64 = 0

    private var loops: [Task<Void, Never>] = []
    private var started = false

    private enum Constant {
        static let heartbeatMs: Int64 = 2_000
        static let requestTimeoutMs: Int64 = 30_000
        static let hereMs: Int64 = 10_000
        static let memberTimeoutMs: Int64 = 45_000
        static let hostTimeoutMs: Int64 = 25_000
        static let syncTickMs: Int64 = 250
        static let settleMs: Int64 = 500
        static let localMs: Int64 = 1_500
    }

    public init(
        code: TogetherCode,
        myName: String,
        hosting: Bool,
        player: TogetherPlayer,
        transport: TogetherTransport,
        crypto: TogetherCrypto = TogetherCryptoFactory.make(),
        askToJoin: Bool = true,
        identity: TogetherIdentity? = nil,
        clock: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.code = code
        self.myName = myName
        self.hosting = hosting
        self.player = player
        self.transport = transport
        self.crypto = crypto
        let resolvedIdentity = identity ?? crypto.newIdentity()
        self.identity = resolvedIdentity
        self.askToJoin = askToJoin
        self.now = clock
        if hosting {
            let key = crypto.randomKey()
            roomKey = key
            roomKeyText = key.base64EncodedString()
        }
        state = TogetherState(
            code: code,
            phase: .connecting,
            hosting: hosting,
            myId: resolvedIdentity.id,
            hostName: hosting ? myName : nil,
            members: hosting ? [TogetherMember(id: resolvedIdentity.id, name: myName, host: true)] : [],
            requests: [],
            open: false,
            track: nil,
            hostPrivate: false,
            askToJoin: askToJoin,
            endedReason: nil,
            relays: 0,
            holding: false
        )
    }

    // MARK: Lifecycle

    public func start() {
        guard !started else { return }
        started = true
        transport.onConnected = { [weak self] count in
            guard let self else { return }
            self.mutate { state in
                state.relays = count
                if state.phase == .connecting, count > 0 {
                    state.phase = self.hosting ? .live : .findingHost
                }
            }
            self.publishState()
        }
        transport.onEvent = { [weak self] event in self?.receive(event) }
        transport.start()
        if hosting { startHost() } else { startGuest() }
        publishState()
    }

    public func stop(saying: Bool = true) {
        if saying { send(hosting ? .end : .bye) }
        setRate(1)
        loops.forEach { $0.cancel() }
        loops = []
        Task { [transport] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            transport.close()
        }
    }

    /// Leaves the room for good, from the screen.
    public func leave() { stop(saying: true) }

    /// Back in the foreground: a dropped channel reconnects now.
    public func wake() { transport.wake() }

    // MARK: Public controls (host and guest)

    public func setOpen(_ on: Bool) {
        guard hosting else { return }
        open = on
        mutate { $0.open = on }
        sendState()
    }

    /// The host's player changed: tell the room now rather than on the next tick.
    public func broadcastState() {
        guard hosting, started else { return }
        sendState()
    }

    public func setAskToJoin(_ on: Bool) {
        guard hosting else { return }
        askToJoin = on
        mutate { $0.askToJoin = on }
        if !on {
            for (id, request) in requests { letIn(id, name: request.name, at: now()) }
        }
    }

    public func approve(_ id: String) {
        guard hosting, let request = requests[id] else { return }
        letIn(id, name: request.name, at: now())
    }

    public func reject(_ id: String) {
        guard hosting, requests.removeValue(forKey: id) != nil else { return }
        send(.deny(to: id, removed: false, host: myName))
        mutate { $0.requests = requestList() }
    }

    /// Puts [id] out, and moves the room to a new key so theirs opens nothing.
    public func remove(_ id: String) {
        guard hosting, let member = members.removeValue(forKey: id) else { return }
        let key = crypto.randomKey()
        roomKey = key
        roomKeyText = key.base64EncodedString()
        epoch += 1
        send(.deny(to: id, removed: true, host: myName))
        members.keys.forEach { admit($0) }
        mutate { $0.members = memberList() }
        notice("\(member.name) was removed")
        sendState()
    }

    /// A song picked on this phone: a guest's goes to the host's queue, or,
    /// with [now] and the host's permission, starts for everyone.
    @discardableResult
    public func suggest(_ track: TogetherTrack, now: Bool = false) -> Bool {
        if hosting {
            player.addToQueue(track)
            return true
        }
        guard state.phase == .live else { return false }
        if now && state.open {
            send(.ask(action: "now", pos: 0, track: track))
            notice("Playing \(track.title) for everyone")
        } else {
            send(.ask(action: "add", pos: 0, track: track))
            notice(now
                ? "Added \(track.title) to the queue. The host hasn't let guests control playback."
                : "Sent \(track.title) to the room")
        }
        return true
    }

    /**
     * A transport button as a guest: with the host's permission it acts here
     * at once and asks the host to do the same for everyone; without it,
     * play/pause only holds this phone back.
     */
    @discardableResult
    public func control(_ action: String, positionMs: Int64 = 0) -> Bool {
        if hosting { return false }
        guard state.phase == .live else { return false }
        if state.open {
            switch action {
            case "play": player.play()
            case "pause": player.pause()
            case "seek": player.seek(toMs: positionMs)
            case "next": player.skipNext()
            case "prev": player.skipPrevious()
            case "playpause":
                if player.isPlaying { player.pause() } else { player.play() }
            default: break
            }
            setRate(1)
            localUntil = now() + Constant.localMs
            let ask = action == "playpause" ? (player.isPlaying ? "play" : "pause") : action
            send(.ask(action: ask, pos: positionMs, track: nil))
            return true
        }
        if action == "playpause" || action == "play" || action == "pause" {
            holding.toggle()
            mutate { $0.holding = holding }
            if holding {
                player.pause()
                notice("Paused for you. The room keeps playing.")
            } else {
                settleUntil = 0
                if let last { follow(last, fresh: true) }
            }
            return true
        }
        notice("Only \(state.hostName ?? "the host") can change the song")
        return true
    }

    // MARK: Host

    private func startHost() {
        mutate {
            $0.hostName = myName
            $0.members = memberList()
            $0.askToJoin = askToJoin
            $0.phase = $0.relays > 0 ? .live : .connecting
        }
        notice("Room open. Share the code so friends can join.")
        loops.append(Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 500_000_000)
                self.hostTick()
            }
        })
    }

    private var transportConnected: Bool { state.relays > 0 }

    private func hostTick() {
        let tickNow = now()
        if let sent = lastSent {
            let pos = player.positionMs
            let jumped = sent.track != nil && abs(pos - TogetherSync.targetPosition(sent, localNow: tickNow, offsetMs: 0)) > 2_000
            if jumped || tickNow - lastSentLocal > Constant.heartbeatMs { sendState() }
        } else if tickNow - lastSentLocal > Constant.heartbeatMs {
            sendState()
        }
        let staleRequests = requests.filter { tickNow - $0.value.lastSeen > Constant.requestTimeoutMs }
        if !staleRequests.isEmpty {
            staleRequests.keys.forEach { requests.removeValue(forKey: $0) }
            mutate { $0.requests = requestList() }
        }
        let gone = members.filter { tickNow - $0.value.lastSeen > Constant.memberTimeoutMs }
        if !gone.isEmpty {
            for (id, member) in gone {
                members.removeValue(forKey: id)
                dropped[id] = member.name
            }
            while dropped.count > 50, let first = dropped.keys.first { dropped.removeValue(forKey: first) }
            gone.values.forEach { notice("\($0.name) left") }
            mutate { $0.members = memberList() }
        }
    }

    private func memberList() -> [TogetherMember] {
        [TogetherMember(id: identity.id, name: myName, host: true)] + members.map { TogetherMember(id: $0.key, name: $0.value.name) }
    }

    private func requestList() -> [TogetherMember] {
        requests.map { TogetherMember(id: $0.key, name: $0.value.name) }
    }

    private func rememberKey(_ id: String, _ pk: String) {
        guard id != identity.id, let data = Data(base64Encoded: pk), data.count == 65, data.first == 0x04 else { return }
        altKeys[id] = data
        while altKeys.count > 200, let first = altKeys.keys.first { altKeys.removeValue(forKey: first) }
    }

    private func admit(_ id: String) {
        guard let key = roomKey else { return }
        guard let recipient = altKeys[id],
              let wrapped = crypto.wrap(key: key, aad: code.tag, to: recipient, identity: identity)
        else {
            // An older phone that only has the secp256k1 key can't be let in
            // by this one; it keeps knocking, and Android hosts still admit it.
            return
        }
        send(.admit(
            to: id,
            key: wrapped.wrapped,
            epoch: epoch,
            host: myName,
            eph: wrapped.ephemeral.base64EncodedString()
        ))
    }

    private func letIn(_ id: String, name: String, at time: Int64) {
        requests.removeValue(forKey: id)
        members[id] = (name, time)
        admit(id)
        notice("\(name) joined")
        mutate {
            $0.members = memberList()
            $0.requests = requestList()
        }
        sendState()
    }

    private func rejoin(_ id: String, name: String, at time: Int64) {
        dropped.removeValue(forKey: id)
        requests.removeValue(forKey: id)
        members[id] = (name, time)
        admit(id)
        notice("\(name) is back")
        mutate {
            $0.members = memberList()
            $0.requests = requestList()
        }
        sendState()
    }

    private func sendState() {
        let track = player.currentTrack
        let upcoming = Array(player.upcomingTracks.prefix(10))
        seq += 1
        let snapshot = TogetherHostState(
            seq: seq,
            host: myName,
            track: track,
            // A song this phone can't hand over plays only here: the room
            // goes quiet rather than guessing at another song.
            isPrivate: player.currentVideoId != nil && track == nil,
            playing: player.isPlaying && !player.isBuffering,
            pos: player.positionMs,
            at: now(),
            next: upcoming,
            members: memberList(),
            open: open
        )
        lastSent = snapshot
        lastSentLocal = now()
        mutate {
            $0.track = track
            $0.members = snapshot.members
            $0.open = open
        }
        send(.state(snapshot))
        publishState()
    }

    private func hostHandle(_ from: String, _ msg: TogetherMsg) {
        let time = now()
        switch msg {
        case let .hello(name, pk):
            if let pk { rememberKey(from, pk) }
            let clean = String(name.prefix(30))
            if let member = members[from] {
                members[from] = (member.name, time)
                admit(from)
                sendState()
            } else if let known = dropped[from] {
                rejoin(from, name: known, at: time)
            } else if !askToJoin {
                letIn(from, name: clean, at: time)
            } else {
                if requests[from] == nil {
                    requests[from] = (clean, time)
                    mutate { $0.requests = requestList() }
                    notice("\(clean) wants to join")
                } else {
                    if var request = requests[from] {
                        request.lastSeen = time
                        requests[from] = request
                    }
                }
                send(.pending(to: from, host: myName))
            }
        case let .here(_, pk):
            if let pk { rememberKey(from, pk) }
            if var member = members[from] {
                member.lastSeen = time
                members[from] = member
            }
        case .bye:
            if requests.removeValue(forKey: from) != nil {
                mutate { $0.requests = requestList() }
            } else if let member = members.removeValue(forKey: from) {
                notice("\(member.name) left")
                mutate { $0.members = memberList() }
                sendState()
            }
        case let .ping(c):
            send(.pong(c: c, h: time, to: from))
        case let .ask(action, pos, track):
            let who = members[from]?.name ?? "Someone"
            if var member = members[from] {
                member.lastSeen = time
                members[from] = member
            }
            if action == "add" || (action == "now" && !open) {
                guard let track else { return }
                player.addToQueue(track)
                notice("\(who) added \(track.title)")
                sendState()
                return
            }
            if action == "now" {
                guard let track else { return }
                player.playNow(track)
                notice("\(who) played \(track.title)")
                return
            }
            guard open else { return }
            switch action {
            case "play": player.play()
            case "pause": player.pause()
            case "seek": player.seek(toMs: pos)
            case "next": player.skipNext()
            case "prev": player.skipPrevious()
            default: break
            }
        default:
            break
        }
    }

    // MARK: Guest

    private func startGuest() {
        mutate { $0.phase = .connecting }
        loops.append(Task { [weak self] in
            var lastHere: Int64 = 0
            while let self, !Task.isCancelled {
                let time = self.now()
                let listed = self.roomKey != nil && self.last?.members.contains { $0.id == self.identity.id } == true
                let lost = self.state.phase == .lostHost
                if self.transportConnected, !listed || lost {
                    self.send(.hello(name: self.myName, pk: self.identity.handoff))
                } else if self.transportConnected, time - lastHere >= Constant.hereMs {
                    self.send(.here(name: self.myName, pk: self.identity.handoff))
                    lastHere = time
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        })
        loops.append(Task { [weak self] in
            var quick = 0
            while let self, !Task.isCancelled {
                if self.hostKey == nil {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
                self.send(.ping(c: self.now()))
                quick += 1
                try? await Task.sleep(nanoseconds: quick <= 6 ? 300_000_000 : 15_000_000_000)
            }
        })
        loops.append(Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Constant.syncTickMs) * 1_000_000)
                let time = self.now()
                if self.state.phase == .live, time - self.lastAt > Constant.hostTimeoutMs {
                    self.mutate { $0.phase = .lostHost }
                    self.notice("Lost touch with the host")
                    self.setRate(1)
                }
                if self.state.phase == .live, let last = self.last {
                    self.follow(last, fresh: false)
                }
            }
        })
    }

    private func guestHandle(_ from: String, _ msg: TogetherMsg) {
        let time = now()
        switch msg {
        case let .pending(to, host) where to == identity.id && roomKey == nil:
            if hostKey == nil || from == hostKey {
                hostKey = from
                mutate {
                    $0.phase = .waiting
                    $0.hostName = host
                }
            }
        case let .admit(to, key, admittedEpoch, host, eph):
            guard to == identity.id, hostKey == nil || from == hostKey, admittedEpoch >= epoch else { return }
            var opened: Data?
            if key.hasPrefix(togetherP256Header) {
                if let eph, let point = Data(base64Encoded: eph) {
                    opened = crypto.unwrap(key, aad: code.tag, ephemeral: point, identity: identity)
                }
            }
            guard let opened else { return }
            hostKey = from
            roomKey = opened
            roomKeyText = opened.base64EncodedString()
            epoch = admittedEpoch
            mutate {
                if $0.phase == .waiting || $0.phase == .connecting {
                    $0.phase = .findingHost
                    $0.hostName = host
                }
            }
            // A room key that arrives means the knock was heard: ask for state.
            send(.here(name: myName, pk: identity.handoff))
        case let .deny(to, removed, host):
            guard to == identity.id else { return }
            let name = host.isEmpty ? (state.hostName ?? "The host") : host
            mutate {
                $0.phase = .ended
                $0.endedReason = removed ? "\(name) removed you from the room" : "\(name) didn't let you in"
            }
            stop(saying: false)
        case let .state(snapshot):
            if hostKey == nil { hostKey = from }
            guard from == hostKey else { return }
            if (last?.seq ?? -1) >= snapshot.seq { return }
            let first = last == nil
            last = snapshot
            lastAt = time
            mutate {
                $0.phase = .live
                $0.hostName = snapshot.host
                $0.members = self.withMe(snapshot.members)
                $0.open = snapshot.open
                $0.track = snapshot.track
                $0.hostPrivate = snapshot.isPrivate
            }
            if first { notice("You joined \(snapshot.host)'s room") }
            follow(snapshot, fresh: true)
        case .end:
            guard from == hostKey else { return }
            mutate {
                $0.phase = .ended
                $0.endedReason = "\($0.hostName ?? "The host") ended the room"
            }
            stop(saying: false)
        case let .pong(c, h, to):
            guard from == hostKey, to == identity.id else { return }
            let rtt = time - c
            if rtt >= 0, rtt <= 10_000, rtt <= bestRtt + 50 {
                bestRtt = min(bestRtt, rtt)
                offset = TogetherSync.clockOffset(sentAt: c, hostAt: h, receivedAt: time)
            }
        default:
            break
        }
        publishState()
    }

    private func withMe(_ list: [TogetherMember]) -> [TogetherMember] {
        list.contains { $0.id == identity.id } ? list : list + [TogetherMember(id: identity.id, name: myName)]
    }

    /// Brings this phone in line with the host: same song, same spot, same
    /// playing or paused. A big gap is a seek; a small one a nudge in speed.
    private func follow(_ snapshot: TogetherHostState, fresh: Bool) {
        guard player.isReady else { return }
        let time = now()
        if time < localUntil {
            if agrees(snapshot, at: time) { localUntil = 0 } else { return }
        }
        guard let track = snapshot.track else {
            setRate(1)
            if snapshot.isPrivate, player.isPlaying, !holding { player.pause() }
            return
        }
        let target = TogetherSync.targetPosition(snapshot, localNow: time, offsetMs: offset)
        if player.currentVideoId != track.id {
            if !fresh, time < settleUntil { return }
            setRate(1)
            let start = snapshot.playing ? target + seekLead : target
            player.playAll([track] + snapshot.next, atMs: start)
            settleUntil = time + Constant.settleMs
            measureSeek = snapshot.playing
            if !snapshot.playing || holding { player.pause() } else { player.play() }
            return
        }
        if fresh {
            let after = Array(player.nextVideoIds.prefix(snapshot.next.count))
            if after != snapshot.next.map(\.id) { player.replaceUpcoming(snapshot.next) }
        }
        if holding {
            setRate(1)
            return
        }
        if snapshot.playing {
            if !player.isPlaying { player.play() }
            if player.isBuffering || time < settleUntil { return }
            let drift = TogetherSync.drift(currentMs: player.positionMs, targetMs: target)
            if measureSeek {
                measureSeek = false
                seekLead = min(3_000, max(0, seekLead - drift))
            }
            if TogetherSync.needsSeek(drift) {
                setRate(1)
                player.seek(toMs: target + seekLead)
                settleUntil = time + Constant.settleMs
                measureSeek = true
            } else {
                setRate(TogetherSync.rate(forDrift: drift))
            }
        } else {
            setRate(1)
            if player.isPlaying { player.pause() }
            if abs(player.positionMs - snapshot.pos) > 100 { player.seek(toMs: snapshot.pos) }
        }
    }

    /// Whether the host's state has caught up with what this phone did after
    /// a button press here.
    private func agrees(_ snapshot: TogetherHostState, at time: Int64) -> Bool {
        snapshot.track?.id == player.currentVideoId
            && snapshot.playing == player.isPlaying
            && abs(TogetherSync.targetPosition(snapshot, localNow: time, offsetMs: offset) - player.positionMs) < 1_500
    }

    private func setRate(_ value: Float) {
        if abs(value - rate) < 0.005, !(value == 1 && rate != 1) { return }
        rate = value
        player.setRate(value)
    }

    // MARK: Wire

    private func receive(_ event: TogetherEvent) {
        guard event.pubkey != identity.id else { return }
        var msg: TogetherMsg?
        if let key = roomKey, let plain = crypto.open(event.content, key: key, aad: code.tag) {
            msg = TogetherMsg.decode(plain)
        } else if let key = crypto.codeKey(code.raw), let plain = crypto.open(event.content, key: key, aad: code.tag) {
            let decoded = TogetherMsg.decode(plain)
            // Only knocking and the host's answers travel under the code.
            msg = decoded?.isLobby == true ? decoded : nil
        }
        guard let msg else { return }
        if hosting { hostHandle(event.pubkey, msg) } else { guestHandle(event.pubkey, msg) }
    }

    /// Handles a message directly: what the transport does once an event is opened.
    public func receive(_ msg: TogetherMsg, from: String) {
        if hosting {
            hostHandle(from, msg)
        } else {
            guestHandle(from, msg)
        }
    }

    private func send(_ msg: TogetherMsg) {
        let text = msg.encoded
        let content: String?
        if msg.isLobby {
            content = crypto.codeKey(code.raw).flatMap { crypto.seal(text, key: $0, aad: code.tag) }
        } else {
            content = roomKey.flatMap { crypto.seal(text, key: $0, aad: code.tag) }
        }
        guard let content else { return }
        let createdAt = now() / 1000
        let id = TogetherHash.hex(TogetherHash.sha256("\(identity.id)|\(createdAt)|\(content)"))
        let event = TogetherEvent(
            id: id,
            pubkey: identity.id,
            createdAt: createdAt,
            kind: Self.kind,
            tags: [["t", code.tag]],
            content: content
        )
        _ = transport.publish(event)
    }

    // MARK: State

    private func mutate(_ change: (inout TogetherState) -> Void) {
        lock.lock()
        var next = state
        change(&next)
        state = next
        let snapshot = next
        lock.unlock()
        onState?(snapshot)
    }

    private func publishState() {
        lock.lock()
        let snapshot = state
        lock.unlock()
        onState?(snapshot)
    }

    private func notice(_ text: String) { onNotice?(text) }

    /// What the room knows of this phone, for the wire and the screen.
    public var myId: String { identity.id }
    public var pendingRequests: [TogetherMember] {
        lock.lock()
        defer { lock.unlock() }
        return requestList()
    }
}
