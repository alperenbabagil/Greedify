import Foundation
import Testing
@testable import GreedifyKit

struct PlaybackClockTests {
    let t0 = Date(timeIntervalSince1970: 0)

    @Test func advancesWhilePlayingAndClampsToDuration() {
        let c = PlaybackClock(progressMs: 1000, durationMs: 5000, isPlaying: true, at: t0)
        #expect(c.positionMs(at: t0.addingTimeInterval(2)) == 3000)
        #expect(c.positionMs(at: t0.addingTimeInterval(60)) == 5000)
    }

    @Test func frozenWhilePaused() {
        var c = PlaybackClock(progressMs: 1000, durationMs: 5000, isPlaying: true, at: t0)
        c.setPlaying(false, at: t0.addingTimeInterval(1))
        #expect(c.positionMs(at: t0.addingTimeInterval(10)) == 2000)
    }

    @Test func seekClamps() {
        var c = PlaybackClock(progressMs: 0, durationMs: 5000, isPlaying: false, at: t0)
        c.seek(toMs: 9000, at: t0)
        #expect(c.positionMs(at: t0) == 5000)
        c.seek(toMs: -5, at: t0)
        #expect(c.positionMs(at: t0) == 0)
    }

    @Test func pollIntervals() {
        func next(visible: Bool, backingOff: Bool = false, local: Bool = false, playing: Bool = true) -> TimeInterval {
            PollInterval.next(uiVisible: visible, backingOff: backingOff, localActive: local, isPlaying: playing)
        }
        #expect(next(visible: true) == 3)                       // another device playing: watch it
        #expect(next(visible: false) == 15)
        #expect(next(visible: true, playing: false) == 10)      // nothing playing: little to watch
        #expect(next(visible: false, playing: false) == 60)
        #expect(next(visible: true, local: true) == 300)        // the Mac speaker reports by itself
        #expect(next(visible: true, backingOff: true) == 60)
    }
}

@MainActor
struct PlayerStoreTests {
    let mac = Device(id: "mac", name: "Studio Mac", type: "Computer", isActive: false, volumePercent: 50)

    func playing(_ playing: Bool, context: String? = "spotify:playlist:p") -> PlaybackState {
        PlaybackState(device: mac, isPlaying: playing, progressMs: 1000, item: Fixture.track,
                      context: context.map { PlaybackContext(uri: $0, type: "playlist") })
    }

    @Test func refreshAppliesStateAndRemembersContext() async {
        let api = FakeSpotifyAPI()
        await api.set(state: playing(true))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        #expect(store.track?.id == "t1")
        #expect(store.isPlaying)
        #expect(store.lastContextURI == "spotify:playlist:p")
    }

    @Test func transferMovesTheDeviceListsCheckmarkAtOnce() async {
        let api = FakeSpotifyAPI()
        let phone = Device(id: "phone", name: "Phone", type: "Smartphone", isActive: true, volumePercent: 80)
        // Spotify's list still names the phone active right after the transfer (Connect lags).
        await api.set(devices: [phone, mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refreshDevices()
        await store.transfer(to: mac)
        #expect(store.devices.first { $0.id == "mac" }?.isActive == true)
        #expect(store.devices.first { $0.id == "phone" }?.isActive == false)
    }

    @Test func aFailedTransferKeepsTheCheckmark() async {
        let api = FakeSpotifyAPI()
        let phone = Device(id: "phone", name: "Phone", type: "Smartphone", isActive: true, volumePercent: 80)
        await api.set(devices: [phone, mac])
        await api.fail("transfer", with: .forbidden("no"))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refreshDevices()
        await store.transfer(to: mac)
        #expect(store.devices.first { $0.id == "phone" }?.isActive == true)
    }

    @Test func aQuickPlaySongInItsAlbumPlaysThere() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        var song = QuickPlayItem(uri: "spotify:track:t1", name: "Song")
        song.albumURI = "spotify:album:al"
        let played = await store.play(song)
        #expect(played == song)
        #expect(await api.lastPlay == .context("spotify:album:al", startingAt: "spotify:track:t1").shuffled(true).repeating(.off))
        #expect(await !api.calls.contains("track(t1)"))
    }

    @Test func aQuickPlaySongWithoutItsAlbumLooksItUpFirst() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        let played = await store.play(QuickPlayItem(uri: "spotify:track:t1", name: "Song"))
        #expect(played.albumURI == "spotify:album:al-t1")      // the caller keeps it, so it's looked up once
        #expect(await api.calls.contains("track(t1)"))
        #expect(await api.lastPlay == .context("spotify:album:al-t1", startingAt: "spotify:track:t1").shuffled(true).repeating(.off))
    }

    @Test func pauseWhenPlaying() async {
        let api = FakeSpotifyAPI()
        await api.set(state: playing(true))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        await store.togglePlayPause()
        #expect(await api.calls.contains("pause"))
    }

    @Test func noActiveDeviceResumesOnMacWhereItLeftOff() async {
        let api = FakeSpotifyAPI()
        await api.set(state: playing(false))
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()                       // remembers spotify:playlist:p
        await api.fail("play(resume,nil)", with: .noActiveDevice)
        await store.togglePlayPause()
        let calls = await api.calls
        #expect(calls.contains("transfer(mac,false)"))
        #expect(calls.contains("play(resume,mac)"))
        #expect(!calls.contains("play(spotify:playlist:p,mac)"))
    }

    @Test func resumeFailureOnMacFallsBackToLastContext() async {
        let api = FakeSpotifyAPI()
        await api.set(state: playing(false))
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        await api.fail("play(resume,nil)", with: .noActiveDevice)
        await api.fail("play(resume,mac)", with: .notFound)
        await store.togglePlayPause()
        #expect(await api.calls.contains("play(spotify:playlist:p,mac)"))
        #expect(store.lastError == nil)
    }

    @Test func nonPlayCommandTransfersToMacThenRetries() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await api.fail("shuffle(true)", with: .noActiveDevice)
        await store.setShuffle(true)
        let calls = await api.calls
        #expect(calls.filter { $0 == "shuffle(true)" }.count == 2)
        #expect(calls.contains("transfer(mac,false)"))
        #expect(store.lastError == nil)
    }

    @Test func playRightAfterTransferIsRetriedWhileTheMacWakes() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        store.deviceWakeDelay = .zero
        await api.fail("play(spotify:user:me:collection,nil)", with: .noActiveDevice)
        // Spotify rejects a command sent before the new device has taken over.
        await api.fail("play(spotify:user:me:collection,mac)", with: .forbidden("Player command failed: Restriction violated"))
        await store.play(.context("spotify:user:me:collection"))
        #expect(await api.calls.filter { $0 == "play(spotify:user:me:collection,mac)" }.count == 2)
        #expect(store.lastError == nil)
    }

    @Test func visibilityCountsSurfaces() {
        let store = PlayerStore(api: FakeSpotifyAPI(), localDeviceName: "Mac")
        store.surfaceAppeared("popover")
        store.surfaceAppeared("window")
        store.surfaceDisappeared("popover")
        #expect(store.uiVisible)          // window still open
        store.surfaceDisappeared("window")
        #expect(!store.uiVisible)
    }

    // MARK: Local speaker events

    let local = Device(id: "mac", name: "Mac", type: "Computer", isActive: true, volumePercent: 40)

    func localStore(_ api: FakeSpotifyAPI, clock: TestNow = TestNow(Date(timeIntervalSince1970: 0))) -> PlayerStore {
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { clock.date })
        store.metadataDelay = .zero
        return store
    }

    /// A track as librespot reports it: no artist or album ids.
    static let bare = Track(id: "t1", name: "Paper Satellites", uri: "spotify:track:t1", durationMs: 245_000,
                            artists: [ArtistRef(id: nil, name: "The Quiet Harbor", uri: "")],
                            album: AlbumRef(id: nil, name: "Low Orbit", uri: "", images: []))

    @Test func localEventsDriveThePlayerWithoutTheAPI() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = localStore(api, clock: clock)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        #expect(store.track?.name == "Paper Satellites")
        #expect(store.activeDevice?.name == "Mac")
        #expect(store.isLocalActive)
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        #expect(store.isPlaying)
        clock.date = clock.date.addingTimeInterval(2)
        #expect(store.positionMs(at: clock.date) == 7000)
        await store.apply(.seeked(trackID: "t1", positionMs: 60_000))
        #expect(store.positionMs(at: clock.date) == 60_000)
        await store.apply(.paused(trackID: "t1", positionMs: 61_000))
        #expect(!store.isPlaying)
        await store.apply(.shuffle(true))
        await store.apply(.repeatMode(.track))
        await store.apply(.volume(percent: 30))
        #expect(store.state?.shuffleState == true && store.state?.repeatState == .track)
        #expect(store.activeDevice?.volumePercent == 30)
        #expect(await api.calls.filter { $0 == "state" }.count == 1)   // one metadata fetch for the new track
    }

    @Test func pollAddsMetadataButLocalPositionWins() async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: local, isPlaying: false, progressMs: 99_000, item: Fixture.track,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = localStore(api, clock: clock)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.refresh()
        #expect(store.track?.album?.id == "al1")                       // full metadata from the API
        #expect(store.lastContextURI == "spotify:playlist:p")
        #expect(store.isPlaying)                                        // not the API's stale "paused"
        #expect(store.positionMs(at: clock.date) == 5000)               // nor its position
    }

    @Test func stalePollDoesNotUndoATrackChange() async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: local, isPlaying: true, progressMs: 0, item: Fixture.track("old")))
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.refresh()
        #expect(store.track?.id == "t1")
        await api.set(state: nil)                                       // 204 lagging behind the speaker
        await store.refresh()
        #expect(store.track?.id == "t1")
    }

    @Test func anotherDeviceTakingOverEndsLocalMode() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Fixture.track("phone")))
        await store.apply(.stopped)
        #expect(!store.isLocalActive)
        #expect(store.track?.id == "phone")                             // stopped → asked the API where playback went
    }

    /// The speaker process was replaced mid-song (its session to Spotify closed): the music stopped, so the clock
    /// stops too, and once the new speaker has logged in, playback moves back to the Mac where it stopped.
    @Test func speakerLostMidSongPausesAndResumesOnTheNewSpeaker() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = localStore(api, clock: clock)
        store.deviceWaitInterval = .zero
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        clock.date = clock.date.addingTimeInterval(10)
        await store.apply(.speakerLost(resume: true))
        #expect(!store.isPlaying)
        clock.date = clock.date.addingTimeInterval(20)
        #expect(store.positionMs(at: clock.date) == 15_000)            // the seek bar stops with the music
        await api.set(state: PlaybackState(device: local, isPlaying: true, progressMs: 40_000, item: Fixture.track("t1")))
        await store.refresh()
        #expect(!store.isPlaying)                                        // Spotify's stale "playing" doesn't restart it
        await api.set(devices: [local])
        store.deviceWakeDelay = .zero
        await api.fail("seek", with: .noActiveDevice)                   // Spotify hasn't finished the transfer yet
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        let calls = await api.calls
        // librespot plays a transfer whenever Spotify still thinks it's playing, so it's sent playing.
        #expect(Array(calls.suffix(3)) == ["transfer(mac,true)", "seek(15000)", "seek(15000)"])
        #expect(store.lastError == nil)
    }

    /// A Mac speaker playing `t1` of a playlist, shuffled and repeating, whose session to Spotify just closed.
    func heldSpeaker(_ api: FakeSpotifyAPI, clock: TestNow) async -> PlayerStore {
        await api.set(devices: [local])
        await api.set(state: PlaybackState(device: local, isPlaying: true, progressMs: 0, item: Fixture.track("t1"),
                                           shuffleState: true, repeatState: .context,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        let store = localStore(api, clock: clock)
        store.deviceWaitInterval = .zero
        store.reattachPollInterval = .zero
        store.deviceWakeDelay = .zero
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.shuffle(true))
        await store.apply(.repeatMode(.context))
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.apply(.sessionLost)
        return store
    }

    /// The session closed while the Mac played: librespot plays on, so the speaker is held until it logs in again.
    /// Spotify may have kept or dropped its playback by then, so the Mac is told exactly what to play: the song it
    /// already plays, where it is, which librespot takes as a seek. Its new session forgot shuffle and repeat.
    @Test func aSpeakerThatLogsInAgainMidSongIsReattachedInPlace() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = await heldSpeaker(api, clock: clock)
        #expect(store.holdsSpeaker)
        #expect(store.isPlaying)                                         // the music goes on
        clock.date = clock.date.addingTimeInterval(60)
        await store.apply(.sessionDisconnected)                          // librespot reconnecting by itself
        await store.apply(.shuffle(false))                               // its new session's defaults
        await store.apply(.repeatMode(.off))
        #expect(store.holdsSpeaker)
        #expect(store.isLocalActive && store.isPlaying)
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(!store.holdsSpeaker)
        #expect(await api.calls.last == "play(spotify:playlist:p,mac)")
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t1",
                                                  positionMs: 65_000 + PlayerStore.reattachLeadMs))
        await store.apply(.playing(trackID: "t1", positionMs: 65_300))
        #expect(await api.calls.suffix(2) == ["shuffle(true)", "repeat(context)"])
        #expect(store.state?.shuffleState == true)
    }

    static let unreachable = SpotifyError.http(status: 502, message: "")

    /// librespot logs in a moment before it registers again, and Spotify still lists it from before: a play sent in
    /// between goes to its closed connection (502). It's sent again, from where the song has got to, with no error.
    @Test func aReattachThatDoesNotReachTheSpeakerYetIsSentAgain() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = await heldSpeaker(api, clock: clock)
        await api.fail("play", with: Self.unreachable)
        await api.fail("play", with: .http(status: 410, message: ""))
        await api.fail("play", with: .from(status: 404, headers: [:], body: Data(#"{"error_type":"DEVICE_NOT_FOUND"}"#.utf8)))
        store.reattachRetryDelay = .zero
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.calls.suffix(4) == Array(repeating: "play(spotify:playlist:p,mac)", count: 4))
        #expect(store.lastError == nil)
        #expect(!store.holdsSpeaker)
        await store.apply(.playing(trackID: "t1", positionMs: 5300))
        #expect(await api.calls.suffix(2) == ["shuffle(true)", "repeat(context)"])
    }

    /// Waits (up to a second) until the first play failed and the speaker is held for the next one.
    func firstAttemptFailed(_ store: PlayerStore, _ api: FakeSpotifyAPI) async {
        for _ in 0..<1000 {
            if await api.calls.contains(where: { $0.hasPrefix("play(") }), store.holdsSpeaker { return }
            try? await Task.sleep(for: .milliseconds(1))
        }
        Issue.record("the speaker isn't held for another attempt")
    }

    /// While it waits to be sent again the speaker is still held, so a preloaded song that starts then is the one
    /// it's given back.
    @Test func aSongThatStartsBetweenReattachAttemptsIsTheOneReattached() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        await api.fail("play", with: Self.unreachable)
        store.reattachRetryDelay = .milliseconds(300)
        await store.apply(.speakerReady)
        let attempt = store.resumeTask
        await firstAttemptFailed(store, api)
        await store.apply(.trackChanged(Track(id: "t2", name: "Next", uri: "spotify:track:t2", durationMs: 180_000, artists: [],
                                              album: AlbumRef(id: nil, name: "", uri: "", images: []))))
        await store.apply(.playing(trackID: "t2", positionMs: 0))
        await attempt?.value
        #expect(await api.lastPlay?.offsetURI == "spotify:track:t2")
        #expect(await api.lastPlay?.positionMs == PlayerStore.reattachLeadMs)
        #expect(store.lastError == nil)
    }

    /// The user's own command wins over sending it again.
    @Test func aCommandBetweenReattachAttemptsCancelsThem() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        await api.fail("play", with: Self.unreachable)
        store.reattachRetryDelay = .milliseconds(100)
        await store.apply(.speakerReady)
        let attempt = store.resumeTask
        await firstAttemptFailed(store, api)
        await store.next()
        await attempt?.value
        #expect(await api.calls.filter { $0.hasPrefix("play(") }.count == 1)
        #expect(await api.calls.contains("next"))
    }

    /// A speaker that never becomes reachable is reported in the end.
    @Test func aReattachThatNeverArrivesIsReported() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        for _ in 0..<PlayerStore.reattachAttempts { await api.fail("play", with: Self.unreachable) }
        store.reattachRetryDelay = .zero
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.calls.filter { $0.hasPrefix("play(") }.count == PlayerStore.reattachAttempts)
        #expect(store.lastError == Self.unreachable)
        #expect(!store.holdsSpeaker)
    }

    /// Spotify can't deliver a pause to the cut-off Mac speaker either: it's restarted, which stops the music, so
    /// there's nothing to report.
    @Test func aPauseThatCannotReachTheMacSpeakerStopsItWithoutAnError() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        var restarts = 0
        store.restartSpeaker = { restarts += 1 }
        store.pauseConfirmWindow = .zero
        await api.fail("pause", with: Self.unreachable)
        await store.togglePlayPause()
        await store.pauseConfirmTask?.value
        #expect(restarts == 1)
        #expect(!store.isPlaying)
        #expect(store.lastError == nil)
    }

    /// Volume, shuffle and repeat can't reach a held speaker, and restarting it for them would cut the music:
    /// they wait for the reattach.
    @Test func settingsChangedWhileHeldWaitForTheReattach() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        let before = await api.calls.count
        await store.setVolume(30)
        await store.setRepeat(.track)
        #expect(store.holdsSpeaker)
        #expect(await api.calls.count == before)
        #expect(store.activeDevice?.volumePercent == 30)
        #expect(store.state?.repeatState == .track)
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5300))
        #expect(await api.calls.suffix(3) == ["shuffle(true)", "repeat(track)", "volume(30)"])
    }

    /// Stopping a held speaker for a pause is fine, but Spotify may have forgotten the song: play starts it again
    /// from what the Mac knew.
    @Test func playAfterAHeldSpeakerWasStoppedStartsTheSongWhereItWas() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = await heldSpeaker(api, clock: clock)
        clock.date = clock.date.addingTimeInterval(10)
        await store.apply(.speakerLost(resume: false))                  // e.g. restarted for the pause
        await api.set(state: nil)
        await store.togglePlayPause()
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t1",
                                                  positionMs: 15_000, shuffled: true, repeatMode: .context))
    }

    /// Spotify can hand the song over paused.
    @Test func aSpeakerReattachedPausedIsResumed() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        await store.apply(.paused(trackID: "t1", positionMs: 5000))
        #expect(await api.calls.last == "play(resume,mac)")
        #expect(store.isPlaying)
    }

    /// librespot had preloaded the next song before its session closed: it plays it on by itself. Restarting it
    /// then would cut that song, so it's held for it, and reattached in place.
    @Test func aHeldSpeakerThatMovesOnToItsPreloadedSongIsStillHeld() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = await heldSpeaker(api, clock: clock)
        await store.apply(.other("end_of_track"))
        #expect(store.holdsSpeaker)                                      // a moment for the next song to start
        let next = Track(id: "t2", name: "Next", uri: "spotify:track:t2", durationMs: 180_000, artists: [],
                         album: AlbumRef(id: nil, name: "", uri: "", images: []))
        await store.apply(.trackChanged(next))
        await store.apply(.playing(trackID: "t2", positionMs: 0))
        await store.apply(.sessionDisconnected)
        clock.date = clock.date.addingTimeInterval(5)
        #expect(store.holdsSpeaker)
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t2",
                                                  positionMs: 5000 + PlayerStore.reattachLeadMs))
    }

    @Test func aHeldSpeakerWithNothingAfterItsSongIsReleasedSoon() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = await heldSpeaker(api, clock: clock)
        await store.apply(.other("end_of_track"))
        clock.date = clock.date.addingTimeInterval(3)
        #expect(!store.holdsSpeaker)
    }

    /// Spotify's next song, asked for when the session closed, starts at once.
    @Test func aSongThatEndsBeforeTheSpeakerIsBackGoesStraightToTheNextOne() async {
        let api = FakeSpotifyAPI()
        await api.set(upNext: [Fixture.track("t2")])
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        await store.apply(.other("end_of_track"))
        await store.apply(.speakerLost(resume: true))
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t2",
                                                  positionMs: nil))
    }

    /// A song played alone has no context: the Mac is given the song itself.
    @Test func aSongWithoutAContextIsReattachedAlone() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.deviceWaitInterval = .zero
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.apply(.sessionLost)
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.lastPlay == PlayRequest(contextURI: nil, uris: ["spotify:track:t1"], offsetURI: nil,
                                                  positionMs: 5000 + PlayerStore.reattachLeadMs))
    }

    /// The song ended before the speaker was back: it's started at its very end, so the Mac moves on by itself.
    @Test func aSongThatEndsBeforeTheSpeakerIsBackContinuesWithTheNextOne() async {
        let api = FakeSpotifyAPI()
        let store = await heldSpeaker(api, clock: TestNow(Date(timeIntervalSince1970: 0)))
        await store.apply(.other("end_of_track"))
        await store.apply(.speakerLost(resume: true))
        await store.apply(.speakerReady)
        await store.resumeTask?.value
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t1",
                                                  positionMs: 200_000 - PlayerStore.endLeadMs))
    }

    @Test func speakerLostWhilePausedOrForSleepDoesNotResume() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.deviceWaitInterval = .zero
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.apply(.speakerLost(resume: false))                  // e.g. restarted after waking from sleep
        #expect(!store.isPlaying)
        await store.apply(.speakerReady)
        #expect(store.resumeTask == nil)
        await store.apply(.speakerLost(resume: true))                   // already paused: nothing to pick up
        await store.apply(.speakerReady)
        #expect(store.resumeTask == nil)
        #expect(await !api.calls.contains { $0.hasPrefix("transfer") })
    }

    @Test func aCommandBeforeTheSpeakerIsBackCancelsTheResume() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.deviceWaitInterval = .zero
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.apply(.speakerLost(resume: true))
        await store.next()
        await store.apply(.speakerReady)
        #expect(store.resumeTask == nil)
        #expect(await !api.calls.contains { $0.hasPrefix("seek") })
    }

    /// The speaker's Spotify session dropped, so it plays the song it already holds but can't be reached: the Web
    /// API's pause returns 2xx yet the music plays on. With no `paused` event to confirm it, the speaker is restarted
    /// to actually stop the sound.
    @Test func pauseThatTheDetachedSpeakerNeverConfirmsForcesItToStop() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.pauseConfirmWindow = .zero
        var restarts = 0
        store.restartSpeaker = { restarts += 1 }
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.togglePlayPause()                                    // pause
        #expect(await api.calls.contains("pause"))
        await store.pauseConfirmTask?.value
        #expect(restarts == 1)                                           // no confirmation arrived, so it's forced
        #expect(!store.isPlaying)
    }

    /// A pause the speaker confirms with a `paused` event is left alone: the speaker isn't restarted.
    @Test func aConfirmedPauseDoesNotRestartTheSpeaker() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.pauseConfirmWindow = .seconds(60)                          // long: the event cancels the check first
        var restarts = 0
        store.restartSpeaker = { restarts += 1 }
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.togglePlayPause()                                    // pause
        await store.apply(.paused(trackID: "t1", positionMs: 5000))      // the speaker stopped, as asked
        await store.pauseConfirmTask?.value
        #expect(restarts == 0)
        #expect(!store.isPlaying)
    }

    /// Another command within the confirm window supersedes the check: the speaker isn't restarted for the pause.
    @Test func aLaterCommandWithinTheWindowCancelsThePauseCheck() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [local])
        let store = localStore(api)
        store.pauseConfirmWindow = .seconds(60)
        var restarts = 0
        store.restartSpeaker = { restarts += 1 }
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.apply(.playing(trackID: "t1", positionMs: 5000))
        await store.togglePlayPause()                                    // pause
        await store.next()                                               // a later command supersedes the check
        #expect(store.pauseConfirmTask == nil)
        #expect(restarts == 0)
    }

    @Test func openingTheUIPollsOnceAndNotInLocalMode() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        func polls() async -> Int { await api.calls.filter { $0 == "state" }.count }
        store.startPolling()
        for _ in 0..<50 where await polls() < 1 { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(await polls() == 1)                                           // first poll, then a long nap
        store.surfaceAppeared("popover")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await polls() == 2)                                           // woken once, not twice
        store.surfaceDisappeared("popover")
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        store.surfaceAppeared("popover")
        try? await Task.sleep(for: .milliseconds(200))
        #expect(await polls() == 2)                                           // the speaker reports by itself
        store.stopPolling()
    }

    @Test func scriptReadsDoNotPollInLocalMode() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        let before = await api.calls.filter { $0 == "state" }.count
        store.scriptDidRead()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(await api.calls.filter { $0 == "state" }.count == before)
    }

    @Test func commandsSkipTheFollowUpPollInLocalMode() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        let before = await api.calls.filter { $0 == "state" }.count
        await store.next()
        #expect(await api.calls.filter { $0 == "state" }.count == before)   // librespot will report the result
    }

    /// librespot 0.8 loads a Web API play in list order even with shuffle on; shuffle is re-sent once it loads.
    @Test func playWithShuffleOnReshufflesOnceTheMacLoadsTheTrack() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.apply(.shuffle(true))
        await store.metadataTask?.value
        await store.play(.context("spotify:playlist:p", startingAt: "spotify:track:t2"))
        #expect(await !api.calls.contains("shuffle(true)"))               // not before the new list has loaded
        await store.apply(.trackChanged(Fixture.track("t2")))
        #expect(await api.calls.filter { $0 == "shuffle(true)" }.count == 1)
        await store.apply(.trackChanged(Fixture.track("t3")))             // later track changes are just playback
        #expect(await api.calls.filter { $0 == "shuffle(true)" }.count == 1)
    }

    @Test func listsShuffleUnlessSwitchedOffAndEachRemembers() async {
        let d = UserDefaults(suiteName: "shuffle-\(UUID().uuidString)")!
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        await store.play(.context("spotify:playlist:p"))
        #expect(await api.lastPlay?.shuffled == true)
        #expect(store.isShuffling)
        await store.setShuffle(false)                                     // the button, while p plays
        await store.apply(.shuffle(false))
        #expect(!store.isShuffling && !store.shuffles("spotify:playlist:p"))
        await store.play(.context("spotify:playlist:q"))                  // another list is untouched
        #expect(await api.lastPlay?.shuffled == true)
        #expect(store.isShuffling)
        await store.play(.context("spotify:playlist:p"))
        #expect(await api.lastPlay?.shuffled == false)
        #expect(!store.isShuffling)
        let relaunched = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        #expect(!relaunched.shuffles("spotify:playlist:p") && relaunched.shuffles("spotify:playlist:q"))
        await store.play(.context("spotify:playlist:p"), shuffled: true)  // the header's Shuffle button
        #expect(store.shuffles("spotify:playlist:p"))
        #expect(await api.calls.filter { $0.hasPrefix("shuffle") } == ["shuffle(false)"])   // the plays carried the rest
    }

    /// librespot switches repeat off on every load, so the play names it; its late defaults don't hide it.
    @Test func repeatStaysOnForTheNextListButNotForAnEpisode() async {
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = localStore(api)
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        await store.apply(.repeatMode(.context))
        await store.play(.context("spotify:playlist:p"))
        #expect(await api.lastPlay?.repeatMode == .context)
        await store.apply(.repeatMode(.off))                              // the default from before the load
        #expect(store.state?.repeatState == .context)
        await store.setRepeat(.off)                                       // the button, right after
        await store.apply(.repeatMode(.off))
        #expect(store.state?.repeatState == .off)
        await store.setRepeat(.track)
        await store.apply(.repeatMode(.track))
        await store.play(.episode("spotify:episode:e1", at: nil))
        #expect(await api.lastPlay?.repeatMode == .off)
        #expect(store.state?.repeatState == .off)
    }

    @Test func repeatSetBeforeAnythingPlaysWaitsForThePlay() async throws {
        let d = UserDefaults(suiteName: "repeat-\(UUID().uuidString)")!
        let list = PlaybackContext(uri: "spotify:playlist:p", type: "playlist")
        d.set(try JSONEncoder().encode(LastPlayed(track: Fixture.track("t1"), context: list, positionMs: 0)), forKey: PlayerStore.lastPlayedKey)
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        await store.setRepeat(.context)
        #expect(await api.calls.isEmpty)
        #expect(store.state?.repeatState == .context)
        await store.togglePlayPause()
        #expect(await api.lastPlay?.repeatMode == .context)
    }

    @Test func aListsOwnSwitchActsAtOnceOnlyWhileItPlays() async {
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = localStore(api)
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        await store.play(.context("spotify:playlist:p"))
        await store.setShuffle(false, for: "spotify:playlist:q")
        #expect(!store.isShuffling("spotify:playlist:q") && store.isShuffling("spotify:playlist:p"))
        #expect(await !api.calls.contains { $0.hasPrefix("shuffle") })   // q isn't playing: p is left alone
        await store.setShuffle(false, for: "spotify:playlist:p")
        await store.apply(.shuffle(false))
        #expect(await api.calls.last { $0.hasPrefix("shuffle") } == "shuffle(false)")
        #expect(!store.isShuffling("spotify:playlist:p") && !store.isShuffling)
    }

    /// After a transfer librespot was still loading the old song and refused the play, so the old song played.
    @Test func aPlayStartsAnIdleMacWithoutATransfer() async {
        let api = FakeSpotifyAPI(playsCarryModes: true)
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await api.fail("play(spotify:playlist:p,nil)", with: .noActiveDevice)
        await store.play(.context("spotify:playlist:p"))
        let calls = await api.calls
        #expect(calls.contains("play(spotify:playlist:p,mac)"))
        #expect(!calls.contains { $0.hasPrefix("transfer(") })
        #expect(store.lastError == nil)
    }

    /// librespot answers 400 while it's still loading a transferred song.
    @Test func aCommandRefusedWhileTheTransferLoadsIsRetried() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [mac])
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        store.deviceWakeDelay = .zero
        await api.fail("seek", with: .noActiveDevice)
        await api.fail("seek", with: .http(status: 400, message: ""))
        await store.seek(toMs: 5_000)
        #expect(await api.calls.filter { $0 == "seek(5000)" }.count == 3)
        #expect(store.lastError == nil)
    }

    @Test func aShowsEpisodesKeepTheirOrder() async {
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = localStore(api)
        #expect(!store.shuffles("spotify:show:s"))
        await store.play(.context("spotify:show:s"))
        #expect(await api.lastPlay?.shuffled == false)
    }

    /// A speaker that becomes active reports its defaults, sometimes after the play was accepted.
    @Test func theSpeakersDefaultsDoNotHideTheStartedShuffle() async {
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = localStore(api, clock: clock)
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        await store.play(.context("spotify:playlist:p"))
        await store.apply(.shuffle(false))
        #expect(store.isShuffling)
        clock.date = clock.date.addingTimeInterval(11)
        await store.apply(.shuffle(false))                                // later: someone switched it off
        #expect(!store.isShuffling)
        #expect(store.shuffles("spotify:playlist:p"))                     // elsewhere, so not remembered
    }

    @Test func aRestoredListShowsAndStartsWithItsShuffle() async throws {
        let d = UserDefaults(suiteName: "shuffle-\(UUID().uuidString)")!
        let list = PlaybackContext(uri: "spotify:playlist:p", type: "playlist")
        d.set(try JSONEncoder().encode(LastPlayed(track: Fixture.track("t1"), context: list, positionMs: 9_000)),
              forKey: PlayerStore.lastPlayedKey)
        let api = FakeSpotifyAPI(playsCarryModes: true)
        let store = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        #expect(store.isShuffling)
        await store.setShuffle(false)
        #expect(!store.isShuffling && !store.shuffles("spotify:playlist:p"))
        #expect(await api.calls.isEmpty)                                  // nothing loaded yet: nothing to send
        await store.togglePlayPause()
        #expect(await api.lastPlay == PlayRequest(contextURI: "spotify:playlist:p", uris: nil, offsetURI: "spotify:track:t1",
                                                  positionMs: 9_000, shuffled: false, repeatMode: .off))
    }

    /// Through the Web API a play can't say "in order", so a shuffle left on by the last list is switched off after.
    @Test func aListInOrderSwitchesOffTheLastListsShuffle() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = localStore(api, clock: clock)
        store.metadataDelay = .seconds(60)
        await store.apply(.trackChanged(Self.bare))
        await store.play(.context("spotify:playlist:p"), shuffled: false)
        clock.date = clock.date.addingTimeInterval(11)
        await store.apply(.shuffle(true))                                 // from the phone, say
        await store.play(.context("spotify:playlist:p", startingAt: "spotify:track:t2"))
        await store.apply(.trackChanged(Fixture.track("t2")))
        #expect(await api.calls.last == "shuffle(false)")
    }

    @Test func playWithShuffleOffDoesNotShuffle() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.play(.context("spotify:playlist:p", startingAt: "spotify:track:t2"), shuffled: false)
        await store.apply(.trackChanged(Fixture.track("t2")))
        #expect(await !api.calls.contains { $0.hasPrefix("shuffle") })
    }

    @Test func shuffledPlayTurnsShuffleOnAfterTheLoad() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.metadataTask?.value
        await store.play(.context("spotify:album:a"), shuffled: true)
        #expect(await !api.calls.contains("shuffle(true)"))
        await store.apply(.playing(trackID: "t1", positionMs: 0))       // same first track: only `playing` arrives
        #expect(await api.calls.filter { $0 == "shuffle(true)" }.count == 1)
    }

    @Test func shuffleOnARemoteDeviceIsSentAfterAShortWait() async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Fixture.track, shuffleState: true))
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        store.remoteReshuffleDelay = .zero
        await store.refresh()
        await store.play(.context("spotify:playlist:p"))
        let calls = await api.calls
        #expect(calls.firstIndex(of: "shuffle(true)") ?? -1 > calls.firstIndex(of: "play(spotify:playlist:p,nil)") ?? .max)
    }

    @Test func pollDoesNotUndoTheSpeakersShuffle() async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: local, isPlaying: true, progressMs: 0, item: Fixture.track("t1"),
                                           shuffleState: false, repeatState: .off))
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.apply(.shuffle(true))
        await store.apply(.repeatMode(.context))
        await store.metadataTask?.value
        await store.refresh()
        #expect(store.state?.shuffleState == true)                      // the API lags the speaker
        #expect(store.state?.repeatState == .context)
    }

    static func episode(_ id: String, show: Bool = true) -> Track {
        let bare = Track(id: id, name: id, uri: "spotify:episode:\(id)", durationMs: 600_000, artists: [], album: nil)
        return bare.inShow(ShowRef(id: show ? "s1" : nil, name: "The Show", uri: "spotify:show:s1", images: []))
    }

    @Test func anEpisodeQueuesTheNextNewerOnceAndNotForTheNewest() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        store.episodesOfShow = { _, _ in [Self.episode("e3"), Self.episode("e2"), Self.episode("e1")] }   // newest first
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Self.episode("e2")))
        await store.refresh()
        await store.refresh()                                            // review focus 5: polls don't queue it twice
        #expect(await api.calls.filter { $0 == "queue(spotify:episode:e3)" }.count == 1)
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Self.episode("e3")))
        await store.refresh()
        #expect(await !api.calls.contains { $0.hasPrefix("queue(spotify:episode:") && $0 != "queue(spotify:episode:e3)" })
    }

    /// Review focus 1: from librespot the show's id isn't known yet; the metadata poll brings it.
    @Test func anEpisodeWithoutItsShowIDWaitsForThePoll() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        store.episodesOfShow = { _, _ in [Self.episode("e2"), Self.episode("e1")] }
        await api.set(state: PlaybackState(device: local, isPlaying: true, progressMs: 0, item: Self.episode("e1")))
        store.metadataDelay = .seconds(60)                               // hold the poll back
        await store.apply(.trackChanged(Self.episode("e1", show: false)))
        #expect(await !api.calls.contains { $0.hasPrefix("queue(") })
        await store.refresh()                                            // what the delayed poll does
        #expect(await api.calls.contains("queue(spotify:episode:e2)"))
    }

    @Test func skipsMoveWithinTheEpisode() async {
        let api = FakeSpotifyAPI()
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { clock.date })
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 10_000, item: Self.episode("e1")))
        await store.refresh()
        await store.skipBack()
        #expect(await api.calls.contains("seek(0)"))                    // 10 s − 15 s clamps to 0
        await store.skipForward()
        #expect(await api.calls.contains("seek(40000)"))              // the follow-up poll put the clock back at the fake's 10 s
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 590_000, item: Self.episode("e1")))
        await store.refresh()
        await store.skipForward()
        #expect(await api.calls.contains("seek(599000)"))               // clamped to duration − 1 s
    }

    @Test func playingAnEpisodeNeverReshuffles() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.bare))
        await store.apply(.shuffle(true))
        await store.metadataTask?.value
        await store.play(.episode("spotify:episode:e1", at: 120_000))
        await store.apply(.trackChanged(Self.episode("e1", show: false)))
        #expect(await !api.calls.contains("shuffle(true)"))
        #expect(await api.lastPlay == .episode("spotify:episode:e1", at: 120_000).repeating(.off))
    }

    @Test func aRestoredEpisodeResumesWhereItStopped() async throws {
        let d = UserDefaults(suiteName: "ep-\(UUID().uuidString)")!
        let saved = LastPlayed(track: Self.episode("e1"), context: nil, positionMs: 42_000)
        d.set(try JSONEncoder().encode(saved), forKey: PlayerStore.lastPlayedKey)
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        #expect(store.track?.isEpisode == true)
        await store.togglePlayPause()
        #expect(await api.lastPlay == PlayRequest(contextURI: nil, uris: ["spotify:episode:e1"], offsetURI: nil, positionMs: 42_000))
    }

    /// Final review 1: overlapping polls must not both queue the follower (Spotify can't unqueue).
    @Test func overlappingPollsQueueTheFollowerOnce() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        store.episodesOfShow = { _, _ in
            try? await Task.sleep(for: .milliseconds(50))                 // a slow first fetch
            return [Self.episode("e3"), Self.episode("e2")]
        }
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Self.episode("e2")))
        async let a: Void = store.refresh()
        async let b: Void = store.refresh()
        _ = await (a, b)
        #expect(await api.calls.filter { $0 == "queue(spotify:episode:e3)" }.count == 1)
    }

    /// Final review 2: last run's episode shown at launch must not queue anything (no device, nothing playing).
    @Test func aRestoredEpisodeQueuesNothingBeforePlay() async throws {
        let d = UserDefaults(suiteName: "ep-\(UUID().uuidString)")!
        d.set(try JSONEncoder().encode(LastPlayed(track: Self.episode("e2"), context: nil, positionMs: 1000)), forKey: PlayerStore.lastPlayedKey)
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac", defaults: d)
        store.episodesOfShow = { _, _ in [Self.episode("e3"), Self.episode("e2")] }
        await store.refresh()                                              // 204: nothing playing
        #expect(await !api.calls.contains { $0.hasPrefix("queue(") || $0.hasPrefix("transfer(") })
    }

    /// Final review 3: a follower already in Spotify's queue (queued before a relaunch) isn't queued again.
    @Test func aFollowerAlreadyQueuedIsLeftAlone() async {
        let api = FakeSpotifyAPI()
        await api.set(upNext: [Self.episode("e3")])
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        store.episodesOfShow = { _, _ in [Self.episode("e3"), Self.episode("e2")] }
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Self.episode("e2")))
        await store.refresh()
        #expect(await !api.calls.contains("queue(spotify:episode:e3)"))
    }

    /// Final review 3: started from a show page, the follower goes in the play request; nothing is queued.
    @Test func aFollowerInThePlayRequestIsNotQueued() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        store.episodesOfShow = { _, _ in [Self.episode("e3"), Self.episode("e2")] }
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Self.episode("e2")))
        await store.play(.episode("spotify:episode:e2", at: 5000, then: "spotify:episode:e3"))
        #expect(await api.lastPlay?.uris == ["spotify:episode:e2", "spotify:episode:e3"])
        #expect(await !api.calls.contains { $0.hasPrefix("queue(") })
    }

    /// Final review 4: where an episode stopped this session beats its (cached, older) resume point.
    @Test func whereAnEpisodeStoppedIsRemembered() async {
        let api = FakeSpotifyAPI()
        let store = localStore(api)
        await store.apply(.trackChanged(Self.episode("e1", show: false)))
        await store.apply(.playing(trackID: "e1", positionMs: 300_000))
        await store.apply(.trackChanged(Self.bare))                       // music took over
        #expect(store.startPosition(for: Self.episode("e1")) == 300_000)
    }

    @Test func forwardWithAnUnknownLengthStaysPut() async {
        let api = FakeSpotifyAPI()
        let bare = Track(id: "e1", name: "e1", uri: "spotify:episode:e1", durationMs: 0, artists: [], album: nil)
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 60_000, item: bare.inShow(ShowRef(id: "s1", name: "S", uri: "", images: []))))
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.refresh()
        await store.skipForward()
        #expect(await !api.calls.contains { $0.hasPrefix("seek(") })
    }

    @Test func scriptReadKeepsPollingFastForAWhile() async {
        let clock = TestNow(Date(timeIntervalSince1970: 0))
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { clock.date })
        #expect(!store.uiVisible)
        store.scriptDidRead()
        #expect(store.uiVisible)
        clock.date = clock.date.addingTimeInterval(PlayerStore.scriptLease - 1)
        #expect(store.uiVisible)
        clock.date = clock.date.addingTimeInterval(2)
        #expect(!store.uiVisible)
    }

    @Test func scriptPlayerState() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        #expect(store.scriptPlayerState == .stopped)       // nothing loaded
        await api.set(state: playing(true))
        await store.refresh()
        #expect(store.scriptPlayerState == .playing)
        await api.set(state: playing(false))
        await store.refresh()
        #expect(store.scriptPlayerState == .paused)
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: nil, context: nil))
        await store.refresh()
        #expect(store.scriptPlayerState == .stopped)       // an ad or episode: no track to report
    }

    @Test func localDeviceOnlineNeedsAFetchedList() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        #expect(store.isLocalDeviceOnline == nil)      // unknown until fetched
        await api.set(devices: [])
        await store.refreshDevices()
        #expect(store.isLocalDeviceOnline == false)    // empty list = speaker missing
        await api.set(devices: [mac])
        await store.refreshDevices()
        #expect(store.isLocalDeviceOnline == true)
    }

    /// A poll cancelled with its task (polling restarted or stopped) isn't "Can't reach Spotify".
    @Test func cancelledPollIsNotAnError() async {
        let api = FakeSpotifyAPI()
        await api.fail("state", throwing: CancellationError())
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        #expect(store.lastError == nil)
    }

    @Test func noActiveDeviceAndMacMissingRecordsError() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [])
        await api.enqueue(.noActiveDevice)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.next()
        #expect(store.lastError == .noActiveDevice)
    }

    @Test func macMissingRestartsSpeakerAndRetriesOnceItRegisters() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [])
        await api.fail("shuffle(true)", with: .noActiveDevice)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        store.deviceWaitInterval = .zero
        var restarts = 0
        var connectingDuringRestart = false
        // librespot's connection went stale: the device is back only after a restart.
        store.restartSpeaker = {
            restarts += 1
            connectingDuringRestart = store.isConnectingSpeaker
            await api.set(devices: [self.mac])
        }
        await store.setShuffle(true)
        let calls = await api.calls
        #expect(restarts == 1)
        #expect(connectingDuringRestart)
        #expect(!store.isConnectingSpeaker)
        #expect(calls.contains("transfer(mac,false)"))
        #expect(calls.filter { $0 == "shuffle(true)" }.count == 2)
        #expect(store.lastError == nil)
    }

    @Test func macStillMissingAfterRestartRecordsError() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [])
        await api.enqueue(.noActiveDevice)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        store.deviceWaitInterval = .zero
        var restarts = 0
        store.restartSpeaker = { restarts += 1 }
        await store.next()
        #expect(restarts == 1)
        #expect(await api.calls.filter { $0 == "devices" }.count == 1 + PlayerStore.deviceWaitAttempts)
        #expect(store.lastError == .noActiveDevice)
        #expect(!store.isConnectingSpeaker)
    }

    @Test func rateLimitFlagsStoreAndClearsOnSuccess() async {
        let api = FakeSpotifyAPI()
        await api.enqueue(.rateLimited(retryAfter: 30, quotaExceeded: true))
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.refresh()
        #expect(store.isRateLimited)
        await store.refresh()
        #expect(!store.isRateLimited)
        #expect(store.lastError == nil)
    }

    @Test func refreshQueueLoadsUpNext() async {
        let api = FakeSpotifyAPI()
        await api.set(upNext: [Fixture.track("n1"), Fixture.track("n2")])
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.refreshQueue()
        #expect(store.upNext.map(\.id) == ["n1", "n2"])
    }

    @Test func radioPlaysSingleTrack() async {
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Mac")
        await store.startRadio(trackURI: "spotify:track:t1")
        #expect(await api.calls.contains("play(spotify:track:t1,nil)"))
    }

    @Test func seekMovesLocalClockImmediately() async {
        let api = FakeSpotifyAPI()
        let fixed = Date(timeIntervalSince1970: 100)
        let store = PlayerStore(api: api, localDeviceName: "Mac", now: { fixed })
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 0, item: Fixture.track))
        await store.refresh()
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 60_000, item: Fixture.track))
        await store.seek(toMs: 60_000)
        #expect(store.positionMs(at: fixed) == 60_000)
        #expect(await api.calls.contains("seek(60000)"))
    }

    // MARK: Last played, across launches

    func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "greedify-test-\(UUID().uuidString)")! }

    /// A first run that played t1 in spotify:playlist:p and paused at 42 s.
    func previousRun(_ defaults: UserDefaults) async {
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 42_000, item: Fixture.track,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        await store.refresh()
        await api.set(state: PlaybackState(device: mac, isPlaying: false, progressMs: 42_000, item: Fixture.track,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        await store.refresh()
    }

    @Test func freshLaunchShowsLastPlayedTrackPaused() async {
        let defaults = freshDefaults()
        await previousRun(defaults)
        let api = FakeSpotifyAPI()                  // nothing playing anywhere (204)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        #expect(store.track?.id == "t1")
        #expect(!store.isPlaying)
        #expect(store.positionMs(at: Date()) == 42_000)
        #expect(store.lastContextURI == "spotify:playlist:p")
        await store.refresh()
        #expect(store.track?.id == "t1")            // a 204 doesn't clear it
        #expect(store.scriptPlayerState == .paused)
    }

    @Test func playingTheRestoredTrackStartsItWhereItStopped() async {
        let defaults = freshDefaults()
        await previousRun(defaults)
        let api = FakeSpotifyAPI()
        await api.set(devices: [mac])
        await api.fail("play(spotify:playlist:p,nil)", with: .noActiveDevice)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        await store.togglePlayPause()
        let calls = await api.calls
        #expect(!calls.contains("transfer(mac,false)"))              // the play itself starts the idle Mac
        #expect(calls.contains("play(spotify:playlist:p,mac)"))
        let request = await api.lastPlay
        #expect(request?.offsetURI == "spotify:track:t1")
        #expect(request?.positionMs == 42_000)
    }

    @Test func restoredTrackFallsBackToTheTrackAloneIfTheContextFails() async {
        let defaults = freshDefaults()
        await previousRun(defaults)
        let api = FakeSpotifyAPI()
        await api.fail("play(spotify:playlist:p,nil)", with: .notFound)
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        await store.togglePlayPause()
        #expect(await api.calls.contains("play(spotify:track:t1,nil)"))
        #expect(await api.lastPlay?.positionMs == 42_000)
    }

    @Test func seekingTheRestoredTrackOnlyMovesTheStartPoint() async {
        let defaults = freshDefaults()
        await previousRun(defaults)
        let api = FakeSpotifyAPI()
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        await store.seek(toMs: 10_000)
        #expect(await api.calls.isEmpty)
        #expect(store.positionMs(at: Date()) == 10_000)
        await store.togglePlayPause()
        #expect(await api.lastPlay?.positionMs == 10_000)
    }

    @Test func livePlaybackReplacesTheRestoredTrack() async {
        let defaults = freshDefaults()
        await previousRun(defaults)
        let api = FakeSpotifyAPI()
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 0, item: Fixture.track("t2")))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac", defaults: defaults)
        await store.refresh()
        #expect(store.track?.id == "t2")
        await api.set(state: nil)
        await store.refresh()
        #expect(store.track?.id == "t2")            // stopped during this run: still shows the last track
        #expect(!store.isPlaying)
    }

    @Test func stoppingKeepsTheLastTrackReadyToPlay() async {
        let api = FakeSpotifyAPI()
        await api.set(devices: [mac])
        await api.set(state: PlaybackState(device: mac, isPlaying: true, progressMs: 30_000, item: Fixture.track,
                                           context: PlaybackContext(uri: "spotify:playlist:p", type: "playlist")))
        let store = PlayerStore(api: api, localDeviceName: "Studio Mac")
        await store.refresh()
        await api.set(state: nil)                   // playback ended everywhere (204)
        await store.refresh()
        #expect(store.track?.id == "t1")
        #expect(!store.isPlaying)
        #expect(store.state?.device == nil)
        #expect(store.scriptPlayerState == .paused)
        await store.togglePlayPause()               // plays it again in its context
        #expect(await api.lastPlay?.offsetURI == "spotify:track:t1")
    }
}
