import Foundation
import Testing
@testable import GreedifyKit

@Suite struct InternalLibraryMappingTests {
    static let rootlist = Data("""
    {"revision": "r0", "length": 4, "contents": {"pos": 0, "items": [
      {"uri": "spotify:playlist:5lUEkqw3YfwATLC8xenrAT", "attributes": {"timestamp": "1765153124000"}},
      {"uri": "spotify:start-group:6999f3a194d72062:New+Folder", "attributes": {}},
      {"uri": "spotify:playlist:37i9dQZF1E361CRGUdYdSL", "attributes": {}},
      {"uri": "spotify:end-group:6999f3a194d72062", "attributes": {}}],
     "metaItems": [
      {"revision": "rev1", "attributes": {"name": "Az", "collaborative": true}, "length": 6, "ownerUsername": "me"},
      {},
      {"revision": "rev2", "attributes": {"name": "Daily Mix 6", "formatAttributes": [
         {"key": "image_url", "value": "https://i.scdn.co/image/ab67"}]}, "length": 50, "ownerUsername": "spotify"},
      {}]}}
    """.utf8)

    @Test func rootlistSkipsFoldersAndReadsMetadata() throws {
        let entries = try InternalLibrary.rootlist(Self.rootlist)
        #expect(entries.map(\.uri) == ["spotify:playlist:5lUEkqw3YfwATLC8xenrAT", "spotify:playlist:37i9dQZF1E361CRGUdYdSL"])
        let az = entries[0].playlist(images: [])
        #expect(az.id == "5lUEkqw3YfwATLC8xenrAT" && az.name == "Az" && az.trackCount == 6)
        #expect(az.owner.id == "me" && az.collaborative && az.snapshotId == "rev1")
        #expect(entries[1].imageURL?.absoluteString == "https://i.scdn.co/image/ab67")
    }

    @Test func aPictureAttributeIsTheCover() throws {
        let data = Data(#"{"length": 1, "attributes": {"name": "Mine", "picture": "q83/9NV+WpmQV0EVY0Qt4Q=="}, "contents": {"items": []}}"#.utf8)
        let p = try InternalLibrary.playlistContents(data)
        // base64 of the 16-byte image id, as hex, on i.scdn.co.
        #expect(p.imageURL?.absoluteString == "https://i.scdn.co/image/abcdfff4d57e5a999057411563442de1")
    }

    @Test func playlistContents() throws {
        let data = Data("""
        {"revision": "rev9", "length": 3, "attributes": {"name": "Melodic"}, "ownerUsername": "me",
         "contents": {"pos": 0, "items": [
           {"uri": "spotify:track:5h2fvU32xygm4CIXdvHkZj", "attributes": {"timestamp": "1780999754000"}},
           {"uri": "spotify:local:a:b:c:1", "attributes": {}}]}}
        """.utf8)
        let p = try InternalLibrary.playlistContents(data)
        #expect(p.name == "Melodic" && p.revision == "rev9" && p.length == 3 && p.owner == "me")
        #expect(p.items.map(\.uri) == ["spotify:track:5h2fvU32xygm4CIXdvHkZj", "spotify:local:a:b:c:1"])
        #expect(p.items[0].addedAt == "2026-06-09T10:09:14Z" && p.items[1].addedAt == nil)
    }

    @Test func collectionPage() throws {
        let data = Data(#"{"items": [{"uri": "spotify:album:03i7Au8ht5adjNI3Us3ZFN", "added_at": "1716631103"}], "next_page_token": "abc"}"#.utf8)
        let page = try InternalLibrary.collection(data)
        #expect(page.items.map(\.uri) == ["spotify:album:03i7Au8ht5adjNI3Us3ZFN"])
        #expect(page.items[0].addedAt == "2024-05-25T09:58:23Z" && page.next == "abc")
    }

    @Test func albumAndArtistMetadata() throws {
        let album = try InternalMetadata.album(from: Data("""
        {"gid": "77e160d485354f8ca0c1ad50f9c0e619", "name": "Everything All The Time",
         "artist": [{"gid": "1a9dce97adc048e487ca6821ade7fefd", "name": "Band of Horses"}],
         "cover_group": {"image": [{"file_id": "ab67", "width": 640, "height": 640}]},
         "disc": [{"number": 1, "track": [{"gid": "2f0a7383f822435a8b67232bf16bb9ab"}]},
                  {"number": 2, "track": [{"gid": "4eb2f7f2e2604d03bc102e3451d4e521"}]}]}
        """.utf8))
        #expect(album.album.name == "Everything All The Time" && album.album.artists.first?.name == "Band of Horses")
        #expect(album.album.totalTracks == 2 && album.album.images.first?.width == 640)
        #expect(album.trackURIs == ["spotify:track:\(SpotifyGID.base62(fromHex: "2f0a7383f822435a8b67232bf16bb9ab")!)",
                                    "spotify:track:\(SpotifyGID.base62(fromHex: "4eb2f7f2e2604d03bc102e3451d4e521")!)"])

        let artist = try InternalMetadata.artist(from: Data("""
        {"gid": "1a9dce97adc048e487ca6821ade7fefd", "name": "Band of Horses",
         "portrait_group": {"image": [{"file_id": "ab6761", "width": 320, "height": 320}]},
         "top_track": [{"country": "TR", "track": [{"gid": "2f0a7383f822435a8b67232bf16bb9ab"}]}],
         "album_group": [{"album": [{"gid": "77e160d485354f8ca0c1ad50f9c0e619"}]}],
         "single_group": [{"album": [{"gid": "4eb2f7f2e2604d03bc102e3451d4e521"}]}]}
        """.utf8))
        #expect(artist.artist.name == "Band of Horses" && artist.artist.images?.first?.width == 320)
        #expect(artist.topTrackURIs.count == 1 && artist.albumURIs.count == 2)
        #expect(artist.albumURIs[0] == "spotify:album:\(SpotifyGID.base62(fromHex: "77e160d485354f8ca0c1ad50f9c0e619")!)")
    }

    @Test func mosaicFromFourDifferentCovers() {
        func track(_ cover: String) -> Track {
            Track(id: "x", name: "", uri: "", durationMs: 0, artists: [],
                  album: AlbumRef(id: nil, name: "", uri: "", images: [SpotifyImage(url: URL(string: "https://i.scdn.co/image/\(cover)")!, width: 640, height: 640)]))
        }
        #expect(InternalLibrary.mosaic([track("a"), track("a"), track("b"), track("c"), track("d")])?.url.absoluteString
                == "https://mosaic.scdn.co/640/abcd")
        #expect(InternalLibrary.mosaic([track("a"), track("b")])?.url.absoluteString == "https://i.scdn.co/image/a")
        #expect(InternalLibrary.mosaic([]) == nil)
    }
}

@Suite struct InternalLibraryAPITests {
    static let trackHex = InternalSpotifyAPITests.trackHex
    static let trackID = "2FsDybzWgntIa8M3Y7AenT"

    static func make(_ routes: @escaping (String) -> String?) -> (InternalSpotifyAPI, StubTransport) {
        let transport = StubTransport { request in
            let path = request.url!.path
            if path.hasPrefix("/metadata/4/track/") { return (200, String(decoding: InternalMetadataTests.trackJSON, as: UTF8.self), [:]) }
            if let body = routes(path) { return (200, body, [:]) }
            return (404, "", [:])
        }
        let provider = SessionTokenProvider(fetch: { Data(#"{"access_token":"t","expires_in":3600,"username":"me"}"#.utf8) })
        return (InternalSpotifyAPI(tokens: provider, transport: transport, dealer: InternalSpotifyAPITests.FakeDealer(),
                                   observerID: "obs"), transport)
    }

    @Test func likedSongsNewestFirstFromTheCollection() async throws {
        let (api, transport) = Self.make { path in
            path == "/collection/v2/paging" ? """
            {"items": [{"uri": "spotify:album:03i7Au8ht5adjNI3Us3ZFN", "added_at": "1716631103"},
                       {"uri": "spotify:track:\(Self.trackID)", "added_at": "1716631100"},
                       {"uri": "spotify:track:0000000000000000000001", "added_at": "1716631200"}]}
            """ : nil
        }
        let page = try await api.savedTracks(offset: 0, limit: 1)
        #expect(page.total == 2 && page.items.count == 1 && page.hasMore)
        let collection = try #require(transport.requests.first { $0.url?.path == "/collection/v2/paging" })
        #expect(collection.bodyJSON["set"] as? String == "collection" && collection.bodyJSON["username"] as? String == "me")
        #expect(try await api.libraryContains(uris: ["spotify:track:\(Self.trackID)", "spotify:track:nope"]) == [true, false])
    }

    @Test func playlistItemsWithSongDetails() async throws {
        let (api, transport) = Self.make { path in
            path == "/playlist/v2/playlist/pl1" ? """
            {"revision": "rev", "length": 5, "attributes": {"name": "Melodic"}, "ownerUsername": "me",
             "contents": {"items": [{"uri": "spotify:track:\(Self.trackID)", "attributes": {"timestamp": "1780999754000"}}]}}
            """ : nil
        }
        let page = try await api.playlistItems(id: "pl1", offset: 2, limit: 1)
        #expect(page.items.first?.track?.name == "O Father O Satan O Sun!" && page.total == 5 && page.offset == 2)
        let request = try #require(transport.requests.first { $0.url?.path == "/playlist/v2/playlist/pl1" })
        #expect(request.query("from") == "2" && request.query("length") == "1")
        let playlist = try await api.playlist(id: "pl1")
        #expect(playlist.name == "Melodic" && playlist.trackCount == 5 && playlist.snapshotId == "rev")
    }
}

@Suite struct InternalLibraryWriteTests {
    static func make() -> (InternalSpotifyAPI, StubTransport) {
        InternalLibraryAPITests.make { path in
            switch path {
            case "/collection/v2/write": return ""
            case "/playlist/v2/playlist": return #"{"uri":"spotify:playlist:11jgSM4wwVUZ3rvKwNlhpG","revision":"r1"}"#
            default: return path.hasSuffix("/changes") ? #"{"revision":"r2"}"# : nil
            }
        }
    }

    static func ops(_ request: URLRequest) -> [[String: Any]] {
        ((request.bodyJSON["deltas"] as? [[String: Any]])?.first?["ops"] as? [[String: Any]]) ?? []
    }

    @Test func likesGoToTheirSet() async throws {
        let (api, transport) = Self.make()
        try await api.saveToLibrary(uris: ["spotify:track:a", "spotify:album:b", "spotify:artist:c", "spotify:episode:d"])
        let writes = transport.requests.filter { $0.url?.path == "/collection/v2/write" }
        let bySet = Dictionary(uniqueKeysWithValues: writes.map { ($0.bodyJSON["set"] as! String, $0.bodyJSON) })
        #expect(Set(bySet.keys) == ["collection", "artist", "listenlater"])
        let items = bySet["collection"]?["items"] as? [[String: Any]]
        #expect(items?.compactMap { $0["uri"] as? String } == ["spotify:track:a", "spotify:album:b"])
        #expect(items?.allSatisfy { $0["is_removed"] as? Bool == false } == true && bySet["collection"]?["username"] as? String == "me")

        try await api.removeFromLibrary(uris: ["spotify:track:a"])
        let removal = try #require(transport.requests.last)
        #expect(((removal.bodyJSON["items"] as? [[String: Any]])?.first?["is_removed"] as? Bool) == true)
    }

    @Test func aLikeShowsInTheFlagsAtOnce() async throws {
        let (api, _) = InternalLibraryAPITests.make { path in
            path == "/collection/v2/paging" ? #"{"items": []}"# : path == "/collection/v2/write" ? "" : nil
        }
        #expect(try await api.libraryContains(uris: ["spotify:track:a"]) == [false])
        try await api.saveToLibrary(uris: ["spotify:track:a"])
        #expect(try await api.libraryContains(uris: ["spotify:track:a"]) == [true])
        try await api.removeFromLibrary(uris: ["spotify:track:a"])
        #expect(try await api.libraryContains(uris: ["spotify:track:a"]) == [false])
    }

    @Test func addAndRemovePlaylistItems() async throws {
        let (api, transport) = Self.make()
        #expect(try await api.addToPlaylist(id: "pl1", uris: ["spotify:track:a", "spotify:track:b"]) == "r2")
        let add = try #require(transport.requests.last)
        #expect(add.url?.path == "/playlist/v2/playlist/pl1/changes")
        let addOp = try #require(Self.ops(add).first)
        #expect(addOp["kind"] as? String == "ADD")
        let added = (addOp["add"] as? [String: Any])
        #expect((added?["items"] as? [[String: Any]])?.compactMap { $0["uri"] as? String } == ["spotify:track:a", "spotify:track:b"])
        #expect(added?["addLast"] as? Bool == true)

        #expect(try await api.removeFromPlaylist(id: "pl1", uris: ["spotify:track:a"], snapshotID: "r1") == "r2")
        let removal = try #require(transport.requests.last)
        let remOp = try #require(Self.ops(removal).first)
        #expect(remOp["kind"] as? String == "REM")
        #expect(((remOp["rem"] as? [String: Any])?["items"] as? [[String: Any]])?.first?["uri"] as? String == "spotify:track:a")
    }

    @Test func createPlaylistAddsItToTheTopOfTheList() async throws {
        let (api, transport) = Self.make()
        let playlist = try await api.createPlaylist(name: "New", isPublic: false)
        #expect(playlist.id == "11jgSM4wwVUZ3rvKwNlhpG" && playlist.name == "New" && playlist.owner.id == "me" && playlist.trackCount == 0)
        let create = try #require(transport.requests.first { $0.url?.path == "/playlist/v2/playlist" })
        let attrs = ((create.bodyJSON["ops"] as? [[String: Any]])?.first?["updateListAttributes"] as? [String: Any])?["newAttributes"] as? [String: Any]
        #expect((attrs?["values"] as? [String: Any])?["name"] as? String == "New")
        let root = try #require(transport.requests.last)
        #expect(root.url?.path == "/playlist/v2/user/me/rootlist/changes")
        let op = try #require(Self.ops(root).first)
        #expect(op["kind"] as? String == "ADD" && (op["add"] as? [String: Any])?["addFirst"] as? Bool == true)
    }
}
