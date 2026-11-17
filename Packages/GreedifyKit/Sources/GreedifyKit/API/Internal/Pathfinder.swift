import Foundation

/// Search through Pathfinder, the GraphQL service Spotify's own apps search with (`api-partner.spotify.com`).
/// Queries are persisted: the request names a query by the SHA-256 hash the web player ships, which changes when
/// Spotify updates the web player, so a stale hash is replaced by reading the current one from open.spotify.com.
/// It answers only Spotify's own User-Agent (others get 403 "Client/request not allowed").
public enum Pathfinder {
    public static let url = URL(string: "https://api-partner.spotify.com/pathfinder/v2/query")!
    public static let userAgent = "Spotify/1.2.70.409 OSX_ARM64/0 (MacBookAir10,1)"
    /// `searchDesktop` as of 2026-11-17 (web player `xpui-routes-search.bdb477e8.js`).
    public static let knownSearchHash = "eef7cc54888d91bdd6802623477873caa3948ae173a0c34fd86827b267e94c03"

    /// `getEpisodeOrChapter` (web-player main script, 2026-11-17): one episode with its show and resume point.
    public static let episodeHash = "5f77db47e5a2ce6680330bb61317aa09e17ddd1d189513cb218e7cd3e43288be"

    static func episodeBody(_ uri: String) -> [String: Any] {
        ["operationName": "getEpisodeOrChapter",
         "variables": ["uri": uri, "includeEpisodeContentRatingsV2": false],
         "extensions": ["persistedQuery": ["version": 1, "sha256Hash": episodeHash]]]
    }

    /// One episode; a restricted or unknown one is `.notFound`.
    public static func episode(_ data: Data) throws -> Track {
        struct Union: Decodable { let episodeUnionV2: Failable<EpisodeData>? }
        struct Envelope: Decodable { let data: Union? }
        let envelope: Envelope
        do { envelope = try JSONDecoder().decode(Envelope.self, from: data) }
        catch { throw SpotifyError.decoding("pathfinder episode: \(error)") }
        guard let e = envelope.data?.episodeUnionV2?.value else { throw SpotifyError.notFound }
        return episodeTrack(e)
    }

    static func episodeTrack(_ e: EpisodeData) -> Track {
        let s = e.podcastV2?.data
        let show = ShowRef(id: s.map { id($0.uri) }, name: s?.name ?? "", uri: s?.uri ?? "", images: s?.coverArt?.images ?? [])
        var t = Track(id: id(e.uri), name: e.name ?? "", uri: e.uri, durationMs: e.duration?.totalMilliseconds ?? 0, artists: [],
                      album: e.coverArt.map { AlbumRef(id: nil, name: show.name, uri: show.uri, images: $0.images) })
        t.releaseDate = e.releaseDate?.isoString.map { String($0.prefix(10)) }
        if let played = e.playedState {
            t.resumePoint = ResumePoint(fullyPlayed: played.state == "COMPLETED", resumePositionMs: played.playPositionMilliseconds ?? 0)
        }
        return t.inShow(show)
    }

    static func searchBody(_ query: String, offset: Int, limit: Int, hash: String) -> [String: Any] {
        [
            "operationName": "searchDesktop",
            "variables": [
                "searchTerm": query, "offset": offset, "limit": limit, "numberOfTopResults": limit,
                "includeAudiobooks": false, "includeArtistHasConcertsField": false, "includePreReleases": false,
                "includeLocalConcertsField": false, "includeAuthors": false,
            ],
            "extensions": ["persistedQuery": ["version": 1, "sha256Hash": hash]],
        ]
    }

    static func isStaleHash(_ data: Data) -> Bool {
        String(decoding: data.prefix(2_000), as: UTF8.self).contains("PersistedQueryNotFound")
    }

    // MARK: Reading results

    struct Sources: Decodable {
        struct Source: Decodable { let url: String; let width: Int?; let height: Int? }
        let sources: [Source]?
        var images: [SpotifyImage] { (sources ?? []).compactMap { s in URL(string: s.url).map { SpotifyImage(url: $0, width: s.width, height: s.height) } } }
    }
    struct Profile: Decodable { let name: String? }
    struct ArtistItem: Decodable { let uri: String; let profile: Profile? }
    struct Artists: Decodable { let items: [ArtistItem]? }
    struct Duration: Decodable { let totalMilliseconds: Int? }
    struct AlbumOfTrack: Decodable { let uri: String; let name: String?; let coverArt: Sources? }
    struct TrackData: Decodable {
        let uri: String; let name: String?; let duration: Duration?; let artists: Artists?; let albumOfTrack: AlbumOfTrack?
    }
    struct AlbumData: Decodable { let uri: String; let name: String?; let artists: Artists?; let coverArt: Sources? }
    struct ArtistData: Decodable {
        struct Visuals: Decodable { let avatarImage: Sources? }
        let uri: String; let profile: Profile?; let visuals: Visuals?
    }
    struct PlaylistData: Decodable {
        struct Images: Decodable { let items: [Sources]? }
        struct Owner: Decodable { struct Data: Decodable { let name: String?; let username: String? }; let data: Data? }
        let uri: String; let name: String?; let images: Images?; let ownerV2: Owner?
    }
    struct ShowData: Decodable { let uri: String; let name: String?; let coverArt: Sources? }
    struct EpisodeData: Decodable {
        struct Release: Decodable { let isoString: String? }
        struct Played: Decodable { let playPositionMilliseconds: Int?; let state: String? }
        struct Show: Decodable { let data: ShowData? }
        let uri: String; let name: String?; let duration: Duration?; let releaseDate: Release?
        let playedState: Played?; let coverArt: Sources?; let podcastV2: Show?
    }
    struct Wrapped<T: Decodable>: Decodable { let data: T? }
    struct TrackWrapper: Decodable { let item: Wrapped<TrackData>? }
    struct Section<T: Decodable>: Decodable { let totalCount: Int?; let items: [T]? }
    struct Search: Decodable {
        let tracksV2: Section<TrackWrapper>?
        let albumsV2: Section<Wrapped<AlbumData>>?
        let artists: Section<Wrapped<ArtistData>>?
        let playlists: Section<Wrapped<PlaylistData>>?
        let podcasts: Section<Wrapped<ShowData>>?
        let episodes: Section<Wrapped<EpisodeData>>?
    }
    struct Envelope: Decodable { struct Data: Decodable { let searchV2: Search? }; let data: Data? }

    static func id(_ uri: String) -> String { String(uri.split(separator: ":").last ?? "") }

    static func artistRefs(_ a: Artists?) -> [ArtistRef] {
        (a?.items ?? []).map { ArtistRef(id: id($0.uri), name: $0.profile?.name ?? "", uri: $0.uri) }
    }

    static func page<T>(_ items: [T], _ total: Int?, offset: Int, limit: Int) -> Paging<T> {
        let total = total ?? items.count
        return Paging(items: items, next: offset + items.count < total && !items.isEmpty ? URL(string: "greedify://next") : nil,
                      offset: offset, limit: limit, total: total)
    }

    public static func searchResults(_ data: Data, types: [SearchType], offset: Int, limit: Int) throws -> SearchResults {
        let search: Search
        do {
            guard let s = try JSONDecoder().decode(Envelope.self, from: data).data?.searchV2 else {
                throw SpotifyError.decoding("pathfinder search: no results")
            }
            search = s
        } catch let error as SpotifyError { throw error } catch { throw SpotifyError.decoding("pathfinder search: \(error)") }
        let want = Set(types)

        let tracks = (search.tracksV2?.items ?? []).compactMap { $0.item?.data }.map { t in
            Track(id: id(t.uri), name: t.name ?? "", uri: t.uri, durationMs: t.duration?.totalMilliseconds ?? 0,
                  artists: artistRefs(t.artists),
                  album: t.albumOfTrack.map { AlbumRef(id: id($0.uri), name: $0.name ?? "", uri: $0.uri, images: $0.coverArt?.images ?? []) })
        }
        let albums = (search.albumsV2?.items ?? []).compactMap(\.data).map { a in
            Album(id: id(a.uri), name: a.name ?? "", uri: a.uri, images: a.coverArt?.images ?? [], artists: artistRefs(a.artists), totalTracks: nil)
        }
        let artists = (search.artists?.items ?? []).compactMap(\.data).map { a in
            Artist(id: id(a.uri), name: a.profile?.name ?? "", uri: a.uri, images: a.visuals?.avatarImage?.images ?? [])
        }
        let playlists = (search.playlists?.items ?? []).compactMap(\.data).map { p in
            Playlist(id: id(p.uri), name: p.name ?? "", uri: p.uri, images: p.images?.items?.first?.images ?? [],
                     owner: PlaylistOwner(id: p.ownerV2?.data?.username ?? "", displayName: p.ownerV2?.data?.name),
                     collaborative: false, snapshotId: "", trackCount: 0)
        }
        let shows = (search.podcasts?.items ?? []).compactMap(\.data).map { s in
            Show(id: id(s.uri), name: s.name ?? "", uri: s.uri, images: s.coverArt?.images ?? [], totalEpisodes: nil, description: nil)
        }
        let episodes = (search.episodes?.items ?? []).compactMap(\.data).map(episodeTrack)

        var results = SearchResults(
            tracks: want.contains(.track) ? page(tracks, search.tracksV2?.totalCount, offset: offset, limit: limit) : nil,
            albums: want.contains(.album) ? page(albums, search.albumsV2?.totalCount, offset: offset, limit: limit) : nil,
            artists: want.contains(.artist) ? page(artists, search.artists?.totalCount, offset: offset, limit: limit) : nil,
            playlists: want.contains(.playlist) ? page(playlists, search.playlists?.totalCount, offset: offset, limit: limit) : nil)
        if want.contains(.show) { results.shows = page(shows, search.podcasts?.totalCount, offset: offset, limit: limit) }
        if want.contains(.episode) { results.episodes = page(episodes, search.episodes?.totalCount, offset: offset, limit: limit) }
        return results
    }

    // MARK: Finding the current hash

    /// Reads `searchDesktop`'s hash from the web player: open.spotify.com names the web-player script, which maps the
    /// search route's chunk to its build hash; that chunk holds the persisted queries.
    public static func discoverSearchHash(transport: HTTPTransport) async throws -> String {
        func get(_ url: String) async throws -> String {
            var request = URLRequest(url: URL(string: url)!)
            request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0 Safari/537.36",
                             forHTTPHeaderField: "User-Agent")
            let (data, http) = try await transport.send(request)
            guard http.statusCode == 200 else { throw SpotifyError.http(status: http.statusCode, message: "web player") }
            return String(decoding: data, as: UTF8.self)
        }
        func first(_ pattern: String, in text: String) -> String? {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let m = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), m.numberOfRanges > 1,
                  let r = Range(m.range(at: 1), in: text) else { return nil }
            return String(text[r])
        }
        let base = "https://open.spotifycdn.com/cdn/build/web-player/"
        let page = try await get("https://open.spotify.com/")
        guard let player = first(#"(https://open\.spotifycdn\.com/cdn/build/web-player/web-player\.[0-9a-f]+\.js)"#, in: page)
        else { throw SpotifyError.decoding("web player script not found") }
        let script = try await get(player)
        guard let chunk = first(#"(\d+):"xpui-routes-search""#, in: script) else { throw SpotifyError.decoding("search chunk not found") }
        let pattern = NSRegularExpression.escapedPattern(for: chunk) + #":"([0-9a-f]{8})""#
        let regex = try NSRegularExpression(pattern: pattern)
        let candidates = regex.matches(in: script, range: NSRange(script.startIndex..., in: script)).compactMap {
            Range($0.range(at: 1), in: script).map { String(script[$0]) }
        }
        for build in candidates {
            guard let source = try? await get("\(base)xpui-routes-search.\(build).js") else { continue }
            if let hash = first(#""searchDesktop","query","([0-9a-f]{64})""#, in: source) { return hash }
        }
        throw SpotifyError.decoding("searchDesktop hash not found")
    }
}
