import Foundation

/// A list or song added to the menu-bar popover (right-click → Add to Menu Bar); a click there plays it.
/// Name and cover are copied when added, so the popover shows them without loading the library.
public struct QuickPlayItem: Codable, Hashable, Sendable, Identifiable {
    public let uri: String
    public var name: String
    /// The artists, for a song.
    public var subtitle: String?
    public var images: [SpotifyImage]
    /// A song's album, which it plays in. Items added before it was kept have none until their first play.
    public var albumURI: String?
    public var id: String { uri }

    public init(uri: String, name: String, subtitle: String? = nil, images: [SpotifyImage] = [], albumURI: String? = nil) {
        self.uri = uri; self.name = name; self.subtitle = subtitle; self.images = images; self.albumURI = albumURI
    }

    public var isSong: Bool { uri.hasPrefix("spotify:track:") }

    /// A song plays inside its album, from that song: librespot 0.8 can't take a bare `uris` play (its
    /// `spotify:web-api` context doesn't resolve, and Spotify answers 403 "Restriction violated"). Anything else is a
    /// context. `nil` for a song whose album isn't known yet (`PlayerStore.play(_:)` looks it up).
    public var playRequest: PlayRequest? {
        guard isSong else { return .context(uri) }
        return albumURI.map { .context($0, startingAt: uri) }
    }
}
