import Foundation

/// Reads the library from Spotify's internal services: the playlist list (`playlist/v2/user/<u>/rootlist`), one
/// playlist (`playlist/v2/playlist/<id>`) and the saved sets (`collection/v2/paging`). All return URIs; song, album
/// and artist details come from `InternalMetadata`.
public enum InternalLibrary {
    public struct Entry: Sendable, Hashable {
        public let uri: String
        /// ISO 8601, as the Web API's `added_at`.
        public let addedAt: String?
    }

    /// A playlist from the rootlist or its own contents.
    public struct PlaylistInfo: Sendable {
        public let uri: String
        public let name: String
        public let owner: String
        public let revision: String
        public let length: Int
        public let collaborative: Bool
        /// A custom picture or a Spotify-made playlist's image; nil for a plain playlist (its cover is a mosaic).
        public let imageURL: URL?
        public let items: [Entry]

        public func playlist(images: [SpotifyImage]) -> Playlist {
            let id = String(uri.split(separator: ":").last ?? "")
            let own = imageURL.map { [SpotifyImage(url: $0, width: 640, height: 640)] } ?? []
            return Playlist(id: id, name: name, uri: uri, images: own.isEmpty ? images : own,
                            owner: PlaylistOwner(id: owner, displayName: nil), collaborative: collaborative,
                            snapshotId: revision, trackCount: length)
        }
    }

    struct Attributes: Decodable {
        struct Format: Decodable { let key: String; let value: String? }
        let name: String?
        let collaborative: Bool?
        let picture: String?
        let formatAttributes: [Format]?
        let timestamp: String?
    }
    struct Item: Decodable { let uri: String; let attributes: Attributes? }
    struct Meta: Decodable {
        let revision: String?; let length: Int?; let attributes: Attributes?; let ownerUsername: String?
    }
    struct Contents: Decodable { let items: [Item]?; let metaItems: [Meta]? }
    struct PlaylistJSON: Decodable {
        let revision: String?; let length: Int?; let attributes: Attributes?; let ownerUsername: String?; let contents: Contents?
    }

    static func image(_ a: Attributes?) -> URL? {
        if let picture = a?.picture, let bytes = Data(base64Encoded: picture), !bytes.isEmpty {
            return URL(string: "https://i.scdn.co/image/\(bytes.map { String(format: "%02x", $0) }.joined())")
        }
        return a?.formatAttributes?.first { $0.key == "image_url" }?.value.flatMap(URL.init(string:))
    }

    static func iso(ms: String?) -> String? { ms.flatMap(Double.init).map { iso(seconds: $0 / 1000) } }
    static func iso(seconds: Double) -> String {
        let f = ISO8601DateFormatter()
        return f.string(from: Date(timeIntervalSince1970: seconds.rounded(.down)))
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data, _ what: String) throws -> T {
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw SpotifyError.decoding("\(what): \(error)") }
    }

    /// The user's playlists in sidebar order, folders left out (their contents stay, flattened).
    public static func rootlist(_ data: Data) throws -> [PlaylistInfo] {
        let root = try decode(PlaylistJSON.self, data, "rootlist")
        let items = root.contents?.items ?? [], metas = root.contents?.metaItems ?? []
        return items.enumerated().compactMap { i, item in
            guard item.uri.hasPrefix("spotify:playlist:") else { return nil }
            let meta = i < metas.count ? metas[i] : nil
            return PlaylistInfo(uri: item.uri, name: meta?.attributes?.name ?? "", owner: meta?.ownerUsername ?? "",
                                revision: meta?.revision ?? "", length: meta?.length ?? 0,
                                collaborative: meta?.attributes?.collaborative ?? false,
                                imageURL: image(meta?.attributes), items: [])
        }
    }

    public static func playlistContents(_ data: Data, uri: String = "") throws -> PlaylistInfo {
        let p = try decode(PlaylistJSON.self, data, "playlist")
        let items = (p.contents?.items ?? []).map { Entry(uri: $0.uri, addedAt: iso(ms: $0.attributes?.timestamp)) }
        return PlaylistInfo(uri: uri, name: p.attributes?.name ?? "", owner: p.ownerUsername ?? "", revision: p.revision ?? "",
                            length: p.length ?? items.count, collaborative: p.attributes?.collaborative ?? false,
                            imageURL: image(p.attributes), items: items)
    }

    /// One page of a saved set; `next` continues it.
    public static func collection(_ data: Data) throws -> (items: [Entry], next: String?) {
        struct Page: Decodable {
            struct Item: Decodable { let uri: String; let added_at: String? }
            let items: [Item]?; let next_page_token: String?
        }
        let page = try decode(Page.self, data, "collection")
        return ((page.items ?? []).map { Entry(uri: $0.uri, addedAt: $0.added_at.flatMap(Double.init).map { iso(seconds: $0) }) },
                page.next_page_token?.nilIfEmpty)
    }

    /// A show's name and episodes, newest first (`context-resolve/v1/spotify:show:<id>`). Its `image_url` holds raw
    /// bytes, invalid UTF-8 that JSONDecoder refuses, so the text is cleaned first.
    public static func showContext(_ data: Data) throws -> (name: String, episodes: [Entry]) {
        struct Context: Decodable {
            struct Page: Decodable {
                struct Item: Decodable { struct Meta: Decodable { let added_at: String? }; let uri: String; let metadata: Meta? }
                let tracks: [Item]?
            }
            let metadata: [String: String]?
            let pages: [Page]?
        }
        let clean = Data(String(decoding: data, as: UTF8.self).unicodeScalars
            .map { $0.value < 0x20 && $0 != "\n" && $0 != "\t" ? " " : Character($0) }.map(String.init).joined().utf8)
        guard !clean.isEmpty else { throw SpotifyError.notFound }
        let c = try decode(Context.self, clean, "show")
        let items = (c.pages ?? []).flatMap { $0.tracks ?? [] }
        let entries = items.map { Entry(uri: $0.uri, addedAt: iso(ms: $0.metadata?.added_at)) }
            .enumerated().sorted { ($0.element.addedAt ?? "", $0.offset) > ($1.element.addedAt ?? "", $1.offset) }.map(\.element)
        return (c.metadata?["context_description"] ?? "", entries)
    }

    /// A plain playlist's cover, as Spotify draws it: four different album covers in a grid, or the first one.
    public static func mosaic(_ tracks: [Track]) -> SpotifyImage? {
        var ids: [String] = []
        for t in tracks {
            guard let url = t.album?.images.best(minSide: 640)?.url ?? t.album?.images.first?.url else { continue }
            let id = url.lastPathComponent
            if !ids.contains(id) { ids.append(id) }
            if ids.count == 4 { break }
        }
        guard let first = ids.first else { return nil }
        if ids.count < 4 { return SpotifyImage(url: URL(string: "https://i.scdn.co/image/\(first)")!, width: 640, height: 640) }
        return SpotifyImage(url: URL(string: "https://mosaic.scdn.co/640/\(ids.joined())")!, width: 640, height: 640)
    }
}

extension InternalMetadata {
    struct AlbumGroup: Decodable { let album: [Ref]? }
    struct TrackList: Decodable { let track: [Ref]? }
    struct AlbumJSON: Decodable {
        let gid: String; let name: String?; let artist: [Ref]?; let coverGroup: ImageGroup?; let disc: [TrackList]?
    }
    struct ArtistJSON: Decodable {
        let gid: String; let name: String?; let portraitGroup: ImageGroup?
        let topTrack: [TrackList]?; let albumGroup: [AlbumGroup]?; let singleGroup: [AlbumGroup]?
    }

    static func artistRefs(_ refs: [Ref]?) -> [ArtistRef] {
        (refs ?? []).compactMap { a in
            guard let name = a.name else { return nil }
            let id = base62ID(a.gid)
            return ArtistRef(id: id, name: name, uri: id.map { "spotify:artist:\($0)" } ?? "")
        }
    }

    /// An album and its songs' URIs, disc by disc (`metadata/4/album/<gid>`).
    public static func album(from data: Data) throws -> (album: GreedifyKit.Album, trackURIs: [String]) {
        let a: AlbumJSON
        do { a = try SpotifyJSON.decoder.decode(AlbumJSON.self, from: data) }
        catch { throw SpotifyError.decoding("metadata album: \(error)") }
        guard let id = base62ID(a.gid) else { throw SpotifyError.decoding("metadata album: bad gid") }
        let tracks = (a.disc ?? []).flatMap { $0.track ?? [] }.compactMap { base62ID($0.gid) }.map { "spotify:track:\($0)" }
        let album = GreedifyKit.Album(id: id, name: a.name ?? "", uri: "spotify:album:\(id)", images: images(a.coverGroup),
                          artists: artistRefs(a.artist), totalTracks: tracks.count)
        return (album, tracks)
    }

    /// An artist, their popular songs (the account's country first) and their albums then singles (`metadata/4/artist/<gid>`).
    public static func artist(from data: Data) throws -> (artist: Artist, topTrackURIs: [String], albumURIs: [String]) {
        let a: ArtistJSON
        do { a = try SpotifyJSON.decoder.decode(ArtistJSON.self, from: data) }
        catch { throw SpotifyError.decoding("metadata artist: \(error)") }
        guard let id = base62ID(a.gid) else { throw SpotifyError.decoding("metadata artist: bad gid") }
        let top = (a.topTrack?.first?.track ?? []).compactMap { base62ID($0.gid) }.map { "spotify:track:\($0)" }
        let albums = ((a.albumGroup ?? []) + (a.singleGroup ?? [])).compactMap { $0.album?.first.flatMap { base62ID($0.gid) } }
            .map { "spotify:album:\($0)" }
        let artist = Artist(id: id, name: a.name ?? "", uri: "spotify:artist:\(id)", images: images(a.portraitGroup))
        return (artist, top, albums)
    }
}
