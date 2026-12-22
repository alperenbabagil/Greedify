import Foundation
import os

private let log = Logger(subsystem: "com.alperen.greedify", category: "api")

/// The live link to Spotify's dealer (a WebSocket), whose connection id lets Greedify join Connect as an observer.
public protocol DealerConnection: Sendable {
    /// The open connection's id, connecting (with `token`) first if there's none.
    func connectionID(token: String) async throws -> String
    /// Drops the connection; the next call reconnects.
    func reset() async
}

/// Spotify through its own internal APIs (spclient and Connect), signed in with librespot's saved login: no developer
/// app, no Web API quota. Playback goes through Connect: Greedify joins as a hidden device that can't play, reads the
/// cluster (devices and the active player) and sends commands from it to the speaker. Song details come from the
/// metadata service; the library from the playlist and collection services; search and episodes from Pathfinder.
public actor InternalSpotifyAPI: SpotifyAPI {
    public static let base = URL(string: "https://spclient.wg.spotify.com")!

    let tokens: SessionTokenProvider
    let transport: HTTPTransport
    let dealer: DealerConnection
    /// Greedify's own Connect device id: commands are sent from it.
    let observerID: String
    let errors: ErrorLog
    private var metadata: [String: Track] = [:]
    private var searchHash = Pathfinder.knownSearchHash
    private var shows: [String: (at: Date, value: (name: String, episodes: [InternalLibrary.Entry]))] = [:]
    /// Songs and episodes the metadata service doesn't know (removed, or episodes): asked once per session.
    private var missing: Set<String> = []
    private var albums: [String: (album: Album, trackURIs: [String])] = [:]
    private var artists: [String: (artist: Artist, topTrackURIs: [String], albumURIs: [String])] = [:]
    private var mosaics: [String: [SpotifyImage]] = [:]
    private var savedSets: [String: (at: Date, entries: [InternalLibrary.Entry])] = [:]
    private var lastActiveDeviceID: String?

    public init(tokens: SessionTokenProvider, transport: HTTPTransport, dealer: DealerConnection,
                observerID: String = InternalSpotifyAPI.newObserverID(), errors: ErrorLog = .shared) {
        self.tokens = tokens; self.transport = transport; self.dealer = dealer
        self.observerID = observerID; self.errors = errors
    }

    public static func newObserverID() -> String {
        (0..<20).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    // MARK: Request pipeline

    enum Method: String { case get = "GET", put = "PUT", post = "POST" }

    /// Sends a request with the session token; on 401 fetches a fresh token (and dealer connection) and retries once.
    @discardableResult
    func send(_ method: Method, _ path: String, json: Any? = nil, query: [String: String] = [:],
              connection: Bool = false, quietNotFound: Bool = false) async throws -> Data {
        var attempt = 0
        while true {
            let token = try await tokens.token().accessToken
            var c = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
            if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
            var request = URLRequest(url: c.url!)
            request.httpMethod = method.rawValue
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            if connection { request.setValue(try await dealer.connectionID(token: token), forHTTPHeaderField: "X-Spotify-Connection-Id") }
            if let json {
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.httpBody = try JSONSerialization.data(withJSONObject: json)
            }
            let data: Data, http: HTTPURLResponse
            do { (data, http) = try await transport.send(request) } catch {
                if error is CancellationError { throw error }
                errors.record("\(method.rawValue) \(path): \(error)", category: "api")
                throw error
            }
            log.info("internal \(method.rawValue, privacy: .public) \(path, privacy: .public) → \(http.statusCode)")
            switch http.statusCode {
            case 200..<300: return data
            case 401 where attempt == 0:
                attempt += 1
                await tokens.invalidate()
                await dealer.reset()
            case 404 where quietNotFound:
                throw SpotifyError.notFound
            default:
                let error = SpotifyError.from(status: http.statusCode, headers: http.allHeaderFields, body: data)
                errors.record("internal \(method.rawValue) \(path) → \(http.statusCode): \(String(decoding: data.prefix(200), as: UTF8.self))",
                              category: "api")
                throw error
            }
        }
    }

    // MARK: Connect

    /// Joins (or refreshes) Greedify's hidden observer device and returns the cluster.
    func cluster() async throws -> ConnectCluster {
        let body: [String: Any] = [
            "member_type": "CONNECT_STATE",
            "device": ["device_info": [
                "can_play": false, "name": "Greedify", "device_type": "COMPUTER",
                "capabilities": ["can_be_player": false, "hidden": true, "is_observable": true,
                                 "supports_command_request": true, "supports_transfer_command": true],
            ]],
        ]
        let data = try await send(.put, "connect-state/v1/devices/\(observerID)", json: body, connection: true)
        let cluster = try ConnectCluster.decode(data)
        lastActiveDeviceID = cluster.activeDeviceID
        return cluster
    }

    func target(_ deviceID: String?) async throws -> String {
        if let deviceID { return deviceID }
        if let active = try await cluster().activeDeviceID { return active }
        throw SpotifyError.noActiveDevice
    }

    func command(_ command: ConnectCommand, to deviceID: String? = nil) async throws {
        let to = try await target(deviceID)
        try await send(.post, "connect-state/v1/player/command/from/\(observerID)/to/\(to)", json: command.body)
    }

    // MARK: Metadata

    /// A song's or episode's details, cached for the session.
    func item(_ uri: String) async throws -> Track? {
        if let cached = metadata[uri] { return cached }
        if missing.contains(uri) { return nil }
        let parts = uri.split(separator: ":")
        guard parts.count == 3 else { return nil }
        let track: Track
        do {
            switch parts[1] {
            case "track":
                guard let hex = SpotifyGID.hex(fromBase62: String(parts[2])) else { return nil }
                track = try InternalMetadata.track(from: try await send(.get, "metadata/4/track/\(hex)", query: ["market": "from_token"],
                                                                        quietNotFound: true))
            case "episode":
                // metadata/4 answers 404 for every episode now; Pathfinder has them, with the show and resume point.
                track = try Pathfinder.episode(try await pathfinder(Pathfinder.episodeBody(uri)))
            default: return nil
            }
        } catch SpotifyError.notFound {
            missing.insert(uri)
            return nil
        }
        if metadata.count > 2_000 { metadata.removeAll() }
        metadata[uri] = track
        return track
    }

    // MARK: Player

    public func playbackState() async throws -> PlaybackState? {
        let cluster = try await cluster()
        guard cluster.activeDeviceID != nil else { return nil }
        var item: Track?
        if let uri = cluster.trackURI { item = try await self.item(uri) }
        return cluster.playbackState(item: item)
    }

    public func devices() async throws -> [Device] { try await cluster().devices }

    public func play(_ request: PlayRequest, deviceID: String?) async throws { try await command(.play(request), to: deviceID) }
    public func pause() async throws { try await command(.pause) }
    public func next() async throws { try await command(.next) }
    public func previous() async throws { try await command(.previous) }
    public func seek(toMs: Int) async throws { try await command(.seek(toMs)) }
    public func setShuffle(_ on: Bool) async throws { try await command(.shuffle(on)) }
    public nonisolated var playsCarryModes: Bool { true }
    public func setRepeat(_ mode: RepeatMode) async throws { try await command(.repeatMode(mode)) }
    public func addToQueue(uri: String) async throws { try await command(.addToQueue(uri)) }

    public func setVolume(_ percent: Int) async throws {
        let to = try await target(nil)
        try await send(.put, "connect-state/v1/connect/volume/from/\(observerID)/to/\(to)", json: ConnectCommand.volumeBody(percent))
    }

    public func transferPlayback(to deviceID: String, play: Bool) async throws {
        // From the active device; with none, from the target itself ("transfer from wherever it was").
        let from = try await cluster().activeDeviceID ?? deviceID
        try await send(.post, "connect-state/v1/connect/transfer/from/\(from)/to/\(deviceID)",
                       json: ["transfer_options": ["restore_paused": play ? "resume" : "pause"]])
    }

    public func queue() async throws -> QueueResponse {
        let cluster = try await cluster()
        var current: Track?
        if let uri = cluster.trackURI { current = try await item(uri) }
        var upNext: [Track] = []
        for uri in cluster.nextURIs.prefix(20) {
            if let track = try? await item(uri) { upNext.append(track) }
        }
        return QueueResponse(currentlyPlaying: current, queue: upNext)
    }

    // MARK: Library

    public func currentUser() async throws -> SpotifyUser {
        let username = try await tokens.token().username
        struct Profile: Decodable { let name: String? }
        let data = try? await send(.get, "user-profile-view/v3/profile/\(username)")
        let name = data.flatMap { try? JSONDecoder().decode(Profile.self, from: $0) }?.name
        return SpotifyUser(id: username, displayName: name)
    }


    public func myPlaylists(offset: Int, limit: Int) async throws -> Paging<Playlist> {
        let username = try await tokens.token().username
        let all = try InternalLibrary.rootlist(try await send(.get, "playlist/v2/user/\(username)/rootlist",
                                                              query: ["decorate": "revision,attributes,length,owner", "from": "0", "length": "1000"]))
        let slice = Array(all.dropFirst(offset).prefix(limit))
        var playlists: [Playlist] = []
        for info in slice {
            playlists.append(info.playlist(images: info.imageURL == nil ? await mosaic(info) : []))
        }
        return Self.page(playlists, offset: offset, limit: limit, total: all.count)
    }

    public func playlist(id: String) async throws -> Playlist {
        let info = try await contents(id, from: 0, length: 0)
        return info.playlist(images: info.imageURL == nil ? await mosaic(info) : [])
    }

    public func playlistItems(id: String, offset: Int, limit: Int) async throws -> Paging<PlaylistItem> {
        let info = try await contents(id, from: offset, length: limit)
        let details = await items(info.items.map(\.uri))
        let items = info.items.map { PlaylistItem(addedAt: $0.addedAt, track: details[$0.uri]) }
        return Self.page(items, offset: offset, limit: limit, total: info.length)
    }

    func contents(_ id: String, from: Int, length: Int) async throws -> InternalLibrary.PlaylistInfo {
        try InternalLibrary.playlistContents(
            try await send(.get, "playlist/v2/playlist/\(id)",
                           query: ["decorate": "revision,attributes,length,owner", "from": String(from), "length": String(length)]),
            uri: "spotify:playlist:\(id)")
    }

    /// A plain playlist's cover from its first songs, kept per revision.
    func mosaic(_ info: InternalLibrary.PlaylistInfo) async -> [SpotifyImage] {
        let key = "\(info.uri)@\(info.revision)"
        if let cached = mosaics[key] { return cached }
        let id = String(info.uri.split(separator: ":").last ?? "")
        guard info.length > 0, let first = try? await contents(id, from: 0, length: 12) else { return [] }
        let details = await items(first.items.map(\.uri))
        let image = InternalLibrary.mosaic(first.items.compactMap { details[$0.uri] }).map { [$0] } ?? []
        mosaics[key] = image
        return image
    }

    static func page<T>(_ items: [T], offset: Int, limit: Int, total: Int) -> Paging<T> {
        Paging(items: items, next: offset + items.count < total && !items.isEmpty ? URL(string: "greedify://next") : nil,
               offset: offset, limit: limit, total: total)
    }

    /// Details for many songs and episodes, 8 at a time; ones that fail are left out.
    func items(_ uris: [String]) async -> [String: Track] {
        var out: [String: Track] = [:]
        var pending = uris.filter { metadata[$0] == nil }
        for uri in uris { if let t = metadata[uri] { out[uri] = t } }
        while !pending.isEmpty {
            let batch = Array(pending.prefix(8)); pending.removeFirst(batch.count)
            await withTaskGroup(of: (String, Track?).self) { group in
                for uri in batch { group.addTask { (uri, try? await self.item(uri)) } }
                for await (uri, track) in group { if let track { out[uri] = track } }
            }
        }
        return out
    }

    /// A saved set (songs and albums, artists, shows, saved episodes), newest first; kept 30 s so a page-by-page
    /// load and the like flags read it once.
    func saved(_ set: String) async throws -> [InternalLibrary.Entry] {
        if let cached = savedSets[set], cached.at.timeIntervalSinceNow > -30 { return cached.entries }
        let username = try await tokens.token().username
        var entries: [InternalLibrary.Entry] = []
        var token: String?
        repeat {
            var body: [String: Any] = ["username": username, "set": set, "limit": 300]
            if let token { body["paging_token"] = token }
            let page = try InternalLibrary.collection(try await send(.post, "collection/v2/paging", json: body))
            entries += page.items; token = page.next
        } while token != nil && entries.count < 20_000
        entries.sort { ($0.addedAt ?? "") > ($1.addedAt ?? "") }
        savedSets[set] = (Date(), entries)
        return entries
    }
    /// Any public playlist's first 100 songs (a pasted mix link), from the playlist service like the user's own.
    public func publicPlaylistTracks(id: String) async throws -> [Track] {
        let info = try await contents(id, from: 0, length: 100)
        let details = await items(info.items.map(\.uri))
        return info.items.compactMap { details[$0.uri] }
    }
    public func savedTracks(offset: Int, limit: Int) async throws -> Paging<SavedTrack> {
        let all = try await saved("collection").filter { $0.uri.hasPrefix("spotify:track:") }
        let slice = Array(all.dropFirst(offset).prefix(limit))
        let details = await items(slice.map(\.uri))
        return Self.page(slice.compactMap { e in details[e.uri].map { SavedTrack(addedAt: e.addedAt, track: $0) } },
                         offset: offset, limit: limit, total: all.count)
    }
    public func savedAlbums(offset: Int, limit: Int) async throws -> Paging<SavedAlbum> {
        let all = try await saved("collection").filter { $0.uri.hasPrefix("spotify:album:") }
        var albums: [SavedAlbum] = []
        for e in all.dropFirst(offset).prefix(limit) {
            if let album = try? await albumDetails(e.uri).album { albums.append(SavedAlbum(addedAt: e.addedAt, album: album)) }
        }
        return Self.page(albums, offset: offset, limit: limit, total: all.count)
    }
    public func followedArtists(after: String?, limit: Int) async throws -> CursorPaging<Artist> {
        let all = try await saved("artist")
        let start = after.flatMap(Int.init) ?? 0
        var artists: [Artist] = []
        for e in all.dropFirst(start).prefix(limit) { if let a = try? await artistDetails(e.uri).artist { artists.append(a) } }
        let end = start + min(limit, max(0, all.count - start))
        return CursorPaging(items: artists, next: end < all.count ? URL(string: "greedify://next") : nil,
                            cursors: .init(after: end < all.count ? String(end) : nil), total: all.count)
    }
    public func albumTracks(id: String, offset: Int, limit: Int) async throws -> Paging<Track> {
        let album = try await albumDetails("spotify:album:\(id)")
        let slice = Array(album.trackURIs.dropFirst(offset).prefix(limit))
        let details = await items(slice)
        return Self.page(slice.compactMap { details[$0] }, offset: offset, limit: limit, total: album.trackURIs.count)
    }
    public func artistAlbums(id: String, offset: Int, limit: Int) async throws -> Paging<Album> {
        let artist = try await artistDetails("spotify:artist:\(id)")
        var albums: [Album] = []
        for uri in artist.albumURIs.dropFirst(offset).prefix(limit) { if let a = try? await albumDetails(uri).album { albums.append(a) } }
        return Self.page(albums, offset: offset, limit: limit, total: artist.albumURIs.count)
    }

    func albumDetails(_ uri: String) async throws -> (album: Album, trackURIs: [String]) {
        if let cached = albums[uri] { return cached }
        guard let hex = SpotifyGID.hex(fromBase62: String(uri.split(separator: ":").last ?? "")) else { throw SpotifyError.notFound }
        let album = try InternalMetadata.album(from: try await send(.get, "metadata/4/album/\(hex)", query: ["market": "from_token"]))
        albums[uri] = album
        return album
    }

    func artistDetails(_ uri: String) async throws -> (artist: Artist, topTrackURIs: [String], albumURIs: [String]) {
        if let cached = artists[uri] { return cached }
        guard let hex = SpotifyGID.hex(fromBase62: String(uri.split(separator: ":").last ?? "")) else { throw SpotifyError.notFound }
        let artist = try InternalMetadata.artist(from: try await send(.get, "metadata/4/artist/\(hex)", query: ["market": "from_token"]))
        artists[uri] = artist
        return artist
    }

    /// The artist's popular songs, from the artist's own metadata.
    public func topTracks(artistID: String) async throws -> [Track]? {
        let top = try await artistDetails("spotify:artist:\(artistID)").topTrackURIs
        let details = await items(top)
        return top.compactMap { details[$0] }
    }
    public func track(id: String) async throws -> Track {
        if let track = try await item("spotify:track:\(id)") { return track }
        throw SpotifyError.notFound
    }
    public func artist(id: String) async throws -> Artist { try await artistDetails("spotify:artist:\(id)").artist }
    public func savedShows(offset: Int, limit: Int) async throws -> Paging<SavedShow> {
        let all = try await saved("show")
        var shows: [SavedShow] = []
        for e in all.dropFirst(offset).prefix(limit) {
            // A show Spotify restricts here answers with nothing: left out.
            if let show = try? await show(id: String(e.uri.split(separator: ":").last ?? "")) { shows.append(SavedShow(show: show)) }
        }
        return Self.page(shows, offset: offset, limit: limit, total: all.count)
    }
    public func showEpisodes(id: String, offset: Int, limit: Int) async throws -> Paging<Track> {
        let episodes = try await showDetails(id).episodes
        let slice = Array(episodes.dropFirst(offset).prefix(limit)).map(\.uri)
        let details = await items(slice)
        return Self.page(slice.compactMap { details[$0] }, offset: offset, limit: limit, total: episodes.count)
    }
    public func savedEpisodes(offset: Int, limit: Int) async throws -> Paging<SavedEpisode> {
        let all = try await saved("listenlater")
        let slice = Array(all.dropFirst(offset).prefix(limit)).map(\.uri)
        let details = await items(slice)
        return Self.page(slice.compactMap { details[$0].map(SavedEpisode.init(episode:)) }, offset: offset, limit: limit, total: all.count)
    }
    /// A show: its name and episode count from its context, its cover from its newest episode.
    public func show(id: String) async throws -> Show {
        let details = try await showDetails(id)
        var images: [SpotifyImage] = []
        if let newest = details.episodes.first, let episode = try? await item(newest.uri) {
            images = episode.show?.images.isEmpty == false ? episode.show!.images : episode.album?.images ?? []
        }
        return Show(id: id, name: details.name, uri: "spotify:show:\(id)", images: images, totalEpisodes: details.episodes.count, description: nil)
    }

    /// A show's context, kept 10 minutes (a show page, its next-episode lookups and the saved list all read it).
    func showDetails(_ id: String) async throws -> (name: String, episodes: [InternalLibrary.Entry]) {
        if let cached = shows[id], cached.at.timeIntervalSinceNow > -600 { return cached.value }
        let value = try InternalLibrary.showContext(try await send(.get, "context-resolve/v1/spotify:show:\(id)"))
        shows[id] = (Date(), value)
        return value
    }
    public func saveToLibrary(uris: [String]) async throws { try await writeLibrary(uris, removed: false) }
    public func removeFromLibrary(uris: [String]) async throws { try await writeLibrary(uris, removed: true) }

    static func setName(_ uri: String) -> String {
        let kind = uri.split(separator: ":").dropFirst().first ?? ""
        return kind == "artist" ? "artist" : kind == "show" ? "show" : kind == "episode" ? "listenlater" : "collection"
    }

    /// Likes or unlikes, one write per set; the cached set follows at once so the hearts don't flicker back.
    func writeLibrary(_ uris: [String], removed: Bool) async throws {
        let username = try await tokens.token().username
        let groups = Dictionary(grouping: uris, by: Self.setName)
        for (set, members) in groups.sorted(by: { $0.key < $1.key }) {
            try await send(.post, "collection/v2/write", json: [
                "username": username, "set": set,
                "items": members.map { ["uri": $0, "is_removed": removed] },
            ])
            if var cached = savedSets[set] {
                cached.entries.removeAll { members.contains($0.uri) }
                if !removed {
                    let now = InternalLibrary.iso(seconds: Date().timeIntervalSince1970)
                    cached.entries.insert(contentsOf: members.map { InternalLibrary.Entry(uri: $0, addedAt: now) }, at: 0)
                }
                savedSets[set] = cached
            }
        }
    }

    /// One change to a playlist (or the rootlist), as Spotify's clients send them; returns the new revision.
    func change(_ path: String, _ op: [String: Any]) async throws -> String {
        let data = try await send(.post, path, json: [
            "deltas": [["ops": [op], "info": ["source": ["client": "WEBPLAYER"]]]],
            "wantResultingRevisions": false, "wantSyncResult": false, "nonces": [String](),
        ])
        struct Result: Decodable { let revision: String? }
        return (try? JSONDecoder().decode(Result.self, from: data))?.revision ?? ""
    }

    static func timestamp() -> String { String(Int(Date().timeIntervalSince1970 * 1000)) }
    public func libraryContains(uris: [String]) async throws -> [Bool] {
        var sets: [String: Set<String>] = [:]
        for name in Set(uris.map(Self.setName)) { sets[name] = Set(try await saved(name).map(\.uri)) }
        return uris.map { sets[Self.setName($0)]?.contains($0) ?? false }
    }
    public func addToPlaylist(id: String, uris: [String]) async throws -> String {
        let at = Self.timestamp()
        return try await change("playlist/v2/playlist/\(id)/changes", [
            "kind": "ADD", "add": ["items": uris.map { ["uri": $0, "attributes": ["timestamp": at]] }, "addLast": true],
        ])
    }
    /// Removes every occurrence of each song, as the Web API did.
    public func removeFromPlaylist(id: String, uris: [String], snapshotID: String?) async throws -> String {
        try await change("playlist/v2/playlist/\(id)/changes", [
            "kind": "REM", "rem": ["items": uris.map { ["uri": $0] }, "itemsAsKey": true],
        ])
    }
    /// A new playlist, put at the top of the user's list.
    public func createPlaylist(name: String, isPublic: Bool) async throws -> Playlist {
        struct Created: Decodable { let uri: String; let revision: String? }
        let data = try await send(.post, "playlist/v2/playlist", json: [
            "ops": [["kind": "UPDATE_LIST_ATTRIBUTES", "updateListAttributes": ["newAttributes": ["values": ["name": name]]]]],
        ])
        guard let created = try? JSONDecoder().decode(Created.self, from: data) else { throw SpotifyError.decoding("created playlist") }
        let username = try await tokens.token().username
        _ = try await change("playlist/v2/user/\(username)/rootlist/changes", [
            "kind": "ADD",
            "add": ["items": [["uri": created.uri, "attributes": ["timestamp": Self.timestamp(), "public": isPublic]]], "addFirst": true],
        ])
        let id = String(created.uri.split(separator: ":").last ?? "")
        return Playlist(id: id, name: name, uri: created.uri, images: [], owner: PlaylistOwner(id: username, displayName: nil),
                        collaborative: false, snapshotId: created.revision ?? "", trackCount: 0)
    }

    // MARK: Search

    /// Through Pathfinder, as Spotify's apps search; a stale query hash is replaced from the web player once.
    public func search(_ query: String, types: [SearchType], offset: Int, limit: Int) async throws -> SearchResults {
        var data = try await pathfinder(Pathfinder.searchBody(query, offset: offset, limit: limit, hash: searchHash))
        if Pathfinder.isStaleHash(data) {
            searchHash = try await Pathfinder.discoverSearchHash(transport: transport)
            log.notice("pathfinder: new searchDesktop hash \(self.searchHash, privacy: .public)")
            data = try await pathfinder(Pathfinder.searchBody(query, offset: offset, limit: limit, hash: searchHash))
        }
        return try Pathfinder.searchResults(data, types: types, offset: offset, limit: limit)
    }

    /// A Pathfinder query with the session token and Spotify's own User-Agent (it refuses others). A stale-hash error
    /// comes back as the body, whatever the status, for the caller to notice.
    func pathfinder(_ body: [String: Any]) async throws -> Data {
        var attempt = 0
        while true {
            var request = URLRequest(url: Pathfinder.url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(try await tokens.token().accessToken)", forHTTPHeaderField: "Authorization")
            request.setValue(Pathfinder.userAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("OSX_ARM64", forHTTPHeaderField: "app-platform")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json;charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, http) = try await transport.send(request)
            log.info("internal POST pathfinder → \(http.statusCode)")
            if http.statusCode == 401, attempt == 0 { attempt += 1; await tokens.invalidate(); continue }
            if (200..<300).contains(http.statusCode) || Pathfinder.isStaleHash(data) { return data }
            errors.record("internal POST pathfinder → \(http.statusCode): \(String(decoding: data.prefix(200), as: UTF8.self))", category: "api")
            throw SpotifyError.from(status: http.statusCode, headers: http.allHeaderFields, body: data)
        }
    }
}

/// The dealer over a `URLSessionWebSocketTask`: connects with the session token, reads the connection id from
/// Spotify's first message and pings every 30 s to keep it. Messages after the first (cluster pushes) are read and
/// dropped for now; Greedify polls.
public actor WebSocketDealer: DealerConnection {
    private var task: URLSessionWebSocketTask?
    private var id: String?
    private var token: String?
    private var keepAlive: Task<Void, Never>?
    private var connecting: Task<String, Error>?

    public init() {}

    public func connectionID(token: String) async throws -> String {
        if let id, self.token == token, task?.state == .running { return id }
        if let connecting { return try await connecting.value }
        reset()
        let task = URLSession.shared.webSocketTask(with: URL(string: "wss://dealer.spotify.com/?access_token=\(token)")!)
        self.task = task
        task.resume()
        let connect = Task<String, Error> {
            let deadline = Date().addingTimeInterval(15)
            while Date() < deadline {
                let message = try await task.receive()
                guard case .string(let text) = message,
                      let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
                      let headers = json["headers"] as? [String: String],
                      let id = headers["Spotify-Connection-Id"] else { continue }
                return id
            }
            throw SpotifyError.transport("Spotify's dealer sent no connection id")
        }
        connecting = connect
        defer { connecting = nil }
        do {
            let id = try await connect.value
            self.id = id; self.token = token
            startKeepAlive(task)
            return id
        } catch {
            reset()
            throw error is SpotifyError ? error : SpotifyError.transport("dealer: \(error.localizedDescription)")
        }
    }

    public func reset() {
        keepAlive?.cancel(); keepAlive = nil
        task?.cancel(with: .goingAway, reason: nil); task = nil
        id = nil; token = nil
    }

    private func startKeepAlive(_ task: URLSessionWebSocketTask) {
        keepAlive = Task { [weak self] in
            // Drain pushes so the socket's buffer doesn't fill, and ping on Spotify's schedule.
            let reader = Task { while !Task.isCancelled { if (try? await task.receive()) == nil { break } } }
            defer { reader.cancel() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                if Task.isCancelled { return }
                do { try await task.send(.string(#"{"type":"ping"}"#)) } catch { await self?.reset(); return }
            }
        }
    }
}
