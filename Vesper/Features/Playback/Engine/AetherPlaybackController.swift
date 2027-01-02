import AVFoundation
import AetherEngine
import Combine
import Foundation
import Observation
import UIKit
import VesperCore

/// Plays one video with AetherEngine and publishes what the player's screen shows.
///
/// The engine is told what to do by the functions here, and `synchronize` copies its state back several
/// times a second. A stream that stops is opened again by `recover`, a few times, before `fail` shows an
/// error; `retry` is the button on that error.
@MainActor @Observable
final class AetherPlaybackController {
    private(set) var timeline = PlaybackTimeline(elapsed: 0, duration: 0, isSeekable: false) {
        didSet { if isSeekable != timeline.isSeekable { isSeekable = timeline.isSeekable } }
    }
    /// Mirrors `timeline.isSeekable` so controls that only need it don't redraw on every tick.
    private(set) var isSeekable = false
    /// The longest duration the engine has reported for this video. Over AirPlay the engine
    /// can stop reporting one (and refuse seeking) while the receiver plays on, which used
    /// to turn the timeline into a live stream with no seek; the known duration stands.
    private var knownDuration: Double = 0
    private(set) var isPlaying = false
    private(set) var isBuffering = true
    /// There has been a picture to show.
    private(set) var hasPicture = false
    private(set) var hasEnded = false
    private(set) var error: String?
    private(set) var audioTracks: [PlaybackTrack] = []
    private(set) var subtitleTracks: [PlaybackTrack] = []
    private(set) var selectedAudio: Int32 = -1
    private(set) var selectedSubtitle: Int32 = -1
    private(set) var speed: Float
    private(set) var isBoosting = false
    private(set) var fillsScreen = false
    /// Cues on screen now. Published only when the set changes, not on every clock tick.
    private(set) var activeSubtitleCues: [SubtitleCue] = []
    /// Replaced when a failed stream is opened again, as a failure shuts the previous one down.
    private(set) var pictureInPicture = NativePictureInPicture()
    var pictureInPictureState: AutomaticPictureInPicture.State { pictureInPicture.state }
    private(set) var videoAspect: CGFloat = 16 / 9
    /// The TV or display showing the video instead of this screen (AirPlay, or a cable), or nil.
    private(set) var externalScreen: String?
    /// The picture is in a window on a display connected by cable (see ExternalDisplay).
    private(set) var showsOnExternalDisplay = false

    /// Chapters marked in the file, for finding its intro and credits.
    private(set) var chapters: [VideoChapter] = []

    @ObservationIgnored private(set) var engine: AetherEngine?
    @ObservationIgnored private var url: URL
    @ObservationIgnored private let reopen: (@MainActor () async throws -> URL)?
    /// Where the stream opens: the saved resume point, then where it was when it failed.
    @ObservationIgnored private var startPosition: Double
    /// The picture's view, kept so a failed stream can be opened again in it.
    @ObservationIgnored private weak var surface: AetherPlayerView?
    @ObservationIgnored let isLive: Bool
    @ObservationIgnored private let mediaInfo: PlaybackMediaInfo?
    /// The movie or show, to keep what is picked here for its next episode.
    @ObservationIgnored private let media: MediaItem?
    /// Episode identity for subtitle lookup (series video id), for the auto-sync
    /// timing reference fetched when the stream has no embedded track to align to.
    @ObservationIgnored private let subtitleVideoID: String?
    @ObservationIgnored private var picks: PlaybackPicks {
        didSet { picks.keep(for: media) }
    }
    @ObservationIgnored private var nowPlaying: SystemNowPlaying?
    @ObservationIgnored private var scrobbleReporter = TraktPlaybackReporter()
    @ObservationIgnored private let onScrobble: (@MainActor (TraktScrobbleEvent) -> Void)?
    @ObservationIgnored private let onProgress: (@MainActor (PlaybackProgressUpdate) -> Void)?
    private var clock: TimeInterval { ProcessInfo.processInfo.systemUptime }
    /// Subtitle files to delete once the video closes.
    @ObservationIgnored private var downloadedSubtitles: [URL] = []
    /// Downloaded subtitles as load-time tracks, so a reopened session declares them again and they
    /// join the native WebVTT renditions instead of staying overlay-only.
    @ObservationIgnored private var externalSubtitles: [ExternalSubtitleTrack] = []
    /// A removed external track is still registered in the engine until the reload without it
    /// opens; until then the published track list is kept as shown, not copied back.
    @ObservationIgnored private var removingExternalSubtitle = false
    /// AVPlayer renders the selected track's WebVTT rendition itself. Asked for as soon as a
    /// track is selected, not when AirPlay starts: a receiver that joins with the legible
    /// selection already active shows it, where a selection made mid-cast can be ignored.
    @ObservationIgnored private var nativeSubtitleRendering = false
    /// Automatic subtitle sync: cue starts parsed from the external file, cue starts
    /// observed from an embedded reference track selected as secondary, and whether the
    /// correlation is still collecting. No manual offset control anywhere.
    @ObservationIgnored private var autoSyncExternalStarts: [Double] = []
    @ObservationIgnored private var autoSyncReferenceStarts: Set<Int> = []
    @ObservationIgnored private var autoSyncPending = false
    @ObservationIgnored private var autoSyncDeadline: Date?
    /// Corrections applied for the current file; capped so a pathological correlation
    /// cannot reload playback over and over.
    @ObservationIgnored private var autoSyncCorrections = 0
    /// Language of the external subtitles being aligned, so a fetched timing reference
    /// is never the same file in the same language (which would trivially agree).
    @ObservationIgnored private var autoSyncLanguage = ""
    @ObservationIgnored private var autoSyncReferenceTask: Task<Void, Never>?
    @ObservationIgnored private var autoSyncReferenceTried = false
    @ObservationIgnored private var autoSyncGeneration = 0
    @ObservationIgnored private var subscriptions = Set<AnyCancellable>()
    @ObservationIgnored private var audioWatcher: AudioSessionWatcher?
    @ObservationIgnored private var externalPlaybackObservation: NSKeyValueObservation?
    @ObservationIgnored private var externalSurface: AetherPlayerView?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var seekTask: Task<Void, Never>?
    /// The audio languages of a stream the system plays by itself.
    @ObservationIgnored private let systemAudio = SystemAudioTracks()
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var audioSessionLease: UUID?
    private var ownsAudioSession: Bool { audioSessionLease != nil }
    @ObservationIgnored private let restorePresentation: PlaybackRestoration?
    @ObservationIgnored private let idleTimerID = UUID()
    @ObservationIgnored private var wantsPlayback = true
    @ObservationIgnored private var resumesAfterInterruption = false
    @ObservationIgnored private var progressReporter = PlaybackProgressReporter()
    /// Reconnects a stream that stopped mid-playback before showing that it couldn't play.
    @ObservationIgnored private var recovery = PlaybackRecovery()
    @ObservationIgnored private var recoveryTask: Task<Void, Never>?
    /// Playing when the app paused it for leaving the screen, so it carries on when the app returns.
    /// A pause of the person's own, from the player, the lock screen or Picture in Picture, clears it.
    @ObservationIgnored private var resumesOnReturn = false
    /// A seek made while the stream was opening, applied once it has.
    @ObservationIgnored private var pendingSeek: Double?
    @ObservationIgnored private var openedAt: TimeInterval?
    @ObservationIgnored private var startSteps = PlaybackStartDiagnostics()
    /// How much of a video may be read to find its tracks. The engine's own 50 MB is spent in full on
    /// films with picture-based subtitles, which say nothing about themselves until one appears.
    private static let probeBytes: Int64 = 16 * 1024 * 1024
    /// What went wrong last, so opening the stream again can work around it.
    @ObservationIgnored private var failure = PlaybackFailure(nil)
    @ObservationIgnored private var decoder = DecodePath.automatic
    /// How much of the video is kept in temporary files, and the watch over the room for it.
    @ObservationIgnored private var cachePlan = StreamingCache.Plan.smallest
    @ObservationIgnored private var spaceWatch: Task<Void, Never>?

    init(
        url: URL, resumeSeconds: Double = 0, isLive: Bool = false, expectedDuration: Double = 0,
        mediaInfo: PlaybackMediaInfo? = nil, media: MediaItem? = nil,
        subtitleVideoID: String? = nil,
        reopen: (@MainActor () async throws -> URL)? = nil,
        onProgress: (@MainActor (PlaybackProgressUpdate) -> Void)? = nil,
        onScrobble: (@MainActor (TraktScrobbleEvent) -> Void)? = nil,
        restorePresentation: PlaybackRestoration? = nil
    ) {
        self.url = url
        startPosition = resumeSeconds.isFinite && resumeSeconds > 0 ? resumeSeconds : 0
        self.isLive = isLive
        self.mediaInfo = mediaInfo
        self.media = media
        self.subtitleVideoID = subtitleVideoID
        let picks = PlaybackPicks.kept(for: media)
        self.picks = picks
        speed = picks.speed
        self.reopen = reopen
        self.onProgress = onProgress
        self.onScrobble = onScrobble
        self.restorePresentation = restorePresentation
        // Over AirPlay the engine may never report a duration on the first play, which made the
        // timeline read LIVE with seek disabled. The title's runtime stands in until it does.
        if !isLive, expectedDuration > 0 {
            knownDuration = expectedDuration
            timeline = PlaybackTimeline(elapsed: startPosition, duration: knownDuration, isSeekable: true)
            isSeekable = true
        }
    }

    isolated deinit {
        nowPlaying?.invalidate()
        loadTask?.cancel()
        seekTask?.cancel()
    }

    // MARK: - Opening

    /// Shows the picture in a view, and opens the video the first time.
    func attach(to surface: AetherPlayerView) {
        guard !stopped else { return }
        self.surface = surface
        if let engine {
            engine.bind(view: surface)
            // The last view bound shows the picture, so an external screen keeps it.
            if let externalSurface { engine.bind(view: externalSurface) }
            return
        }
        do {
            let engine = try AetherEngine()
            self.engine = engine
            configure(engine)
            engine.bind(view: surface)
            engine.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
            try activateAudio()
            if let mediaInfo { nowPlaying = SystemNowPlaying(owner: self, media: mediaInfo, isLive: isLive) }
            follow(engine)
            audioWatcher = AudioSessionWatcher { [weak self] in self?.audioSessionChanged($0) }
            load(at: startPosition)
        } catch { fail("The Aether player could not start. Try again or choose an external player.") }
    }

    private func configure(_ engine: AetherEngine) {
        engine.backgroundPlaybackEnabled = true
        // A paused video keeps its pipeline in the background instead of the engine releasing it
        // after 15 seconds, so coming back is instant rather than a reopen of the stream. If the
        // system breaks it meanwhile, the stream reconnects where it was (see `recover`).
        engine.retainsVideoPipelineWhenBackgrounded = true
        engine.ownsVideoNowPlayingSession = true
        // Subtitles have no offset control here, so the engine keeps only its minimum reach of
        // decoded bitmap cues (PGS, DVB, DVD) instead of a minute either side of the playhead.
        engine.maximumSubtitleOffsetSeconds = 0
    }

    /// Hears from the engine whenever something changes in it.
    private func follow(_ engine: AetherEngine) {
        engine.objectWillChange.debounce(for: .milliseconds(16), scheduler: RunLoop.main)
            .sink { [weak self] in self?.synchronize() }.store(in: &subscriptions)
        engine.clock.$currentTime.throttle(for: .milliseconds(250), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] _ in self?.synchronize() }.store(in: &subscriptions)
        // The engine makes a new player for each load. Each is watched for AirPlay to a TV.
        engine.$currentAVPlayer.receive(on: RunLoop.main)
            .sink { [weak self] player in self?.adoptPlayer(player) }.store(in: &subscriptions)
        engine.$startupProgress.sink { [weak self] in self?.noteStart($0?.checkpoint) }
            .store(in: &subscriptions)
    }

    /// Opens a failed stream again in this player from a fresh link, where it was, or at its resume
    /// point if it never played. If the file was turned down, the other decoder is used. Returns false
    /// if the player can't, so the caller can start over.
    func retry() -> Bool {
        guard error != nil, !stopped, surface != nil else { return false }
        if !isLive, timeline.elapsed > 1 { startPosition = timeline.elapsed }
        error = nil
        recovery = PlaybackRecovery()
        scrobbleReporter = TraktPlaybackReporter()
        pictureInPicture = NativePictureInPicture()
        wantsPlayback = true
        loaded = false
        isBuffering = true
        decoder = failure.nextDecoder(after: decoder)
        let delay = failure.retryDelay
        failure = PlaybackFailure(nil)
        loadTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
                let fresh = try await self?.reopen?()
                try Task.checkCancellation()
                guard let self, let surface = self.surface else { return }
                if let fresh { self.url = fresh }
                self.attach(to: surface)
                ExternalDisplay.shared.show(self)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                self?.fail(error.localizedDescription)
            }
        }
        return true
    }

    private func activateAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playback, mode: .moviePlayback)
        try audio.setActive(true)
        audioSessionLease = PlaybackAudioOwnership.acquire()
    }

    /// Times each step of opening the video for the diagnostics, once per open.
    private func noteStart(_ checkpoint: StartupCheckpoint?) {
        if let checkpoint, checkpoint >= .presenting { update(\.hasPicture, to: true) }
        guard let checkpoint, let openedAt else { return }
        let now = Int((clock - openedAt) * 1000)
        if checkpoint >= .sourceOpened, startSteps.connected == nil { startSteps.connected = now }
        if checkpoint >= .streamsProbed, startSteps.probed == nil { startSteps.probed = now }
        if checkpoint >= .sessionConstructed, startSteps.prepared == nil { startSteps.prepared = now }
        guard checkpoint >= .presenting else { return }
        startSteps.firstFrame = now
        self.openedAt = nil
        let steps = startSteps
        Task { await DiagnosticRecorder.shared.recordStart(steps) }
    }

    /// Opens the stream at `position`. Restoring reopens the session the engine already had, keeping
    /// the audio language and subtitles picked, including downloaded ones; a fresh load picks them anew.
    /// `changingCache` restores it with the `cachePlan` there is now.
    private func load(at position: Double, restoring: Bool = false, changingCache: Bool = false) {
        guard let engine, !stopped else { return }
        spaceWatch?.cancel()
        loadTask?.cancel()
        seekTask?.cancel()
        loaded = false
        hasEnded = false
        isBuffering = true
        progressReporter = PlaybackProgressReporter()
        openedAt = restoring ? nil : clock
        startSteps = PlaybackStartDiagnostics()
        let url = url, options = loadOptions
        loadTask = Task { [weak self] in
            do {
                if restoring, engine.sessionReloadRefusal == nil {
                    if changingCache, let plan = self?.cachePlan {
                        try await engine.reloadAtCurrentPosition { $0.keep(plan) }
                    } else {
                        try await engine.reloadAtCurrentPosition()
                    }
                } else {
                    var options = options
                    if let plan = await self?.planCache() { options.keep(plan) }
                    try Task.checkCancellation()
                    try await engine.load(
                        url: url, startPosition: position > 0 ? position : nil, options: options)
                }
                try Task.checkCancellation()
                try await self?.opened(engine, at: position, restoring: restoring)
            } catch is CancellationError {} catch {
                guard !Task.isCancelled, let self else { return }
                // A reconnect or restore that couldn't reopen a stream that has played tries again,
                // until its tries run out. A stream that never opened shows its failure at once.
                if restoring || self.recovery.isRecovering { self.recover() } else { self.failPlayback() }
            }
        }
    }

    private var loadOptions: LoadOptions {
        var options = LoadOptions(isLive: isLive, autoplay: false)
        options.preferredDecodePath = decoder
        // Neither is shown here, and both are read from the server as playback starts.
        options.generatesBackgroundScrubPreviews = false
        options.skipsContainerAttachments = true
        if !isLive { options.probesize = Self.probeBytes }
        options.preferredAudioLanguages = picks.audioLanguages
        options.preferredSubtitleLanguages = picks.subtitleLanguages
        // Without this the engine prepares no legible rendition at all, so subtitles cannot reach
        // Picture in Picture or an AirPlay receiver, where the overlay on this screen cannot draw.
        // The engine converts each text track (SRT included) to a WebVTT rendition and selects it
        // in the legible media-selection group when native rendering is asked for.
        options.prepareNativeSubtitles = true
        options.externalSubtitles = externalSubtitles
        return options
    }

    /// Loading a whole video at full speed takes data and warms the device, so it's for Wi-Fi, and not while
    /// the device is hot or saving power.
    private var loadsFreely: Bool { NetworkRecovery.shared.loadsFreely && !PowerSaving.shared.isOn }

    /// Works out how much of the video to keep, from the setting, the connection and the room there is.
    private func planCache() async -> StreamingCache.Plan {
        cachePlan = .smallest
        // A live stream is never far ahead, and a download is on the device already.
        guard !isLive, !url.isFileURL else { return cachePlan }
        let free = await Task.detached { StreamingCacheFiles.freeSpace() }.value
        // Usenet comes through a server of Vesper's own, which keeps some of it too.
        let isUsenet = url.host == "127.0.0.1"
        cachePlan = AppPreferenceStorage.streamingCache().plan(
            free: free, workingBytes: isUsenet ? Int64(StreamingCache.usenetBytes(free: free)) : 0,
            loadsFreely: loadsFreely)
        return cachePlan
    }

    /// Looks every so often whether the video may still be kept as planned. If the device fills up from
    /// elsewhere, it lets go of what it kept and goes on with as little as it can; off Wi-Fi, or once the
    /// device runs hot, it no longer loads all of the video.
    private func watchSpace() {
        spaceWatch?.cancel()
        guard cachePlan != .smallest else { return }
        spaceWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                let free = await Task.detached { StreamingCacheFiles.freeSpace() }.value
                guard !Task.isCancelled, let self else { return }
                guard let plan = self.smallerCache(free: free), self.loaded, !self.stopped,
                    self.recoveryTask == nil, let engine = self.engine, !engine.isSeeking,
                    engine.sessionReloadRefusal == nil
                else { continue }
                self.cachePlan = plan
                self.load(at: self.timeline.elapsed, restoring: true, changingCache: true)
                return
            }
        }
    }

    private func smallerCache(free: Int64?) -> StreamingCache.Plan? {
        if StreamingCache.mustShrink(cachePlan, free: free) { return .smallest }
        guard !loadsFreely, let engine,
            StreamingCache.stopsLoadingAhead(
                cachePlan, elapsed: engine.currentTime, loadedTo: engine.bufferedPosition,
                duration: engine.duration)
        else { return nil }
        return StreamingCache.limited.plan(free: free, loadsFreely: false)
    }

    /// The stream is open and still paused. Moves it to where it should be, and plays it if wanted.
    private func opened(_ engine: AetherEngine, at position: Double, restoring: Bool) async throws {
        guard !stopped else { return }
        // A restore reopens where the engine was; a seek made meanwhile, or a position the engine lost
        // track of, moves it to where it should be.
        let target = pendingSeek ?? (restoring ? position : nil)
        pendingSeek = nil
        if let target, !isLive, engine.canSeek, abs(engine.currentTime - target) > 1 {
            await engine.seek(to: target)
            try Task.checkCancellation()
            guard !stopped else { return }
        }
        if !restoring { selectPickedTracks(in: engine) }
        removingExternalSubtitle = false
        // A fresh item carries no legible selection yet, even if the picture is already off this
        // screen, so the standing request is made again for the session that just opened.
        nativeSubtitleRendering = false
        updateNativeSubtitleRendering()
        engine.videoGravity = fillsScreen ? .resizeAspectFill : .resizeAspect
        loaded = true
        recovery.opened(at: target ?? position)
        watchSpace()
        if wantsPlayback {
            applyPlaybackRate()
            engine.play()
        } else {
            // A restore can come back playing; it stays paused if it was.
            engine.pause()
        }
        synchronize()
    }

    /// The engine goes by language alone. If the file has the very track that was picked before, such as a
    /// commentary or subtitles with sound descriptions, that is the one.
    private func selectPickedTracks(in engine: AetherEngine) {
        if let audio = picks.audio, engine.videoRoute != .remoteBypass,
            let track = engine.audioTracks.first(where: {
                audio.isSame(name: $0.name, language: $0.language)
            }), track.id != engine.activeAudioTrackIndex
        {
            engine.selectAudioTrack(index: track.id)
        }
        if case .track(let subtitles) = picks.subtitles,
            let track = engine.subtitleTracks.first(where: {
                subtitles.isSame(name: $0.name, language: $0.language)
            }), track.id != engine.activeSubtitleTrackIndex
        {
            engine.selectSubtitleTrack(index: track.id)
        }
    }

    // MARK: - Controls

    var canAcceptRemoteCommands: Bool { loaded && !stopped && error == nil }

    func togglePlayback() {
        guard let engine, !stopped, error == nil else { return }
        if isPlaying {
            pause()
            return
        }
        do { if !ownsAudioSession { try activateAudio() } } catch {
            fail("Audio playback could not resume. Try another player.")
            return
        }
        wantsPlayback = true
        if hasEnded {
            load(at: 0)
            return
        }
        guard loaded else { return }
        if !engine.isSessionReady || engine.needsForegroundVideoRestore {
            load(at: timeline.elapsed, restoring: true)
            return
        }
        applyPlaybackRate()
        engine.play()
        synchronize()
    }

    func pause() {
        guard !stopped else { return }
        resumesOnReturn = false
        reportProgress(force: true)
        wantsPlayback = false
        isBoosting = false
        engine?.pause()
        applyPlaybackRate()
        isPlaying = false
        reportScrobble()
        nowPlaying?.update()
        ScreenAwake.set(idleTimerID, active: false)
    }

    func seek(fraction: Double) {
        guard let engine, let seconds = timeline.seekTarget(fraction: fraction), !stopped, error == nil else {
            return
        }
        seekTask?.cancel()
        timeline = PlaybackTimeline(elapsed: seconds, duration: timeline.duration, isSeekable: true)
        nowPlaying?.update()
        // While the stream is reconnecting or opening, it goes to the new spot once it has.
        guard loaded, recoveryTask == nil, !engine.needsForegroundVideoRestore else {
            pendingSeek = seconds
            return
        }
        seekTask = Task { [weak self] in
            await engine.seek(to: seconds)
            guard !Task.isCancelled else { return }
            self?.synchronize()
        }
    }

    func skip(seconds: Double) {
        if let target = timeline.skipTarget(seconds: seconds) {
            seek(fraction: target / timeline.duration)
            return
        }
        // No duration known yet (first play over AirPlay): ±10 needs none, seek by seconds.
        guard !isLive, let engine, !stopped, error == nil else { return }
        let target = max(0, timeline.elapsed + seconds)
        guard loaded, recoveryTask == nil, !engine.needsForegroundVideoRestore else {
            pendingSeek = target
            return
        }
        seekTask?.cancel()
        seekTask = Task { [weak self] in
            await engine.seek(to: target)
            guard !Task.isCancelled else { return }
            self?.synchronize()
        }
    }

    func selectAudio(_ id: Int32) {
        guard audioTracks.contains(where: { $0.id == id }), !stopped, id != selectedAudio
        else { return }
        if engine?.videoRoute == .remoteBypass, systemAudio.select(id) {
            selectedAudio = id
            picks.audio = systemAudio.pick(id)
        } else {
            engine?.selectAudioTrack(index: Int(id))
            picks.audio = engine?.audioTracks.first { $0.id == Int(id) }.map(Self.pick)
        }
        // The engine packages the first frame with the track chosen at load, and a media
        // selection made mid-cast may never reach an AirPlay receiver, so a pick made
        // while playing changed nothing that could be heard. Loading again where it
        // stands applies the pick at load, the same way a fetched subtitle is applied.
        if loaded, !isLive {
            load(at: timeline.elapsed)
        }
    }

    func addSubtitle(url: URL, name: String, language: String) {
        guard let engine, !stopped else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let external = ExternalSubtitleTrack(url: url, name: name, language: language)
        let track = engine.addExternalSubtitleTrack(external)
        downloadedSubtitles.append(url)
        externalSubtitles.append(external)
        engine.selectSubtitleTrack(index: track.id)
        picks.subtitles = .track(Self.pick(track))
        synchronize()
        // A track added after load is overlay-only: it has no WebVTT rendition, so Picture in
        // Picture and AirPlay would show nothing. Loading again where it stands declares it in
        // the load options, so it is registered before the rendition table is built, and the
        // pick is reselected by name and language. A session reload was tried first and could
        // fail outright on some streams (reloadFailed), killing playback that was already
        // playing; a fresh load is the same path that opened the stream in the first place.
        // Arm automatic sync. First choice of reference is an embedded track, whose cue
        // starts are collected as secondary while playback runs and correlated with this
        // file's cue starts. With no embedded track, a reference subtitle for the same
        // title is fetched from OpenSubtitles in another language and correlated the same
        // way. Either way a clear offset is applied by itself, with no manual step, and
        // the subtitles are never simply left as they are for want of a reference.
        autoSyncGeneration += 1
        autoSyncReferenceTask?.cancel()
        autoSyncReferenceTask = nil
        autoSyncReferenceTried = false
        autoSyncCorrections = 0
        autoSyncLanguage = language
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            autoSyncExternalStarts = Self.cueStarts(in: text)
            autoSyncReferenceStarts = []
            autoSyncPending = !autoSyncExternalStarts.isEmpty
            autoSyncDeadline = Date().addingTimeInterval(240)
        }
        if loaded, !isLive {
            load(at: timeline.elapsed)
        }
    }

    /// Cue start times from SRT/WebVTT text, in seconds. Hours are optional in WebVTT.
    private static func cueStarts(in text: String) -> [Double] {
        let pattern = #"(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[,.](\d{3})\s*-->"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            match in
            func group(_ index: Int) -> Double? {
                guard match.range(at: index).location != NSNotFound,
                    let range = Range(match.range(at: index), in: text)
                else { return nil }
                return Double(text[range])
            }
            guard let m = group(2), let s = group(3), let ms = group(4)
            else { return nil }
            return (group(1) ?? 0) * 3600 + m * 60 + s + ms / 1000
        }
    }

    /// Smart auto-align: selects an embedded text track as the sync reference, preferring
    /// a transcribed track because its timing comes from the speech itself, and once
    /// enough of its cue starts have been seen applies the offset they agree on, seconds
    /// either way. Still conservative: enough cues, most of them matching, and a peak
    /// well clear of the runner-up, or nothing is changed at all. After a correction it
    /// checks once more, so a remaining fraction is caught too.
    ///
    /// A stream with no embedded text track is not left unaligned: a reference subtitle
    /// for the same title is fetched from OpenSubtitles in another language and used as
    /// the timing reference instead (`fetchAutoSyncReference`). The same fallback runs if
    /// an embedded reference never produces a clear correlation before the deadline.
    private func updateAutoSync(_ engine: AetherEngine) {
        guard autoSyncPending, !stopped else { return }
        if let deadline = autoSyncDeadline, Date() > deadline {
            engine.clearSecondarySubtitle()
            if !autoSyncReferenceTried {
                startAutoSyncReferenceFetch()
            } else {
                autoSyncPending = false
            }
            return
        }
        if !engine.isSecondarySubtitleActive {
            if autoSyncReferenceTask != nil { return }
            let bitmap: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"]
            let embedded = engine.subtitleTracks.filter {
                !$0.isExternal && !bitmap.contains($0.codec) && !$0.isForced
            }
            guard let reference = embedded.first(where: {
                $0.name.localizedCaseInsensitiveContains("transcri")
            }) ?? embedded.first else {
                // No embedded reference at all: fetch one instead of giving up.
                if !autoSyncReferenceTried {
                    startAutoSyncReferenceFetch()
                } else {
                    autoSyncPending = false
                }
                return
            }
            engine.selectSecondarySubtitleTrack(index: reference.id)
            return
        }
        for cue in engine.secondarySubtitleCues {
            autoSyncReferenceStarts.insert(Int((cue.startTime * 10).rounded()))
        }
        guard autoSyncReferenceStarts.count >= 15,
            let offset = Self.correlatedOffset(
                referenceStarts: autoSyncReferenceStarts,
                externalStarts: autoSyncExternalStarts)
        else { return }
        engine.clearSecondarySubtitle()
        applyAutoSyncOffset(offset, verifyAgain: true)
    }

    /// The offset reference cue starts agree on, or nil when they do not agree clearly
    /// enough to move subtitles by it: at least half of them matching within 0.3 s at
    /// that offset (cue starts differ a little between translations even when the sync
    /// is right), and the peak well clear of any runner-up more than a second away.
    /// Starts are in tenths of a second for the reference, seconds for the external file.
    private static func correlatedOffset(
        referenceStarts: Set<Int>, externalStarts: [Double]
    ) -> Double? {
        guard referenceStarts.count >= 15, !externalStarts.isEmpty else { return nil }
        let external = Set(externalStarts.map { Int(($0 * 10).rounded()) })
        var best: (offset: Double, score: Int) = (0, 0)
        var runnerUp = 0
        for step in stride(from: -300, through: 300, by: 1) {
            var score = 0
            for start in referenceStarts
            where (-3...3).contains(where: { external.contains(start - step + $0) }) {
                score += 1
            }
            if score > best.score {
                if abs(Double(step) / 10 - best.offset) > 1 { runnerUp = max(runnerUp, best.score) }
                best = (Double(step) / 10, score)
            } else if abs(Double(step) / 10 - best.offset) > 1 {
                runnerUp = max(runnerUp, score)
            }
        }
        guard best.score >= referenceStarts.count / 2, best.score * 2 >= runnerUp * 3
        else { return nil }
        return best.offset
    }

    /// Applies a correlated offset. Already in sync leaves the file and playback exactly
    /// as they are. Otherwise the file is shifted and, for an embedded reference, checked
    /// once more against fresh cues; corrections are capped so playback cannot reload in
    /// a loop.
    private func applyAutoSyncOffset(_ offset: Double, verifyAgain: Bool) {
        guard abs(offset) >= 0.3, autoSyncCorrections < 2 else {
            autoSyncPending = false
            return
        }
        autoSyncCorrections += 1
        autoSyncExternalStarts = autoSyncExternalStarts.map { max(0, $0 + offset) }
        autoSyncReferenceStarts = []
        if verifyAgain {
            autoSyncDeadline = Date().addingTimeInterval(240)
        } else {
            autoSyncPending = false
        }
        shiftSubtitles(by: offset)
    }

    /// Fetches a timing reference from OpenSubtitles: the same title/episode in another
    /// language, English first, purely for its cue starts. The person's subtitles are
    /// never replaced; the reference file is deleted once parsed. A reference that does
    /// not correlate clearly (a different release can segment cues differently) falls
    /// through to the next result, then the next language, before giving up silently —
    /// only when no reference exists anywhere are the subtitles left as they are.
    private func startAutoSyncReferenceFetch() {
        guard !autoSyncReferenceTried, autoSyncReferenceTask == nil, !stopped,
            let media
        else {
            autoSyncPending = false
            return
        }
        autoSyncReferenceTried = true
        autoSyncDeadline = Date().addingTimeInterval(240)
        let generation = autoSyncGeneration
        let videoID = subtitleVideoID
        let selected = String(autoSyncLanguage.lowercased().prefix(2))
        var languages = ["en", "ru"]
        if let preferred = UserDefaults.standard.string(forKey: "openSubtitlesLanguage") {
            languages.append(String(preferred.lowercased().prefix(2)))
        }
        languages.append("lt")
        languages = languages.filter { !$0.isEmpty && $0 != selected }
        var seen = Set<String>()
        languages = languages.filter { seen.insert($0).inserted }
        let externalStarts = autoSyncExternalStarts
        autoSyncReferenceTask = Task { [weak self] in
            let client = OpenSubtitlesClient()
            var downloads = 0
            for language in languages {
                guard !Task.isCancelled else { return }
                guard
                    let found = try? await client.search(
                        media: media, videoID: videoID, language: language)
                else { continue }
                for candidate in found.prefix(2) {
                    guard !Task.isCancelled, downloads < 4 else { break }
                    downloads += 1
                    guard let url = try? await client.download(candidate) else { continue }
                    let text = try? String(contentsOf: url, encoding: .utf8)
                    try? FileManager.default.removeItem(at: url)
                    guard let text else { continue }
                    let referenceStarts = Set(
                        Self.cueStarts(in: text).map { Int(($0 * 10).rounded()) })
                    guard
                        let offset = Self.correlatedOffset(
                            referenceStarts: referenceStarts, externalStarts: externalStarts)
                    else { continue }
                    guard let self, !self.stopped, self.autoSyncPending,
                        self.autoSyncGeneration == generation
                    else { return }
                    self.autoSyncReferenceTask = nil
                    // The whole file was correlated at once, so the offset is final;
                    // no second verification pass is needed.
                    self.applyAutoSyncOffset(offset, verifyAgain: false)
                    return
                }
            }
            guard let self, self.autoSyncGeneration == generation else { return }
            self.autoSyncReferenceTask = nil
            self.autoSyncPending = false
        }
    }

    /// Shifts the selected external subtitles earlier or later by rewriting their file's
    /// timestamps and loading again where playback stands, so the correction reaches the
    /// overlay here and the WebVTT rendition on an AirPlay receiver at the same time.
    /// Embedded tracks have no file to rewrite and are left alone.
    func shiftSubtitles(by delta: Double) {
        guard delta != 0, loaded, !isLive, !stopped,
            let external = externalSubtitles.last,
            let text = try? String(contentsOf: external.url, encoding: .utf8)
        else { return }
        let shifted = Self.shiftedTimestamps(in: text, by: delta)
        guard shifted != text,
            (try? shifted.write(to: external.url, atomically: true, encoding: .utf8)) != nil
        else { return }
        load(at: timeline.elapsed)
    }

    /// Moves every SRT/WebVTT cue time in `text` by `delta` seconds, never before zero.
    private static func shiftedTimestamps(in text: String, by delta: Double) -> String {
        let pattern = #"(\d{1,2}):(\d{2}):(\d{2})([,.])(\d{3})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        var result = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.reversed() {
            func group(_ index: Int) -> String {
                guard let range = Range(match.range(at: index), in: text) else { return "" }
                return String(text[range])
            }
            let seconds = Double(group(1))! * 3600 + Double(group(2))! * 60
                + Double(group(3))! + Double(group(5))! / 1000
            let moved = max(0, seconds + delta)
            let whole = Int(moved)
            let stamp = String(
                format: "%02d:%02d:%02d%@%03d", whole / 3600, (whole / 60) % 60, whole % 60,
                group(4), Int((moved - Double(whole)) * 1000))
            if let range = Range(match.range, in: result) {
                result.replaceSubrange(range, with: stamp)
            }
        }
        return result
    }

    func selectSubtitle(_ id: Int32) {
        guard id == -1 || subtitleTracks.contains(where: { $0.id == id }), !stopped else { return }
        // A hand pick supersedes automatic sync: its embedded reference track sits selected as
        // secondary, and picking that same stream as primary (or any other) while the secondary
        // drainer still holds it can leave the picked track decoding to nothing.
        if autoSyncPending || engine?.isSecondarySubtitleActive == true {
            autoSyncPending = false
            autoSyncGeneration += 1
            autoSyncReferenceTask?.cancel()
            autoSyncReferenceTask = nil
            engine?.clearSecondarySubtitle()
        }
        // Nothing may linger on the phone while the picture is on AirPlay.
        if airPlayActive, !showsOnExternalDisplay { activeSubtitleCues = [] }
        if id == -1 {
            engine?.clearSubtitle()
            picks.subtitles = .off
        } else {
            engine?.selectSubtitleTrack(index: Int(id))
            picks.subtitles = engine?.subtitleTracks.first { $0.id == Int(id) }.map { .track(Self.pick($0)) }
        }
        // A hand-picked embedded track (a stream's own "Transcribed" legible track, say)
        // never passes through a reload, so without this the native rendition was never
        // asked for: the phone overlay showed it and the AirPlay receiver never did.
        // Force the request even if it was already standing: the standing flag here can
        // outlive the engine session it was made on, and then nothing re-asks.
        nativeSubtitleRendering = false
        updateNativeSubtitleRendering()
        synchronize()
        // A legible selection made mid-cast may never reach an AirPlay receiver, the same
        // way an audio pick mid-cast changed nothing that could be heard. Loading again
        // where it stands applies the pick at load, before the receiver joins the item.
        if airPlayActive, !showsOnExternalDisplay, loaded, !isLive, id != -1 {
            load(at: timeline.elapsed)
        }
    }

    /// Removes a fetched or added subtitle track for good: its file is deleted and the stream
    /// loads again where it stands without it, so the WebVTT rendition an AirPlay receiver
    /// renders drops it too. Removing the selected track turns subtitles off; removing another
    /// keeps the current pick, reselected by name and language after the load. Embedded tracks
    /// are part of the stream and cannot be removed.
    func removeExternalSubtitle(_ id: Int32) {
        guard !stopped, let engine,
            subtitleTracks.contains(where: { $0.id == id && $0.isExternal })
        else { return }
        // External track numbers are the engine's base plus registration order, which is the
        // order they are declared in the load options, so the track's place among the external
        // tracks is its place in `externalSubtitles`.
        let externals = subtitleTracks.filter(\.isExternal).sorted { $0.id < $1.id }
        guard externals.count == externalSubtitles.count,
            let index = externals.firstIndex(where: { $0.id == id })
        else { return }
        let wasSelected = selectedSubtitle == id
        let wasSyncTarget = index == externalSubtitles.count - 1
        let removed = externalSubtitles.remove(at: index)
        downloadedSubtitles.removeAll { $0 == removed.url }
        try? FileManager.default.removeItem(at: removed.url)
        if wasSyncTarget, autoSyncPending {
            autoSyncPending = false
            autoSyncGeneration += 1
            autoSyncReferenceTask?.cancel()
            autoSyncReferenceTask = nil
            engine.clearSecondarySubtitle()
        }
        if wasSelected {
            picks.subtitles = .off
            engine.clearSubtitle()
            activeSubtitleCues = []
            selectedSubtitle = -1
        }
        // Show the removal at once. External tracks after the removed one are renumbered by
        // the reload, so their numbers here shift down to match what the engine will report.
        subtitleTracks = subtitleTracks.compactMap { other in
            guard other.id != id else { return nil }
            guard other.isExternal, other.id > id else { return other }
            return PlaybackTrack(id: other.id - 1, name: other.name, isExternal: true)
        }
        if !wasSelected, selectedSubtitle > id,
            subtitleTracks.contains(where: { $0.id == selectedSubtitle - 1 && $0.isExternal })
        {
            selectedSubtitle -= 1
        }
        if loaded, !isLive {
            removingExternalSubtitle = true
            load(at: timeline.elapsed)
        } else {
            // Not loaded (or live, where fetched subtitles are not offered): the track is
            // already out of the load options, so it stays gone from the next load on.
            updateNativeSubtitleRendering()
        }
    }

    func setSpeed(_ value: Float) {
        guard PlaybackSpeed.values.contains(value), !stopped else { return }
        speed = value
        picks.speed = value
        applyPlaybackRate()
    }

    func beginBoost() {
        guard loaded, !stopped, error == nil, wantsPlayback, isPlaying,
            !isBuffering, !hasEnded, !isBoosting
        else { return }
        isBoosting = true
        applyPlaybackRate()
    }

    func endBoost() {
        guard isBoosting else { return }
        isBoosting = false
        if !stopped, error == nil { applyPlaybackRate() }
    }

    private func applyPlaybackRate() {
        guard loaded, !stopped, !hasEnded, error == nil else { return }
        engine?.setRate(isBoosting ? PlaybackSpeed.boost : speed)
        nowPlaying?.update()
    }

    func setFill(_ fill: Bool) {
        guard !stopped else { return }
        fillsScreen = fill
        engine?.videoGravity = fill ? .resizeAspectFill : .resizeAspect
    }

    // MARK: - Other screens

    /// The video is on another screen, by AirPlay or by cable, so picture in picture has nothing to show.
    var externalPlaybackActive: Bool { showsOnExternalDisplay || airPlayActive }

    private var airPlayActive: Bool { engine?.currentAVPlayer?.isExternalPlaybackActive == true }

    /// Moves the picture to a view on an external screen. Unbinding it returns the picture here.
    func attachExternal(_ surface: AetherPlayerView) {
        guard !stopped, let engine else { return }
        externalSurface = surface
        engine.bind(view: surface)
        showsOnExternalDisplay = true
        updateExternalScreen()
    }

    func detachExternal(_ surface: AetherPlayerView) {
        guard externalSurface === surface else { return }
        externalSurface = nil
        engine?.unbind(view: surface)
        showsOnExternalDisplay = false
        updateExternalScreen()
    }

    private func adoptPlayer(_ player: AVPlayer?) {
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        guard let player else {
            updateExternalScreen()
            return
        }
        player.allowsExternalPlayback = true
        player.usesExternalPlaybackWhileExternalScreenIsActive = true
        externalPlaybackObservation = player.observe(\.isExternalPlaybackActive) { [weak self] _, _ in
            Task { @MainActor in self?.updateExternalScreen() }
        }
        updateExternalScreen()
    }

    /// Hands the selected subtitles to AVPlayer's WebVTT rendition from the moment they are
    /// selected, so the legible selection is already active when Picture in Picture or an
    /// AirPlay receiver joins. There is no mirrored fallback switch: toggling it broke the
    /// native selection mid-cast, and reselecting the track was the only way back. The
    /// overlay stands down while the rendition is drawn, in `synchronizePicture`, so they
    /// are never drawn twice.
    private func updateNativeSubtitleRendering() {
        let wanted = !stopped && engine?.activeSubtitleTrackIndex != nil
        guard wanted != nativeSubtitleRendering else { return }
        nativeSubtitleRendering = wanted
        engine?.setNativeSubtitleRendering(wanted)
    }

    /// Names the screen now showing the video, from the audio route that goes with it.
    private func updateExternalScreen() {
        // The picture just left this screen (or came back): no cue may stay frozen on the
        // phone, and the rendition request is made again for the receiver that just joined.
        // A cable display keeps the overlay cues, drawn on that screen instead of this one.
        if airPlayActive, !showsOnExternalDisplay {
            if !activeSubtitleCues.isEmpty { activeSubtitleCues = [] }
            nativeSubtitleRendering = false
        }
        updateNativeSubtitleRendering()
        guard !stopped, externalPlaybackActive else {
            if externalScreen != nil { externalScreen = nil }
            // Back on the phone: repopulate the overlay with the cues due now.
            synchronize()
            return
        }
        let output = AVAudioSession.sharedInstance().currentRoute.outputs.first {
            $0.portType == .airPlay || $0.portType == .HDMI
        }
        let name =
            output.map { $0.portType == .HDMI ? "External Display" : $0.portName } ?? "External Display"
        if externalScreen != name { externalScreen = name }
    }

    // MARK: - Picture in Picture and the background

    func setPictureInPicture(_ active: Bool) { engine?.pictureInPictureActive = active }

    /// Pauses because the app left the screen with no Picture in Picture to carry on in.
    func pauseForBackground() {
        guard !stopped else { return }
        let playing = wantsPlayback && !hasEnded && error == nil
        pause()
        resumesOnReturn = playing
    }

    func enteredBackground() {
        guard !stopped else { return }
        synchronize()
        reportProgress(force: true)
        // Keeps the engine pipeline alive off screen, so playback runs in the background
        // until the user stops it, with or without AirPlay or Picture in Picture.
        engine?.pictureInPictureActive = true
        pictureInPicture.enteredBackground()
    }

    func enteredForeground() {
        guard !stopped else { return }
        if pictureInPictureState == .inactive { engine?.pictureInPictureActive = false }
        pictureInPicture.enteredForeground()
        // A video left paused in the background has its picture released by the engine after a short
        // while, to spare the system's decoders. It's rebuilt now, still paused, so the picture,
        // scrubbing and the play button are all ready when the player is seen again.
        // One still opening has no position of its own yet; the engine settles it once it opens.
        if let engine, loaded, error == nil, recoveryTask == nil, engine.needsForegroundVideoRestore {
            load(at: timeline.elapsed, restoring: true)
        }
        // Carry on where it was, as it was paused only because the app went away.
        if resumesOnReturn {
            resumesOnReturn = false
            if error == nil, !isPlaying { togglePlayback() }
        }
        synchronize()
    }

    func restorePictureInPicturePresentation(completion: @escaping @MainActor (Bool) -> Void) {
        guard !stopped, let restorePresentation else {
            completion(false)
            return
        }
        restorePresentation(completion)
    }

    func skipFromPictureInPicture(seconds: Double) async {
        guard !stopped, error == nil else { return }
        skip(seconds: seconds)
        await seekTask?.value
    }

    // MARK: - Closing

    func stop() {
        guard !stopped else { return }
        reportProgress(force: true)
        reportScrobble(finishing: true)
        stopped = true
        isBoosting = false
        wantsPlayback = false
        isPlaying = false
        cancelWork()
        releaseEngine()
        ScreenAwake.set(idleTimerID, active: false)
    }

    private func cancelWork() {
        loadTask?.cancel()
        loadTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        seekTask?.cancel()
        seekTask = nil
        autoSyncReferenceTask?.cancel()
        autoSyncReferenceTask = nil
        spaceWatch?.cancel()
        spaceWatch = nil
        systemAudio.reset()
        subscriptions.removeAll()
        audioWatcher = nil
    }

    private func releaseEngine() {
        externalPlaybackObservation?.invalidate()
        externalPlaybackObservation = nil
        externalSurface = nil
        showsOnExternalDisplay = false
        externalScreen = nil
        nowPlaying?.invalidate()
        nowPlaying = nil
        let engine = engine
        let lease = audioSessionLease
        let subtitles = downloadedSubtitles
        downloadedSubtitles.removeAll()
        // Their files go with the engine, so a retry must not declare tracks that no longer exist.
        externalSubtitles.removeAll()
        nativeSubtitleRendering = false
        self.engine = nil
        audioSessionLease = nil
        pictureInPicture.invalidate {
            engine?.stop()
            StreamingCacheFiles.clearAfterVideo()
            for url in subtitles { try? FileManager.default.removeItem(at: url) }
            if let lease, PlaybackAudioOwnership.release(lease) {
                DownloadKeepAlive.shared.videoClosed()
            }
        }
    }

    // MARK: - Following the engine

    /// Copies the engine's state to what is published here.
    ///
    /// Observation tells the views on every assignment, equal or not, and this runs several times a
    /// second. So everything goes through `update`, which leaves a value alone when it hasn't changed.
    private func synchronize() {
        guard let engine, !stopped, error == nil else { return }
        if case .error = engine.state {
            recover()
            return
        }
        synchronizePlayback(engine)
        synchronizeTracks(engine)
        synchronizePicture(engine)
        updateNativeSubtitleRendering()
        if hasEnded {
            wantsPlayback = false
            isBoosting = false
            applyPlaybackRate()
        }
        ScreenAwake.set(idleTimerID, active: isPlaying)
        pictureInPicture.configure(owner: self)
        reportProgress(force: hasEnded)
        reportScrobble()
        nowPlaying?.update()
    }

    private func update<Value: Equatable>(
        _ property: ReferenceWritableKeyPath<AetherPlaybackController, Value>, to value: Value
    ) {
        if self[keyPath: property] != value { self[keyPath: property] = value }
    }

    private func synchronizePlayback(_ engine: AetherEngine) {
        update(\.hasEnded, to: engine.state == .ended)
        if engine.duration > 0 { knownDuration = max(knownDuration, engine.duration) }
        update(
            \.timeline,
            to: PlaybackTimeline(
                elapsed: engine.isSeeking ? engine.seekTarget ?? engine.currentTime : engine.currentTime,
                duration: max(engine.duration, knownDuration),
                isSeekable: engine.canSeek || (knownDuration > 0 && !isLive)
                    || (hasEnded && timeline.isSeekable)))
        if !engine.isSeeking { recovery.played(to: timeline.elapsed) }
        update(\.isBuffering, to: engine.isBuffering || (!engine.isSessionReady && !hasEnded))
        if !isBuffering { update(\.hasPicture, to: true) }
        update(\.isPlaying, to: engine.state == .playing || (engine.state == .seeking && wantsPlayback))
        // Playback the system resumed itself (the Picture in Picture window, the lock screen, the end of
        // an interruption) never passes through togglePlayback, and hold for 2× is refused until it's set.
        if engine.state == .playing { wantsPlayback = true }
    }

    private func synchronizeTracks(_ engine: AetherEngine) {
        if engine.videoRoute == .remoteBypass {
            if let item = engine.currentAVPlayer?.currentItem {
                systemAudio.follow(item, picked: picks.audio) { [weak self] in self?.synchronize() }
                update(\.audioTracks, to: systemAudio.tracks)
                update(\.selectedAudio, to: systemAudio.selected)
            }
        } else {
            update(\.audioTracks, to: engine.audioTracks.compactMap(Self.track))
            update(\.selectedAudio, to: Self.trackID(engine.activeAudioTrackIndex))
        }
        if !removingExternalSubtitle {
            update(\.subtitleTracks, to: engine.subtitleTracks.compactMap(Self.track))
            update(\.selectedSubtitle, to: Self.trackID(engine.activeSubtitleTrackIndex))
        }
        update(
            \.chapters,
            to: engine.mediaChapters.map {
                VideoChapter(
                    name: $0.name, startSeconds: $0.startSeconds,
                    endSeconds: $0.startSeconds + $0.durationSeconds)
            })
    }

    private func synchronizePicture(_ engine: AetherEngine) {
        let time = engine.sourceTime
        // On the remote-bypass route AVPlayer renders an embedded legible track itself, so the
        // overlay would draw it a second time. An external track is not in that legible group,
        // though: its cues only exist here, and dropping them left the track listed with no text.
        let activeTrack = engine.subtitleTracks.first { $0.id == engine.activeSubtitleTrackIndex }
        let activeIsExternal = activeTrack?.isExternal == true
        // A bitmap track has no WebVTT rendition, and the software route has no AVPlayer layer
        // to draw one in, so both keep the overlay even while native rendering is asked for.
        // The same goes for any codec the engine does not convert to a rendition (CEA-708,
        // unknown text codecs): asking for native rendering there is a no-op in the engine,
        // and suppressing the overlay on that assumption left such a track — a stream's own
        // "Translated" track, say — showing nowhere, neither here nor on a receiver.
        let renditionCodecs: Set<String> = [
            "subrip", "srt", "ass", "ssa", "webvtt", "mov_text", "text",
        ]
        let renditionDrawn =
            nativeSubtitleRendering && engine.videoRoute != .software
            && engine.videoRoute != .audio
            && (activeIsExternal
                || (activeTrack.map { renditionCodecs.contains($0.codec) } ?? false))
        // While the picture is on AirPlay the phone shows no subtitles at all, whatever the
        // track: the receiver draws the rendition, and any cue left here froze on screen
        // when tracks were toggled mid-cast. A cable display is the opposite — the cues are
        // drawn on that screen, so they stay; only this screen's surface stands down.
        let onAirPlay = airPlayActive && !showsOnExternalDisplay
        let cues =
            onAirPlay || renditionDrawn
            || (engine.videoRoute == .remoteBypass && !activeIsExternal)
            ? [] : engine.subtitleCues.filter { $0.startTime <= time && time < $0.endTime }
        if cues.map(\.id) != activeSubtitleCues.map(\.id) { activeSubtitleCues = cues }
        updateAutoSync(engine)
        guard engine.sourceVideoHeight > 0 else { return }
        update(
            \.videoAspect,
            to: CGFloat(engine.sourceVideoWidth) * CGFloat(engine.sourceVideoPixelAspectRatio)
                / CGFloat(engine.sourceVideoHeight))
    }

    private static func track(_ value: TrackInfo) -> PlaybackTrack? {
        guard let id = Int32(exactly: value.id) else { return nil }
        return PlaybackTrack(id: id, name: value.name, isExternal: value.isExternal)
    }

    private static func pick(_ track: TrackInfo) -> PlaybackPicks.Track {
        PlaybackPicks.Track(language: track.language, name: track.name)
    }

    /// The engine's track number as used here, where -1 is none.
    private static func trackID(_ index: Int?) -> Int32 {
        index.flatMap(Int32.init(exactly:)) ?? -1
    }

    // MARK: - Reporting

    /// While a jump is still loading only `force` reports, with where it goes to: closed there, the video is
    /// picked up from the new place and not the old.
    private func reportProgress(force: Bool) {
        guard let onProgress, let engine, !stopped, !engine.isLive else { return }
        var timeline = timeline
        if !loaded || engine.isSeeking {
            guard force, let target = loaded ? engine.seekTarget : pendingSeek else { return }
            timeline = PlaybackTimeline(elapsed: target, duration: timeline.duration, isSeekable: true)
        }
        guard timeline.isSeekable, timeline.duration > 0, timeline.elapsed >= 5 || hasEnded else { return }
        if let update = progressReporter.checkpoint(
            timeline: timeline, ended: hasEnded, force: force, now: clock)
        {
            onProgress(update)
        }
    }

    private func reportScrobble(finishing: Bool = false) {
        guard let onScrobble, !stopped, !isLive else { return }
        if loaded, engine?.isSeeking != true, timeline.duration > 0 {
            let sample = TraktPlaybackSample(
                elapsed: timeline.elapsed, duration: timeline.duration,
                playing: isPlaying, buffering: isBuffering, ended: hasEnded)
            if let event = scrobbleReporter.update(sample) { onScrobble(event) }
        }
        // Closing during a seek still ends the previous valid watching session.
        if finishing, let event = scrobbleReporter.finish() { onScrobble(event) }
    }

    // MARK: - Failing and recovering

    /// Reopens a stream that stopped mid-playback where it was, after a short wait, showing it as
    /// buffering meanwhile. Shows the failure if the stream never played, can't pick up where it
    /// was, or has used up its tries.
    private func recover() {
        guard recoveryTask == nil, !stopped, error == nil else { return }
        // A video carries on where it was; a live stream picks up wherever it is now.
        guard isLive || timeline.isSeekable, let delay = recovery.nextDelay() else {
            failPlayback()
            return
        }
        loadTask?.cancel()
        seekTask?.cancel()
        loaded = false
        isBoosting = false
        isPlaying = false
        isBuffering = true
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopped else { return }
            self.recoveryTask = nil
            self.load(at: self.isLive ? 0 : self.timeline.elapsed, restoring: true)
        }
    }

    /// Fails with the engine's own reason, read before the engine is let go.
    private func failPlayback() {
        failure = PlaybackFailure(engine?.errorInfo)
        fail(failure.message)
    }

    private func fail(_ message: String) {
        guard !stopped, error == nil else { return }
        reportProgress(force: true)
        reportScrobble(finishing: true)
        error = message
        isPlaying = false
        isBuffering = false
        isBoosting = false
        wantsPlayback = false
        cancelWork()
        releaseEngine()
        ScreenAwake.set(idleTimerID, active: false)
    }

    // MARK: - Other sounds

    private func audioSessionChanged(_ change: AudioSessionWatcher.Change) {
        guard !stopped else { return }
        switch change {
        case .lost(let isInterruption):
            resumesAfterInterruption = isInterruption && (isPlaying || wantsPlayback)
            if let audioSessionLease { _ = PlaybackAudioOwnership.release(audioSessionLease) }
            audioSessionLease = nil
            pause()
        case .interruptionEnded(let shouldResume):
            let resumes = resumesAfterInterruption && shouldResume
            resumesAfterInterruption = false
            guard resumes, !isPlaying else { return }
            // Background playback is the point: an interruption ending resumes it where it
            // was, on screen or off, until the user stops it.
            togglePlayback()
        case .outputRemoved:
            pause()
        case .routeChanged:
            // The screen's name comes with the route, which can settle after the video moves.
            updateExternalScreen()
        }
    }
}

extension LoadOptions {
    fileprivate mutating func keep(_ plan: StreamingCache.Plan) {
        forwardBufferSegments = plan.segmentsAhead
        sessionCacheByteBudget = plan.bytes
    }
}
