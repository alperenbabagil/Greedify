import Foundation

/// Spotify ids: the 22-character base62 form in URIs, the 32-character hex "gid" in Spotify's internal APIs.
public enum SpotifyGID {
    static let alphabet = Array("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")
    static let index: [Character: Int] = Dictionary(uniqueKeysWithValues: alphabet.enumerated().map { ($1, $0) })

    /// "2FsDybzWgntIa8M3Y7AenT" → "57afb8ff…": base62 into 16 bytes.
    public static func hex(fromBase62 id: String) -> String? {
        guard id.count == 22 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 16)
        for c in id {
            guard let digit = index[c] else { return nil }
            var carry = digit
            for i in stride(from: 15, through: 0, by: -1) {
                let v = Int(bytes[i]) * 62 + carry
                bytes[i] = UInt8(v & 0xff); carry = v >> 8
            }
            guard carry == 0 else { return nil }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// "57afb8ff…" → "2FsDybzWgntIa8M3Y7AenT": 16 bytes into 22 base62 digits.
    public static func base62(fromHex hex: String) -> String? {
        guard hex.count == 32 else { return nil }
        var bytes: [Int] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let j = hex.index(i, offsetBy: 2)
            guard let b = Int(hex[i..<j], radix: 16) else { return nil }
            bytes.append(b); i = j
        }
        var digits: [Character] = []
        for _ in 0..<22 {
            var remainder = 0
            for k in bytes.indices {
                let v = remainder * 256 + bytes[k]
                bytes[k] = v / 62; remainder = v % 62
            }
            digits.append(alphabet[remainder])
        }
        return String(digits.reversed())
    }
}

/// A token for Spotify's internal APIs, from librespot's saved login (`greedify-token`).
public struct SessionToken: Sendable, Equatable {
    public let accessToken: String
    public let expiresAt: Date
    public let username: String
}

/// Hands out the session token, fetching a new one (by running `greedify-token`, ~1.5 s) only when there's none or it
/// has under a minute left. Concurrent callers share one fetch.
public actor SessionTokenProvider {
    let fetch: @Sendable () async throws -> Data
    let now: @Sendable () -> Date
    private var current: SessionToken?
    private var pending: Task<SessionToken, Error>?

    public init(fetch: @escaping @Sendable () async throws -> Data, now: @escaping @Sendable () -> Date = Date.init) {
        self.fetch = fetch; self.now = now
    }

    public func token() async throws -> SessionToken {
        if let current, current.expiresAt.timeIntervalSince(now()) > 60 { return current }
        if let pending { return try await pending.value }
        let task = Task { [fetch, now] in try Self.decode(try await fetch(), now: now()) }
        pending = task
        defer { pending = nil }
        let token = try await task.value
        current = token
        return token
    }

    /// After a 401: the next call fetches a fresh token.
    public func invalidate() { current = nil }

    static func decode(_ data: Data, now: Date) throws -> SessionToken {
        struct Output: Decodable { let access_token: String; let expires_in: Double; let username: String }
        guard let o = try? JSONDecoder().decode(Output.self, from: data), !o.access_token.isEmpty else {
            throw SpotifyError.notAuthenticated
        }
        return SessionToken(accessToken: o.access_token, expiresAt: now.addingTimeInterval(o.expires_in), username: o.username)
    }
}
