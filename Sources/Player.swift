import SwiftUI
import AVFoundation
import Combine

@MainActor
final class HymnPlayer: NSObject, ObservableObject {
    @Published var song: Hymn?
    @Published var isPlaying = false
    @Published var isBuffering = false
    @Published var elapsed: TimeInterval = 0
    @Published var duration: TimeInterval = 0
    @Published var volume: Double = 0.65 { didSet { audio?.volume = Float(volume) } }
    @Published var repeatOne = false
    @Published var shuffled = false
    @Published var backing = false
    @Published var failure: String?
    @Published var downloading = false
    @Published var downloadStatus = ""
    @Published private(set) var unavailableRecordings:Set<String> = []
    var automaticDownloads = true
    var downloader: AudioDownloads?
    var onDownloaded: (() -> Void)?
    private var downloadWork:Task<Void,Never>?
    private var transfer:AudioTransfer?
    private var wantsPlayback = false
    private var audio: AVPlayer?
    private var timer: AnyCancellable?
    private var finished:AnyCancellable?
    var queue: [Hymn] = []
    var database: HymnDatabase?
    var onSelection: ((Hymn) -> Void)?
    var onModeChange: (() -> Void)?

    override init() {
        super.init()
        timer = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self, let audio=self.audio,let item=audio.currentItem else { return }
            let current=audio.currentTime().seconds
            self.elapsed=current.isFinite ? current : 0
            let length=item.duration.seconds
            self.duration=length.isFinite ? length : 0
            self.isBuffering=self.wantsPlayback && audio.timeControlStatus == .waitingToPlayAtSpecifiedRate
            self.isPlaying=self.wantsPlayback && (audio.timeControlStatus != .paused || item.status == .unknown)
            if item.status == .failed {
                self.failure="音频暂时无法播放，请重试。"; self.stop()
            }
        }
    }

    func stop() {
        downloadWork?.cancel(); downloadWork=nil
        audio?.pause(); audio=nil; finished=nil
        transfer?.cancel(); transfer=nil
        database?.audioCache.protect(nil)
        wantsPlayback=false; isPlaying=false; isBuffering=false; downloading=false
    }

    func select(_ hymn:Hymn,play:Bool=false,queue:[Hymn]?=nil) {
        load(hymn,play:play,queue:queue)
        onSelection?(hymn)
    }

    /// Changing a recording leaves the open score and its key/version untouched.
    func chooseRecording(_ hymn:Hymn,backing:Bool=false) { load(hymn,play:isPlaying || wantsPlayback,queue:nil,backing:backing) }

    private func load(_ hymn:Hymn,play:Bool,queue:[Hymn]?,backing:Bool=false) {
        stop(); song=hymn; elapsed=0; duration=0; self.backing=backing; failure=nil; downloadStatus=""
        if let queue { self.queue=queue }
        if let url=database?.audioURL(hymn,backing:backing) {
            install(url); database?.audioCache.touch(hymn,backing:backing)
            downloadStatus="本地音频"; if play { toggle() }
        } else if play { ensureAudio(play:true) }
        // Browsing scores does not download every recording in the background.
    }

    private func install(_ url:URL) {
        let item=AVPlayerItem(url:url)
        item.preferredForwardBufferDuration=8
        let player=AVPlayer(playerItem:item)
        player.automaticallyWaitsToMinimizeStalling=true
        player.volume=Float(volume); audio=player
        if url.isFileURL { database?.audioCache.protect(url) }
        finished=NotificationCenter.default.publisher(for:.AVPlayerItemDidPlayToEndTime,object:item).sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.repeatOne { self.seek(0); self.audio?.play() }
                else { self.skip(1) }
            }
        }
    }

    func toggle() {
        guard song != nil else { return }
        if wantsPlayback {
            wantsPlayback=false; audio?.pause(); isPlaying=false; isBuffering=false
            return
        }
        wantsPlayback=true
        if let audio { audio.play(); isPlaying=true }
        else { ensureAudio(play:true) }
    }

    private func ensureAudio(play:Bool) {
        wantsPlayback=play
        guard !downloading,let song,let database,let downloader else { return }
        guard automaticDownloads else { failure="这首诗歌尚无本地音频，请导入音频或开启自动缓存。"; wantsPlayback=false; return }
        let mode=backing
        downloading=true; downloadStatus="正在查找音源…"; failure=nil; isBuffering=play; isPlaying=play
        downloadWork=Task {
            do {
                let source=try await downloader.resolve(song,backing:mode)
                try Task.checkCancellation()
                if let existing=database.audioCache.track(source:source.audio,backing:mode) {
                    try database.audioCache.save(DownloadedTrack(songID:song.id,backing:mode,filename:existing.filename,provider:existing.provider,page:source.page,source:source.audio,sourceBytes:existing.sourceBytes,cachedBytes:existing.cachedBytes,lastAccess:Date(),keepOffline:existing.keepOffline))
                    self.install(database.audioCache.root.appendingPathComponent(existing.filename))
                    self.downloading=false; self.downloadStatus="本地缓存"; self.onDownloaded?()
                    if self.wantsPlayback { self.audio?.play() }
                    return
                }
                if let stream=try await downloader.begin(source) {
                    guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { stream.cancel(); return }
                    self.transfer=stream
                    if let state=stream.snapshot(),state.total > 0 {
                        self.install(state.url)
                        self.downloadStatus="在线缓冲 · \(source.provider)"
                        if self.wantsPlayback { self.audio?.play() }
                    }
                    let local=try await downloader.finish(stream,source:source,song:song,backing:mode,cache:database.audioCache)
                    guard !Task.isCancelled,self.song?.id == song.id,self.backing == mode else { return }
                    if self.audio == nil { self.install(local); if self.wantsPlayback {self.audio?.play()} }
                    database.audioCache.protect(local)
                } else {
                    let local=try await downloader.fetch(song,backing:mode,cache:database.audioCache)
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
                    self.audio?.pause(); self.wantsPlayback=false; self.isPlaying=false; self.isBuffering=false
                    self.transfer?.cancel(); self.transfer=nil
                }
                self.failure=error.localizedDescription
            }
        }
    }

    func seek(_ time:Double) {
        guard let audio else {return}
        let target=min(max(0,time),max(duration,0))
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
    func skip(_ direction:Int) {
        guard let song,!queue.isEmpty else {return}
        let playable=queue.filter {database?.audioURL($0,backing:backing) != nil || (automaticDownloads && AudioDownloads.supports($0))}
        guard !playable.isEmpty else {return}
        let index=playable.firstIndex(where:{$0.id == song.id}) ?? (direction > 0 ? -1 : 0)
        let next=shuffled ? playable.randomElement()! : playable[(index+direction+playable.count)%playable.count]
        select(next,play:wantsPlayback)
    }
    static func time(_ value:Double) -> String {
        guard value.isFinite else {return "0:00"}
        return String(format:"%d:%02d",Int(max(value,0))/60,Int(max(value,0))%60)
    }
}

enum Destination: Hashable {
    case listen, books, songs, favorites, recent, downloads, settings, book(Int)
    var title: String {
        switch self {
        case .listen: return "现在聆听"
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

private struct SavedLibrary: Codable {
    var favorites: Set<Int> = []
    var recentIDs: [Int] = []
    var rootPath: String?
    var selectedBooks: [String]?
    var scoreAppearance:ScoreAppearance?
    var scorePaper:ScoreRGB?
    var scoreInk:ScoreRGB?
}

@MainActor
final class LibraryStore: ObservableObject {
    @Published var books: [HymnBook] = []
    @Published var songs: [Hymn] = []
    @Published var recent: [Hymn] = []
    @Published var downloads: [Hymn] = []
    @Published var favorites = Set<Int>()
    @Published var route: Destination = .listen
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
    @Published var automaticDownloads = true
    @Published var compressAudio = true
    private(set) var database: HymnDatabase?
    let player = HymnPlayer()
    let alignment: LyricAlignment
    let downloader:AudioDownloads
    private var saved = SavedLibrary()
    private var searchWork: Task<Void,Never>?
    private var selectionWork: Task<Void,Never>?
    private var scoreWork:Task<Void,Never>?
    private var scoreRequestID:UUID?
    private var attemptedScores:Set<Int> = []
    private var subscriptions = Set<AnyCancellable>()
    private let stateURL: URL
    private var readyToPersist=false

    init(stateDirectory:URL? = nil,libraryRoot:URL? = nil,downloader injectedDownloader:AudioDownloads? = nil) {
        self.downloader=injectedDownloader ?? AudioDownloads()
        let directory = stateDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/HymnalMusic")
        alignment = LyricAlignment(cacheRoot:directory)
        stateURL = directory.appendingPathComponent("library.json")
        if let data = try? Data(contentsOf: stateURL), let state = try? JSONDecoder().decode(SavedLibrary.self, from: data) { saved = state; favorites = state.favorites }
        selectedBookNames = saved.selectedBooks ?? ["赞美之泉","灵栖清泉","小羊诗歌"]
        scoreAppearance=saved.scoreAppearance ?? .original
        scorePaper=saved.scorePaper ?? ScoreRGB(0.97,0.94,0.86)
        scoreInk=saved.scoreInk ?? ScoreRGB(0.15,0.19,0.24)
        automaticLyrics = false
        automaticDownloads = UserDefaults.standard.object(forKey:"HymnalMusic.autoDownloads") as? Bool ?? true
        compressAudio = UserDefaults.standard.object(forKey:"HymnalMusic.compressAudio") as? Bool ?? true
        cacheLimitMB = UserDefaults.standard.object(forKey:"HymnalMusic.cacheLimitMB") as? Int ?? 1000
        player.automaticDownloads = automaticDownloads; downloader.compress = compressAudio
        player.downloader = downloader
        player.onDownloaded = { [weak self] in
            guard let self else { return }
            self.downloads = self.database?.downloadedSongs() ?? []
            self.cacheBytes = self.database?.audioCache.usedBytes ?? 0
            self.refreshAlignment(); self.reload()
        }
        downloader.$status.sink { [weak self] status in self?.player.downloadStatus = status }.store(in:&subscriptions)
        theme = UserDefaults.standard.string(forKey: "HymnalMusic.appearance") ?? "跟随系统"
        player.onSelection = { [weak self] song in self?.didSelect(song) }
        player.onModeChange = { [weak self] in self?.refreshAlignment() }
        alignment.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in:&subscriptions)
        // Published delivers in willSet. Defer reads until the new value is stored.
        $search.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.reload(debounce:true) }
        }.store(in: &subscriptions)
        $route.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in self?.limit = 500; self?.reload() }
        }.store(in: &subscriptions)
        readyToPersist=true
        connect(root:libraryRoot)
    }

    var totalSongs: Int { books.reduce(0) { $0 + $1.count } }
    var featuredBooks: [HymnBook] {
        selectedBookNames.compactMap { name in books.first { $0.name == name } }
    }
    var currentBook: HymnBook? { if case .book(let id) = route { return books.first { $0.id == id } }; return nil }
    var title: String { !search.isEmpty ? "搜索" : currentBook?.name ?? route.title }
    var colorScheme: ColorScheme? { theme == "浅色" ? .light : theme == "深色" ? .dark : nil }

    func connect(root: URL? = nil) {
        cancelScoreDownload()
        attemptedScores=[];scoreErrors=[:];unavailableScores=[]
        let location = root ?? saved.rootPath.map { URL(fileURLWithPath:$0) } ?? HymnDatabase.defaultRoot
        loading = true; loadError = nil
        Task {
            do {
                let database = try await Task.detached(priority:.userInitiated) { try HymnDatabase(root: location) }.value
                let data = await Task.detached(priority:.userInitiated) { (database.books(), database.recent(), database.downloadedSongs()) }.value
                self.database = database; player.database = database
                database.audioCache.limitBytes=cacheLimitMB * 1_000_000
                cacheBytes=database.audioCache.usedBytes
                books = data.0; recent = data.1; downloads = data.2
                let retainedIDs = saved.recentIDs
                if !retainedIDs.isEmpty {
                    let retained = await Task.detached { database.songs(ids: retainedIDs) }.value
                    let ordered = retainedIDs.compactMap { id in retained.first { $0.id == id } }
                    recent = ordered + recent.filter { song in !retainedIDs.contains(song.id) }
                }
                loading = false
                if root != nil { saved.rootPath = location.path; persist() }
                if selected == nil {
                    if let initial = recent.first ?? downloads.first { player.select(initial, queue:downloads) }
                } else { refreshAlignment() }
                reload()
            } catch { loading = false; loadError = error.localizedDescription }
        }
    }

    func reload(debounce: Bool = false) {
        searchWork?.cancel()
        guard let database else { return }
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let route = route; let ids = Array(favorites); let currentLimit = limit
        let localDownloads = downloads; let localRecent = recent
        searchWork = Task {
            if debounce { try? await Task.sleep(nanoseconds: 240_000_000) }
            guard !Task.isCancelled else { return }
            loading = true
            let result: [Hymn] = await Task.detached(priority:.userInitiated) {
                if !query.isEmpty { return database.songs(search: query, limit: 250) }
                switch route {
                case .book(let id): return database.songs(bookID:id, limit:currentLimit)
                case .songs: return database.songs(limit:currentLimit)
                case .favorites: return database.songs(ids:ids, limit:10000)
                case .downloads: return localDownloads
                case .recent: return localRecent
                default: return []
                }
            }.value
            guard !Task.isCancelled else { return }
            songs = result; loading = false
        }
    }

    func navigate(_ destination: Destination) { search = ""; route = destination; showReader = false }
    func select(_ song: Hymn, play: Bool = false, queue: [Hymn]? = nil) { player.select(song, play: play, queue: queue ?? songs) }
    func read(_ song: Hymn) {
        if selected?.id != song.id {select(song)}
        scoreFit = .page;scoreZoom=1
        detailMode="歌谱"; showReader=true
        downloadScore(automatic:true)
    }
    func chooseScore(_ song:Hymn) {didSelect(song);detailMode="歌谱";showReader=true;downloadScore(automatic:true)}

    private func didSelect(_ song: Hymn) {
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
            let (result,versions) = await Task.detached { (database.lyrics(song),database.sameTitle(song)) }.value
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
        for song in current+sameTitleVersions where sameTitleVersions.contains(where:{$0.id == song.id}) {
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
                    self.downloads=database.downloadedSongs(); self.reload(); self.objectWillChange.send()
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
                downloads=database.downloadedSongs(); reload(); objectWillChange.send()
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
        selectedBookNames = names; saved.selectedBooks = names; persist()
    }

    func resourceCounts(_ book:HymnBook) -> (audio:Int,score:Int,unique:Int) {
        guard let database else { return (0,0,0) }
        let all = database.songs(bookID:book.id,limit:10000)
        return (all.filter { database.audioURL($0) != nil }.count,all.filter { database.scoreURL($0) != nil }.count,Set(all.map(\.vocalID).filter {$0>0}).count)
    }

    func toggleFavorite(_ song: Hymn) {
        if favorites.contains(song.id) { favorites.remove(song.id) } else { favorites.insert(song.id) }
        saved.favorites = favorites; persist()
        if route == .favorites { reload() }
    }

    func persist() {
        guard readyToPersist else {return}
        do {
            saved.scoreAppearance=scoreAppearance;saved.scorePaper=scorePaper;saved.scoreInk=scoreInk
            try FileManager.default.createDirectory(at:stateURL.deletingLastPathComponent(),withIntermediateDirectories:true)
            try JSONEncoder().encode(saved).write(to:stateURL,options:.atomic)
        } catch { message = "未能保存收藏与浏览记录：\(error.localizedDescription)" }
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
