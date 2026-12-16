import SwiftUI
import AVFoundation
import Combine

/// Count time actually played. Pauses, buffering and dragging the playhead add no listening time.
struct ListeningProgress {
    private var position = 0.0
    private var heard = 0.0
    private var recorded = false

    mutating func seek(to time: Double) { position = time }

    var isEarlySkip: Bool { !recorded && heard < 10 }

    mutating func advance(to time: Double, duration: Double, playing: Bool) -> Bool {
        defer { position = time }
        let delta = time - position
        guard playing, !recorded, delta > 0, delta < 1 else { return false }
        heard += delta
        guard heard >= (duration > 0 ? min(10, duration * 0.75) : 10) else { return false }
        recorded = true
        return true
    }
}

struct PreferredPair: Codable, Identifiable, Equatable {
    let score: Hymn
    let original: Bool
    let recording: Hymn
    let backing: Bool
    var id: Int { recording.id }
    func includes(_ song: Hymn) -> Bool { score.id == song.id || recording.id == song.id }
}

private struct PreparedRecording {
    let source: PublicAudioSource
    let transfer: AudioTransfer?
}

/// Progress changes are local to the scrubber and synchronized lyrics.
@MainActor
final class PlaybackTimeline: ObservableObject {
    @Published fileprivate(set) var elapsed: TimeInterval = 0
    @Published fileprivate(set) var duration: TimeInterval = 0
}

@MainActor
final class HymnPlayer: NSObject, ObservableObject {
    @Published private(set) var song: Hymn?
    @Published var isPlaying = false
    @Published var isBuffering = false
    let timeline = PlaybackTimeline()
    var elapsed: TimeInterval {
        get { timeline.elapsed }
        set { if newValue != timeline.elapsed { timeline.elapsed = newValue } }
    }
    var duration: TimeInterval {
        get { timeline.duration }
        set { if newValue != timeline.duration { timeline.duration = newValue } }
    }
    @Published var volume: Double = 0.65 { didSet { audio?.volume = Float(volume) } }
    @Published var repeatOne = false { didSet { if repeatOne { cancelPreload() } } }
    @Published var shuffled = false {
        didSet { if oldValue != shuffled { arrangeQueue() } }
    }
    @Published var backing = false
    @Published var failure: String?
    @Published var downloading = false
    @Published var downloadStatus = ""
    @Published private(set) var unavailableRecordings:Set<String> = []
    var automaticDownloads = true { didSet { if !automaticDownloads { cancelPreload() } } }
    var preloadEnabled = true { didSet { if !preloadEnabled { cancelPreload() } } }
    private var preloadTask: Task<PreparedRecording?, Never>?
    private var preloadBacking = false
    @Published private(set) var preloadingID: Int?
    @Published private(set) var radioTitle: String?
    private var previousRadioSongs: [Hymn] = []
    private var waitingForNext = false
    private var failures = 0
    var preferredPairs: [Int: PreferredPair] = [:]
    var onRadioAdvance: (() -> Void)?
    var onFeedback: ((Hymn, Bool) -> Void)?
    var downloader: AudioDownloads?
    var onDownloaded: (() -> Void)?
    var onListened: ((Hymn) -> Void)?
    private var listening = ListeningProgress()
    private var downloadWork:Task<Void,Never>?
    private var transfer:AudioTransfer?
    private var wantsPlayback = false
    private var audio: AVPlayer?
    private var progressObserver: AnyCancellable?
    private var playbackObserver: AnyCancellable?
    private var finished:AnyCancellable?
    @Published private(set) var queue: [Hymn] = [] {
        didSet {
            if let preloadingID, queue.dropFirst().first?.id != preloadingID && queue.first?.id != preloadingID {
                cancelPreload()
            }
        }
    }
    private var orderedQueue: [Hymn] = []
    private(set) var localQueue = false
    var database: HymnDatabase?
    var onSelection: ((Hymn) -> Void)?
    var onModeChange: (() -> Void)?

    private func observePlayback(_ player: AVPlayer, item: AVPlayerItem) {
        playbackObserver = player.publisher(for: \.timeControlStatus)
            .combineLatest(item.publisher(for: \.status))
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player, weak item] _ in
                guard let self, let player, self.audio === player, let item, player.currentItem === item else { return }
                if item.status == .failed {
                    self.handleFailure("音频暂时无法播放，请重试。")
                    return
                }
                let buffering = self.wantsPlayback && player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                let playing = self.wantsPlayback && (player.timeControlStatus != .paused || item.status == .unknown)
                if self.isBuffering != buffering { self.isBuffering = buffering }
                if self.isPlaying != playing { self.isPlaying = playing }
                if item.duration.seconds.isFinite { self.duration = item.duration.seconds }
            }
        let interval = CMTime(seconds: 0.2, preferredTimescale: 600)
        let token = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self, weak player, weak item] time in
            MainActor.assumeIsolated {
                guard let self, let player, self.audio === player, let item, player.currentItem === item,
                      time.seconds.isFinite else { return }
                self.elapsed = time.seconds
                if item.duration.seconds.isFinite { self.duration = item.duration.seconds }
                let playing = player.timeControlStatus == .playing
                if self.listening.advance(to: self.elapsed, duration: self.duration, playing: playing), let song = self.song {
                    self.failures = 0
                    self.onListened?(song)
                }
                if playing { self.prepareUpcoming() }
            }
        }
        progressObserver = AnyCancellable { player.removeTimeObserver(token) }
    }

    func stop() {
        waitingForNext = false
        cancelPreload()
        downloadWork?.cancel(); downloadWork=nil
        progressObserver = nil
        playbackObserver = nil
        audio?.pause(); audio=nil; finished=nil
        transfer?.cancel(); transfer=nil
        listening = ListeningProgress()
        database?.audioCache.protect(nil)
        wantsPlayback=false; isPlaying=false; isBuffering=false; downloading=false
    }

    func resetLibrary() {
        endRadio()
        preferredPairs.removeAll()
        stop()
        song = nil
        queue = []
        orderedQueue = []
        localQueue = false
        unavailableRecordings = []
        elapsed = 0
        duration = 0
        downloadStatus = ""
    }

    func select(_ hymn: Hymn, play: Bool = false, queue: [Hymn]? = nil, localOnly: Bool = false) {
        waitingForNext = false
        let pair = preference(for: hymn, localOnly: queue == nil ? localQueue : localOnly)
        let chosen = pair?.recording ?? hymn
        if let queue {
            endRadio()
            let resolved = preferredPairs.isEmpty ? queue : queue.map { preference(for: $0, localOnly: localOnly)?.recording ?? $0 }
            setQueue(resolved, startingAt: chosen, localOnly: localOnly)
        } else if radioTitle != nil, let index = self.queue.firstIndex(where: { $0.id == chosen.id }) {
            previousRadioSongs = Array((previousRadioSongs + self.queue.prefix(index)).suffix(24))
            self.queue = Array(self.queue.dropFirst(index))
            orderedQueue = self.queue
        } else {
            rotateQueue(to: chosen)
        }
        load(chosen, play: play, backing: pair?.backing ?? false)
        onSelection?(chosen)
        if radioTitle != nil { onRadioAdvance?() }
    }

    func preference(for song: Hymn, localOnly: Bool) -> PreferredPair? {
        guard let pair = preferredPairs[song.id], pair.includes(song) else { return nil }
        return available(pair.recording, backing: pair.backing, localOnly: localOnly) ? pair : nil
    }

    private func cancelPreload() {
        preloadTask?.cancel()
        preloadTask = nil
        preloadingID = nil
    }

    // Only prepare the immediate successor. Ownership passes to the foreground
    // download on a matching transition, including an unfinished transfer.
    func prepareUpcoming() {
        guard preloadEnabled, automaticDownloads, !localQueue, !repeatOne, !downloading,
              wantsPlayback, duration > 0, duration - elapsed <= min(25, duration / 3),
              let queued = queue.dropFirst().first, let database, let downloader else { return }
        let pair = preference(for: queued, localOnly: false)
        let next = pair?.recording ?? queued
        let backing = pair?.backing ?? false
        if next.id == preloadingID && preloadBacking == backing { return }
        cancelPreload()
        guard database.audioURL(next, backing: backing) == nil,
              available(next, backing: backing, localOnly: false) else { return }
        preloadingID = next.id
        preloadBacking = backing
        preloadTask = Task(priority: .utility) {
            do {
                let meta = database.metadata(next)
                let source = try await downloader.resolve(next, backing: backing, metadata: meta)
                try Task.checkCancellation()
                if database.audioCache.track(source: source.audio, backing: backing) == nil {
                    if let transfer = try await downloader.begin(source) {
                        return PreparedRecording(source: source, transfer: transfer)
                    }
                    _ = try await downloader.fetch(next, backing: backing, cache: database.audioCache,
                                                   metadata: meta, afterStreamAttempt: source)
                }
                return PreparedRecording(source: source, transfer: nil)
            } catch { return nil }
        }
    }

    func startRadio(_ songs: [Hymn], title: String, localOnly: Bool) {
        guard let first = songs.first else { return }
        repeatOne = false
        select(first, play: true, queue: songs, localOnly: localOnly)
        radioTitle = title
        onRadioAdvance?()
    }

    func endRadio() {
        waitingForNext = false
        radioTitle = nil
        previousRadioSongs.removeAll()
        failures = 0
    }

    func appendRadio(_ songs: [Hymn]) {
        guard radioTitle != nil else { return }
        var ids = Set(queue.map(\.id))
        let more = songs.map { preference(for: $0, localOnly: localQueue)?.recording ?? $0 }
            .filter { ids.insert($0.id).inserted && canPlay($0, localOnly: localQueue) }
        orderedQueue += more
        queue += more
    }

    // A skip or end notification can beat the asynchronous refill. Consume the
    // pending transition exactly once, with the user's current pause state.
    func finishRadioRefill(requestedFor original: [Hymn]) {
        guard waitingForNext, radioTitle != nil else { return }
        if let next = queue.dropFirst().first(where: { canPlay($0, localOnly: localQueue) }) {
            select(next, play: wantsPlayback)
        } else if queue != original {
            onRadioAdvance?()
        } else if let song, canPlay(song, localOnly: localQueue) {
            select(song, play: wantsPlayback)
        } else {
            stop()
            endRadio()
            failure = "当前电台暂时没有可播放的诗歌。"
        }
    }

    var radioExclusions: [Hymn] { previousRadioSongs + queue }

    private func handleFailure(_ reason: String) {
        let advance = radioTitle != nil && wantsPlayback && failures < 3 && queue.count > 1
        stop()
        if advance {
            failures += 1
            wantsPlayback = true
            skip(1, manual: false)
        } else { failure = reason }
    }

    /// Changing a recording leaves the open score and its key/version untouched.
    func chooseRecording(_ hymn: Hymn, backing: Bool = false, play: Bool = false, resetQueue: Bool = false) {
        if resetQueue {
            endRadio()
            setQueue([hymn], startingAt: hymn, localOnly: localQueue)
        } else if song?.id != hymn.id {
            let previous = song?.id
            orderedQueue.removeAll { $0.id == previous || $0.id == hymn.id }
            queue.removeAll { $0.id == previous || $0.id == hymn.id }
            orderedQueue.insert(hymn, at: 0)
            queue.insert(hymn, at: 0)
        }
        load(hymn, play: play || isPlaying || wantsPlayback, backing: backing)
    }

    private func load(_ hymn:Hymn,play:Bool,backing:Bool=false) {
        if play, downloading, song?.id == hymn.id, self.backing == backing {
            if !wantsPlayback { toggle() }
            return
        }
        let prepared = play && preloadingID == hymn.id && preloadBacking == backing ? preloadTask : nil
        if prepared != nil { preloadTask = nil }
        // Detach the old observers before switching items. Local skips can
        // reuse the output pipeline instead of starting a new player each time.
        let reusable = transfer == nil && audio?.status == .readyToPlay ? audio : nil
        stop(); song=hymn; elapsed=0; duration=0; self.backing=backing; failure=nil; downloadStatus=""
        if let url=database?.audioURL(hymn,backing:backing) {
            install(url, reusing: reusable)
            database?.audioCache.touch(hymn,backing:backing)
            downloadStatus="本地音频"; if play { toggle() }
        } else if play { ensureAudio(play:true, prepared: prepared) }
        // Browsing scores does not download every recording in the background.
    }

    private func install(_ url: URL, reusing existing: AVPlayer? = nil) {
        let item=AVPlayerItem(url:url)
        item.preferredForwardBufferDuration = url.isFileURL ? 8 : 2
        let player = existing ?? AVPlayer(playerItem: item)
        existing?.replaceCurrentItem(with: item)
        player.automaticallyWaitsToMinimizeStalling=true
        player.volume=Float(volume); audio=player
        observePlayback(player, item: item)
        if url.isFileURL { database?.audioCache.protect(url) }
        finished=NotificationCenter.default.publisher(for:.AVPlayerItemDidPlayToEndTime,object:item).sink { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                guard let self, let item, self.audio?.currentItem === item, self.wantsPlayback else { return }
                if let song = self.song { self.onFeedback?(song, true) }
                if self.repeatOne { self.listening = ListeningProgress(); self.seek(0); self.audio?.play() }
                else { self.skip(1, manual: false) }
            }
        }
    }

    var canRetryPlayback: Bool {
        guard let song, !wantsPlayback, !downloading, !waitingForNext else { return false }
        return available(song, backing: backing, localOnly: localQueue)
    }

    func toggle() {
        guard song != nil else { return }
        if waitingForNext {
            wantsPlayback.toggle()
            isBuffering = wantsPlayback
            return
        }
        if wantsPlayback {
            wantsPlayback=false; audio?.pause(); isPlaying=false; isBuffering=false
            return
        }
        wantsPlayback=true
        if let audio { audio.play(); isPlaying=true }
        else { ensureAudio(play:true) }
    }

    private func ensureAudio(play:Bool, prepared: Task<PreparedRecording?, Never>? = nil) {
        wantsPlayback=play
        guard !downloading,let song,let database,let downloader else { return }
        guard automaticDownloads && !localQueue else { failure="这首诗歌尚无本地音频，请导入音频或开启在线播放。"; wantsPlayback=false; return }
        let mode=backing
        downloading=true; downloadStatus="正在查找音源…"; failure=nil; isBuffering=play; isPlaying=play
        downloadWork=Task {
            do {
                let ready = await withTaskCancellationHandler(operation: { await prepared?.value }, onCancel: { prepared?.cancel() })
                try Task.checkCancellation()
                var source: PublicAudioSource
                if let ready { source = ready.source }
                else { source = try await downloader.resolve(song, backing: mode, metadata: database.metadata(song)) }
                try Task.checkCancellation()
                if let cached = try database.audioCache.reuse(source, for: song, backing: mode) {
                    self.install(cached)
                    self.downloading=false; self.downloadStatus="本地缓存"; self.onDownloaded?()
                    if self.wantsPlayback { self.audio?.play() }
                    return
                }
                let stream: AudioTransfer?
                if let staged = ready?.transfer, staged.snapshot()?.error == nil { stream = staged }
                else {
                    do { stream = try await downloader.begin(source) }
                    catch let error as AudioDownloadError {
                        source = try await downloader.refreshLink(source, song: song, backing: mode,
                                                                  metadata: database.metadata(song), error: error)
                        stream = try await downloader.begin(source)
                    }
                }
                if let stream {
                    guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { stream.cancel(); return }
                    self.transfer=stream
                    if let state=stream.snapshot(),state.total > 0 {
                        self.install(state.url)
                        self.downloadStatus="在线缓冲 · \(source.provider)"
                        if self.wantsPlayback { self.audio?.playImmediately(atRate: 1) }
                    }
                    let local=try await downloader.finish(stream,source:source,song:song,backing:mode,cache:database.audioCache)
                    guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { return }
                    if self.audio == nil { self.install(local); if self.wantsPlayback {self.audio?.play()} }
                    database.audioCache.protect(local)
                } else {
                    self.downloadStatus = "正在下载 · \(source.provider)"
                    let local = try await downloader.fetch(song, backing: mode, cache: database.audioCache,
                                                           metadata: database.metadata(song), afterStreamAttempt: source)
                    guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { return }
                    self.install(local); if self.wantsPlayback {self.audio?.play()}
                }
                self.downloading=false; self.downloadStatus="本地缓存 · \(source.provider)"; self.onDownloaded?()
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { return }
                if let error=error as? AudioDownloadError,case .unavailable=error {
                    self.unavailableRecordings.insert("\(song.id)-\(mode ? "backing" : "vocal")")
                }
                self.downloading=false; self.downloadStatus=error.localizedDescription
                if self.transfer?.snapshot()?.complete != true {
                    downloader.invalidateSource(song, backing: mode)
                    // Discard the failed loopback item so Play can start a fresh transfer.
                    self.handleFailure(error.localizedDescription)
                    return
                }
                self.failure=error.localizedDescription
            }
        }
    }

    func seek(_ time:Double) {
        guard let audio else {return}
        let target=min(max(0,time),max(duration,0))
        listening.seek(to: target)
        audio.seek(to:CMTime(seconds:target,preferredTimescale:600),toleranceBefore:.zero,toleranceAfter:CMTime(seconds:0.1,preferredTimescale:600))
        elapsed=target
    }
    func changeMode(_ useBacking:Bool) {
        guard backing != useBacking,let song else {return}
        let resume=wantsPlayback
        stop(); backing=useBacking; elapsed=0; duration=0; failure=nil
        downloadStatus=""
        // Different performances can have different timing; never carry the old position across.
        if let url=database?.audioURL(song,backing:useBacking) {
            install(url); wantsPlayback=resume; if resume {audio?.play()}
        } else if resume { ensureAudio(play:true) }
        onModeChange?()
    }
    func canPlay(_ song: Hymn, localOnly: Bool = false) -> Bool {
        preference(for: song, localOnly: localOnly) != nil || available(song, backing: false, localOnly: localOnly)
    }

    private func available(_ song: Hymn, backing: Bool, localOnly: Bool) -> Bool {
        let key = "\(song.id)-\(backing ? "backing" : "vocal")"
        if automaticDownloads && !localOnly && AudioDownloads.supports(song, backing: backing)
            && !unavailableRecordings.contains(key) { return true }
        return database?.audioURL(song, backing: backing) != nil
    }

    /// Both orders start at the current song, so the visible queue is the actual playback order.
    private func cycle(_ songs: [Hymn], from song: Hymn) -> [Hymn] {
        guard let index = songs.firstIndex(where: { $0.id == song.id }) else { return [song] + songs }
        return Array(songs[index...]) + songs[..<index]
    }

    private func rotateQueue(to song: Hymn) {
        orderedQueue = cycle(orderedQueue, from: song)
        queue = cycle(queue, from: song)
    }

    private func arrangeQueue() {
        if shuffled, let first = orderedQueue.first {
            queue = [first] + orderedQueue.dropFirst().shuffled()
        } else {
            queue = orderedQueue
        }
    }

    private func setQueue(_ songs: [Hymn], startingAt song: Hymn, localOnly: Bool = false) {
        localQueue = localOnly
        var seen = Set<Int>()
        orderedQueue = cycle(songs, from: song).filter {
            seen.insert($0.id).inserted && ($0.id == song.id || canPlay($0, localOnly: localOnly))
        }
        arrangeQueue()
    }

    func startStation(_ seed: Hymn, similar: [Hymn], localOnly: Bool) {
        endRadio()
        repeatOne = false
        let songs = [seed] + similar
        if song?.id == seed.id && !backing && (audio != nil || downloading) {
            setQueue(songs, startingAt: seed, localOnly: localOnly)
            if !wantsPlayback { toggle() }
        } else {
            select(seed, play: true, queue: songs, localOnly: localOnly)
        }
        radioTitle = "相似连播"
        onRadioAdvance?()
    }

    func removeFromQueue(_ item: Hymn) {
        guard item.id != song?.id else { return }
        orderedQueue.removeAll { $0.id == item.id }
        queue.removeAll { $0.id == item.id }
    }

    func enqueue(_ item: Hymn, next: Bool) {
        let item = preference(for: item, localOnly: localQueue)?.recording ?? item
        guard item.id != song?.id, canPlay(item, localOnly: localQueue) else { return }
        guard song != nil else { select(item, queue: [item]); return }
        removeFromQueue(item)
        orderedQueue.insert(item, at: next ? 1 : orderedQueue.count)
        queue.insert(item, at: next ? 1 : queue.count)
    }

    func skip(_ direction: Int, manual: Bool = true) {
        guard let song else { return }
        if radioTitle != nil {
            if direction < 0 {
                guard let previous = previousRadioSongs.popLast() else { return }
                queue.insert(previous, at: 0)
                select(previous, play: wantsPlayback)
                return
            }
            if manual && listening.isEarlySkip && wantsPlayback { onFeedback?(song, false) }
        }
        let others = queue.dropFirst()
        let eligible = { (item: Hymn) in self.canPlay(item, localOnly: self.localQueue) }
        let target = direction > 0 ? others.first(where: eligible) : others.last(where: eligible)
        if let target { select(target, play: wantsPlayback) }
        else if radioTitle != nil, let onRadioAdvance {
            if waitingForNext { return }
            waitingForNext = true
            audio?.pause()
            isBuffering = wantsPlayback
            queue = [song]
            orderedQueue = queue
            onRadioAdvance()
        }
        else if canPlay(song, localOnly: localQueue) { select(song, play: wantsPlayback) }
    }
    static func time(_ value:Double) -> String {
        guard value.isFinite else {return "0:00"}
        return String(format:"%d:%02d",Int(max(value,0))/60,Int(max(value,0))%60)
    }
}

enum Destination: Hashable {
    case listen, books, songs, favorites, recent, downloads, settings, book(Int)
    case discover, album(String), topic(String), recommendations, history
    var isDiscovery: Bool {
        switch self {
        case .discover, .album, .topic: return true
        default: return false
        }
    }
    var title: String {
        switch self {
        case .listen: return "现在聆听"
        case .recommendations: return "为你推荐"
        case .history: return "最近播放"
        case .discover: return "专辑与主题"
        case .album: return "专辑"
        case .topic: return "主题"
        case .books: return "歌本"
        case .songs: return "全部诗歌"
        case .favorites: return "喜爱的诗歌"
        case .recent: return "最近浏览"
        case .downloads: return "已下载"
        case .settings: return "设置"
        case .book: return "歌本"
        }
    }
}

private struct ListeningHistory: Codable {
    var playedIDs: [Int] = []
    var recommendedIDs: [Int]?
    var hiddenIDs: Set<Int> = []
    var skipped: [Int]?
    var completed: [Int]?
    var pairs: [PreferredPair]?
}

private struct SavedLibrary: Codable {
    var favorites: Set<Int> = []
    var recentIDs: [Int] = []
    var listeningByLibrary: [String: ListeningHistory]?
    var localMixOnly: Bool?
    var rootPath: String?
    var selectedBooks: [String]?
    var scoreAppearance:ScoreAppearance?
    var scorePaper:ScoreRGB?
    var scoreInk:ScoreRGB?
}

// A scrollback page is immutable. A compact snapshot lets the view recover
// the exact rows it showed without waiting for a catalog search to finish.
private struct RecommendationPage {
    static let size = 60
    let firstID: Int?
    private let compressed: NSData?
    private let fallback: [SongRecommendation]

    init(_ rows: [SongRecommendation]) {
        firstID = rows.first?.id
        let data = try? JSONEncoder().encode(rows)
        compressed = try? (data as NSData?)?.compressed(using: .lz4)
        fallback = compressed == nil ? rows : []
    }

    func expand() -> [SongRecommendation] {
        guard let compressed, let data = try? compressed.decompressed(using: .lz4),
              let rows = try? JSONDecoder().decode([SongRecommendation].self, from: data as Data)
        else { return fallback }
        return rows
    }
}

// Share immutable pages with the feed until playback reaches them. Refreshing
// the screen cannot reorder an existing station or trigger a database scan.
private struct RecommendationQueue {
    var pages: ArraySlice<RecommendationPage>
    var offset: Int
    var tail: ArraySlice<SongRecommendation>
    var included: Set<Int>

    mutating func nextBlock() -> [Hymn]? {
        let rows: ArraySlice<SongRecommendation>
        if let page = pages.popFirst() {
            rows = page.expand().dropFirst(offset)
            offset = 0
        } else {
            guard !tail.isEmpty else { return nil }
            rows = tail.prefix(RecommendationPage.size)
            tail = tail.dropFirst(rows.count)
        }
        return rows.compactMap { included.insert($0.id).inserted ? $0.song : nil }
    }
}

/// Group once per result set. The preferred recording can still change while the list is open.
struct SongListing {
    let songs: [Hymn]
    private(set) var first: [Hymn] = []
    private(set) var counts: [Int: Int] = [:]
    private(set) var alternatives: [(group: Int, row: Int)] = []

    init(_ songs: [Hymn]) {
        self.songs = songs
        var positions: [String: Int] = [:]
        for (row, song) in songs.enumerated() {
            guard !Task.isCancelled else { return }
            let base = song.versionTitle.base
            let title = base.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? base
            if let group = positions[title] {
                counts[group, default: 1] += 1
                alternatives.append((group, row))
            } else {
                positions[title] = first.count
                first.append(song)
            }
        }
    }
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var books: [HymnBook] = []
    @Published private(set) var listing = SongListing([])
    var songs: [Hymn] { listing.songs }
    @Published var recent: [Hymn] = []
    @Published private(set) var history: [Hymn] = []
    @Published private(set) var recommendations: [SongRecommendation] = []
    private var earlierRecommendations: [RecommendationPage] = []
    private var recalledPages: [Int: [SongRecommendation]] = [:]
    private var archivedCount: Int { earlierRecommendations.count * RecommendationPage.size }
    var recommendationCount: Int { archivedCount + recommendations.count }
    var firstRecommendationID: Int? { earlierRecommendations.first?.firstID ?? recommendations.first?.id }
    @Published private(set) var hiddenIDs = Set<Int>()
    @Published private(set) var preparingMix = false
    @Published private(set) var extendingMix = false
    @Published var localMixOnly = false {
        didSet {
            guard readyToPersist else { return }
            saved.localMixOnly = localMixOnly
            if mixIsLocal { endRadio() }
            persist()
            refreshRecommendations()
        }
    }
    @Published var downloads: [Hymn] = []
    @Published var favorites = Set<Int>()
    @Published var route: Destination = .listen
    @Published var versionSong: Hymn?
    @Published private(set) var pairs: [PreferredPair] = []
    @Published private(set) var startingRadio = false
    @Published var preloadNext = true {
        didSet {
            player.preloadEnabled = preloadNext
            if readyToPersist { UserDefaults.standard.set(preloadNext, forKey: "HymnalMusic.preloadNext") }
        }
    }
    @Published var search = ""
    @Published var loading = false
    @Published var loadError: String?
    @Published var message: String?
    @Published var selected: Hymn?
    @Published var lyrics = Lyrics(text: "", source: nil)
    @Published var detailMode = "歌谱"
    @Published var showReader = false
    @Published var showQueue = false
    @Published var inspector = false
    @Published var limit = 500
    @Published var theme = "跟随系统"
    @Published var lyricsSize: Double = 26
    @Published var scoreZoom: Double = 1
    @Published var scoreFit:ScoreFit = .page
    @Published var enhancedScore = false
    @Published var scoreAppearance:ScoreAppearance = .original {didSet {persist()}}
    @Published var scorePaper=ScoreRGB(0.97,0.94,0.86) {didSet {persist()}}
    @Published var scoreInk=ScoreRGB(0.15,0.19,0.24) {didSet {persist()}}
    @Published var useOriginalScore = false
    @Published var sameTitleVersions:[Hymn] = []
    @Published var combineTitles = true
    @Published var cacheLimitMB = 1000
    @Published var cacheBytes = 0
    @Published private(set) var scoreDownloadSongID:Int?
    @Published private(set) var scoreErrors:[Int:String] = [:]
    var fetchingScore:Bool {scoreDownloadSongID != nil && scoreDownloadSongID == selected?.id}
    @Published private(set) var unavailableScores:Set<Int> = []
    @Published var selectedBookNames = ["赞美之泉","灵栖清泉","小羊诗歌"]
    @Published var automaticLyrics = false
    @Published var automaticDownloads = true {
        didSet {
            player.automaticDownloads = automaticDownloads
            guard readyToPersist else { return }
            if !automaticDownloads { endRadio() }
            refreshRecommendations()
        }
    }
    @Published var cacheQuality: CacheQuality = .standard {
        didSet {
            guard readyToPersist else { return }
            downloader.quality = cacheQuality
            UserDefaults.standard.set(cacheQuality.rawValue, forKey: "HymnalMusic.cacheQuality")
        }
    }
    private(set) var database: HymnDatabase?
    let player = HymnPlayer()
    let alignment: LyricAlignment
    let downloader:AudioDownloads
    private var saved = SavedLibrary()
    private var playedIDs: [Int] = []
    private var recommendedIDs: [Int] = []
    private var quickOpeners = Set<Int>()
    private var skipped: [Int] = []
    private var completed: [Int] = []
    private var radioScene: ListeningScene?
    private var radioSeed: Hymn?
    private var recommendationQueue: RecommendationQueue?
    private var radioWork: Task<Void, Never>?
    private var recommender: SongRecommender?
    private var connectionWork: Task<Void, Never>?
    private var downloadsWork: Task<Void, Never>?
    private var pendingAudioChange = false
    private var mixWork: Task<Void, Never>?
    private var stationWork: Task<Void, Never>?
    private var searchWork: Task<Void,Never>?
    private var selectionWork: Task<Void,Never>?
    private var scoreWork:Task<Void,Never>?
    private var scoreRequestID:UUID?
    private var attemptedScores:Set<Int> = []
    private var subscriptions = Set<AnyCancellable>()
    private let stateURL: URL
    private var readyToPersist=false
    private static let stateIO = DispatchQueue(label: "HymnalMusic.state", qos: .utility)
    private var pendingSave: DispatchWorkItem?

    init(stateDirectory:URL? = nil,libraryRoot:URL? = nil,downloader injectedDownloader:AudioDownloads? = nil) {
        self.downloader=injectedDownloader ?? AudioDownloads()
        let directory = stateDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/HymnalMusic")
        alignment = LyricAlignment(cacheRoot:directory)
        stateURL = directory.appendingPathComponent("library.json")
        // A store reopened immediately after a change must see the last queued snapshot.
        if let data = Self.stateIO.sync(execute: { try? Data(contentsOf: stateURL) }),
           let state = try? JSONDecoder().decode(SavedLibrary.self, from: data) {
            saved = state
            favorites = state.favorites
        }
        localMixOnly = saved.localMixOnly ?? false
        selectedBookNames = saved.selectedBooks ?? ["赞美之泉","灵栖清泉","小羊诗歌"]
        scoreAppearance=saved.scoreAppearance ?? .original
        scorePaper=saved.scorePaper ?? ScoreRGB(0.97,0.94,0.86)
        scoreInk=saved.scoreInk ?? ScoreRGB(0.15,0.19,0.24)
        automaticLyrics = false
        automaticDownloads = UserDefaults.standard.object(forKey:"HymnalMusic.autoDownloads") as? Bool ?? true
        let previousCompression = UserDefaults.standard.object(forKey: "HymnalMusic.compressAudio") as? Bool ?? true
        let savedQuality = UserDefaults.standard.object(forKey: "HymnalMusic.cacheQuality") as? Int
        cacheQuality = savedQuality.flatMap(CacheQuality.init(rawValue:)) ?? (previousCompression ? .standard : .original)
        cacheLimitMB = UserDefaults.standard.object(forKey:"HymnalMusic.cacheLimitMB") as? Int ?? 1000
        player.automaticDownloads = automaticDownloads
        preloadNext = UserDefaults.standard.object(forKey: "HymnalMusic.preloadNext") as? Bool ?? true
        player.preloadEnabled = preloadNext
        downloader.quality = cacheQuality
        player.downloader = downloader
        player.onDownloaded = { [weak self] in
            guard let self else { return }
            self.refreshAlignment()
            self.refreshDownloads(audioChanged: self.mixIsLocal)
        }
        player.onListened = { [weak self] song in self?.recordListen(song) }
        player.$unavailableRecordings.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.refreshRecommendations() }
        }.store(in: &subscriptions)
        downloader.$status.sink { [weak self] status in self?.player.downloadStatus = status }.store(in:&subscriptions)
        theme = UserDefaults.standard.string(forKey: "HymnalMusic.appearance") ?? "跟随系统"
        player.onSelection = { [weak self] song in
            guard let self else { return }
            let pair = self.player.preference(for: song, localOnly: self.player.localQueue)
            self.didSelect(pair?.score ?? song)
            if let pair { self.useOriginalScore = pair.original }
        }
        player.onRadioAdvance = { [weak self] in self?.refillRadio() }
        player.onFeedback = { [weak self] song, finished in
            guard let self else { return }
            self.skipped.removeAll { $0 == song.id }
            if finished {
                self.completed = [song.id] + self.completed.prefix(19)
            } else {
                self.skipped = [song.id] + self.skipped.prefix(23)
            }
            self.persistListening()
        }
        player.onModeChange = { [weak self] in self?.refreshAlignment() }
        alignment.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in:&subscriptions)
        // Published delivers in willSet. Defer reads until the new value is stored.
        $search.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if !self.search.isEmpty { self.showReader = false }
                self.reload(debounce: !self.search.isEmpty)
            }
        }.store(in: &subscriptions)
        $route.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.limit = 500; self?.reload() }
        }.store(in: &subscriptions)
        readyToPersist=true
        connect(root:libraryRoot)
    }

    var totalSongs: Int { books.reduce(0) { $0 + $1.count } }
    var mixIsLocal: Bool { localMixOnly || !automaticDownloads }
    var canQuickPlay: Bool { loadError == nil && !preparingMix && !recommendations.isEmpty }
    var featuredBooks: [HymnBook] {
        selectedBookNames.compactMap { name in books.first { $0.name == name } }
    }
    var currentBook: HymnBook? { if case .book(let id) = route { return books.first { $0.id == id } }; return nil }
    var currentCollection: HymnCollection? {
        switch route {
        case .album(let id): return database?.albums.first { $0.id == id }
        case .topic(let tag): return database?.topics.first { $0.id == tag }
        default: return nil
        }
    }
    var hasCollections: Bool {
        guard let database else { return false }
        return !database.albums.isEmpty || !database.topics.isEmpty
    }
    var title: String { !search.isEmpty ? "搜索" : currentBook?.name ?? route.title }
    var colorScheme: ColorScheme? { theme == "浅色" ? .light : theme == "深色" ? .dark : nil }

    func connect(root: URL? = nil) {
        database?.audioCache.flushAccessTimes()
        downloadsWork?.cancel()
        pendingAudioChange = false
        searchWork?.cancel()
        endRadio()
        cancelScoreDownload()
        connectionWork?.cancel()
        mixWork?.cancel()
        preparingMix = false
        extendingMix = false
        stationWork?.cancel()
        attemptedScores=[];scoreErrors=[:];unavailableScores=[]
        let location = root ?? saved.rootPath.map { URL(fileURLWithPath:$0) } ?? HymnDatabase.defaultRoot
        loading = true; loadError = nil
        connectionWork = Task {
            do {
                let database = try await Task.detached(priority:.userInitiated) { try HymnDatabase(root: location) }.value
                let retainedIDs = saved.recentIDs
                let data = await Task.detached(priority:.userInitiated) {
                    (database.books(), database.recent(), database.downloadedSongs(), database.songs(ids: retainedIDs))
                }.value
                guard !Task.isCancelled else { return }
                if let previous = self.database, previous.root != database.root {
                    player.resetLibrary()
                    selected = nil
                    versionSong = nil
                }
                self.database = database; player.database = database
                if route.isDiscovery && currentCollection == nil {
                    route = hasCollections ? .discover : .listen
                }
                database.audioCache.limitBytes=cacheLimitMB * 1_000_000
                cacheBytes=database.audioCache.usedBytes
                books = data.0; recent = data.1; downloads = data.2
                let profile = saved.listeningByLibrary?[database.root.standardizedFileURL.path] ?? ListeningHistory()
                playedIDs = profile.playedIDs
                var seenRecommendations = Set<Int>()
                recommendedIDs = (profile.recommendedIDs ?? []).filter { seenRecommendations.insert($0).inserted }
                hiddenIDs = profile.hiddenIDs
                skipped = profile.skipped ?? []
                completed = profile.completed ?? []
                let savedPairs = profile.pairs ?? []
                let ids = Set(savedPairs.flatMap { [$0.score.id, $0.recording.id] })
                let found = database.songs(ids: Array(ids), limit: ids.count)
                let known = Dictionary(uniqueKeysWithValues: found.map { ($0.id, $0) })
                pairs = savedPairs.filter { known[$0.score.id] == $0.score && known[$0.recording.id] == $0.recording }
                updatePreferences()
                let playedSongs = database.songs(ids: Array(Set(playedIDs)), limit: playedIDs.count)
                let byID = Dictionary(uniqueKeysWithValues: playedSongs.map { ($0.id, $0) })
                var seen = Set<Int>()
                history = playedIDs.filter { seen.insert($0).inserted }.compactMap { byID[$0] }
                recommender = SongRecommender(database: database, books: featuredBooks)
                replaceRecommendations([])
                refreshRecommendations()
                if !retainedIDs.isEmpty {
                    let retained = data.3
                    let ordered = retainedIDs.compactMap { id in retained.first { $0.id == id } }
                    recent = ordered + recent.filter { song in !retainedIDs.contains(song.id) }
                }
                loading = false
                if root != nil { saved.rootPath = location.path; persist() }
                if selected == nil {
                    if let initial = recent.first ?? downloads.first { player.select(initial, queue:downloads) }
                } else { refreshAlignment() }
                reload()
            } catch {
                guard !Task.isCancelled else { return }
                loading = false
                loadError = error.localizedDescription
            }
        }
    }

    private func refreshDownloads(audioChanged: Bool = true) {
        guard let database else { return }
        let updateMix = audioChanged || pendingAudioChange
        pendingAudioChange = updateMix
        downloadsWork?.cancel()
        downloadsWork = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                (database.downloadedSongs(), database.audioCache.usedBytes)
            }.value
            guard !Task.isCancelled, let self, self.database === database else { return }
            self.pendingAudioChange = false
            if self.downloads != result.0 {
                self.downloads = result.0
                if self.route == .downloads && self.search.isEmpty { self.reload() }
            }
            if self.cacheBytes != result.1 { self.cacheBytes = result.1 }
            if updateMix { self.refreshRecommendations() }
        }
    }

    func reload(debounce: Bool = false) {
        searchWork?.cancel()
        guard let database else { return }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let collection = currentCollection?.songs ?? []
        let route = route; let ids = Array(favorites); let currentLimit = limit
        let localDownloads = downloads; let localRecent = recent; let localHistory = history
        searchWork = Task {
            if debounce { try? await Task.sleep(nanoseconds: 120_000_000) }
            guard !Task.isCancelled else { return }
            loading = true
            let work = Task.detached(priority: .userInitiated) {
                let rows: [Hymn]
                if !query.isEmpty {
                    rows = database.searchSongs(query)
                } else {
                    switch route {
                    case .book(let id): rows = database.songs(bookID:id, limit:currentLimit)
                    case .songs: rows = database.songs(limit:currentLimit)
                    case .favorites: rows = database.songs(ids:ids, limit:10000)
                    case .downloads: rows = localDownloads
                    case .recent: rows = localRecent
                    case .history: rows = localHistory
                    case .album, .topic: rows = collection
                    default: rows = []
                    }
                }
                return SongListing(rows)
            }
            let result = await withTaskCancellationHandler(operation: { await work.value }, onCancel: { work.cancel() })
            guard !Task.isCancelled else { return }
            listing = result
            loading = false
        }
    }

    func navigate(_ destination: Destination) { search = ""; route = destination; showReader = false }
    private var preferences: ListeningPreferences {
        ListeningPreferences(favorites: favorites, plays: playedIDs, hidden: hiddenIDs,
                             localOnly: mixIsLocal, unavailable: player.unavailableRecordings,
                             skipped: skipped, completed: completed, recommended: recommendedIDs)
    }

    private func persistListening() {
        guard let database else { return }
        if saved.listeningByLibrary == nil { saved.listeningByLibrary = [:] }
        saved.listeningByLibrary?[database.root.standardizedFileURL.path] = ListeningHistory(
            playedIDs: playedIDs, recommendedIDs: recommendedIDs, hiddenIDs: hiddenIDs,
            skipped: skipped, completed: completed, pairs: pairs
        )
        persist()
    }

    // Only accepted batches enter the rotation. Suggestions never count as listens.
    private func rememberRecommendations(_ songs: [Hymn]) {
        guard !songs.isEmpty else { return }
        var seen = Set<Int>()
        // One entry per catalog ID, newest last in a page. Once all eligible
        // songs have appeared, the oldest rotates back into the next page.
        let newest = songs.reversed().map(\.id).filter { seen.insert($0).inserted }
        recommendedIDs = newest + recommendedIDs.filter { !seen.contains($0) }
        persistListening()
    }

    private func recordListen(_ song: Hymn) {
        skipped.removeAll { $0 == song.id }
        playedIDs = [song.id] + playedIDs.prefix(99)
        history.removeAll { $0.id == song.id }
        history.insert(song, at: 0)
        let retained = Set(playedIDs)
        history.removeAll { !retained.contains($0.id) }
        persistListening()
        if route == .history { reload() }
        guard route != .recommendations else { return }
        if let title = player.radioTitle {
            // Advance the compact preview with playback. Generating a separate
            // page on every listen would consume songs the user never saw.
            let upcoming = player.queue.dropFirst().filter { !hiddenIDs.contains($0.id) }.prefix(12)
            if !upcoming.isEmpty && !preparingMix && !extendingMix {
                replaceRecommendations(upcoming.map { SongRecommendation(song: $0, reason: title) })
                quickOpeners.removeAll()
            }
        } else {
            refreshRecommendations()
        }
    }

    private func replaceRecommendations(_ rows: [SongRecommendation]) {
        earlierRecommendations.removeAll()
        recalledPages.removeAll()
        recommendations = rows
    }

    private func appendRecommendations(_ rows: [SongRecommendation]) {
        let block = RecommendationPage.size
        if recommendations.count + rows.count > 4 * block {
            earlierRecommendations.append(RecommendationPage(Array(recommendations.prefix(block))))
            recommendations = Array(recommendations.dropFirst(block)) + rows
        } else {
            recommendations.append(contentsOf: rows)
        }
    }

    func recommendation(at position: Int) -> SongRecommendation? {
        guard position >= 0, position < recommendationCount else { return nil }
        if position >= archivedCount {
            return recommendations[position - archivedCount]
        }
        let (page, offset) = position.quotientAndRemainder(dividingBy: RecommendationPage.size)
        if recalledPages[page] == nil {
            // Keep both sides of a page boundary warm while scrolling.
            recalledPages = recalledPages.filter { abs($0.key - page) == 1 }
            recalledPages[page] = earlierRecommendations[page].expand()
        }
        guard let rows = recalledPages[page], rows.indices.contains(offset) else { return nil }
        return rows[offset]
    }

    func extendRecommendations(after count: Int) {
        guard !preparingMix, !extendingMix, count > 0, recommendationCount == count else { return }
        refreshRecommendations(append: true)
    }

    func refreshRecommendations(replace: Bool = false, append: Bool = false) {
        guard let recommender else { return }
        mixWork?.cancel()
        let preferences = preferences
        let downloads = downloads
        let previous = replace ? Set(recommendations.suffix(12).map(\.id)) : []
        if preferences.localOnly && !append {
            replaceRecommendations(recommendations.filter { database?.audioURL($0.song) != nil })
        }
        preparingMix = !append
        extendingMix = append
        mixWork = Task { [weak self] in
            let songs = await recommender.page(preferences: preferences, downloads: downloads, replacing: previous)
            guard !Task.isCancelled, let self else { return }
            if append {
                self.appendRecommendations(songs)
            } else {
                self.replaceRecommendations(songs)
                self.quickOpeners.removeAll()
            }
            self.rememberRecommendations(songs.map(\.song))
            self.preparingMix = false
            self.extendingMix = false
        }
    }

    func toggleRecommendation(_ song: Hymn) {
        if hiddenIDs.contains(song.id) { hiddenIDs.remove(song.id) }
        else { hiddenIDs.insert(song.id) }
        persistListening()
        refreshRecommendations()
    }

    func restoreRecommendations() {
        hiddenIDs = []
        persistListening()
        refreshRecommendations()
    }

    func playSimilar(to seed: Hymn) {
        guard let recommender else { return }
        endRadio()
        stationWork?.cancel()
        let preferences = preferences
        let downloads = downloads
        stationWork = Task { [weak self] in
            let mix = await recommender.page(preferences: preferences, downloads: downloads, seed: seed)
            guard !Task.isCancelled, let self, self.mixIsLocal == preferences.localOnly else { return }
            self.stationWork = nil
            let similar = mix.map(\.song).filter { self.player.canPlay($0, localOnly: self.mixIsLocal) }
            guard !similar.isEmpty else {
                self.message = self.mixIsLocal ? "本地没有相似的录音，可以换一首歌试试。" : "暂时没有可连播的相似歌曲。"
                return
            }
            self.radioSeed = seed
            self.rememberRecommendations(similar)
            if self.player.canPlay(seed, localOnly: self.mixIsLocal) {
                self.player.startStation(seed, similar: similar, localOnly: self.mixIsLocal)
            } else {
                self.player.startRadio(similar, title: "相似连播", localOnly: self.mixIsLocal)
            }
            self.showQueue = true
            self.inspector = false
        }
    }

    func endRadio() {
        radioWork?.cancel()
        radioWork = nil
        radioScene = nil
        radioSeed = nil
        recommendationQueue = nil
        startingRadio = false
        player.endRadio()
    }

    func playRadio(_ scene: ListeningScene? = nil, quick: Bool = false) {
        guard let recommender else { return }
        endRadio()
        stationWork?.cancel()
        startingRadio = true
        let prefs = preferences
        let old = Array(player.queue.prefix(12))
        radioWork = Task { [weak self, downloads] in
            let result = await recommender.page(preferences: prefs, downloads: downloads,
                                               replacing: Set(old.map(\.id)), scene: scene)
            guard !Task.isCancelled, let self else { return }
            self.startingRadio = false
            self.radioWork = nil
            guard self.mixIsLocal == prefs.localOnly else { return }
            guard !result.isEmpty else {
                self.message = prefs.localOnly ? "这个场景暂时没有本地录音。" : "暂时没有符合条件的录音。"
                return
            }
            self.radioScene = scene
            self.rememberRecommendations(result.map(\.song))
            self.player.shuffled = false
            self.player.startRadio(result.map(\.song), title: quick ? "随便听听" : scene?.name ?? "私人电台", localOnly: prefs.localOnly)
            if !quick { self.showQueue = true }
            self.inspector = false
        }
    }

    private func refillRadio() {
        guard let recommender, player.radioTitle != nil, player.queue.count <= 4, radioWork == nil else { return }
        let queued = player.queue
        while let songs = recommendationQueue?.nextBlock() {
            player.appendRadio(songs.filter { !hiddenIDs.contains($0.id) })
            if player.queue.count > queued.count {
                player.finishRadioRefill(requestedFor: queued)
                return
            }
        }
        recommendationQueue = nil
        let avoid = player.radioExclusions
        var prefs = preferences
        prefs.localOnly = player.localQueue || mixIsLocal
        radioWork = Task { [weak self, downloads, radioScene, radioSeed] in
            let result = await recommender.page(preferences: prefs, downloads: downloads, seed: radioSeed,
                                                scene: radioScene, avoiding: queued, recentQueue: avoid)
            guard !Task.isCancelled, let self else { return }
            self.radioWork = nil
            guard self.player.radioTitle != nil, !self.mixIsLocal || prefs.localOnly else { return }
            let before = self.player.queue.count
            let newSkips = Set(self.skipped).subtracting(prefs.skipped)
            self.player.appendRadio(result.map(\.song).filter { !self.hiddenIDs.contains($0.id) && !newSkips.contains($0.id) })
            self.rememberRecommendations(Array(self.player.queue.dropFirst(before)))
            self.player.finishRadioRefill(requestedFor: queued)
        }
    }

    func playQuickMix() {
        guard canQuickPlay, let database else { return }
        let songs = (0..<min(12, recommendationCount)).compactMap { recommendation(at: $0)?.song }
            .filter { player.canPlay($0, localOnly: mixIsLocal) }
        let started = player.isPlaying || player.elapsed > 0 || player.downloading
        let current = started ? player.song.map { AudioDownloads.normalized($0.versionTitle.base) } : nil
        let alternatives = songs.filter { AudioDownloads.normalized($0.versionTitle.base) != current }
        let candidates = alternatives.isEmpty ? songs : alternatives
        if candidates.allSatisfy({ quickOpeners.contains($0.id) }) {
            playRadio(quick: true)
            return
        }
        let choices = candidates.filter { !quickOpeners.contains($0.id) }
        let local = choices.filter { database.audioURL($0) != nil }
        let starters = local.isEmpty ? choices : local
        let recent = Set(playedIDs.prefix(12))
        let fresh = starters.filter { !recent.contains($0.id) }
        let choicesByBook = Dictionary(grouping: fresh.isEmpty ? starters : fresh, by: \.bookID)
        guard let first = choicesByBook.values.randomElement()?.randomElement() else {
            refreshRecommendations()
            message = "这批录音暂时无法播放，正在重新选歌。"
            return
        }
        // Repeated taps should not put an earlier opener straight back at the front.
        let remaining = songs.filter { $0.id != first.id }
        let queue = [first] + remaining.filter { !quickOpeners.contains($0.id) } + remaining.filter { quickOpeners.contains($0.id) }
        quickOpeners.insert(first.id)
        stationWork?.cancel()
        endRadio()
        player.startRadio(queue, title: "随便听听", localOnly: mixIsLocal)
    }

    func playRecommendations(at index: Int = 0) {
        guard let selected = recommendation(at: index) else { return }
        // Radio refills as playback advances. Starting at the top of a long
        // feed should not expand thousands of old rows into the player queue.
        let end = min(recommendationCount, index + RecommendationPage.size)
        let playable = (index..<end).compactMap { recommendation(at: $0)?.song }
            .filter { player.canPlay($0, localOnly: mixIsLocal) }
        guard let first = playable.first, first.id == selected.id else {
            refreshRecommendations()
            message = "这批录音暂时无法播放，正在重新选歌。"
            return
        }
        stationWork?.cancel()
        endRadio()
        if end < recommendationCount {
            let (page, offset) = end.quotientAndRemainder(dividingBy: RecommendationPage.size)
            recommendationQueue = RecommendationQueue(
                pages: end < archivedCount ? earlierRecommendations.dropFirst(page) : [],
                offset: offset,
                tail: recommendations.dropFirst(max(0, end - archivedCount)),
                included: Set(playable.map(\.id))
            )
        }
        player.startRadio(playable, title: "为你推荐", localOnly: mixIsLocal)
    }

    func playSongs(_ collection: [Hymn], localOnly: Bool = false) {
        let playable = collection.filter { player.canPlay($0, localOnly: localOnly) }
        guard let first = playable.first else {
            message = "暂时没有可播放的音频，可以先选择诗歌阅读。"
            return
        }
        select(first, play: true, queue: playable, localOnly: localOnly)
    }

    func enqueue(_ song: Hymn, next: Bool) {
        stationWork?.cancel()
        player.enqueue(song, next: next)
        showQueue = true
        inspector = false
    }

    func select(_ song: Hymn, play: Bool = false, queue: [Hymn]? = nil, localOnly: Bool = false) {
        endRadio()
        player.select(song, play: play, queue: queue ?? songs, localOnly: localOnly)
    }
    func read(_ song: Hymn) {
        let song = player.preferredPairs[song.id]?.score ?? song
        if selected?.id != song.id {
            if player.isPlaying || player.downloading { didSelect(song) }
            else { select(song) }
        }
        if let pair = player.preferredPairs[song.id] { useOriginalScore = pair.original }
        scoreFit = .page;scoreZoom=1
        detailMode="歌谱"; showReader=true
        downloadScore(automatic:true)
    }
    func chooseScore(_ song:Hymn) {didSelect(song);detailMode="歌谱";showReader=true;downloadScore(automatic:true)}

    private func updatePreferences() {
        player.preferredPairs = [:]
        for pair in pairs {
            player.preferredPairs[pair.score.id] = pair
            player.preferredPairs[pair.recording.id] = pair
        }
    }

    var currentPair: PreferredPair? {
        guard let selected, let recording = player.song, readingScoreURL != nil,
              sameTitleVersions.contains(where: { $0.id == recording.id }),
              database?.audioURL(recording, backing: player.backing) != nil || player.isPlaying else { return nil }
        return PreferredPair(score: selected, original: useOriginalScore, recording: recording, backing: player.backing)
    }

    func togglePair(_ pair: PreferredPair) {
        guard pair == currentPair || pairs.contains(pair) else { return }
        let removing = pairs.contains(pair)
        pairs.removeAll { $0.includes(pair.score) || $0.includes(pair.recording) }
        if !removing { pairs.insert(pair, at: 0) }
        updatePreferences()
        persistListening()
    }

    func playVersion(_ recording: Hymn, backing: Bool, among candidates: [Hymn]) {
        guard candidates.contains(where: { $0.id == recording.id }) else { return }
        stationWork?.cancel()
        if startingRadio { endRadio() }
        if !candidates.contains(where: { $0.id == selected?.id }) {
            didSelect(recording)
        }
        let related = candidates.contains { $0.id == player.song?.id }
        player.chooseRecording(recording, backing: backing, play: true, resetQueue: !related)
    }

    private func didSelect(_ song: Hymn) {
        stationWork?.cancel()
        cancelScoreDownload()
        alignment.cancel(); alignment.lines = []; alignment.status = ""
        selected = song; lyrics = Lyrics(text:"",source:nil)
        sameTitleVersions=[song]
        useOriginalScore=database?.originalScoreURL(song) != nil
        enhancedScore=false; scoreFit = .page; scoreZoom=1
        recent.removeAll { $0.id == song.id }; recent.insert(song,at:0)
        recent = Array(recent.prefix(60)); saved.recentIDs = recent.map(\.id); persist()
        selectionWork?.cancel()
        guard let database else { return }
        selectionWork = Task {
            guard !Task.isCancelled else { return }
            let lookup = Task.detached(priority: .userInitiated) {
                (database.lyrics(song), database.sameTitle(song, includeKeyVariants: true))
            }
            let (result, versions) = await withTaskCancellationHandler(operation: { await lookup.value },
                                                                        onCancel: { lookup.cancel() })
            guard !Task.isCancelled, selected?.id == song.id else { return }
            lyrics = result
            sameTitleVersions=versions
            refreshAlignment()
        }
    }

    var readingScoreURL:URL? {
        guard let selected,let database else {return nil}
        return useOriginalScore ? database.originalScoreURL(selected) : database.scoreURL(selected)
    }
    var scorePalette:ScorePalette? {scoreAppearance.palette(paper:scorePaper,ink:scoreInk)}
    var scoreVersions:[ReaderScoreVersion] {
        guard let database else {return []}
        return sameTitleVersions.flatMap {song -> [ReaderScoreVersion] in
            var result:[ReaderScoreVersion]=[]
            if let original=database.originalScoreURL(song) {result.append(ReaderScoreVersion(song:song,url:original,original:true))}
            if let imported=database.assets.score(song) {result.append(ReaderScoreVersion(song:song,url:imported,original:false))}
            return result
        }
    }
    var selectedScoreVersionID:String {
        guard let selected,let url=readingScoreURL else {return ""}
        return scoreVersions.first {$0.song.id == selected.id && $0.url == url}?.id ?? ""
    }
    func chooseScoreVersion(_ version:ReaderScoreVersion) {
        if selected?.id != version.song.id {chooseScore(version.song)}
        useOriginalScore=version.original
        scoreFit = .page;scoreZoom=1
    }
    var recordingVersions:[ReaderRecordingVersion] {
        guard let database else {return []}
        var seen=Set<String>(),versions:[ReaderRecordingVersion]=[]
        let current=player.song.map {[$0]} ?? []
        let preferred = current.filter { item in sameTitleVersions.contains { $0.id == item.id } }
        for song in preferred + sameTitleVersions {
            for backing in [false,true] {
                let local=database.audioURL(song,backing:backing)
                let version=ReaderRecordingVersion(song:song,backing:backing,local:local != nil)
                guard local != nil || (AudioDownloads.supports(song,backing:backing) && !player.unavailableRecordings.contains(version.id)) else {continue}
                let recording=backing ? song.backingID : song.vocalID
                let key:String
                if let manual=database.assets.audio(song,backing:backing) {key="manual-\(manual.path)-\(backing)"}
                else if song.book != "小羊诗歌",recording > 0 {key="recording-\(recording)-\(backing)"}
                else {key=local.map {"file-\($0.path)-\(backing)"} ?? version.id}
                if seen.insert(key).inserted {versions.append(version)}
            }
        }
        return versions
    }
    func canDownloadScore(_ song:Hymn) -> Bool {AudioDownloads.supportsScore(song) && !unavailableScores.contains(song.id)}
    func updateCacheLimit(_ mb:Int) {
        database?.audioCache.limitBytes=mb * 1_000_000
        UserDefaults.standard.set(mb,forKey:"HymnalMusic.cacheLimitMB")
        // Apply eviction on future downloads. Changing a setting alone does not delete files.
    }
    func clearAudioCache(_ preview: AudioCache.Cleanup, from cache: AudioCache) {
        guard cache === database?.audioCache else { return }
        defer { refreshDownloads() }
        do {
            let released = try cache.clear(preview)
            message = "已清理 " + ByteCountFormatter.string(fromByteCount: Int64(released), countStyle: .file) + " 音频缓存。"
        } catch {
            message = "缓存清理未完成，" + error.localizedDescription
        }
    }
    func pinCurrentAudio() {
        guard let song=player.song,let cache=database?.audioCache,let track=cache.track(song,backing:player.backing) else {return}
        do {try cache.pin(song,backing:player.backing,keep:track.keepOffline != true); objectWillChange.send()}
        catch {message=error.localizedDescription}
    }
    func importFile(score:Bool) {
        guard let selected,let database else {return}
        let recording=player.song ?? selected; let backing=player.backing
        let picker=NSOpenPanel(); picker.canChooseDirectories=false; picker.allowsMultipleSelection=false
        picker.allowedContentTypes=score ? [.pdf,.png,.jpeg,.tiff] : [.mp3,.mpeg4Audio,.wav,.aiff,.audio]
        picker.message=score ? "为当前歌谱导入高清图片或 PDF" : "为当前演唱版本导入音频"
        picker.begin { [weak self] response in
            guard response == .OK,let file=picker.url else {return}
            Task { @MainActor [weak self] in
                guard let self else {return}
                do {
                    try await Task.detached(priority:.utility) {
                        if score {try database.assets.importScore(file,song:selected)}
                        else {try database.assets.importAudio(file,song:recording,backing:backing)}
                    }.value
                    if score {self.useOriginalScore=false}
                    else if self.player.song?.id == recording.id {self.player.chooseRecording(recording); if backing {self.player.changeMode(true)}}
                    self.refreshDownloads(audioChanged: !score)
                } catch {self.message="导入失败："+error.localizedDescription}
            }
        }
    }
    func cancelScoreDownload() {
        if let songID=scoreDownloadSongID {attemptedScores.remove(songID)}
        scoreWork?.cancel();scoreWork=nil;scoreRequestID=nil;scoreDownloadSongID=nil
    }
    func downloadScore(automatic:Bool=false,original:Bool=true) {
        guard let selected,let database,!fetchingScore,
              original ? canDownloadScore(selected) : selected.book == "小羊诗歌" else {return}
        if automatic {
            guard detailMode == "歌谱",readingScoreURL == nil,!attemptedScores.contains(selected.id) else {return}
            attemptedScores.insert(selected.id)
        }
        cancelScoreDownload()
        let request=UUID();scoreRequestID=request;scoreDownloadSongID=selected.id;scoreErrors[selected.id]=nil
        scoreWork=Task {
            defer {
                if scoreRequestID == request {scoreDownloadSongID=nil;scoreRequestID=nil;scoreWork=nil}
            }
            do {
                try await downloader.fetchScore(selected,assets:database.assets,original:original)
                try Task.checkCancellation()
                guard scoreRequestID == request,self.database === database else {return}
                if self.selected?.id == selected.id, !automatic || database.assets.score(selected) == nil {
                    useOriginalScore=original;scoreFit = .page;scoreZoom=1
                }
                refreshDownloads(audioChanged: false)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled,scoreRequestID == request,self.database === database else {return}
                if original,let error=error as? AudioDownloadError,case .unavailable=error {unavailableScores.insert(selected.id)}
                scoreErrors[selected.id]="未能下载歌谱，请检查网络后重试。"
                if !automatic {message="未能下载歌谱："+error.localizedDescription}
            }
        }
    }

    func refreshAlignment(force:Bool = false) {
        alignment.cancel(); alignment.lines=[]; alignment.status=""
    }

    func updateSelectedBooks(_ names:[String]) {
        endRadio()
        selectedBookNames = names; saved.selectedBooks = names; persist()
        if let database {
            recommender = SongRecommender(database: database, books: featuredBooks)
            refreshRecommendations()
        }
    }

    func toggleFavorite(_ song: Hymn) {
        skipped.removeAll { $0 == song.id }
        if favorites.contains(song.id) { favorites.remove(song.id) }
        else {
            favorites.insert(song.id)
            recommendedIDs.removeAll { $0 == song.id }
        }
        saved.favorites = favorites
        persistListening()
        refreshRecommendations()
        if route == .favorites { reload() }
    }

    func persist() {
        guard readyToPersist else { return }
        saved.scoreAppearance = scoreAppearance
        saved.scorePaper = scorePaper
        saved.scoreInk = scoreInk
        // Feedback and selection can change together on a skip. Coalesce pending
        // snapshots, and finish any write already in flight before its successor.
        pendingSave?.cancel()
        let write = DispatchWorkItem { [weak self, saved, stateURL] in
            do {
                try FileManager.default.createDirectory(at: stateURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(saved).write(to: stateURL, options: .atomic)
            } catch {
                DispatchQueue.main.async { [weak self] in
                    self?.message = "未能保存收藏与浏览记录：\(error.localizedDescription)"
                }
            }
        }
        pendingSave = write
        Self.stateIO.async(execute: write)
    }

    func flushPendingSave() {
        database?.audioCache.flushAccessTimes()
        Self.stateIO.sync {}
    }

    func chooseFolder() {
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true; picker.canChooseFiles = false
        picker.message = "选择包含 db 与「诗歌本」文件夹的数据目录"
        picker.directoryURL = database?.root ?? HymnDatabase.defaultRoot
        picker.begin { [weak self] response in
            guard response == .OK, let url = picker.url else { return }
            Task { @MainActor in self?.connect(root:url) }
        }
    }
}
