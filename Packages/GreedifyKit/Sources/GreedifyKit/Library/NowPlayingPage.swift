import Foundation

/// The page that shows what's playing (opening the window from the menu bar): the list it plays from, else the
/// song's album or the episode's show.
public enum NowPlayingPage: Equatable, Sendable {
    case liked
    case playlist(String)
    case album(String)
    case artist(String)
    case show(String)

    public static func `for`(context: String?, track: Track?) -> NowPlayingPage? {
        if let context {
            let parts = context.split(separator: ":").map(String.init)
            if parts.last == "collection", parts.count == 4, parts[1] == "user" { return .liked }
            if parts.count == 3 {
                switch parts[1] {
                case "playlist": return .playlist(parts[2])
                case "album": return .album(parts[2])
                case "artist": return .artist(parts[2])
                case "show": return .show(parts[2])
                default: break
                }
            }
        }
        if let track {
            if track.isEpisode, let show = track.show?.id { return .show(show) }
            if let album = track.album?.id { return .album(album) }
        }
        return nil
    }
}
