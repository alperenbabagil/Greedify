import Foundation
import Observation
import os

private let log = Logger(subsystem: "com.alperen.greedify", category: "player")

/// How often `/me/player` is polled. Spotify's development-mode quota is small, so poll only as much as needed.
public enum PollInterval {
    public static let visible: TimeInterval = 3
    public static let hidden: TimeInterval = 15
    /// Nothing playing: only a resume elsewhere (e.g. on the phone) would change anything.
    public static let idleVisible: TimeInterval = 10
    public static let idleHidden: TimeInterval = 60
    /// The Mac speaker is active and reports through librespot events; polling is only a safety net.
    public static let local: TimeInterval = 300
    public static let backoff: TimeInterval = 60

    public static func next(uiVisible: Bool, backingOff: Bool, localActive: Bool, isPlaying: Bool) -> TimeInterval {
        if backingOff { return backoff }
        if localActive { return local }
        if !isPlaying { return uiVisible ? idleVisible : idleHidden }
        return uiVisible ? visible : hidden
    }
}

/// The last track played, saved so a fresh launch can show it (paused where it stopped) before anything plays.
public struct LastPlayed: Codable, Equatable, Sendable {
    public let track: Track
    public let context: PlaybackContext?
    public let positionMs: Int
}

/// `player state` as Spotify's and Music's AppleScript dictionaries spell it.
public enum ScriptPlayerState: Sendable { case stopped, playing, paused }

@MainActor @Observable
public final class PlayerStore {
    public private(set) var state: PlaybackState? {
        didSet {
            // The Mac speaker's own state carries the old song's playing flag into the new one while it loads, so
            // there librespot's "playing" event ends the wait instead (`apply`).
            if isStartingPlayback, startingCommandSent, !isLocalActive, let state, Self.startedPlaying(state, from: startingFromURI) {
                endStartingPlayback()
            }
        }
    }
    /// From a play click until the new song is actually playing (the window and popover block clicks meanwhile):
    /// Spotify reports the new song while librespot is still loading it, 2–3 s before the sound. At once if the
    /// command failed; at most `startingPlaybackLimit`.
    public private(set) var isStartingPlayback = false
    /// The longest a play click can block, however slow Spotify is.
    var startingPlaybackLimit: Duration = .seconds(8)
    private var startingFromURI: String?
    private var startingCommandSent = false

    /// Playing, and either another song than before the click or the same one restarted (back near its start).
    static func startedPlaying(_ state: PlaybackState, from uri: String?) -> Bool {
        guard state.isPlaying, let item = state.item else { return false }
        return item.uri != uri || (state.progressMs ?? .max) < 3_000
    }
    private var startingPlaybackEnd: Task<Void, Never>?

    private func beginStartingPlayback() {
        startingFromURI = state?.item?.uri
        startingCommandSent = false
        isStartingPlayback = true
        endStartingPlayback(after: startingPlaybackLimit)
    }

    private func endStartingPlayback(after delay: Duration? = nil) {
        startingPlaybackEnd?.cancel()
        guard let delay else { isStartingPlayback = false; startingPlaybackEnd = nil; return }
        startingPlaybackEnd = Task { [weak self] in
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { self?.isStartingPlayback = false }
        }
    }
    public private(set) var devices: [Device] = []
    public private(set) var clock = PlaybackClock()
    public private(set) var lastError: SpotifyError?
    public private(set) var isRateLimited = false
    /// Open UI surfaces (popover, main window). Polling is fast while any is open.
    public private(set) var visibleSurfaces: Set<String> = []
    public var uiVisible: Bool { !visibleSurfaces.isEmpty || scriptLeaseEnds.map { now() < $0 } ?? false }
    /// Until when an AppleScript client (e.g. a terminal's now-playing widget) counts as an open surface.
    private var scriptLeaseEnds: Date?
    /// How long one AppleScript read keeps polling fast.
    public static let scriptLease: TimeInterval = 10
    private var devicesFetched = false
    /// Name of the librespot device, used when no device is active.
    public var localDeviceName: String
    /// The Mac speaker is playing (or paused on) the current track: librespot events are the source of truth
    /// and the Web API is only asked for what they lack (artist and album ids, the context).
    public private(set) var isLocalActive = false
    /// Wait before fetching a new track's full metadata; the Web API lags the speaker by a few seconds.
    var metadataDelay: Duration = .seconds(3)
    private(set) var metadataTask: Task<Void, Never>?

    let api: SpotifyAPI
    let now: @Sendable () -> Date
    private var pollTask: Task<Void, Never>?
    private var sleeper: Task<Void, Never>?
    /// Last context played, remembered so media keys can resume it with no active device.
    public private(set) var lastContextURI: String? {
        // Another list (from a poll, or another device): no longer the album around a clicked song.
        // Another list (from a poll, or another device): no longer the album around a clicked song, unless it's the
        // one a clicked song was played in before a relaunch.
        didSet {
            guard lastContextURI != oldValue else { return }
            let saved = defaults?.string(forKey: Self.chosenSongKey)?.split(separator: "|").map(String.init)
            chosenSongURI = saved?.count == 2 && saved?[0] == lastContextURI ? saved?[1] : nil
        }
    }
    /// Where the last played track is saved; `nil` keeps nothing across launches.
    let defaults: UserDefaults?
    static let lastPlayedKey = "lastPlayed"
    /// The state shows last run's track, not anything Spotify reports: play starts it, seek only moves its start.
    public private(set) var isRestored = false
    private var lastSavedKey: String?

    public init(api: SpotifyAPI, localDeviceName: String, defaults: UserDefaults? = nil,
                now: @escaping @Sendable () -> Date = Date.init) {
        self.api = api; self.localDeviceName = localDeviceName; self.defaults = defaults; self.now = now
        shuffleByList = defaults?.dictionary(forKey: Self.shuffleByListKey) as? [String: Bool] ?? [:]
        restoreLastPlayed()
    }

    public var track: Track? { state?.item }
    public var isPlaying: Bool { state?.isPlaying ?? false }
    public var activeDevice: Device? { state?.device ?? devices.first(where: \.isActive) }
    public func positionMs(at date: Date) -> Int { clock.positionMs(at: date) }

    // MARK: Polling

    public func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let interval = PollInterval.next(uiVisible: self.uiVisible, backingOff: self.isRateLimited,
                                                 localActive: self.isLocalActive, isPlaying: self.isPlaying)
                let nap = Task<Void, Never> { try? await Task.sleep(for: .seconds(interval)) }
                self.sleeper = nap
                await nap.value
            }
        }
    }

    public func stopPolling() { pollTask?.cancel(); pollTask = nil; sleeper?.cancel() }

    /// Ends the current poll wait early so the next poll uses the new interval.
    func nudge() { sleeper?.cancel() }

    /// A surface opened: poll now (the woken loop does it) unless the Mac speaker keeps the state current.
    private func pollSoon() {
        guard !isLocalActive else { return }
        if pollTask != nil { nudge() } else { Task { await refresh() } }
    }

    public func surfaceAppeared(_ id: String) {
        let wasVisible = uiVisible
        visibleSurfaces.insert(id)
        if !wasVisible { pollSoon() }
    }

    public func surfaceDisappeared(_ id: String) { visibleSurfaces.remove(id) }

    /// An AppleScript client read the player. Keeps polling fast while it keeps asking, so it sees fresh state.
    public func scriptDidRead() {
        let wasVisible = uiVisible
        scriptLeaseEnds = now().addingTimeInterval(Self.scriptLease)
        if !wasVisible { pollSoon() }
    }

    /// `player state` for AppleScript, in Spotify's vocabulary.
    public var scriptPlayerState: ScriptPlayerState {
        guard let state, state.item != nil else { return .stopped }
        return state.isPlaying ? .playing : .paused
    }

    public func refresh() async {
        do {
            let fresh = try await api.playbackState()
            apply(fresh)
            await queueNextEpisode()
            isRateLimited = false
            if case .rateLimited? = lastError { lastError = nil }
        } catch let error as SpotifyError {
            record(error)
        } catch is CancellationError {
            // cancelled with its task: nothing went wrong
        } catch {
            record(.transport("\(error)"))
        }
    }

    func apply(_ fresh: PlaybackState?) {
        defer { rememberLastPlayed() }
        if isRestored {
            guard fresh?.item != nil else { return } // nothing playing yet: keep showing last run's track
            isRestored = false
        }
        if isLocalActive, let local = state, local.item != nil {
            // The API lags the speaker: a 204 or an older track here is stale, not news.
            guard let fresh, let device = fresh.device else { return }
            if device.name == localDeviceName {
                guard fresh.item?.id == local.item?.id else { return }
                // Same track: take its metadata; the speaker's play state, position, shuffle and repeat win.
                state = PlaybackState(device: device, isPlaying: local.isPlaying, progressMs: fresh.progressMs,
                                      item: fresh.item, shuffleState: local.shuffleState ?? fresh.shuffleState,
                                      repeatState: local.repeatState ?? fresh.repeatState, context: fresh.context)
                if let context = fresh.context?.uri { lastContextURI = context }
                return
            }
            isLocalActive = false // another device took over
        }
        if fresh?.item == nil, fresh?.isPlaying != true, track != nil { keepLastPlayed(); return }
        if fresh?.item?.id != track?.id { noteEpisodeProgress() }
        state = fresh
        if let context = fresh?.context?.uri { lastContextURI = context }
        clock.sync(progressMs: fresh?.progressMs ?? 0, durationMs: fresh?.item?.durationMs ?? 0,
                   isPlaying: fresh?.isPlaying ?? false, at: now())
    }

    /// Counts recorded errors, so a command can tell whether it failed.
    private var commandFailures = 0

    func record(_ error: SpotifyError) {
        commandFailures += 1
        lastError = error
        if case .rateLimited = error { isRateLimited = true }
    }

    public func clearError() { lastError = nil }
    /// nil until the device list has been fetched; then whether the librespot device is in it.
    public var isLocalDeviceOnline: Bool? {
        devicesFetched ? devices.contains { $0.name == localDeviceName } : nil
    }

    public func refreshDevices() async {
        do { devices = try await api.devices(); devicesFetched = true } catch let e as SpotifyError { record(e) } catch {}
    }

    // MARK: Local speaker events

    /// Applies an event from the local librespot (see `LibrespotEvent`).
    public func apply(_ event: LibrespotEvent) async {
        defer { rememberLastPlayed() }
        switch event {
        case .trackChanged(let track):
            if track.id != self.track?.id { noteEpisodeProgress() }
            if reattach == .inPlace || reattach == .nextSong {
                // The held speaker moved on to the song it had preloaded: hold it for that one.
                reattach = .inPlace
                reattachSong = (track, reattachSong?.contextURI)
                reattachNext = nil
            }
            isRestored = false
            isLocalActive = true
            let old = state
            state = PlaybackState(device: localDevice(), isPlaying: old?.isPlaying ?? false, progressMs: 0, item: track,
                                  shuffleState: old?.shuffleState, repeatState: old?.repeatState, context: old?.context)
            clock.sync(progressMs: 0, durationMs: track.durationMs, isPlaying: isPlaying, at: now())
            fetchMetadata()
            await reshuffleIfPending(trackID: track.id, loaded: true)
            await queueNextEpisode()
        case .playing(let id, let position):
            await applyLocal(playing: true, trackID: id, positionMs: position)
            // Another song can only be the one asked for, even if this arrives before the command returns; the same
            // song restarted counts only after the command went out.
            if isStartingPlayback, !(startingFromURI?.hasSuffix(":\(id)") ?? false) || (startingCommandSent && position < 3_000) {
                endStartingPlayback()
            }
            await reshuffleIfPending(trackID: id, loaded: false)
            await restoreModesAfterReattach()
        case .paused(let id, let position):
            if let device = reattachedDevice, reattachModes != nil, id == track?.id {
                // Handed over paused: play on.
                try? await api.play(.resume, deviceID: device)
                return
            }
            await applyLocal(playing: false, trackID: id, positionMs: position)
            noteEpisodeProgress()
        case .seeked(let id, let position):
            guard state?.item?.id == id else { return }
            clock.seek(toMs: position, at: now())
        case .stopped, .sessionDisconnected:
            // A held speaker reports its closed session when its player wakes it, on its way to logging in again:
            // its song plays on.
            if event == .sessionDisconnected, reattach == .inPlace { return }
            guard isLocalActive else { return }
            isLocalActive = false
            nudge()
            await refresh() // where did playback go?
        case .sessionLost:
            if reattach != nil { resumeTask?.cancel() } // waiting to try again: the next login starts over
            guard isLocalActive, isPlaying, let track else {
                // Not held: the speaker may be restarted mid-song. Record why, so a music-kept-playing report is diagnosable.
                ErrorLog.shared.note("speaker session lost but not held (localActive=\(isLocalActive) playing=\(isPlaying) track=\(self.track != nil))")
                return
            }
            ErrorLog.shared.note("speaker session lost while playing \u{201C}\(track.name)\u{201D}; holding the restart until it logs in again")
            reattach = .inPlace
            reattachSong = (track, state?.context?.uri)
            reattachModes = (state?.shuffleState ?? false, state?.repeatState ?? .off)
            // Spotify's next song, while Spotify still has the queue: if this one ends first, that one starts at once.
            let queue = try? await api.queue()
            reattachNext = queue?.currentlyPlaying?.id == track.id ? queue?.queue.first.flatMap { $0.kind == .episode ? nil : $0 } : nil
        case .speakerLost(let resume):
            speakerLost(resume: resume)
        case .speakerReady:
            guard let pending = reattach else { return }
            reattach = nil
            resumeTask?.cancel()
            // In a task: the speaker's events must keep flowing while it registers.
            resumeTask = Task { [weak self] in await self?.reattachSpeaker(pending) }
        case .volume(let percent):
            showVolume(percent)
        case .shuffle(let on):
            guard reattach == nil else { return } // a held speaker's new session reports its defaults
            // A speaker that just became active reports its defaults too, before it loads the list it was given.
            if let startedShuffle, startedShuffle.on != on, now() < startedShuffle.until { return }
            state = state?.replacing(shuffle: on)
        case .repeatMode(let mode):
            guard reattach == nil else { return }
            if let startedRepeat, startedRepeat.mode != mode, now() < startedRepeat.until { return } // as for shuffle
            state = state?.replacing(repeatMode: mode)
        case .other("end_of_track"):
            guard reattach == .inPlace else { return }
            reattach = .nextSong // unless a preloaded song follows at once, the held speaker may be restarted
            reattachSongEnded = now()
        case .other:
            break
        }
    }

    // MARK: Speaker session lost

    /// How playback goes back to the Mac speaker once it has logged in to Spotify again.
    enum Reattach: Equatable {
        /// Its session closed mid-song, but it plays on: give it back the same song, where it is.
        case inPlace
        /// It was replaced mid-song: continue where it stopped.
        case at(positionMs: Int)
        /// Its song ended before it was back: continue with the next one.
        case nextSong
    }
    private var reattach: Reattach?
    private(set) var resumeTask: Task<Void, Never>?
    /// What the held speaker played (the song and its context), and its shuffle and repeat, which its new session
    /// forgets. Taken when the session closed: the Web API's view may be gone by the time it's back.
    private var reattachSong: (track: Track, contextURI: String?)?
    private var reattachModes: (shuffle: Bool, repeatMode: RepeatMode)?
    private var reattachedDevice: String?
    private var reattachNext: Track?
    /// Between device-list checks while a held speaker registers again: the music may be waiting.
    var reattachPollInterval: Duration = .milliseconds(250)
    /// How often, and how far apart, a reattach that doesn't reach the speaker is sent.
    static let reattachAttempts = 10
    var reattachRetryDelay: Duration = .milliseconds(500)
    /// A volume set while the speaker was held.
    private var reattachVolume: Int?
    /// The play request reaches librespot a moment after it's sent: start that much further on.
    static let reattachLeadMs = 250
    /// A song that ended is started this close to its end, so librespot moves on to the next one by itself.
    static let endLeadMs = 500

    /// The Mac speaker's session closed but it still plays the song it has: restarting it would cut the music.
    /// librespot 0.8 logs in again only when its player wakes it (preloading the next song 30 s before the end).
    public var holdsSpeaker: Bool {
        switch reattach {
        case .inPlace?: isPlaying
        case .nextSong?: reattachSongEnded.map { now().timeIntervalSince($0) < Self.preloadedSongWait } ?? false
        default: false
        }
    }
    private var reattachSongEnded: Date?
    /// After its song ends, how long a held speaker gets to start the song it preloaded.
    static let preloadedSongWait: TimeInterval = 2

    /// The speaker process is gone, and its music with it: stop the clock where it stopped. Spotify may still
    /// report the Mac playing, so the Mac stays the source of truth until another device shows up.
    private func speakerLost(resume: Bool) {
        guard let s = state, s.item != nil, isLocalActive || s.device?.name == localDeviceName else { return }
        let position = clock.positionMs(at: now())
        if reattach != nil { resumeTask?.cancel() } // waiting to try again: the next speaker starts over
        if reattach != .nextSong { // a song that had ended still goes on to the next one
            reattach = resume && (s.isPlaying || reattach == .inPlace) ? .at(positionMs: position) : nil
        }
        isLocalActive = true
        state = s.replacing(isPlaying: false)
        clock.sync(progressMs: position, durationMs: s.item?.durationMs ?? 0, isPlaying: false, at: now())
        // Not resuming by itself: Spotify may have dropped the song with the speaker, so play starts it from here.
        if reattach == nil { isRestored = true }
    }

    /// Moves playback to the Mac once Spotify lists the speaker again.
    ///
    /// A held speaker is told exactly what to play: Spotify sometimes keeps the cut-off speaker's playback
    /// (paused) and sometimes deletes it, so neither a transfer nor a plain resume is reliable. For the song
    /// librespot already plays, a play request is only a seek. A replaced speaker resumes through a transfer:
    /// librespot 0.8 starts one playing whenever Spotify thinks it plays, `play: false` or not.
    ///
    /// "Logged in" comes before "reachable": librespot opens its Connect socket only after its session, and until it
    /// registers, Spotify still lists the speaker and sends commands to its closed socket (`isUnreachable`). So a
    /// reattach that didn't arrive is sent again, and until then the speaker counts as held.
    private func reattachSpeaker(_ first: Reattach) async {
        defer { if !Task.isCancelled { resumeTask = nil } } // cancelled: a newer one may be running
        var id: String?
        for _ in 0..<Self.deviceWaitAttempts * 4 {
            try? await Task.sleep(for: reattachPollInterval)
            guard !Task.isCancelled else { return }
            guard let list = try? await api.devices() else { continue }
            devices = list
            devicesFetched = true
            if let found = list.first(where: { $0.name == localDeviceName })?.id { id = found; break }
        }
        guard let id, !Task.isCancelled else {
            ErrorLog.shared.record("\(localDeviceName) didn't register after its session closed; not resuming", category: "player")
            return
        }
        var how = first
        for attempt in 1...Self.reattachAttempts {
            ErrorLog.shared.note("reattaching the speaker (\(String(describing: how)), attempt \(attempt))")
            do {
                return try await giveBack(how, to: id)
            } catch {
                guard !Task.isCancelled else { return }
                guard attempt < Self.reattachAttempts, Self.isUnreachable(error) else {
                    if let e = error as? SpotifyError { record(e) }
                    else { ErrorLog.shared.record("reattaching the speaker: \(error)", category: "player") }
                    return
                }
            }
            reattachedDevice = nil
            reattach = how
            try? await Task.sleep(for: reattachRetryDelay)
            // The song may have changed or ended meanwhile; a command of the user's clears it.
            guard !Task.isCancelled, let next = reattach else { return }
            reattach = nil
            how = next
        }
    }

    private func giveBack(_ how: Reattach, to id: String) async throws {
        switch how {
        case .at(let position):
            try await api.transferPlayback(to: id, play: true)
            try await afterTransfer { try await api.seek(toMs: position) }
        case .nextSong where reattachNext != nil && reattachSong?.contextURI != nil:
            reattachedDevice = id
            do {
                try await api.play(.context(reattachSong!.contextURI!, startingAt: reattachNext!.uri), deviceID: id)
            } catch where !Self.isUnreachable(error) {
                // e.g. a song the user queued isn't in the context: let the old song run out instead
                try await playReattachSong(how, on: id)
            }
        case .inPlace, .nextSong:
            try await playReattachSong(how, on: id)
        }
    }

    /// Gives the held speaker its song back: where it is now, or (`nextSong`) at its very end, so librespot moves
    /// on to the next one by itself.
    private func playReattachSong(_ how: Reattach, on id: String) async throws {
        guard let song = reattachSong else { return }
        let position = how == .inPlace
            ? clock.positionMs(at: now()) + Self.reattachLeadMs // still running: the music never stopped
            : max(0, song.track.durationMs - Self.endLeadMs)
        let request = song.contextURI.map {
            PlayRequest(contextURI: $0, uris: nil, offsetURI: song.track.uri, positionMs: position)
        } ?? PlayRequest(contextURI: nil, uris: [song.track.uri], offsetURI: nil, positionMs: position)
        reattachedDevice = id
        try await api.play(request, deviceID: id)
    }

    /// Once the reattached speaker plays: shuffle and repeat as they were. librespot 0.8 loads a Web API play in
    /// list order, so shuffle is re-sent only now.
    private func restoreModesAfterReattach() async {
        guard reattachedDevice != nil, let modes = reattachModes else { return }
        reattachModes = nil
        reattachedDevice = nil
        reattachSong = nil
        reattachNext = nil
        if modes.shuffle {
            try? await api.setShuffle(true)
            state = state?.replacing(shuffle: true)
        }
        if modes.repeatMode != .off {
            try? await api.setRepeat(modes.repeatMode)
            state = state?.replacing(repeatMode: modes.repeatMode)
        }
        if let volume = reattachVolume {
            reattachVolume = nil
            try? await api.setVolume(volume)
            showVolume(volume)
        }
    }

    private func showVolume(_ percent: Int) {
        guard let s = state, let d = s.device, d.name == localDeviceName else { return }
        state = s.replacing(device: Device(id: d.id, name: d.name, type: d.type, isActive: d.isActive, volumePercent: percent))
    }

    private func cancelResume() {
        reattachVolume = nil
        reattachNext = nil
        reattach = nil
        reattachSong = nil
        reattachModes = nil
        reattachedDevice = nil
        resumeTask?.cancel()
        resumeTask = nil
        pauseConfirmTask?.cancel()   // a new command (e.g. play within the window) supersedes the pause check
        pauseConfirmTask = nil
    }

    private func applyLocal(playing: Bool, trackID: String, positionMs: Int) async {
        if !playing { pauseConfirmTask?.cancel(); pauseConfirmTask = nil }   // the speaker confirmed the pause itself
        isLocalActive = true
        isRestored = false
        if state?.item?.id != trackID {
            await refresh() // Greedify started mid-track: learn the track once
            if state?.item?.id != trackID { fetchMetadata() }
        }
        guard let s = state, s.item?.id == trackID else { return }
        state = s.replacing(isPlaying: playing)
        clock.sync(progressMs: positionMs, durationMs: s.item?.durationMs ?? 0, isPlaying: playing, at: now())
    }

    /// One delayed poll for what librespot doesn't report (ids, context).
    private func fetchMetadata() {
        metadataTask?.cancel()
        let delay = metadataDelay
        metadataTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.isLocalActive else { return }
            await self.refresh()
        }
    }

    /// The Mac speaker as a device: from the last poll or device list when known.
    private func localDevice() -> Device {
        if let d = state?.device, d.name == localDeviceName { return d }
        let known = devices.first { $0.name == localDeviceName }
        return Device(id: known?.id, name: localDeviceName, type: "Computer", isActive: true, volumePercent: known?.volumePercent)
    }

    // MARK: Commands

    /// Runs a command, then re-polls. `NO_ACTIVE_DEVICE` moves playback to the Mac (paused) and retries once there.
    /// `namesWhatToPlay`: a play of a given list or song is sent straight to the Mac instead, which starts it from
    /// idle. After a transfer librespot is still loading the old song when the play arrives: it refused the play
    /// ("context is not available", a 400) and the old song played on.
    func perform(namesWhatToPlay: Bool = false, _ command: @escaping @Sendable (String?) async throws -> Void) async {
        cancelResume() // the user's command wins over picking up after a speaker restart
        do {
            try await command(nil)
        } catch SpotifyError.noActiveDevice {
            do {
                guard let id = try await localDeviceIDRestartingSpeaker() else { record(.noActiveDevice); return }
                if namesWhatToPlay {
                    do { try await command(id); if !isLocalActive { await refresh() }; return }
                    catch let error as SpotifyError where Self.isNotReady(error) {
                        ErrorLog.shared.note("the idle speaker refused a play (\(error)); transferring to it first")
                    }
                }
                try await api.transferPlayback(to: id, play: false)
                try await afterTransfer { try await command(id) }
            } catch let e as SpotifyError { record(e) } catch { ErrorLog.shared.record("command after transfer: \(error)", category: "player") }
        } catch let e as SpotifyError {
            record(e)
        } catch {
            ErrorLog.shared.record("command: \(error)", category: "player")
        }
        // The Mac speaker reports the result itself; otherwise ask.
        if !isLocalActive { await refresh() }
    }

    /// How long the Mac gets to take over after a transfer before a rejected command is re-sent.
    var deviceWakeDelay: Duration = .milliseconds(500)

    /// Runs a command sent right after a transfer. Spotify answers 403 "Restriction violated" (or 404 "no active
    /// device") until the new device has taken over, and librespot 400 while it loads the transferred song, so a
    /// rejection is retried twice.
    private func afterTransfer(_ command: () async throws -> Void) async throws {
        for attempt in 0..<3 {
            do { return try await command() }
            catch let error as SpotifyError where attempt < 2 && Self.isNotReady(error) { try? await Task.sleep(for: deviceWakeDelay) }
        }
    }

    /// A device's answers while it isn't ready for commands yet.
    private static func isNotReady(_ error: SpotifyError) -> Bool {
        switch error {
        case .forbidden, .noActiveDevice, .http(status: 400, _): true
        default: false
        }
    }

    /// Spotify couldn't deliver a command: the device's connection is closed (502) or gone (410, and then 404
    /// `DEVICE_NOT_FOUND`, the only 404 that is `.http`). A device that got the command and refused it answers 400.
    private nonisolated static func isUnreachable(_ error: any Error) -> Bool {
        guard case SpotifyError.http(let status, _) = error else { return false }
        return [404, 410, 502, 503, 504].contains(status)
    }

    /// Restarts librespot. Its connection to Spotify can go stale (sleep, network change); librespot reconnects
    /// by itself, but the new connection may never register the Mac as a Connect device again.
    public var restartSpeaker: (@MainActor () async -> Void)?
    static let deviceWaitAttempts = 10
    /// Between device-list checks while a restarted speaker registers.
    var deviceWaitInterval: Duration = .seconds(1)
    private var speakerRestart: Task<String?, Error>?
    /// The speaker is being restarted for a command: the app shows it connecting, not an error.
    public private(set) var isConnectingSpeaker = false

    /// The Mac's device id; if Spotify doesn't list it, restarts the speaker and waits for it to register.
    /// Commands arriving meanwhile share the one restart.
    private func localDeviceIDRestartingSpeaker() async throws -> String? {
        if let running = speakerRestart { return try await running.value }
        if let id = try await localDeviceID() { return id }
        guard let restartSpeaker else { return nil }
        let task = Task { [weak self] () -> String? in
            log.notice("restarting the speaker to register it again")
            await restartSpeaker()
            for _ in 0..<Self.deviceWaitAttempts {
                guard let self else { return nil }
                try? await Task.sleep(for: self.deviceWaitInterval)
                if let id = try await self.localDeviceID() { return id }
            }
            return nil
        }
        speakerRestart = task
        isConnectingSpeaker = true
        defer { speakerRestart = nil; isConnectingSpeaker = false }
        return try await task.value
    }

    func localDeviceID() async throws -> String? {
        let list = try await api.devices()
        devices = list
        devicesFetched = true
        let id = list.first { $0.name == localDeviceName }?.id
        if id == nil { ErrorLog.shared.record("\(localDeviceName) not among devices: \(list.map(\.name))", category: "player") }
        return id
    }

    /// How long the Mac speaker gets to confirm a pause (with a `paused` event) before it's forced to stop.
    var pauseConfirmWindow: Duration = .seconds(3)
    private(set) var pauseConfirmTask: Task<Void, Never>?

    /// Play/pause. With no active device, moves playback to the Mac and resumes (or plays the last context).
    public func togglePlayPause() async {
        if isRestored, let track {
            await playRestored(track)
        } else if isPlaying {
            let wasLocal = isLocalActive
            clock.setPlaying(false, at: now())
            await perform { [api] _ in
                do { try await api.pause() }
                catch where wasLocal && Self.isUnreachable(error) {} // confirmLocalPause stops the music
            }
            if wasLocal { confirmLocalPause() }
        } else {
            clock.setPlaying(true, at: now())
            let fallback = lastContextURI.map { PlayRequest.context($0).shuffled(shuffles($0)).repeating(repeatMode) }
            await perform { [api, weak self] device in
                if let device {
                    // Resume where Spotify left off; only restart the last context if there's nothing to resume.
                    do { try await api.play(.resume, deviceID: device) }
                    catch let error as SpotifyError where error != .noActiveDevice && fallback != nil {
                        try await api.play(fallback!, deviceID: device)
                        await self?.showStartedModes(shuffle: fallback!.shuffled!, repeatMode: fallback!.repeatMode!)
                    }
                } else {
                    try await api.play(.resume, deviceID: nil)
                }
            }
        }
    }

    /// After pausing the Mac speaker, make sure the music actually stopped. When librespot's session to Spotify
    /// has dropped (the every-30–60-min drop), the Web API's `pause` returns 2xx but never reaches librespot, which
    /// keeps playing the song it already holds — so the user mashes pause and nothing happens. The speaker reports a
    /// real pause with a `paused` event; if none arrives within `pauseConfirmWindow`, restart librespot to cut the
    /// sound and re-register the device. The user asked for a pause, so cutting is exactly what they want; the next
    /// play reconnects the fresh speaker.
    private func confirmLocalPause() {
        pauseConfirmTask?.cancel()
        let window = pauseConfirmWindow
        pauseConfirmTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled, let self, self.isLocalActive, self.isPlaying else { return }
            ErrorLog.shared.record("pause didn't reach the Mac speaker (its Spotify session dropped); restarting it to stop the music",
                                   category: "player")
            self.clock.setPlaying(false, at: self.now())
            self.state = self.state?.replacing(isPlaying: false)
            await self.restartSpeaker?()
        }
    }

    /// Starts last run's track where it stopped, in its context when the context allows starting at a track.
    private func playRestored(_ track: Track) async {
        let position = clock.positionMs(at: now())
        let context = state?.context?.uri
        let shuffle = isShuffling
        let repeatMode = track.isEpisode ? .off : self.repeatMode
        if context != nil { resendShuffle(shuffle, startingAt: track.uri) }
        clock.setPlaying(true, at: now())
        await perform(namesWhatToPlay: true) { [api, weak self] device in
            if let context {
                do {
                    try await api.play(PlayRequest(contextURI: context, uris: nil, offsetURI: track.uri, positionMs: position,
                                                   shuffled: shuffle, repeatMode: repeatMode), deviceID: device)
                    await self?.showStartedModes(shuffle: shuffle, repeatMode: repeatMode)
                    return
                } catch let error as SpotifyError where error != .noActiveDevice {
                    // e.g. an artist context can't start at a given track: play the track alone
                }
            }
            try await api.play(PlayRequest(contextURI: nil, uris: [track.uri], offsetURI: nil, positionMs: position),
                               deviceID: device)
        }
    }

    public func next() async { await perform { [api] _ in try await api.next() } }
    public func previous() async { await perform { [api] _ in try await api.previous() } }

    static let skipBackMs = 15_000
    static let skipForwardMs = 30_000

    /// Back 15 s, for episodes (podcasts spec §6.3).
    public func skipBack() async {
        await seek(toMs: max(0, clock.positionMs(at: now()) - Self.skipBackMs))
    }

    /// Forward 30 s, stopping a second before the end.
    public func skipForward() async {
        guard let duration = track?.durationMs, duration > 0 else { return } // unknown length: don't jump to the start
        let end = duration - 1000
        await seek(toMs: min(end, clock.positionMs(at: now()) + Self.skipForwardMs))
    }

    // MARK: Next newer episode

    /// The show's episodes, newest first (the app reads them through `LibraryStore`'s cache).
    /// Given the show and the playing episode's id (the app pages on until the list holds it).
    public var episodesOfShow: (@MainActor (ShowRef, String) async -> [Track])?
    /// The episode whose follower was already queued (or found to be the newest), so polls don't queue it again.
    private var queuedAfter: String?

    /// When an episode plays, queues the one released after it (podcasts spec §6.2). Needs the show's id, which a
    /// librespot event lacks: the metadata poll brings it and calls this again.
    func queueNextEpisode() async {
        guard !isRestored, state?.device != nil, let current = track, current.isEpisode, current.id != queuedAfter,
              let show = current.show, show.id != nil, let episodesOfShow else { return }
        queuedAfter = current.id // before any await: an overlapping poll stops at the guard
        let episodes = await episodesOfShow(show, current.id)
        guard track?.id == current.id else { return }
        guard let index = episodes.firstIndex(where: { $0.id == current.id }) else { queuedAfter = nil; return } // retry later
        guard index > 0 else { return } // the newest: nothing after it
        let next = episodes[index - 1]
        guard !upNext.contains(where: { $0.id == next.id }) else { return }
        // Queued items survive new plays and relaunches, and Spotify can't unqueue: ask before adding.
        if let queued = try? await api.queue(), queued.queue.contains(where: { $0.id == next.id }) { return }
        await addToQueue(uri: next.uri)
    }

    // MARK: Episode progress

    /// Where each episode stopped this session: its cached resume point can be hours old (podcasts review 4).
    public private(set) var episodeProgress: [String: Int] = [:]

    /// Where playing `episode` should start: where it stopped this session, else its resume point.
    public func startPosition(for episode: Track) -> Int? { episodeProgress[episode.id] ?? episode.startPositionMs }

    /// Remembers the current episode's position before the player moves on or pauses.
    private func noteEpisodeProgress() {
        guard let current = track, current.isEpisode, !isRestored else { return }
        episodeProgress[current.id] = clock.positionMs(at: now())
    }

    public func seek(toMs ms: Int) async {
        clock.seek(toMs: ms, at: now())
        if isRestored { return } // nothing loaded anywhere yet: play will start here
        await perform { [api] _ in try await api.seek(toMs: ms) }
    }

    public func setVolume(_ percent: Int) async {
        // A held speaker can't be reached, and restarting it would cut the music: set it once it's back.
        if holdsSpeaker { reattachVolume = percent; showVolume(percent); return }
        await perform { [api] _ in try await api.setVolume(percent) }
    }
    /// The shuffle button: also remembered for the list that's playing.
    public func setShuffle(_ on: Bool) async {
        if let list = state?.context?.uri { rememberShuffle(on, for: list) }
        startedShuffle = nil
        // Nothing loaded anywhere yet: play starts the list this way.
        if isRestored { state = state?.replacing(shuffle: on); return }
        if holdsSpeaker { reattachModes?.shuffle = on; state = state?.replacing(shuffle: on); return }
        await sendShuffle(on)
    }
    private func sendShuffle(_ on: Bool) async { await perform { [api] _ in try await api.setShuffle(on) } }
    public func setRepeat(_ mode: RepeatMode) async {
        startedRepeat = nil
        // Nothing loaded anywhere yet: the play carries it.
        if isRestored, api.playsCarryModes { state = state?.replacing(repeatMode: mode); return }
        if holdsSpeaker { reattachModes?.repeatMode = mode; state = state?.replacing(repeatMode: mode); return }
        await perform { [api] _ in try await api.setRepeat(mode) }
    }

    // MARK: Shuffle, per list

    /// The lists whose shuffle was switched away from the default, by URI.
    private var shuffleByList: [String: Bool] = [:] {
        didSet { defaults?.set(shuffleByList, forKey: Self.shuffleByListKey) }
    }
    static let shuffleByListKey = "shuffleByList"

    /// Lists shuffle unless switched off; a show's episodes keep their order.
    private static func shufflesByDefault(_ uri: String) -> Bool {
        !uri.hasPrefix("spotify:show:") && !uri.hasPrefix("spotify:episode:")
    }

    /// Whether the list `uri` plays shuffled: as last set for it, else on.
    public func shuffles(_ uri: String) -> Bool { shuffleByList[uri] ?? Self.shufflesByDefault(uri) }

    private func rememberShuffle(_ on: Bool, for uri: String) {
        shuffleByList[uri] = on == Self.shufflesByDefault(uri) ? nil : on
    }

    /// What a list's own switch (its page header) shows: the player's mode while it's the one playing.
    public func isShuffling(_ list: String) -> Bool { state?.context?.uri == list ? isShuffling : shuffles(list) }

    /// The list's own switch: at once when it's the one playing, else from its next play.
    public func setShuffle(_ on: Bool, for list: String) async {
        if state?.context?.uri == list { await setShuffle(on) } else { rememberShuffle(on, for: list) }
    }

    /// What the shuffle button shows: the player's mode, or before anything plays, how the shown list will play.
    public var isShuffling: Bool { state?.shuffleState ?? state?.context.map { shuffles($0.uri) } ?? false }

    /// The mode a list was just started with. librespot doesn't report it, only (late) the defaults it had before.
    private var startedShuffle: (on: Bool, until: Date)?

    private var startedRepeat: (mode: RepeatMode, until: Date)?

    private func showStartedModes(shuffle: Bool?, repeatMode: RepeatMode) {
        let until = now().addingTimeInterval(10)
        if let shuffle { startedShuffle = (shuffle, until) }
        startedRepeat = (repeatMode, until)
        state = state?.replacing(shuffle: shuffle, repeatMode: repeatMode)
    }

    /// Repeat isn't kept per list: the next list starts with the mode that's on.
    private var repeatMode: RepeatMode { state?.repeatState ?? .off }

    /// The song clicked on its own (it plays inside its album): that song was chosen, not the album. Nil when a
    /// list was played.
    public private(set) var chosenSongURI: String? {
        didSet { defaults?.set(chosenSongURI.map { "\(lastContextURI ?? "")|\($0)" }, forKey: Self.chosenSongKey) }
    }
    static let chosenSongKey = "chosenSong"

    /// Whether `uri` is the list being played because it was chosen (not just the album around a clicked song).
    public func isPlayingList(_ uri: String) -> Bool { lastContextURI == uri && chosenSongURI == nil }

    /// Starts a list the way it was last played, shuffled unless switched off; `shuffled` sets (and remembers) it.
    /// `song`: the song clicked on its own, played inside `request`'s album.
    public func play(_ request: PlayRequest, shuffled: Bool? = nil, song: String? = nil) async {
        log.info("play \(request.contextURI ?? request.uris?.first ?? "?", privacy: .public) from \(request.offsetURI ?? "start", privacy: .public)")
        // A song list has no list of its own; a plain resume keeps whatever was playing.
        let newList = request.contextURI != nil || request.uris != nil
        if newList { lastContextURI = request.contextURI; chosenSongURI = song }
        // An episode plays alone: nothing to shuffle.
        let isEpisode = request.uris?.first?.hasPrefix("spotify:episode:") == true
        // Its follower rides in the request: nothing to queue after it.
        if isEpisode, let uris = request.uris, uris.count > 1, let id = uris[0].split(separator: ":").last { queuedAfter = String(id) }
        let hasMode = newList && !isEpisode
        if let shuffled, let list = request.contextURI { rememberShuffle(shuffled, for: list) }
        let shuffle = shuffled ?? request.contextURI.map(shuffles) ?? state?.shuffleState ?? false
        // An episode plays once: repeating the list would loop it and its follower.
        let repeatMode = isEpisode ? .off : self.repeatMode
        let request = !newList ? request : hasMode ? request.shuffled(shuffle).repeating(repeatMode) : request.repeating(repeatMode)
        pendingReshuffle = nil
        let resendLater = hasMode && resendShuffle(shuffle, startingAt: request.offsetURI)
        beginStartingPlayback()
        let failures = commandFailures
        await perform(namesWhatToPlay: newList) { [api] device in try await api.play(request, deviceID: device) }
        if newList, commandFailures == failures { showStartedModes(shuffle: hasMode ? shuffle : nil, repeatMode: repeatMode) }
        // The list is known now: the Mac speaker's events never carry it, and the poll that would comes seconds later
        // (meanwhile a mix's song capture and the window's now-playing page read it).
        if newList, commandFailures == failures, let s = state {
            state = s.replacing(context: .some(request.contextURI.map { PlaybackContext(uri: $0, type: ConnectCluster.contextType($0)) }))
        }
        startingCommandSent = true
        if isStartingPlayback, commandFailures != failures { endStartingPlayback() }
        if resendLater {
            try? await Task.sleep(for: remoteReshuffleDelay)
            await sendShuffle(shuffle)
        }
    }

    /// Without `playsCarryModes`, shuffle is sent again once the list has loaded: librespot 0.8 loads a Web API play in
    /// list order even while shuffling, and re-sending reshuffles it after the playing track. Sent together with the
    /// play, Spotify may run the two in either order. True when the caller must send it: on a remote device, nothing
    /// reports the load.
    @discardableResult
    private func resendShuffle(_ on: Bool, startingAt uri: String?) -> Bool {
        guard !api.playsCarryModes, on || state?.shuffleState == true else { return false }
        guard isLocalActive || activeDevice == nil || activeDevice?.name == localDeviceName else { return true }
        pendingReshuffle = PendingReshuffle(on: on, startTrackID: uri.flatMap { Self.trackID(fromURI: $0) },
                                            until: now().addingTimeInterval(10))
        return false
    }

    /// Shuffle to re-send when the Mac reports the list it was just asked to play.
    struct PendingReshuffle {
        let on: Bool
        let startTrackID: String?
        let until: Date
    }
    private var pendingReshuffle: PendingReshuffle?
    /// How long a remote device gets to load the list before shuffle is sent.
    var remoteReshuffleDelay: Duration = .seconds(1)

    /// A new track loaded (or the requested first track started): send the pending shuffle once.
    private func reshuffleIfPending(trackID: String, loaded: Bool) async {
        guard let pending = pendingReshuffle else { return }
        guard now() < pending.until else { pendingReshuffle = nil; return }
        guard loaded || pending.startTrackID == nil || pending.startTrackID == trackID else { return }
        pendingReshuffle = nil
        await sendShuffle(pending.on)
    }

    private static func trackID(fromURI uri: String) -> String? {
        uri.hasPrefix("spotify:track:") ? String(uri.dropFirst("spotify:track:".count)) : nil
    }

    /// Plays a popover item (an added one or a search result). A song without a known album has it looked up first;
    /// returns the item with the album filled in, for the caller to keep.
    @discardableResult
    public func play(_ item: QuickPlayItem) async -> QuickPlayItem {
        var item = item
        if item.isSong, item.albumURI == nil, let id = item.uri.split(separator: ":").last {
            do { item.albumURI = try await api.track(id: String(id)).album?.uri }
            catch let e as SpotifyError { record(e); return item }
            catch { return item }
        }
        guard let request = item.playRequest else {
            ErrorLog.shared.record("no album for \(item.uri); can't play it", category: "player")
            return item
        }
        await play(request, song: item.isSong ? item.uri : nil)
        return item
    }

    /// Song radio (spec §4.6): play only this track; autoplay continues with similar songs.
    public func startRadio(trackURI: String) async { await play(.tracks([trackURI])) }

    /// Up next, for the player bar's queue popover.
    public private(set) var upNext: [Track] = []

    public func refreshQueue() async {
        do { upNext = try await api.queue().queue } catch let e as SpotifyError { record(e) } catch {}
    }

    public func addToQueue(uri: String) async { await perform { [api] _ in try await api.addToQueue(uri: uri) } }

    public func transfer(to device: Device) async {
        guard let id = device.id else { return }
        let failures = commandFailures
        await perform { [api] _ in try await api.transferPlayback(to: id, play: true) }
        // The list was read when the picker opened and Connect reports the move late, so the checkmark
        // follows the transfer itself.
        guard commandFailures == failures else { return }
        devices = devices.map {
            Device(id: $0.id, name: $0.name, type: $0.type, isActive: $0.id == id, volumePercent: $0.volumePercent)
        }
    }
}

// MARK: Last played

extension PlayerStore {
    private func restoreLastPlayed() {
        guard let data = defaults?.data(forKey: Self.lastPlayedKey),
              let saved = try? JSONDecoder().decode(LastPlayed.self, from: data) else { return }
        state = PlaybackState(device: nil, isPlaying: false, progressMs: saved.positionMs, item: saved.track,
                              context: saved.context)
        clock.sync(progressMs: saved.positionMs, durationMs: saved.track.durationMs, isPlaying: false, at: now())
        lastContextURI = saved.context?.uri
        isRestored = true
    }

    /// Playback stopped everywhere: keep showing the last track, paused, as if restored at launch (play starts it again).
    private func keepLastPlayed() {
        noteEpisodeProgress()
        clock.setPlaying(false, at: now())
        state = PlaybackState(device: nil, isPlaying: false, progressMs: clock.positionMs(at: now()), item: track,
                              context: state?.context)
        rememberLastPlayed()
        isRestored = true
    }

    /// Saves when the track, play state or context changes (a pause saves the position it paused at).
    func rememberLastPlayed() {
        guard !isRestored, let track else { return }
        let key = "\(track.id)|\(isPlaying)|\(state?.context?.uri ?? "")"
        guard key != lastSavedKey else { return }
        lastSavedKey = key
        saveLastPlayed()
    }

    /// Saves the current track and position now; call it when the app quits.
    public func saveLastPlayed() {
        guard let defaults, let track else { return }
        let saved = LastPlayed(track: track, context: state?.context, positionMs: clock.positionMs(at: now()))
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: Self.lastPlayedKey) }
    }
}

extension PlaybackState {
    func replacing(isPlaying: Bool? = nil, device: Device? = nil, shuffle: Bool? = nil, repeatMode: RepeatMode? = nil,
                   context: PlaybackContext?? = nil) -> PlaybackState {
        PlaybackState(device: device ?? self.device, isPlaying: isPlaying ?? self.isPlaying, progressMs: progressMs, item: item,
                      shuffleState: shuffle ?? shuffleState, repeatState: repeatMode ?? repeatState, context: context ?? self.context)
    }
}
