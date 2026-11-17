import Testing
@testable import GreedifyKit

@Suite struct NowPlayingPageTests {
    let song = Track(id: "t1", name: "Song", uri: "spotify:track:t1", durationMs: 1, artists: [],
                     album: AlbumRef(id: "al1", name: "Album", uri: "spotify:album:al1", images: []))

    @Test func theListItPlaysFrom() {
        #expect(NowPlayingPage.for(context: "spotify:user:me:collection", track: song) == .liked)
        #expect(NowPlayingPage.for(context: "spotify:playlist:p1", track: song) == .playlist("p1"))
        #expect(NowPlayingPage.for(context: "spotify:album:al2", track: song) == .album("al2"))
        #expect(NowPlayingPage.for(context: "spotify:artist:ar1", track: song) == .artist("ar1"))
        #expect(NowPlayingPage.for(context: "spotify:show:s1", track: song) == .show("s1"))
    }

    @Test func withoutAListTheSongsAlbumOrTheEpisodesShow() {
        #expect(NowPlayingPage.for(context: nil, track: song) == .album("al1"))
        #expect(NowPlayingPage.for(context: "spotify:station:track:t1", track: song) == .album("al1"))
        var episode = Track(id: "e1", name: "Ep", uri: "spotify:episode:e1", durationMs: 1, artists: [], album: nil)
            .inShow(ShowRef(id: "s9", name: "Show", uri: "spotify:show:s9", images: []))
        episode.kind = .episode
        #expect(NowPlayingPage.for(context: nil, track: episode) == .show("s9"))
    }

    @Test func nothingPlayingIsNoPage() {
        #expect(NowPlayingPage.for(context: nil, track: nil) == nil)
        #expect(NowPlayingPage.for(context: "spotify:playlist:p1", track: nil) == .playlist("p1"))
    }
}
