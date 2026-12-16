import SwiftUI
import WebKit
import AVFoundation
import MediaPlayer
import Network

@main
struct HymnalMusicApp: App {
    var body: some Scene {
        WindowGroup { LibraryView() }
    }
}

struct LibraryView: UIViewRepresentable {
    func makeCoordinator() -> MusicController { MusicController() }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.userContentController.add(context.coordinator, name: "music")
        let browser = WKWebView(frame: .zero, configuration: config)
        browser.navigationDelegate = context.coordinator
        browser.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.browser = browser
        if let page = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web") {
            browser.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        }
        return browser
    }

    func updateUIView(_ view: WKWebView, context: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: MusicController) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: "music")
        coordinator.stop()
    }
}

private struct Track: Decodable {
    let id: Int
    let src, title, artist: String
    let backing: Bool
}

private struct Command: Decodable {
    let type: String
    let id, delta: Int?
    let seconds: Double?
    let items: [Track]?
    let reserve: [Track]?
    let station: String?
    let last: Int?
}

@MainActor
final class MusicController: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    private static let release = URL(string: "https://github.com/subway-jack/HymnalMusic/releases/latest")!
    private var updateCheck: Task<Void, Never>?
    weak var browser: WKWebView?
    private let player = AVPlayer()
    private var queue: [Track] = []
    private var reserve: [Track] = []
    private var reserveIndex = 0
    private var station = ""
    private var reason = ""
    private var failures = 0
    private let network = NWPathMonitor()
    private var canPreload = false
    private var nextSource: String?
    private var preload: Task<AVURLAsset?, Never>?
    private var index = 0
    private var wanted = false
    private var failed = false
    private var audioTask: Task<Void, Never>?
    private var scoreTask: Task<Void, Never>?
    private var observation: NSKeyValueObservation?
    private var ticker: Any?
    private var publishedRate: Float = 0
    private var publishedDuration: Double = 0
    private var lastPosition: Double = 0
    private let remote = MPRemoteCommandCenter.shared()

    override init() {
        super.init()
        network.pathUpdateHandler = { [weak self] path in
            let permitted = path.status == .satisfied && !path.isExpensive && !path.isConstrained
            Task { @MainActor in
                self?.canPreload = permitted
                if !permitted { self?.cancelUpcoming() }
            }
        }
        network.start(queue: DispatchQueue(label: "music.network"))
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(ended), name: .AVPlayerItemDidPlayToEndTime, object: nil)
        center.addObserver(self, selector: #selector(stalled), name: .AVPlayerItemFailedToPlayToEndTime, object: nil)
        center.addObserver(self, selector: #selector(interrupted), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        remote.playCommand.addTarget(self, action: #selector(handleRemote))
        remote.pauseCommand.addTarget(self, action: #selector(handleRemote))
        remote.togglePlayPauseCommand.addTarget(self, action: #selector(handleRemote))
        remote.nextTrackCommand.addTarget(self, action: #selector(handleRemote))
        remote.previousTrackCommand.addTarget(self, action: #selector(handleRemote))
        remote.changePlaybackPositionCommand.addTarget(self, action: #selector(handleRemote))
        ticker = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
                                                queue: .main) { [weak self] _ in
            Task { @MainActor in self?.report(progressOnly: true) }
        }
    }

    func stop() {
        updateCheck?.cancel()
        network.cancel()
        cancelUpcoming()
        audioTask?.cancel()
        scoreTask?.cancel()
        if let ticker { player.removeTimeObserver(ticker) }
        ticker = nil
        observation = nil
        for command in [remote.playCommand, remote.pauseCommand, remote.togglePlayPauseCommand,
                        remote.nextTrackCommand, remote.previousTrackCommand, remote.changePlaybackPositionCommand] {
            command.removeTarget(self)
        }
        NotificationCenter.default.removeObserver(self)
        player.pause()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        let allowed = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Web")
        decisionHandler(navigation.request.url?.isFileURL == true && navigation.request.url == allowed ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, let raw = message.body as? String,
              let event = try? JSONDecoder().decode(Command.self, from: Data(raw.utf8)) else { return }
        switch event.type {
        case "ready":
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
            send(["type": "platform", "platform": "iOS", "version": version])
            report()
        case "checkUpdates":
            updateCheck?.cancel()
            updateCheck = Task { [weak self] in
                let url = Self.release.appendingPathComponent("download/mobile.json")
                let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                var latest = ""
                if let (data, response) = try? await URLSession.shared.data(for: request),
                   (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 4096,
                   let feed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   feed["schema_version"] as? Int == 1 {
                    latest = feed["iOS"] as? String ?? ""
                }
                if !Task.isCancelled { self?.send(["type": "update", "latest": latest]) }
            }
        case "releases": UIApplication.shared.open(Self.release)
        case "upgrade": UIApplication.shared.open(Self.release.appendingPathComponent("download/HymnalMusic-iOS.zip"))
        case "play":
            guard let tracks = event.items, (1...40).contains(tracks.count) else { return }
            station = event.station ?? ""
            failures = 0
            reason = ""
            queue = tracks
            reserve = event.reserve ?? []
            reserveIndex = 0
            index = 0
            load()
        case "append":
            guard !station.isEmpty, station == event.station, queue.last?.id == event.last,
                  let tracks = event.items else { return }
            let drop = max(0, index - 8)
            queue.removeFirst(drop)
            index -= drop
            queue.append(contentsOf: tracks.prefix(40 - queue.count))
            reserve = event.reserve ?? []
            reserveIndex = 0
            report()
        case "endRadio":
            station = ""
            reserve = []
            report()
        case "jump":
            guard !station.isEmpty, station == event.station, let id = event.id,
                  let target = queue[index...].firstIndex(where: { $0.id == id }) else { return }
            if target == index { setPlayback(!wanted) }
            else { step(target - index, cause: "skip") }
        case "step": step(event.delta == -1 ? -1 : 1)
        case "toggle": setPlayback(!wanted)
        case "seek": if let seconds = event.seconds { seek(seconds) }
        case "score":
            guard let id = event.id else { return }
            scoreTask?.cancel()
            scoreTask = Task { [weak self] in
                let image = (try? await MediaSource.score(id)) ?? ""
                if !Task.isCancelled { self?.send(["type": "score", "id": id, "data": image]) }
            }
        default: break
        }
    }

    private func send(_ event: [String: Any]) {
        browser?.callAsyncJavaScript("window.receive(event)", arguments: ["event": event],
                                     in: nil, in: .page, completionHandler: nil)
    }

    private func cancelUpcoming() {
        preload?.cancel()
        preload = nil
        nextSource = nil
    }

    private func prepareUpcoming() {
        guard canPreload, wanted, queue.count > 1, preload == nil,
              station.isEmpty || index + 1 < queue.count else { return }
        let source = queue[(index + 1) % queue.count].src
        nextSource = source
        preload = Task(priority: .utility) {
            do {
                let url = try await MediaSource.audio(source, preloading: true)
                try Task.checkCancellation()
                let asset = AVURLAsset(url: url)
                _ = try await asset.load(.duration)
                return asset
            } catch { return nil }
        }
    }

    private func load() {
        audioTask?.cancel()
        observation = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        wanted = true
        failed = false
        report()
        let track = queue[index]
        let prepared = nextSource == track.src ? preload : nil
        if prepared != nil { preload = nil }
        cancelUpcoming()
        audioTask = Task { [weak self] in
            do {
                let ready = await withTaskCancellationHandler(operation: {
                    await prepared?.value
                }, onCancel: { prepared?.cancel() })
                try Task.checkCancellation()
                let asset: AVURLAsset
                if let ready { asset = ready }
                else { asset = AVURLAsset(url: try await MediaSource.audio(track.src)) }
                guard let self, !Task.isCancelled else { return }
                let item = AVPlayerItem(asset: asset)
                self.observation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    Task { @MainActor in
                        guard let self, self.player.currentItem === item else { return }
                        if item.status == .failed { self.fail() }
                        else { self.report() }
                    }
                }
                self.player.replaceCurrentItem(with: item)
                self.setPlayback(self.wanted)
            } catch {
                if !Task.isCancelled { self?.fail() }
            }
        }
    }

    private func fail() {
        if !station.isEmpty && wanted && failures < 3 && index + 1 < queue.count {
            failures += 1
            step(1, cause: "failure")
            return
        }
        failed = true
        setPlayback(false)
    }

    private func setPlayback(_ play: Bool) {
        guard !queue.isEmpty else { return }
        if play && failed { load(); return }
        wanted = play
        if !play { cancelUpcoming() }
        if play && player.currentItem != nil {
            do {
                let audio = AVAudioSession.sharedInstance()
                try audio.setCategory(.playback)
                try audio.setActive(true)
                player.play()
            } catch { fail(); return }
        } else {
            player.pause()
        }
        report()
    }

    private func step(_ delta: Int, cause: String? = nil) {
        guard !queue.isEmpty else { return }
        if !station.isEmpty && index == 0 && delta < 0 { return }
        if !station.isEmpty && index + delta == queue.count {
            extendInBackground()
        }
        reason = cause ?? (delta > 0 ? "skip" : "previous")
        index = (index + delta + queue.count) % queue.count
        load()
    }

    // If WebKit is suspended, the audio session still owns a supply of
    // scene-matched IDs. Keep the same back stack as a normal WebView append.
    private func extendInBackground() {
        guard !reserve.isEmpty else { return }
        if reserveIndex == reserve.count {
            reserve.shuffle()
            reserveIndex = 0
        }
        let recent = Set(queue.suffix(9).map(\.src))
        var next: [Track] = []
        while reserveIndex < reserve.count && next.count < 12 {
            let track = reserve[reserveIndex]
            reserveIndex += 1
            if !recent.contains(track.src) { next.append(track) }
        }
        guard !next.isEmpty else { return }
        let drop = max(0, index - 8)
        queue.removeFirst(drop)
        index -= drop
        queue.append(contentsOf: next)
    }

    private func seek(_ seconds: Double) {
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, seconds.isFinite else { return }
        player.seek(to: CMTime(seconds: min(duration, max(0, seconds)), preferredTimescale: 600))
    }

    @objc private func ended(_ note: Notification) {
        if let item = note.object as? AVPlayerItem, item === player.currentItem && wanted { step(1, cause: "complete") }
    }

    @objc private func stalled(_ note: Notification) {
        if let item = note.object as? AVPlayerItem, item === player.currentItem { fail() }
    }

    @objc private func interrupted(_ note: Notification) {
        if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue {
            setPlayback(false)
        }
    }

    @objc private func routeChanged(_ note: Notification) {
        if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
            setPlayback(false)
        }
    }

    @objc private func handleRemote(_ event: MPRemoteCommandEvent) -> MPRemoteCommandHandlerStatus {
        guard !queue.isEmpty else { return .noSuchContent }
        if let seekEvent = event as? MPChangePlaybackPositionCommandEvent { seek(seekEvent.positionTime) }
        else if event.command === remote.nextTrackCommand { step(1) }
        else if event.command === remote.previousTrackCommand { step(-1) }
        else if event.command === remote.togglePlayPauseCommand { setPlayback(!wanted) }
        else { setPlayback(event.command === remote.playCommand) }
        return .success
    }

    private func report(progressOnly: Bool = false) {
        guard !queue.isEmpty else { return }
        let track = queue[index]
        let seconds = player.currentTime().seconds
        let duration = player.currentItem?.duration.seconds ?? 0
        let elapsed = seconds.isFinite ? max(0, seconds) : 0
        let length = duration.isFinite ? max(0, duration) : 0
        if elapsed >= 10 { failures = 0 }
        if length > 0 && length - elapsed <= min(25, length / 3) && player.timeControlStatus == .playing {
            prepareUpcoming()
        }
        let loading = !failed && (player.currentItem?.status != .readyToPlay || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        var event: [String: Any] = [
            "id": track.id, "position": elapsed, "duration": length, "backing": track.backing,
            "station": station, "index": index, "reason": reason,
            "playing": wanted, "loading": loading, "error": failed
        ]
        if !progressOnly {
            event["queue"] = queue.map(\.id)
            event["fromReserve"] = reserveIndex > 0 && !station.isEmpty
        }
        send(event)
        reason = ""
        // The lock screen advances elapsed time from the playback rate between state changes.
        let rate = player.timeControlStatus == .playing ? player.rate : 0
        let delta = elapsed - lastPosition
        lastPosition = elapsed
        if progressOnly && rate == publishedRate && length == publishedDuration &&
            delta >= 0 && delta < 1 && (rate != 0 || delta == 0) { return }
        publishedRate = rate
        publishedDuration = length
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: track.title,
            MPMediaItemPropertyArtist: (track.backing ? "伴奏 · " : "") + track.artist,
            MPMediaItemPropertyPlaybackDuration: length,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
    }
}
