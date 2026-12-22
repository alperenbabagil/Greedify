import Foundation

/// An int64 from Spotify's protobuf JSON, which writes them as strings ("61097").
struct Int64String: Decodable, Hashable {
    let value: Int
    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { value = i }
        else if let s = try? c.decode(String.self), let i = Int(s) { value = i }
        else { value = 0 }
    }
}

/// What Spotify Connect knows about the account: every device and the active one's player (the cluster that Connect's
/// `PUT connect-state/v1/devices/…` returns). Read as the Web API's `PlaybackState` and `Device`s.
public struct ConnectCluster: Decodable, Sendable {
    struct Options: Decodable, Sendable {
        let shufflingContext: Bool?
        let repeatingContext: Bool?
        let repeatingTrack: Bool?
    }
    struct ProvidedTrack: Decodable, Sendable {
        let uri: String
        let provider: String?
    }
    struct PlayerState: Decodable, Sendable {
        let timestamp: Int64String?
        let contextUri: String?
        let track: ProvidedTrack?
        let positionAsOfTimestamp: Int64String?
        let duration: Int64String?
        let isPlaying: Bool?
        let isPaused: Bool?
        let options: Options?
        let nextTracks: [ProvidedTrack]?
    }
    struct DeviceInfo: Decodable, Sendable {
        struct Capabilities: Decodable, Sendable { let hidden: Bool? }
        let name: String?
        let volume: Int?
        let deviceType: String?
        let deviceId: String?
        let capabilities: Capabilities?
    }

    let activeDeviceId: String?
    let serverTimestampMs: Int64String?
    let playerState: PlayerState?
    let devicesByID: [String: DeviceInfo]?

    enum CodingKeys: String, CodingKey { case activeDeviceId, serverTimestampMs, playerState, devicesByID = "devices" }

    public static func decode(_ data: Data) throws -> ConnectCluster {
        do { return try SpotifyJSON.decoder.decode(ConnectCluster.self, from: data) }
        catch { throw SpotifyError.decoding("connect cluster: \(error)") }
    }

    public var activeDeviceID: String? { activeDeviceId.flatMap { $0.isEmpty ? nil : $0 } }
    /// The current song or episode, if the active device has one.
    public var trackURI: String? { playerState?.track?.uri.nilIfEmpty }

    /// Visible devices (Greedify's own hidden observer left out), ordered by name.
    public var devices: [Device] {
        (devicesByID ?? [:]).compactMap { key, d -> Device? in
            guard d.capabilities?.hidden != true, let name = d.name else { return nil }
            let id = d.deviceId ?? key
            return Device(id: id, name: name, type: Self.typeName(d.deviceType), isActive: id == activeDeviceID,
                          volumePercent: d.volume.map { Int((Double($0) / 65_535 * 100).rounded()) })
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// The Web API's view: nil without an active device (the Web API's 204). The position runs on to the server's
    /// clock while playing.
    public func playbackState(item: Track?) -> PlaybackState? {
        guard let active = activeDeviceID, let ps = playerState else { return nil }
        let playing = (ps.isPlaying ?? false) && !(ps.isPaused ?? false)
        var position = ps.positionAsOfTimestamp?.value ?? 0
        if playing, let at = ps.timestamp?.value, let server = serverTimestampMs?.value, server > at {
            position += server - at
        }
        if let duration = ps.duration?.value, duration > 0 { position = min(position, duration) }
        let options = ps.options
        let repeatMode: RepeatMode = options?.repeatingTrack == true ? .track : options?.repeatingContext == true ? .context : .off
        let context = ps.contextUri?.nilIfEmpty.map { PlaybackContext(uri: $0, type: Self.contextType($0)) }
        return PlaybackState(device: devices.first { $0.id == active }, isPlaying: playing, progressMs: position, item: item,
                             shuffleState: options?.shufflingContext ?? false, repeatState: repeatMode, context: context)
    }

    /// Up next, queued songs first, without Spotify's page delimiters.
    public var nextURIs: [String] {
        (playerState?.nextTracks ?? []).map(\.uri).filter { !$0.isEmpty && $0 != "spotify:delimiter" && !$0.hasPrefix("spotify:meta:") }
    }

    static func contextType(_ uri: String) -> String {
        let parts = uri.split(separator: ":")
        if parts.last == "collection" { return "collection" }
        return parts.count > 1 ? String(parts[1]) : ""
    }

    /// "SMARTPHONE" → "Smartphone", as the Web API names device types.
    static func typeName(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "Unknown" }
        return raw.prefix(1).uppercased() + raw.dropFirst().lowercased()
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

/// A Connect player command, as the JSON body `POST connect-state/v1/player/command/from/…/to/…` takes.
public enum ConnectCommand: Sendable {
    case play(PlayRequest)
    case pause, next, previous
    case seek(Int)
    case shuffle(Bool)
    case repeatMode(RepeatMode)
    case addToQueue(String)

    var body: [String: Any] {
        var command: [String: Any]
        switch self {
        case .play(let request):
            command = Self.playCommand(request)
        case .pause: command = ["endpoint": "pause"]
        case .next: command = ["endpoint": "skip_next"]
        case .previous: command = ["endpoint": "skip_prev"]
        case .seek(let ms): command = ["endpoint": "seek_to", "value": ms]
        case .shuffle(let on): command = ["endpoint": "set_shuffling_context", "value": on]
        case .repeatMode(let mode):
            command = ["endpoint": "set_options", "repeating_context": mode != .off, "repeating_track": mode == .track]
        case .addToQueue(let uri):
            command = ["endpoint": "add_to_queue", "track": ["uri": uri, "metadata": ["is_queued": "true"], "provider": "queue"]]
        }
        return ["command": command]
    }

    static func playCommand(_ request: PlayRequest) -> [String: Any] {
        var context: [String: Any]
        if let uri = request.contextURI {
            context = ["uri": uri, "url": "context://\(uri)", "metadata": [String: String]()]
        } else if let uris = request.uris, uris.count == 1 {
            // One song or episode plays as its own context.
            context = ["uri": uris[0], "url": "context://\(uris[0])", "metadata": [String: String]()]
        } else if let uris = request.uris {
            context = ["uri": "", "url": "", "metadata": [String: String](), "pages": [["tracks": uris.map { ["uri": $0] }]]]
        } else {
            return ["endpoint": "resume"]
        }
        var options: [String: Any] = [:]
        if let offset = request.offsetURI { options["skip_to"] = ["track_uri": offset] }
        if let position = request.positionMs { options["seek_to"] = position }
        // Without it librespot loads every list in order; with it and no song named, it also starts at a random one.
        // Repeat is switched off by every load too, unless it's named here.
        var modes: [String: Any] = [:]
        if let shuffled = request.shuffled { modes["shuffling_context"] = shuffled }
        if let mode = request.repeatMode { modes["repeating_context"] = mode != .off; modes["repeating_track"] = mode == .track }
        if !modes.isEmpty { options["player_options_override"] = modes }
        return ["endpoint": "play", "context": context, "options": options,
                "play_origin": ["feature_identifier": "greedify"]]
    }

    static func volumeBody(_ percent: Int) -> [String: Any] {
        ["volume": Int((Double(min(100, max(0, percent))) / 100 * 65_535).rounded())]
    }
}

/// Song and episode details from Spotify's internal metadata service (`metadata/4/track/<gid>`, JSON).
public enum InternalMetadata {
    struct Image: Decodable { let fileId: String; let width: Int?; let height: Int? }
    struct ImageGroup: Decodable { let image: [Image]? }
    struct Ref: Decodable { let gid: String?; let name: String? }
    struct Date: Decodable { let year: Int?; let month: Int?; let day: Int? }
    struct Album: Decodable { let gid: String?; let name: String?; let coverGroup: ImageGroup?; let date: Date? }
    struct TrackJSON: Decodable {
        let gid: String; let name: String?; let duration: Int?
        let artist: [Ref]?; let album: Album?; let canonicalUri: String?
    }
    struct Show: Decodable { let gid: String?; let name: String?; let coverImage: ImageGroup? }
    struct EpisodeJSON: Decodable { let gid: String; let name: String?; let duration: Int?; let show: Show?; let coverImage: ImageGroup? }

    static func images(_ group: ImageGroup?) -> [SpotifyImage] {
        (group?.image ?? []).compactMap { i in
            URL(string: "https://i.scdn.co/image/\(i.fileId)").map { SpotifyImage(url: $0, width: i.width, height: i.height) }
        }
    }

    static func base62ID(_ gid: String?) -> String? { gid.flatMap(SpotifyGID.base62(fromHex:)) }

    public static func track(from data: Data) throws -> Track {
        let t: TrackJSON
        do { t = try SpotifyJSON.decoder.decode(TrackJSON.self, from: data) }
        catch { throw SpotifyError.decoding("metadata track: \(error)") }
        guard let id = base62ID(t.gid) else { throw SpotifyError.decoding("metadata track: bad gid") }
        let artists = (t.artist ?? []).compactMap { a -> ArtistRef? in
            guard let name = a.name else { return nil }
            let artistID = base62ID(a.gid)
            return ArtistRef(id: artistID, name: name, uri: artistID.map { "spotify:artist:\($0)" } ?? "")
        }
        let album = t.album.map { a in
            let albumID = base62ID(a.gid)
            return AlbumRef(id: albumID, name: a.name ?? "", uri: albumID.map { "spotify:album:\($0)" } ?? "", images: images(a.coverGroup))
        }
        var track = Track(id: id, name: t.name ?? "", uri: t.canonicalUri ?? "spotify:track:\(id)",
                          durationMs: t.duration ?? 0, artists: artists, album: album)
        if let d = t.album?.date, let year = d.year {
            track.releaseDate = [year, d.month, d.day].compactMap { $0 }.enumerated()
                .map { $0.offset == 0 ? String($0.element) : String(format: "%02d", $0.element) }.joined(separator: "-")
        }
        return track
    }

    public static func episode(from data: Data) throws -> Track {
        let e: EpisodeJSON
        do { e = try SpotifyJSON.decoder.decode(EpisodeJSON.self, from: data) }
        catch { throw SpotifyError.decoding("metadata episode: \(error)") }
        guard let id = base62ID(e.gid) else { throw SpotifyError.decoding("metadata episode: bad gid") }
        let showID = base62ID(e.show?.gid)
        let show = ShowRef(id: showID, name: e.show?.name ?? "", uri: showID.map { "spotify:show:\($0)" } ?? "",
                           images: images(e.show?.coverImage))
        let own = images(e.coverImage)
        let base = Track(id: id, name: e.name ?? "", uri: "spotify:episode:\(id)", durationMs: e.duration ?? 0,
                         artists: [], album: own.isEmpty ? nil : AlbumRef(id: nil, name: show.name, uri: show.uri, images: own))
        return base.inShow(show)
    }
}
