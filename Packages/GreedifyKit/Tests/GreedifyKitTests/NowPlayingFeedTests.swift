import Foundation
import Testing
@testable import GreedifyKit

struct NowPlayingFeedTests {
    let t0 = Date(timeIntervalSince1970: 1_000)

    func info(playing: Bool = true, positionMs: Int = 10_000, item: Track = Fixture.track) -> NowPlayingInfo {
        NowPlayingInfo(state: PlaybackState(device: nil, isPlaying: playing, progressMs: 0, item: item), positionMs: positionMs)!
    }

    func feed(playing: Bool = true, positionMs: Int = 10_000, lyrics: Lyrics = .none, lyricsTrackID: String? = "t1",
              at: Date? = nil) -> NowPlayingFeed {
        NowPlayingFeed(info: info(playing: playing, positionMs: positionMs), lyrics: lyrics, lyricsTrackID: lyricsTrackID,
                       at: at ?? t0)
    }

    @Test func carriesTheTrackAndClock() {
        let f = feed()
        #expect(f.trackID == "t1")
        #expect(f.title == "Paper Satellites")
        #expect(f.artist == "The Quiet Harbor")
        #expect(f.durationMs == 245_000)
        #expect(f.positionMs == 10_000)
        #expect(f.at == 1_000_000)
        #expect(f.artworkURL == "https://i.scdn.co/300")
    }

    @Test func syncedLyricsKeepTheirTimes() {
        let lines = [LyricLine(timeMs: 1_000, text: "one"), LyricLine(timeMs: 2_500, text: "two")]
        let f = feed(lyrics: .synced(lines))
        #expect(f.lyrics.kind == "synced")
        #expect(f.lyrics.lines == [.init(t: 1_000, text: "one"), .init(t: 2_500, text: "two")])
    }

    @Test func lyricsOfAnotherTrackShowAsLoading() {
        let f = feed(lyrics: .plain("old song"), lyricsTrackID: "other")
        #expect(f.lyrics.kind == "loading")
        #expect(f.lyrics.text == nil)
    }

    @Test func positionAdvancesOnlyWhilePlaying() {
        let later = t0.addingTimeInterval(5)
        #expect(feed().position(at: later) == 15_000)
        #expect(feed(playing: false).position(at: later) == 10_000)
        #expect(feed().position(at: t0.addingTimeInterval(10_000)) == 245_000)   // capped at the end
    }

    @Test func theClockAloneDoesNotRewrite() {
        let old = feed()
        // 3 s later, 3 s further on: exactly what a reader extrapolates.
        #expect(!feed(positionMs: 13_000, at: t0.addingTimeInterval(3)).differs(from: old))
        #expect(!feed(positionMs: 13_800, at: t0.addingTimeInterval(3)).differs(from: old))
    }

    @Test func seeksPausesAndLyricsRewrite() {
        let old = feed()
        #expect(feed(positionMs: 60_000, at: t0.addingTimeInterval(1)).differs(from: old))   // seek
        #expect(feed(playing: false).differs(from: old))
        #expect(feed(lyrics: .plain("words")).differs(from: old))
        #expect(feed().differs(from: nil))
    }

    @Test func encodesSortedJSON() throws {
        let json = try #require(String(data: feed(lyrics: .plain("la")).jsonData(), encoding: .utf8))
        #expect(json.hasPrefix("{\"album\":\"Low Orbit\""))
        #expect(json.contains("\"lyrics\":{\"kind\":\"plain\",\"text\":\"la\"}"))
        #expect(json.contains("\"version\":1"))
    }

    @Test func writerWritesAndRemoves() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = dir.appendingPathComponent("now-playing.json")
        defer { try? FileManager.default.removeItem(at: dir) }
        let writer = NowPlayingFeedWriter(url: url)
        writer.publish(feed())
        writer.remove()   // runs after the queued write
        #expect(!FileManager.default.fileExists(atPath: url.path))
        writer.publish(feed(playing: false))
        writer.publish(nil)
        writer.publish(feed())
        writer.remove()
        writer.publish(feed())   // written again after a remove, though the content is the same
        let deadline = Date().addingTimeInterval(2)
        while !FileManager.default.fileExists(atPath: url.path), Date() < deadline { usleep(10_000) }
        let data = try Data(contentsOf: url)
        #expect(String(data: data, encoding: .utf8)?.contains("\"isPlaying\":true") == true)
    }
}
