import Foundation
import Testing
@testable import GreedifyKit

@Suite struct SpotifyGIDTests {
    @Test func base62RoundTripsThroughHex() {
        #expect(SpotifyGID.hex(fromBase62: "2FsDybzWgntIa8M3Y7AenT") == "57afb8fff16a4292a11ec0dd5250b891")
        #expect(SpotifyGID.base62(fromHex: "57afb8fff16a4292a11ec0dd5250b891") == "2FsDybzWgntIa8M3Y7AenT")
        // Leading zeros survive both ways.
        #expect(SpotifyGID.base62(fromHex: "00000000000000000000000000000001") == "0000000000000000000001")
        #expect(SpotifyGID.hex(fromBase62: "0000000000000000000001") == "00000000000000000000000000000001")
    }

    @Test func rejectsMalformedIDs() {
        #expect(SpotifyGID.hex(fromBase62: "short") == nil)
        #expect(SpotifyGID.hex(fromBase62: "2FsDybzWgntIa8M3Y7Ae-T") == nil)
        #expect(SpotifyGID.base62(fromHex: "zz") == nil)
    }
}

@Suite struct SessionTokenProviderTests {
    final class Counter: @unchecked Sendable {
        private let lock = NSLock(); private var value = 0
        func next() -> Int { lock.withLock { value += 1; return value } }
        var count: Int { lock.withLock { value } }
    }
    final class Clock: @unchecked Sendable {
        private let lock = NSLock(); private var t = Date(timeIntervalSince1970: 1_000)
        var now: Date { lock.withLock { t } }
        func advance(_ s: TimeInterval) { lock.withLock { t += s } }
    }

    static func json(_ n: Int) -> Data {
        Data(#"{"access_token":"tok\#(n)","expires_in":3600,"username":"me"}"#.utf8)
    }

    @Test func fetchesOnceAndReusesUntilNearExpiry() async throws {
        let calls = Counter(), clock = Clock()
        let provider = SessionTokenProvider(fetch: { Self.json(calls.next()) }, now: { clock.now })
        let a = try await provider.token()
        let b = try await provider.token()
        #expect(a.accessToken == "tok1" && b.accessToken == "tok1" && a.username == "me")
        clock.advance(3600 - 30)  // inside the last minute: fetch a fresh one
        #expect(try await provider.token().accessToken == "tok2")
        #expect(calls.count == 2)
    }

    @Test func concurrentCallersShareOneFetch() async throws {
        let calls = Counter()
        let provider = SessionTokenProvider(fetch: {
            try await Task.sleep(for: .milliseconds(50)); return Self.json(calls.next())
        })
        async let a = provider.token(); async let b = provider.token(); async let c = provider.token()
        let tokens = try await [a, b, c].map(\.accessToken)
        #expect(tokens == ["tok1", "tok1", "tok1"] && calls.count == 1)
    }

    @Test func invalidateForcesAFreshToken() async throws {
        let calls = Counter()
        let provider = SessionTokenProvider(fetch: { Self.json(calls.next()) })
        _ = try await provider.token()
        await provider.invalidate()
        #expect(try await provider.token().accessToken == "tok2")
    }

    @Test func badOutputIsNotAuthenticated() async {
        let provider = SessionTokenProvider(fetch: { Data("nope".utf8) })
        await #expect(throws: SpotifyError.notAuthenticated) { try await provider.token() }
    }
}

@Suite struct ConnectClusterTests {
    static let mac = "3ba6420c987596e830a8726d64e08cff9c9a8eb4"
    static func cluster(active: String? = mac, paused: Bool = false, shuffle: Bool = false,
                        repeatContext: Bool = false, repeatTrack: Bool = false) -> Data {
        let activeField = active.map { #""active_device_id": "\#($0)","# } ?? ""
        return Data("""
        {
          "timestamp": "1794905011955", \(activeField)
          "server_timestamp_ms": "1794905013955",
          "player_state": {
            "timestamp": "1794905011955",
            "context_uri": "spotify:user:me:collection",
            "track": {"uri": "spotify:track:2FsDybzWgntIa8M3Y7AenT", "provider": "context"},
            "position_as_of_timestamp": "61097",
            "duration": "433440",
            "is_playing": true, "is_paused": \(paused),
            "options": {"shuffling_context": \(shuffle), "repeating_context": \(repeatContext), "repeating_track": \(repeatTrack)},
            "next_tracks": [
              {"uri": "spotify:track:7zAt4tdL44D3VuzsvM0N8n", "provider": "queue"},
              {"uri": "spotify:delimiter", "provider": "context"},
              {"uri": "spotify:track:4VdQBhm4dnvBPgZfFNjSzH", "provider": "context"}
            ]
          },
          "devices": {
            "\(mac)": {"can_play": true, "volume": 32768, "name": "MacBook Air", "device_type": "COMPUTER",
                       "device_id": "\(mac)", "capabilities": {"can_be_player": true}},
            "phone1": {"can_play": true, "volume": 65535, "name": "Phone", "device_type": "SMARTPHONE",
                       "device_id": "phone1", "capabilities": {"can_be_player": true}},
            "hobs_observer": {"name": "Greedify observer", "device_id": "hobs_observer",
                              "capabilities": {"hidden": true}}
          }
        }
        """.utf8)
    }

    @Test func readsDevicesWithoutHiddenOnes() throws {
        let c = try ConnectCluster.decode(Self.cluster())
        let devices = c.devices
        #expect(devices.map(\.name) == ["MacBook Air", "Phone"])
        #expect(devices[0] == Device(id: Self.mac, name: "MacBook Air", type: "Computer", isActive: true, volumePercent: 50))
        #expect(devices[1].isActive == false && devices[1].type == "Smartphone" && devices[1].volumePercent == 100)
    }

    @Test func playingStateAdvancesPositionToServerTime() throws {
        let c = try ConnectCluster.decode(Self.cluster(shuffle: true, repeatContext: true))
        let item = Track(id: "2FsDybzWgntIa8M3Y7AenT", name: "Song", uri: "spotify:track:2FsDybzWgntIa8M3Y7AenT",
                         durationMs: 433_440, artists: [], album: nil)
        let state = try #require(c.playbackState(item: item))
        #expect(state.isPlaying && state.progressMs == 61_097 + 2_000)
        #expect(state.device?.id == Self.mac && state.item == item)
        #expect(state.shuffleState == true && state.repeatState == .context)
        #expect(state.context == PlaybackContext(uri: "spotify:user:me:collection", type: "collection"))
        #expect(c.trackURI == "spotify:track:2FsDybzWgntIa8M3Y7AenT" && c.activeDeviceID == Self.mac)
    }

    @Test func pausedStateKeepsItsPosition() throws {
        let state = try #require(try ConnectCluster.decode(Self.cluster(paused: true, repeatTrack: true)).playbackState(item: nil))
        #expect(!state.isPlaying && state.progressMs == 61_097 && state.repeatState == .track)
    }

    @Test func noActiveDeviceIsNoPlayback() throws {
        // What the Web API answers with 204.
        #expect(try ConnectCluster.decode(Self.cluster(active: nil)).playbackState(item: nil) == nil)
    }

    @Test func upNextSkipsDelimitersQueueFirst() throws {
        #expect(try ConnectCluster.decode(Self.cluster()).nextURIs ==
                ["spotify:track:7zAt4tdL44D3VuzsvM0N8n", "spotify:track:4VdQBhm4dnvBPgZfFNjSzH"])
    }

    @Test func contextTypes() {
        #expect(ConnectCluster.contextType("spotify:playlist:abc") == "playlist")
        #expect(ConnectCluster.contextType("spotify:album:abc") == "album")
        #expect(ConnectCluster.contextType("spotify:user:me:collection") == "collection")
        #expect(ConnectCluster.contextType("spotify:show:abc") == "show")
    }
}

@Suite struct InternalMetadataTests {
    static let trackJSON = Data("""
    {"gid": "57afb8fff16a4292a11ec0dd5250b891", "name": "O Father O Satan O Sun!",
     "album": {"gid": "7b5d28cc168f467b8e1bf9928c3729f4", "name": "The Satanist",
               "artist": [{"gid": "3ab00b5afd0b41428baa4c3a513deac1", "name": "Behemoth"}],
               "date": {"year": 2014, "month": 2, "day": 7},
               "cover_group": {"image": [
                 {"file_id": "ab67616d00004851180987ab035f6ae9d4459415", "size": "SMALL", "width": 64, "height": 64},
                 {"file_id": "ab67616d00001e02180987ab035f6ae9d4459415", "size": "DEFAULT", "width": 300, "height": 300}]}},
     "artist": [{"gid": "3ab00b5afd0b41428baa4c3a513deac1", "name": "Behemoth"}],
     "duration": 433440, "canonical_uri": "spotify:track:2FsDybzWgntIa8M3Y7AenT"}
    """.utf8)

    @Test func readsATrack() throws {
        let t = try InternalMetadata.track(from: Self.trackJSON)
        #expect(t.id == "2FsDybzWgntIa8M3Y7AenT" && t.uri == "spotify:track:2FsDybzWgntIa8M3Y7AenT")
        #expect(t.name == "O Father O Satan O Sun!" && t.durationMs == 433_440)
        let artistID = try #require(SpotifyGID.base62(fromHex: "3ab00b5afd0b41428baa4c3a513deac1"))
        #expect(t.artists == [ArtistRef(id: artistID, name: "Behemoth", uri: "spotify:artist:\(artistID)")])
        let album = try #require(t.album)
        #expect(album.name == "The Satanist" && album.uri == "spotify:album:\(SpotifyGID.base62(fromHex: "7b5d28cc168f467b8e1bf9928c3729f4")!)")
        #expect(album.images.map(\.url.absoluteString).contains("https://i.scdn.co/image/ab67616d00001e02180987ab035f6ae9d4459415"))
        #expect(album.images.first { $0.width == 300 } != nil)
        #expect(t.releaseDate == "2014-02-07")
    }

    @Test func readsAnEpisode() throws {
        let json = Data("""
        {"gid": "57afb8fff16a4292a11ec0dd5250b891", "name": "Episode 12", "duration": 1800000,
         "show": {"gid": "7b5d28cc168f467b8e1bf9928c3729f4", "name": "The Show",
                  "cover_image": {"image": [{"file_id": "abcd", "size": "DEFAULT", "width": 300, "height": 300}]}},
         "cover_image": {"image": [{"file_id": "ef01", "size": "DEFAULT", "width": 300, "height": 300}]}}
        """.utf8)
        let e = try InternalMetadata.episode(from: json)
        #expect(e.isEpisode && e.uri == "spotify:episode:2FsDybzWgntIa8M3Y7AenT" && e.name == "Episode 12")
        #expect(e.show?.name == "The Show" && e.artistLine == "The Show")
        #expect(e.album?.images.first?.url.absoluteString == "https://i.scdn.co/image/ef01")
    }
}

@Suite struct ConnectCommandTests {
    static func command(_ body: [String: Any]) -> [String: Any] { body["command"] as? [String: Any] ?? [:] }

    @Test func playsAContextFromATrackAndPosition() {
        let c = Self.command(ConnectCommand.play(.context("spotify:album:a", startingAt: "spotify:track:t")).body)
        #expect(c["endpoint"] as? String == "play")
        let context = c["context"] as? [String: Any]
        #expect(context?["uri"] as? String == "spotify:album:a" && context?["url"] as? String == "context://spotify:album:a")
        let options = c["options"] as? [String: Any]
        #expect((options?["skip_to"] as? [String: Any])?["track_uri"] as? String == "spotify:track:t")
        #expect(options?["seek_to"] == nil)

        var request = PlayRequest.context("spotify:album:a", startingAt: "spotify:track:t"); request.positionMs = 1_250
        #expect((Self.command(ConnectCommand.play(request).body)["options"] as? [String: Any])?["seek_to"] as? Int == 1_250)
    }

    @Test func aPlayCarriesItsShuffleMode() {
        func override(_ shuffled: Bool?) -> [String: Any]? {
            var request = PlayRequest.context("spotify:album:a"); request.shuffled = shuffled
            return (Self.command(ConnectCommand.play(request).body)["options"] as? [String: Any])?["player_options_override"] as? [String: Any]
        }
        #expect(override(true)?["shuffling_context"] as? Bool == true)
        #expect(override(false)?["shuffling_context"] as? Bool == false)
        #expect(override(nil) == nil)
    }

    @Test func aPlayCarriesItsRepeatMode() {
        func override(_ mode: RepeatMode) -> [String: Any]? {
            (Self.command(ConnectCommand.play(.context("spotify:album:a").repeating(mode)).body)["options"] as? [String: Any])?["player_options_override"] as? [String: Any]
        }
        #expect(override(.off)?["repeating_context"] as? Bool == false && override(.off)?["repeating_track"] as? Bool == false)
        #expect(override(.context)?["repeating_context"] as? Bool == true && override(.context)?["repeating_track"] as? Bool == false)
        #expect(override(.track)?["repeating_context"] as? Bool == true && override(.track)?["repeating_track"] as? Bool == true)
        #expect(override(.context)?["shuffling_context"] == nil)
    }

    @Test func resumeIsResume() {
        #expect(Self.command(ConnectCommand.play(.resume).body)["endpoint"] as? String == "resume")
    }

    @Test func aSongListBecomesAPagedContext() {
        let c = Self.command(ConnectCommand.play(.tracks(["spotify:track:a", "spotify:track:b"], startingAt: "spotify:track:b")).body)
        let context = c["context"] as? [String: Any]
        let pages = context?["pages"] as? [[String: Any]]
        #expect((pages?.first?["tracks"] as? [[String: Any]])?.compactMap { $0["uri"] as? String } == ["spotify:track:a", "spotify:track:b"])
        #expect(((c["options"] as? [String: Any])?["skip_to"] as? [String: Any])?["track_uri"] as? String == "spotify:track:b")
    }

    @Test func oneEpisodeIsItsOwnContext() {
        let c = Self.command(ConnectCommand.play(.episode("spotify:episode:e", at: 30_000)).body)
        #expect((c["context"] as? [String: Any])?["uri"] as? String == "spotify:episode:e")
        #expect((c["options"] as? [String: Any])?["seek_to"] as? Int == 30_000)
    }

    @Test func simpleCommands() {
        #expect(Self.command(ConnectCommand.pause.body)["endpoint"] as? String == "pause")
        #expect(Self.command(ConnectCommand.next.body)["endpoint"] as? String == "skip_next")
        #expect(Self.command(ConnectCommand.previous.body)["endpoint"] as? String == "skip_prev")
        let seek = Self.command(ConnectCommand.seek(90_000).body)
        #expect(seek["endpoint"] as? String == "seek_to" && seek["value"] as? Int == 90_000)
        let shuffle = Self.command(ConnectCommand.shuffle(true).body)
        #expect(shuffle["endpoint"] as? String == "set_shuffling_context" && shuffle["value"] as? Bool == true)
        let repeatTrack = Self.command(ConnectCommand.repeatMode(.track).body)
        #expect(repeatTrack["endpoint"] as? String == "set_options")
        #expect(repeatTrack["repeating_track"] as? Bool == true && repeatTrack["repeating_context"] as? Bool == true)
        let repeatOff = Self.command(ConnectCommand.repeatMode(.off).body)
        #expect(repeatOff["repeating_track"] as? Bool == false && repeatOff["repeating_context"] as? Bool == false)
        let queue = Self.command(ConnectCommand.addToQueue("spotify:track:q").body)
        #expect(queue["endpoint"] as? String == "add_to_queue")
        #expect((queue["track"] as? [String: Any])?["uri"] as? String == "spotify:track:q")
    }

    @Test func volumeIsSixteenBit() {
        #expect(ConnectCommand.volumeBody(50)["volume"] as? Int == 32_768)
        #expect(ConnectCommand.volumeBody(100)["volume"] as? Int == 65_535)
        #expect(ConnectCommand.volumeBody(-5)["volume"] as? Int == 0)
    }
}

@Suite struct InternalSpotifyAPITests {
    actor FakeDealer: DealerConnection {
        var resets = 0
        func connectionID(token: String) async throws -> String { "conn-\(token)" }
        func reset() { resets += 1 }
    }

    static let mac = ConnectClusterTests.mac
    static let trackHex = "57afb8fff16a4292a11ec0dd5250b891"

    static func make(cluster: Data = ConnectClusterTests.cluster(),
                     tokens: [String] = ["t1", "t2", "t3"]) -> (InternalSpotifyAPI, StubTransport, FakeDealer) {
        let transport = StubTransport { request in
            let path = request.url!.path
            if path.hasPrefix("/connect-state/v1/devices/") { return (200, String(decoding: cluster, as: UTF8.self), [:]) }
            if path.hasPrefix("/metadata/4/track/") { return (200, String(decoding: InternalMetadataTests.trackJSON, as: UTF8.self), [:]) }
            if path.hasPrefix("/user-profile-view/v3/profile/") { return (200, #"{"uri":"spotify:user:me","name":"Alperen"}"#, [:]) }
            return (200, #"{"ack_id":"x"}"#, [:])
        }
        let issued = SessionTokenProviderTests.Counter()
        let provider = SessionTokenProvider(fetch: {
            let n = issued.next()
            return Data(#"{"access_token":"\#(tokens[min(n, tokens.count) - 1])","expires_in":3600,"username":"me"}"#.utf8)
        })
        let dealer = FakeDealer()
        return (InternalSpotifyAPI(tokens: provider, transport: transport, dealer: dealer, observerID: "obs"),
                transport, dealer)
    }

    @Test func playbackStateRegistersTheObserverAndFillsInTheSong() async throws {
        let (api, transport, _) = Self.make()
        let state = try #require(try await api.playbackState())
        #expect(state.item?.name == "O Father O Satan O Sun!" && state.item?.artistLine == "Behemoth")
        #expect(state.device?.name == "MacBook Air" && state.isPlaying)
        let put = try #require(transport.requests.first { $0.httpMethod == "PUT" })
        #expect(put.url?.absoluteString == "https://spclient.wg.spotify.com/connect-state/v1/devices/obs")
        #expect(put.value(forHTTPHeaderField: "Authorization") == "Bearer t1")
        #expect(put.value(forHTTPHeaderField: "X-Spotify-Connection-Id") == "conn-t1")
        let caps = ((put.bodyJSON["device"] as? [String: Any])?["device_info"] as? [String: Any])?["capabilities"] as? [String: Any]
        #expect(caps?["hidden"] as? Bool == true && caps?["can_be_player"] as? Bool == false)
        #expect(transport.requests.contains { $0.url?.path == "/metadata/4/track/\(Self.trackHex)" })
    }

    @Test func songDetailsAreLookedUpOnce() async throws {
        let (api, transport, _) = Self.make()
        _ = try await api.playbackState(); _ = try await api.playbackState()
        #expect(transport.requests.filter { $0.url?.path.hasPrefix("/metadata/") == true }.count == 1)
    }

    @Test func commandsGoFromTheObserverToTheActiveDevice() async throws {
        let (api, transport, _) = Self.make()
        try await api.pause()
        let post = try #require(transport.requests.last)
        #expect(post.httpMethod == "POST")
        #expect(post.url?.path == "/connect-state/v1/player/command/from/obs/to/\(Self.mac)")
        #expect((post.bodyJSON["command"] as? [String: Any])?["endpoint"] as? String == "pause")
    }

    @Test func playOnANamedDeviceTargetsIt() async throws {
        let (api, transport, _) = Self.make(cluster: ConnectClusterTests.cluster(active: nil))
        try await api.play(.context("spotify:album:a"), deviceID: "phone1")
        #expect(transport.requests.last?.url?.path == "/connect-state/v1/player/command/from/obs/to/phone1")
    }

    @Test func withoutAnActiveDeviceCommandsFailLikeTheWebAPI() async throws {
        let (api, _, _) = Self.make(cluster: ConnectClusterTests.cluster(active: nil))
        await #expect(throws: SpotifyError.noActiveDevice) { try await api.next() }
        #expect(try await api.playbackState() == nil)
    }

    @Test func volumeAndTransfer() async throws {
        let (api, transport, _) = Self.make()
        try await api.setVolume(50)
        let volume = try #require(transport.requests.last)
        #expect(volume.httpMethod == "PUT" && volume.url?.path == "/connect-state/v1/connect/volume/from/obs/to/\(Self.mac)")
        #expect(volume.bodyJSON["volume"] as? Int == 32_768)
        try await api.transferPlayback(to: "phone1", play: true)
        let transfer = try #require(transport.requests.last)
        #expect(transfer.url?.path == "/connect-state/v1/connect/transfer/from/\(Self.mac)/to/phone1")
        #expect((transfer.bodyJSON["transfer_options"] as? [String: Any])?["restore_paused"] as? String == "resume")
    }

    @Test func aRejectedTokenIsReplacedOnce() async throws {
        let (api, transport, dealer) = Self.make()
        let original = transport
        var first = true
        original.setHandler { request in
            if first, request.httpMethod == "POST" { first = false; return (401, "", [:]) }
            if request.httpMethod == "PUT" { return (200, String(decoding: ConnectClusterTests.cluster(), as: UTF8.self), [:]) }
            return (200, "{}", [:])
        }
        try await api.pause()
        let posts = transport.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.map { $0.value(forHTTPHeaderField: "Authorization") } == ["Bearer t1", "Bearer t2"])
        #expect(await dealer.resets == 1)
    }

    @Test func currentUserComesFromTheSession() async throws {
        let (api, _, _) = Self.make()
        let user = try await api.currentUser()
        #expect(user.id == "me" && user.displayName == "Alperen")
    }

    @Test func aPublicPlaylistsSongsComeFromThePlaylistService() async throws {
        let (api, transport, _) = Self.make()
        transport.setHandler { request in
            let path = request.url!.path
            if path == "/playlist/v2/playlist/mix1" {
                return (200, #"{"length": 1, "attributes": {"name": "Mix"}, "contents": {"items": [{"uri": "spotify:track:2FsDybzWgntIa8M3Y7AenT"}]}}"#, [:])
            }
            if path.hasPrefix("/metadata/4/track/") { return (200, String(decoding: InternalMetadataTests.trackJSON, as: UTF8.self), [:]) }
            return (404, "", [:])
        }
        #expect(try await api.publicPlaylistTracks(id: "mix1").map(\.name) == ["O Father O Satan O Sun!"])
    }
}

@Suite struct SessionTokenToolTests {
    static func script(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("token-tool-\(UUID().uuidString)")
        try "#!/bin/sh\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url
    }

    @Test func returnsWhatTheToolPrintsForTheCacheFolder() async throws {
        let tool = try Self.script(#"echo "{\"dir\":\"$1\"}""#)
        let data = try await SessionTokenTool(executable: tool, cacheDir: URL(fileURLWithPath: "/tmp/cache dir")).run()
        #expect(String(decoding: data, as: UTF8.self) == #"{"dir":"/tmp/cache dir"}"# + "\n")
    }

    @Test func aFailingToolIsNotAuthenticatedWithItsMessage() async throws {
        let tool = try Self.script("echo 'no saved login' >&2; exit 3")
        await #expect(throws: SpotifyError.notAuthenticated) {
            _ = try await SessionTokenTool(executable: tool, cacheDir: URL(fileURLWithPath: "/tmp")).run()
        }
    }

    @Test func spotifyUnreachableIsATransportError() async throws {
        let tool = try Self.script("echo 'timed out' >&2; exit 4")
        await #expect(throws: SpotifyError.transport("greedify-token: timed out")) {
            _ = try await SessionTokenTool(executable: tool, cacheDir: URL(fileURLWithPath: "/tmp")).run()
        }
    }
}
