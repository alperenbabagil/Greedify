<p align="center">
  <img src="docs/icon/greedify-icon.svg" width="128" alt="Greedify icon">
</p>

<h1 align="center">Greedify</h1>

<p align="center">
  A small, native Spotify client for macOS that lives in your menu bar.<br>
  SwiftUI on top of Spotify's own backend, with audio from a bundled <a href="https://github.com/librespot-org/librespot">librespot</a>. One login, no developer app.
</p>

<p align="center">
  <img alt="macOS 15+" src="https://img.shields.io/badge/macOS-15%2B-black?logo=apple">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white">
  <img alt="SwiftUI" src="https://img.shields.io/badge/UI-SwiftUI-0A84FF">
</p>

<p align="center">
  <img src="docs/screenshots/main-window.png" alt="Greedify's main window: search results with synced lyrics beside them">
</p>

---

## Why

The official Spotify desktop app is built on the Chromium Embedded Framework and easily sits at hundreds of megabytes. Greedify does the everyday things (play, browse your library, search, lyrics) with a native UI and a footprint measured in tens of megabytes:

| State | Greedify |
|---|---|
| Menu bar only (fresh launch) | ~23 MB |
| Main window open | ~56–74 MB |
| After closing the window | ~50 MB |

librespot, which plays the audio, adds about 7 MB.

## Features

**Menu bar**
- Now playing with cover, seek bar and transport controls
- Search right in the popover: songs, artists, albums and playlists, one click to play
- Pin playlists, mixes and songs to the popover for one-click playback
- Optional synced lyrics line right in the menu bar

<p align="center">
  <img src="docs/screenshots/popover.png" width="300" alt="The menu-bar popover, with the current lyric line in the menu bar">
</p>

**Main window**
- Liked Songs, albums, artists, playlists, Daily Mixes, podcasts and episodes
- Search across everything, artist pages with popular songs and releases
- Synced lyrics from [LRCLIB](https://lrclib.net), in a resizable side panel
- Adapts as you resize it: the lyrics fold away first, then the sidebar, and the player bar rearranges itself, all animated
- A refresh button picks up playlist edits made in other Spotify apps
- Context menus: add to queue, start song radio, add to playlist, go to album or artist

**Playback**
- The Mac itself is a Spotify Connect speaker (librespot runs as a child process and stops with the app)
- Switch playback between your devices
- Shuffle is on by default and remembered per list: switch it off for an album and it stays off for that album
- Media keys, macOS Now Playing and Control Center integration
- AppleScript support using Spotify's own dictionary, so existing scripts and tools keep working
- Podcasts resume where you left off and play the next episode

**Themes**
- System look, a few plain themes, and curated skins: Winamp Classic and Winamp5 Classified

<p align="center">
  <img src="docs/screenshots/winamp.png" width="600" alt="The whole window in the Winamp Classic skin">
  <img src="docs/screenshots/compact.png" width="230" alt="A narrow window in the Winamp5 Classified skin">
</p>

## Download

Grab `Greedify-<version>.zip` from the [latest release](../../releases/latest). It runs on Apple silicon Macs with macOS 15 or later.

1. Unzip it and drag **Greedify** to your **Applications** folder. Run it from there, because the Spotify login comes back through a `greedify://` link that is tied to the app's location.
2. Greedify isn't notarized by Apple (that needs a paid developer account), so macOS blocks it the first time. Either open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**, or clear the download flag in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Greedify.app
```

Then follow [Setting up](#setting-up): it's one Spotify login.

## Requirements

- macOS 15 or later
- A **Spotify Premium** account (librespot plays only for Premium accounts)
- To build: Xcode 27 (what it's developed with), [Homebrew](https://brew.sh), `librespot`, `xcodegen` and Rust (through `rustup`)

## Building

```bash
brew install librespot xcodegen rustup && rustup default stable
```

Rust builds `greedify-token`, a small helper the app build bundles automatically (see [How it talks to Spotify](#how-it-talks-to-spotify)).

It builds signed ad-hoc out of the box. If you'll rebuild often, sign with your own Apple Development certificate instead: a stable identity keeps the Keychain and Accessibility permissions from resetting on every build. Copy `Local.xcconfig.example` to `Local.xcconfig` (git-ignored) and put your team ID in it; this lists your certificates and their team IDs:

```bash
security find-identity -v -p codesigning
```

```bash
scripts/install.sh
```

That builds a Release copy and installs it to `/Applications`. Always run the installed copy: the login item and the `greedify://` login callback are tied to its location.

## Setting up

The setup window opens on first launch:

1. **Log in to Spotify.** Your browser opens Spotify's login once. That login is librespot's, which makes the Mac a Spotify Connect speaker, and Greedify uses the same session for everything else.
2. Optionally allow Accessibility so the media keys control Spotify.
3. Choose whether Greedify starts when you log in.

**Log Out** in Settings forgets that login.

## How it talks to Spotify

Greedify used to need your own Spotify developer app for the Web API. Since 2026 a developer app in development mode serves at most five users and has tight per-endpoint quotas, and the Web API answers every request made with librespot's token with "rate limit exceeded" (that token's quota is shared by every librespot user). So Greedify now talks to Spotify's own backend, the services Spotify's apps use, with librespot's session:

- **`greedify-token`** (Rust, built on librespot's libraries) opens a session from librespot's saved login and prints a token, which lasts an hour.
- **Playback** goes through Spotify Connect: Greedify joins as a hidden device that can't play, reads the player and your devices, and sends play, pause, seek, volume and the rest to the speaker.
- **Your library, playlists, likes and song details** come from Spotify's internal playlist, collection and metadata services.
- **Search and podcast episodes** come from Pathfinder, the GraphQL service Spotify's apps use. It answers only Spotify's own User-Agent, so Greedify sends that one.

No development-mode limits apply: search isn't capped at 10 results, artists' popular songs and Daily Mixes can be read, and there are no daily quotas.

Know what you're opting into: none of these services are public or documented, so Spotify can change them without notice, and Spotify's terms don't allow unofficial clients. librespot already relied on that for audio; Greedify now relies on it for everything, and presents itself as Spotify's app to Pathfinder. It's your account, so use it at your own risk.

A build without Rust (no `greedify-token` in the bundle) falls back to the old way: your own developer app, set up in the same window.

## Development

```bash
# Unit tests (all logic lives in the Swift package)
cd Packages/GreedifyKit && swift test
```

```bash
# Debug build (the Xcode project is generated from project.yml; never edit it by hand)
xcodegen generate && xcodebuild -project Greedify.xcodeproj -scheme Greedify -configuration Debug -derivedDataPath build build
```

```bash
# Memory: Greedify + librespot physical footprint
scripts/measure-memory.sh
```

```bash
# A release zip for GitHub Releases (ad-hoc signed, arm64): build/release/Greedify-<version>.zip
scripts/package.sh
```

The code is split in two:

- **`Packages/GreedifyKit`**: everything testable, covered by Swift Testing. The Spotify clients (the internal-API one, `InternalSpotifyAPI`, and the older Web API one), the observable stores, caches, lyrics, layout rules, the librespot process and the theme engine.
- **`Tools/greedify-token`**: the Rust helper that turns librespot's saved login into a session token.
- **`App/`**: SwiftUI views and wiring only.

[`CLAUDE.md`](CLAUDE.md) is the detailed engineering notebook: architecture, the Spotify API's quirks, and the lessons that keep the memory and CPU numbers where they are. To add a skin, see [`docs/adding-a-skin.md`](docs/adding-a-skin.md).

## Credits

- [librespot](https://github.com/librespot-org/librespot) for the Spotify Connect speaker and, through its libraries, the session token
- [LRCLIB](https://lrclib.net) for lyrics
- Skins: Winamp base skin 2.91 by Nullsoft; Winamp5 Classified by Sven Kistner, Zarko Jovic, GuidoD and Wildrose-Wally

## Disclaimer

Greedify is a personal, unofficial project. It is not affiliated with, endorsed by or connected to Spotify AB. Spotify is a trademark of Spotify AB.
