import Foundation
import Testing
@testable import GreedifyKit

@Suite struct PathfinderTests {
    static let response = Data("""
    {"data": {"searchV2": {
      "tracksV2": {"totalCount": 447, "items": [{"item": {"data": {
        "id": "68xnudIZzP49DreYAMlbqZ", "uri": "spotify:track:68xnudIZzP49DreYAMlbqZ", "name": "Kupa Kızı Ve Sinek Valesi",
        "duration": {"totalMilliseconds": 295066}, "playability": {"playable": true},
        "artists": {"items": [{"profile": {"name": "Teoman"}, "uri": "spotify:artist:40KlwpvpKEQtZTJgbml8lT"}]},
        "albumOfTrack": {"id": "2xp00pPd9vCR4X25tOtUUM", "uri": "spotify:album:2xp00pPd9vCR4X25tOtUUM", "name": "Teo",
                         "coverArt": {"sources": [{"url": "https://i.scdn.co/image/a300", "width": 300, "height": 300}]}}}}}]},
      "albumsV2": {"totalCount": 199, "items": [{"data": {"uri": "spotify:album:6eMkysyk568crDy2HN9WQy", "name": "O",
        "artists": {"items": [{"profile": {"name": "Teoman"}, "uri": "spotify:artist:40KlwpvpKEQtZTJgbml8lT"}]},
        "coverArt": {"sources": [{"url": "https://i.scdn.co/image/b640", "width": 640, "height": 640}]}}}]},
      "artists": {"totalCount": 143, "items": [{"data": {"uri": "spotify:artist:40KlwpvpKEQtZTJgbml8lT", "profile": {"name": "Teoman"},
        "visuals": {"avatarImage": {"sources": [{"url": "https://i.scdn.co/image/c640", "width": 640, "height": 640}]}}}}]},
      "playlists": {"totalCount": 199, "items": [{"data": {"uri": "spotify:playlist:0bCvXCupe1N1y6Qamzlz0X", "name": "Teoman En İyileri",
        "images": {"items": [{"sources": [{"url": "https://image-cdn-fa.spotifycdn.com/image/d", "width": null, "height": null}]}]},
        "ownerV2": {"data": {"name": "Someone", "username": "someone1"}}}}]},
      "podcasts": {"totalCount": 131, "items": [{"data": {"uri": "spotify:show:1X7gIhknLskgbMqi1a5mcZ", "name": "Felsefe",
        "coverArt": {"sources": [{"url": "https://i.scdn.co/image/e", "width": 300, "height": 300}]}}}]},
      "episodes": {"totalCount": 548, "items": [{"data": {"uri": "spotify:episode:7Hngpmzi8SUJQUWZKlxlhv", "name": "Boomer Olmak",
        "duration": {"totalMilliseconds": 2058945}, "releaseDate": {"isoString": "2024-10-24T13:29:00Z"},
        "playedState": {"playPositionMilliseconds": 61000, "state": "IN_PROGRESS"},
        "coverArt": {"sources": [{"url": "https://i.scdn.co/image/f", "width": 64, "height": 64}]},
        "podcastV2": {"data": {"uri": "spotify:show:6kxVA3VW12EPh9Ef2OcBx9", "name": "Aslına Bakarsan",
                               "coverArt": {"sources": [{"url": "https://i.scdn.co/image/g", "width": 64, "height": 64}]}}}}}]}
    }}}
    """.utf8)

    @Test func readsEveryKind() throws {
        let r = try Pathfinder.searchResults(Self.response, types: SearchType.allCases, offset: 0, limit: 5)
        let track = try #require(r.tracks?.items.first)
        #expect(track.id == "68xnudIZzP49DreYAMlbqZ" && track.name == "Kupa Kızı Ve Sinek Valesi" && track.durationMs == 295_066)
        #expect(track.artists == [ArtistRef(id: "40KlwpvpKEQtZTJgbml8lT", name: "Teoman", uri: "spotify:artist:40KlwpvpKEQtZTJgbml8lT")])
        #expect(track.album?.uri == "spotify:album:2xp00pPd9vCR4X25tOtUUM" && track.album?.images.first?.width == 300)
        #expect(r.tracks?.total == 447 && r.tracks?.hasMore == true)
        #expect(r.albums?.items.first?.id == "6eMkysyk568crDy2HN9WQy" && r.albums?.items.first?.artists.first?.name == "Teoman")
        #expect(r.artists?.items.first?.images?.first?.url.absoluteString == "https://i.scdn.co/image/c640")
        let playlist = try #require(r.playlists?.items.first)
        #expect(playlist.id == "0bCvXCupe1N1y6Qamzlz0X" && playlist.owner == PlaylistOwner(id: "someone1", displayName: "Someone"))
        #expect(playlist.images.first?.url.absoluteString == "https://image-cdn-fa.spotifycdn.com/image/d")
        #expect(r.shows?.items.first?.name == "Felsefe")
        let episode = try #require(r.episodes?.items.first)
        #expect(episode.isEpisode && episode.show?.name == "Aslına Bakarsan" && episode.durationMs == 2_058_945)
        #expect(episode.releaseDate == "2024-10-24" && episode.resumePoint == ResumePoint(fullyPlayed: false, resumePositionMs: 61_000))
    }

    @Test func onlyAskedForKinds() throws {
        let r = try Pathfinder.searchResults(Self.response, types: [.track], offset: 0, limit: 5)
        #expect(r.tracks != nil && r.albums == nil && r.episodes == nil)
    }

    @Test func requestBody() {
        let body = Pathfinder.searchBody("teoman", offset: 10, limit: 5, hash: "abc")
        #expect(body["operationName"] as? String == "searchDesktop")
        let variables = body["variables"] as? [String: Any]
        #expect(variables?["searchTerm"] as? String == "teoman" && variables?["offset"] as? Int == 10 && variables?["limit"] as? Int == 5)
        let persisted = (body["extensions"] as? [String: Any])?["persistedQuery"] as? [String: Any]
        #expect(persisted?["sha256Hash"] as? String == "abc")
    }

    @Test func findsTheSearchHashInTheWebPlayer() async throws {
        let transport = StubTransport { request in
            switch request.url!.absoluteString {
            case "https://open.spotify.com/":
                return (200, #"<script src="https://open.spotifycdn.com/cdn/build/web-player/web-player.73ca6ea8.js"></script>"#, [:])
            case "https://open.spotifycdn.com/cdn/build/web-player/web-player.73ca6ea8.js":
                return (200, #"{4406:"xpui-routes-search"}...{4406:"bdb477e8"}"#, [:])
            case "https://open.spotifycdn.com/cdn/build/web-player/xpui-routes-search.bdb477e8.js":
                return (200, #"x("searchDesktop","query","\#(String(repeating: "e", count: 64))",y)"#, [:])
            default: return (404, "", [:])
            }
        }
        #expect(try await Pathfinder.discoverSearchHash(transport: transport) == String(repeating: "e", count: 64))
    }

    @Test func aStaleHashIsNoticed() {
        #expect(Pathfinder.isStaleHash(Data(#"{"errors":[{"message":"PersistedQueryNotFound"}]}"#.utf8)))
        #expect(!Pathfinder.isStaleHash(Self.response))
    }
}

@Suite struct InternalSearchTests {
    @Test func searchesThroughPathfinderAsSpotify() async throws {
        let (api, transport) = InternalLibraryAPITests.make { _ in nil }
        transport.setHandler { request in
            request.url == Pathfinder.url ? (200, String(decoding: PathfinderTests.response, as: UTF8.self), [:]) : (404, "", [:])
        }
        let r = try await api.search("teoman", types: [.track, .artist], offset: 0, limit: 5)
        #expect(r.tracks?.items.first?.name == "Kupa Kızı Ve Sinek Valesi" && r.albums == nil)
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST" && request.value(forHTTPHeaderField: "User-Agent") == Pathfinder.userAgent)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer t")
        let persisted = (request.bodyJSON["extensions"] as? [String: Any])?["persistedQuery"] as? [String: Any]
        #expect(persisted?["sha256Hash"] as? String == Pathfinder.knownSearchHash)
    }

    @Test func aStaleHashIsReplacedOnce() async throws {
        let fresh = String(repeating: "f", count: 64)
        let (api, transport) = InternalLibraryAPITests.make { _ in nil }
        transport.setHandler { request in
            let url = request.url!.absoluteString
            if request.url == Pathfinder.url {
                let hash = ((request.bodyJSON["extensions"] as? [String: Any])?["persistedQuery"] as? [String: Any])?["sha256Hash"] as? String
                return hash == fresh ? (200, String(decoding: PathfinderTests.response, as: UTF8.self), [:])
                                     : (200, #"{"errors":[{"message":"PersistedQueryNotFound"}]}"#, [:])
            }
            if url == "https://open.spotify.com/" { return (200, "https://open.spotifycdn.com/cdn/build/web-player/web-player.1.js", [:]) }
            if url.hasSuffix("web-player.1.js") { return (200, #"9:"xpui-routes-search" 9:"0000000a""#, [:]) }
            if url.hasSuffix("xpui-routes-search.0000000a.js") { return (200, #""searchDesktop","query","\#(fresh)""#, [:]) }
            return (404, "", [:])
        }
        let r = try await api.search("teoman", types: [.track], offset: 0, limit: 5)
        #expect(r.tracks?.items.count == 1)
        _ = try await api.search("again", types: [.track], offset: 0, limit: 5)
        #expect(transport.requests.filter { $0.url?.absoluteString == "https://open.spotify.com/" }.count == 1)
    }
}

@Suite struct InternalPodcastTests {
    static let episode = Data("""
    {"data": {"episodeUnionV2": {"uri": "spotify:episode:08rpwBhdYAKptJej5LGbYq", "name": "KALT'ın Podcast'i - İzmir",
      "duration": {"totalMilliseconds": 3906954}, "releaseDate": {"isoString": "2020-11-17T12:13:00Z"},
      "playedState": {"playPositionMilliseconds": 2771000, "state": "IN_PROGRESS"},
      "coverArt": {"sources": [{"url": "https://i.scdn.co/image/ep64", "width": 64, "height": 64},
                               {"url": "https://i.scdn.co/image/ep640", "width": 640, "height": 640}]},
      "podcastV2": {"data": {"uri": "spotify:show:682fdhMOkvM4invZymxCWV", "name": "KALT'ın Podcast'i",
        "coverArt": {"sources": [{"url": "https://i.scdn.co/image/show640", "width": 640, "height": 640}]}}}}}}
    """.utf8)

    @Test func readsAnEpisode() throws {
        let e = try Pathfinder.episode(Self.episode)
        #expect(e.isEpisode && e.uri == "spotify:episode:08rpwBhdYAKptJej5LGbYq" && e.durationMs == 3_906_954)
        #expect(e.show?.uri == "spotify:show:682fdhMOkvM4invZymxCWV" && e.show?.images.first?.width == 640)
        #expect(e.resumePoint == ResumePoint(fullyPlayed: false, resumePositionMs: 2_771_000) && e.releaseDate == "2020-11-17")
        #expect(e.album?.images.count == 2)
    }

    @Test func restrictedIsNotFound() {
        #expect(throws: SpotifyError.notFound) { _ = try Pathfinder.episode(Data(#"{"data":{"episodeUnionV2":{"__typename":"RestrictedContent"}}}"#.utf8)) }
    }

    @Test func aShowsEpisodesFromItsContextEvenWithBadBytes() throws {
        var data = Data(#"{"metadata":{"context_description":"Havadan Sudan","image_url":""#.utf8)
        data.append(contentsOf: [0xab, 0x67, 0x00, 0xff])
        data.append(Data(#""},"pages":[{"tracks":[{"uri":"spotify:episode:a","metadata":{"added_at":"1544604180000"}},{"uri":"spotify:episode:b","metadata":{"added_at":"1547003220000"}}]}]}"#.utf8))
        let show = try InternalLibrary.showContext(data)
        #expect(show.name == "Havadan Sudan")
        #expect(show.episodes.map(\.uri) == ["spotify:episode:b", "spotify:episode:a"])  // newest first
    }

    @Test func showsAndTheirEpisodesNewestFirst() async throws {
        let (api, transport) = InternalLibraryAPITests.make { path in
            if path == "/context-resolve/v1/spotify:show:s1" {
                return #"{"metadata":{"context_description":"Show One"},"pages":[{"tracks":[{"uri":"spotify:episode:old","metadata":{"added_at":"1000"}},{"uri":"spotify:episode:new","metadata":{"added_at":"2000"}}]}]}"#
            }
            if path == "/collection/v2/paging" { return #"{"items":[{"uri":"spotify:show:s1","added_at":"5"},{"uri":"spotify:show:gone","added_at":"4"}]}"# }
            return nil
        }
        let handler: StubTransport.Handler = { request in
            if request.url == Pathfinder.url {
                let uri = (request.bodyJSON["variables"] as? [String: Any])?["uri"] as? String ?? ""
                let body = String(decoding: Self.episode, as: UTF8.self).replacingOccurrences(of: "spotify:episode:08rpwBhdYAKptJej5LGbYq", with: uri)
                return (200, body, [:])
            }
            return (404, "", [:])
        }
        let fallback = transport.currentHandler
        transport.setHandler { request in request.url == Pathfinder.url ? try handler(request) : try fallback(request) }

        let page = try await api.showEpisodes(id: "s1", offset: 0, limit: 1)
        #expect(page.items.map(\.uri) == ["spotify:episode:new"] && page.total == 2 && page.hasMore)
        let show = try await api.show(id: "s1")
        #expect(show.name == "Show One" && show.totalEpisodes == 2 && show.images.first?.url.absoluteString == "https://i.scdn.co/image/show640")
        let saved = try await api.savedShows(offset: 0, limit: 10)
        #expect(saved.items.map(\.show.name) == ["Show One"])
    }
}
