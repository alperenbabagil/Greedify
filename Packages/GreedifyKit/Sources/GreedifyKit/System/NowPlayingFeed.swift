import Foundation

/// The current track, its position and its lyrics as a small JSON file other local programs can read
/// (e.g. a desk display), with no Automation prompt and no listening socket. Written by the app on every
/// player or lyrics change; a reader extrapolates the position from `positionMs` + `at` while `isPlaying`.
public struct NowPlayingFeed: Equatable, Encodable, Sendable {
    public struct Line: Equatable, Encodable, Sendable {
        public let t: Int        // ms from the start of the track
        public let text: String
    }

    public struct LyricsBlock: Equatable, Encodable, Sendable {
        public let kind: String  // "synced" | "plain" | "none" | "loading"
        public let lines: [Line]?
        public let text: String?
    }

    public static let version = 1
    /// A rewrite for position alone happens only when the extrapolated position is off by more than this.
    public static let driftToleranceMs = 1_000

    public let version: Int
    public let trackID: String
    public let title: String
    public let artist: String
    public let album: String
    public let durationMs: Int
    public let positionMs: Int
    public let at: Int64     // Unix ms when `positionMs` was true
    public let isPlaying: Bool
    public let isEpisode: Bool
    public let artworkURL: String?
    public let lyrics: LyricsBlock

    /// `lyricsTrackID` says which track `lyrics` belong to; lyrics of another track show as "loading".
    public init(info: NowPlayingInfo, lyrics: Lyrics, lyricsTrackID: String?, at date: Date) {
        version = Self.version
        trackID = info.trackID
        title = info.title
        artist = info.artist
        album = info.album
        durationMs = Int((info.durationSec * 1000).rounded())
        positionMs = Int((info.elapsedSec * 1000).rounded())
        at = Int64((date.timeIntervalSince1970 * 1000).rounded())
        isPlaying = info.isPlaying
        isEpisode = info.isEpisode
        artworkURL = info.artworkURL?.absoluteString
        if lyricsTrackID != info.trackID {
            self.lyrics = LyricsBlock(kind: info.isEpisode ? "none" : "loading", lines: nil, text: nil)
        } else {
            switch lyrics {
            case .synced(let lines):
                self.lyrics = LyricsBlock(kind: "synced", lines: lines.map { Line(t: $0.timeMs, text: $0.text) }, text: nil)
            case .plain(let text):
                self.lyrics = LyricsBlock(kind: "plain", lines: nil, text: text)
            case .none:
                self.lyrics = LyricsBlock(kind: "none", lines: nil, text: nil)
            }
        }
    }

    /// Where a reader thinks the track is at `date`.
    public func position(at date: Date) -> Int {
        guard isPlaying else { return positionMs }
        let elapsed = Int((date.timeIntervalSince1970 * 1000).rounded()) - Int(at)
        return min(durationMs, positionMs + max(0, elapsed))
    }

    /// True when `self` tells a reader something `old` doesn't: anything other than the clock changed,
    /// or `old`'s extrapolated position has drifted past the tolerance.
    public func differs(from old: NowPlayingFeed?) -> Bool {
        guard let old else { return true }
        if old.trackID != trackID || old.isPlaying != isPlaying || old.lyrics != lyrics || old.title != title
            || old.artist != artist || old.album != album || old.durationMs != durationMs
            || old.artworkURL != artworkURL || old.isEpisode != isEpisode { return true }
        let now = Date(timeIntervalSince1970: Double(at) / 1000)
        return abs(old.position(at: now) - positionMs) > Self.driftToleranceMs
    }

    public func jsonData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    /// `~/Library/Application Support/Greedify/now-playing.json`
    public static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Greedify", isDirectory: true)
            .appendingPathComponent("now-playing.json")
    }
}

/// Keeps the feed file current. Writes atomically, only when the content says something new, and removes
/// the file when nothing is loaded or the app quits, so a stale track never shows as playing.
public final class NowPlayingFeedWriter: @unchecked Sendable {
    private let url: URL
    private let queue = DispatchQueue(label: "greedify.nowplaying-feed")
    private var last: NowPlayingFeed?
    private var removed = false

    public init(url: URL = NowPlayingFeed.defaultURL) { self.url = url }

    /// Call on the main actor; the disk write happens on a private queue.
    public func publish(_ feed: NowPlayingFeed?) {
        queue.async { [self] in
            guard let feed else {
                last = nil
                if !removed { try? FileManager.default.removeItem(at: url); removed = true }
                return
            }
            guard feed.differs(from: last), let data = try? feed.jsonData() else { return }
            do {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                last = feed
                removed = false
            } catch {
                last = nil
            }
        }
    }

    /// Synchronous, for app termination.
    public func remove() {
        queue.sync {
            last = nil
            try? FileManager.default.removeItem(at: url)
            removed = true
        }
    }
}
