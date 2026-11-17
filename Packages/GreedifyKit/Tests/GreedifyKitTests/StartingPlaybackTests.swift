import Foundation
import Testing
@testable import GreedifyKit

/// From a play click until the new song is actually playing: the window and popover block clicks meanwhile.
@MainActor @Suite struct StartingPlaybackTests {
    let mac = Device(id: "mac", name: "Studio Mac", type: "Computer", isActive: true, volumePercent: 50)

    func state(_ track: Track, playing: Bool = true, at ms: Int = 0) -> PlaybackState {
        PlaybackState(device: mac, isPlaying: playing, progressMs: ms, item: track)
    }
    func track(_ id: String) -> Track {
        Track(id: id, name: id, uri: "spotify:track:\(id)", durationMs: 100_000, artists: [], album: nil)
    }

    @Test func upUntilTheNewSongPlays() async {
        let api = FakeSpotifyAPI()
        await api.set(state: state(track("old"), at: 50_000))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        #expect(!store.isStartingPlayback)
        let play = Task { await store.play(.context("spotify:album:a")) }
        await Task.yield()
        #expect(store.isStartingPlayback)
        await play.value
        #expect(store.isStartingPlayback)          // the follow-up poll still shows the old song
        await api.set(state: state(track("new"), playing: false))
        await store.refresh()
        #expect(store.isStartingPlayback)          // loaded, not playing yet: librespot is still buffering
        await api.set(state: state(track("new"), playing: true))
        await store.refresh()
        #expect(!store.isStartingPlayback)
    }

    @Test func theSameSongRestartedEndsWhenItsPositionResets() async {
        let api = FakeSpotifyAPI()
        await api.set(state: state(track("same"), at: 60_000))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        await store.play(.context("spotify:album:a", startingAt: "spotify:track:same"))
        #expect(store.isStartingPlayback)          // still at 1:00
        await api.set(state: state(track("same"), at: 400))
        await store.refresh()
        #expect(!store.isStartingPlayback)
    }

    @Test func endsAtTheLimitWhateverHappens() async throws {
        let api = FakeSpotifyAPI()
        await api.set(state: state(track("old"), at: 50_000))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        store.startingPlaybackLimit = .milliseconds(50)
        await store.refresh()
        await store.play(.context("spotify:album:a"))
        #expect(store.isStartingPlayback)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!store.isStartingPlayback)
    }

    @Test func downAtOnceWhenTheCommandFails() async {
        let api = FakeSpotifyAPI()
        await api.set(state: state(track("old")))
        await api.fail("play", with: .forbidden("Player command failed: Restriction violated"))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        await store.play(.context("spotify:album:a"))
        #expect(!store.isStartingPlayback)
    }

    @Test func onTheMacSpeakerItEndsWhenLibrespotStartsPlaying() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { Date(timeIntervalSince1970: 0) })
        await store.apply(.trackChanged(track("old")))
        await store.apply(.playing(trackID: "old", positionMs: 50_000))
        let play = Task { await store.play(.context("spotify:album:a")) }
        await play.value
        #expect(store.isStartingPlayback)
        // librespot reports the new song as it starts loading, still flagged as playing from the old one…
        await store.apply(.trackChanged(track("new")))
        #expect(store.isStartingPlayback)
        // …and the sound starts with its "playing" event.
        await store.apply(.playing(trackID: "new", positionMs: 0))
        #expect(!store.isStartingPlayback)
    }
}

/// What's playing from where: a play click knows its list before Spotify or librespot report it.
@MainActor @Suite struct PlayContextTests {
    let mac = Device(id: "mac", name: "Mac", type: "Computer", isActive: true, volumePercent: 50)
    func track(_ id: String) -> Track { Track(id: id, name: id, uri: "spotify:track:\(id)", durationMs: 100_000, artists: [], album: nil) }

    @Test func aPlayClickSetsItsListAtOnceAndTheSpeakersNextSongKeepsIt() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { Date(timeIntervalSince1970: 0) })
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: track("old"),
                                           context: PlaybackContext(uri: "spotify:playlist:mix1", type: "playlist")))
        await store.refresh()
        await store.apply(.playing(trackID: "old", positionMs: 0))
        await store.play(.context("spotify:playlist:tms"))
        #expect(store.state?.context?.uri == "spotify:playlist:tms" && store.lastContextURI == "spotify:playlist:tms")
        await store.apply(.trackChanged(track("new")))   // librespot: no context in its event
        #expect(store.state?.context?.uri == "spotify:playlist:tms")
    }

    @Test func aSongListPlayHasNoList() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.play(.context("spotify:playlist:tms"))
        await store.play(.tracks(["spotify:track:a"]))
        #expect(store.lastContextURI == nil)
        await store.play(.resume)                         // resuming keeps whatever was playing
        #expect(store.lastContextURI == nil)
        await store.play(.context("spotify:album:x"))
        await store.play(.resume)
        #expect(store.lastContextURI == "spotify:album:x")
    }

    @Test func aFailedPlayLeavesTheListAlone() async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: track("old"),
                                           context: PlaybackContext(uri: "spotify:playlist:mix1", type: "playlist")))
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.refresh()
        await api.fail("play", with: .forbidden("Player command failed: Restriction violated"))
        await store.play(.context("spotify:playlist:tms"))
        #expect(store.state?.context?.uri == "spotify:playlist:mix1")
    }
}

/// A song clicked on its own plays inside its album, but it's the song that was chosen, not the album.
@MainActor @Suite struct ChosenSongTests {
    @Test func aSongClickIsTheSongNotItsAlbum() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        var song = QuickPlayItem(uri: "spotify:track:t1", name: "Song")
        song.albumURI = "spotify:album:al"
        await store.play(song)
        #expect(store.lastContextURI == "spotify:album:al" && store.chosenSongURI == "spotify:track:t1")
        #expect(!store.isPlayingList("spotify:album:al"))
        await store.play(QuickPlayItem(uri: "spotify:album:al", name: "Album"))
        #expect(store.chosenSongURI == nil && store.isPlayingList("spotify:album:al"))
    }
}

@MainActor @Suite struct ChosenSongMemoryTests {
    @Test func aRelaunchStillKnowsTheSongWasChosen() async {
        let defaults = UserDefaults(suiteName: "chosen-\(UUID().uuidString)")!
        let api = FakeSpotifyAPI()
        var song = QuickPlayItem(uri: "spotify:track:t1", name: "Song")
        song.albumURI = "spotify:album:al"
        await PlayerStore(api: api, localDeviceName: "Mac", defaults: defaults).play(song)

        let mac = Device(id: "mac", name: "Mac", type: "Computer", isActive: true, volumePercent: 50)
        let t1 = Track(id: "t1", name: "Song", uri: "spotify:track:t1", durationMs: 1, artists: [], album: nil)
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: t1,
                                           context: PlaybackContext(uri: "spotify:album:al", type: "album")))
        let relaunched = PlayerStore(api: api, localDeviceName: "Mac", defaults: defaults)
        await relaunched.refresh()
        #expect(relaunched.chosenSongURI == "spotify:track:t1" && !relaunched.isPlayingList("spotify:album:al"))

        // Another list since: forgotten.
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: t1,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        await relaunched.refresh()
        #expect(relaunched.chosenSongURI == nil)
    }
}
