import Foundation
import AVFoundation

final class SourceProtocol: URLProtocol, @unchecked Sendable {
    static var fail = false
    static var paths: [String] = []
    static var serviceRequests: [URL] = []
    static var recording = Data()
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if Self.fail { client?.urlProtocol(self,didFailWithError:URLError(.timedOut)); return }
        let url = request.url!
        Self.paths.append(url.path)
        if url.pathExtension == "mp3" {
            let status = url.lastPathComponent == "expired.mp3" ? 404 : 200
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: status == 200 ? Self.recording : Data("missing".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if url.path == "/api/download/music" {
            Self.serviceRequests.append(url)
            if Self.serviceRequests.count == 1 {
                client?.urlProtocol(self, didFailWithError: URLError(.serverCertificateHasBadDate))
                return
            }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                           headerFields: ["Content-Type": "audio/mpeg"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.recording)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let html = url.path.hasPrefix("/catalog") ? "<a href='/songs/yi-li-mai-zi/'>一粒麥子</a><a href='/songs/yi-li-mai-zi/'>一粒麦子</a>" : "<a href='/files/songs/一粒麥子.mp3'>mp3 原唱音樂</a><a href='/files/songs/一粒麥子伴奏.mp3'>mp3 伴奏音樂</a>"
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"text/html"])!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:Data(html.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

@main
enum DownloadSmoke {
    @MainActor
    static func main() async throws {
        setbuf(stdout,nil)
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [SourceProtocol.self]
        let downloads = AudioDownloads(session:URLSession(configuration:config))
        let song = Hymn(id:1,bookID:1,book:"小羊诗歌",name:"一粒麦子",number:1,variant:"",category:"",vocalID:1,backingID:2)
        let vocal = try await downloads.resolve(song,backing:false)
        print("Resolved vocal:",vocal.audio)
        let backing = try await downloads.resolve(song,backing:true)
        precondition(vocal.audio.lastPathComponent == "一粒麥子.mp3" && backing.audio.lastPathComponent == "一粒麥子伴奏.mp3")
        precondition(AudioDownloads.links("<a href='https://other.example/song.mp3'>mp3 原唱音樂</a>",base:vocal.page).isEmpty)
        print("PASS: public catalog resolves unique titles across simplified/traditional Chinese and separates vocals/backing")
        let direct = AudioDownloads(session: URLSession(configuration: config))
        let info = HymnMetadata(fields: ["catalog_book": song.book, "catalog_number": song.number],
                                provenance: ["title": ["provider": "lamb_official", "source": vocal.page.absoluteString]],
                                conflicts: [:], cover: nil)
        SourceProtocol.paths = []
        let published = try await direct.resolve(song, backing: false, metadata: info)
        precondition(published.audio == vocal.audio && SourceProtocol.paths == [vocal.page.path])
        print("PASS: a bound official song page skips the catalog request")
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:temporary) }
        let streamFile = temporary.appendingPathComponent("current")
        let stateFile = streamFile.appendingPathExtension("json")
        let localCopy = temporary.appendingPathComponent("saved.mp3")
        let transfer = AudioTransfer(file: streamFile, state: stateFile, job: HymnNetworkJob(Process()))
        try Data([1, 2, 3]).write(to: streamFile)
        try Data().write(to: stateFile)
        try FileManager.default.linkItem(at: streamFile, to: localCopy)
        transfer.cancel()
        precondition(!FileManager.default.fileExists(atPath: streamFile.path))
        precondition(!FileManager.default.fileExists(atPath: stateFile.path))
        let retained = try Data(contentsOf: localCopy)
        precondition(retained == Data([1, 2, 3]))
        print("PASS: stopping removes temporary stream files immediately and preserves the cached hard link")
        let indexed = ["date": 0, "source": ["audio": vocal.audio.absoluteString, "page": vocal.page.absoluteString]] as [String: Any]
        let index = try JSONSerialization.data(withJSONObject: ["1-1-false": indexed])
        try index.write(to: temporary.appendingPathComponent("resolved.json"))
        let previous = AudioDownloads(session: URLSession(configuration: config), networkRoot: temporary)
        SourceProtocol.paths = []
        let hit = try await previous.resolve(song, backing: false, metadata: info)
        precondition(hit.audio == vocal.audio && SourceProtocol.paths.isEmpty)
        previous.invalidateSource(song, backing: false)
        _ = try await previous.resolve(song, backing: false, metadata: info)
        precondition(SourceProtocol.paths == [vocal.page.path])
        let unbound = AudioDownloads(session: URLSession(configuration: config), networkRoot: temporary)
        SourceProtocol.paths = []
        _ = try await unbound.resolve(song, backing: false)
        precondition(SourceProtocol.paths.count == 2)
        print("PASS: a matching version and official page reuse the indexed MP3 directly, failed or unbound sources refresh")
        SourceProtocol.fail = true
        let memoized=try await downloads.resolve(song,backing:false)
        precondition(memoized.audio == vocal.audio)
        let offline=AudioDownloads(session:URLSession(configuration:config))
        do { _ = try await offline.resolve(song,backing:false); fatalError("timeout accepted") }
        catch AudioDownloadError.connection { }
        print("PASS: connection failures report a retryable error")
        print("PASS: resolved sources remain available from memory without reloading the catalog")

        let sop = Hymn(id:29378,bookID:47,book:"赞美之泉",name:"全然向你",number:101,variant:"",category:"让赞美飞扬",vocalID:12696,backingID:0)
        let ling = Hymn(id:86516,bookID:172,book:"灵栖清泉",name:"Shaky Shaky Time",number:1,variant:"",category:"",vocalID:51691,backingID:51692)
        let legacySource = try await downloads.resolve(sop,backing:false)
        let alternate = try await downloads.resolve(ling,backing:true)
        precondition(legacySource.audio.query == "id=12696" && alternate.audio.query == "id=51692")
        precondition(legacySource.provider == "诗歌本原服务" && AudioDownloads.supports(sop) && !AudioDownloads.supports(sop,backing:true))
        precondition(AudioDownloads.supportsScore(sop) && AudioDownloads.supportsScore(ling))
        precondition(AudioDownloads.allowedSource(legacySource.audio))
        let directRequest=AudioDownloads.publicRequest(legacySource.audio,now:Date(timeIntervalSince1970:1_798_000_000))
        precondition(directRequest.value(forHTTPHeaderField:"appid") == "hymn")
        precondition(directRequest.url!.query!.contains("&timestamp=") && directRequest.url!.query!.contains("&code="))
        for bad in ["http://22.400400.icu:9003/api/download/music?id=12696", "https://22.400400.icu:9003/api/download/music?id=0", "https://22.400400.icu:9003/api/download/music?id=1&id=2", "https://22.400400.icu:9003/api/download/music?id=12696&code=old"] {
            precondition(!AudioDownloads.allowedSource(URL(string:bad)!))
        }
        do { _ = try await downloads.resolve(sop,backing:true); fatalError("missing backing ID accepted") }
        catch AudioDownloadError.unavailable { }
        print("PASS: original services resolve exact catalog recording IDs and keep vocal/backing identities distinct")
        let relatedBook=Hymn(id:102,bookID:200,book:"其他歌本",name:"同名候选",number:1,variant:"",category:"",vocalID:12696,backingID:0)
        precondition(AudioDownloads.supports(relatedBook))
        let relatedSource=try await downloads.resolve(relatedBook,backing:false)
        precondition(relatedSource.audio.query == "id=12696")
        print("PASS: explicitly selected recordings from other original books use their own recording ID")

        SourceProtocol.fail = false
        let unlisted = Hymn(id: 29830, bookID: 28, book: "小羊诗歌", name: "荣耀都归他",
                            number: 811, variant: "", category: "", vocalID: 13148, backingID: 0)
        let fallback = try await downloads.resolve(unlisted, backing: false)
        precondition(fallback.audio.query == "id=13148")
        do { _ = try await downloads.resolve(unlisted, backing: true); fatalError("vocal reused for missing backing") }
        catch AudioDownloadError.unavailable { }
        print("PASS: an unlisted official title can use only its own catalog recording for the requested mode")

        let original = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/cz.hymn/Data/Documents/诗歌本/music/51/u51889.mp3")
        let compressed = try await Task.detached { try AudioStorage.prepare(original,directory:temporary,quality:.standard) }.value
        let size = try compressed.resourceValues(forKeys:[.fileSizeKey]).fileSize!
        precondition(size < 5_000_000)
        let player = try AVAudioPlayer(contentsOf:compressed)
        precondition(abs(player.duration-299) < 0.15)
        let low = HymnDatabase.defaultRoot.appendingPathComponent("诗歌本/music/51/u51688.mp3")
        SourceProtocol.recording = try Data(contentsOf: low)
        let routed = AudioCache(root: temporary.appendingPathComponent("routed"))
        let recovered = try await downloads.fetch(sop, backing: false, cache: routed)
        let alias = try await downloads.fetch(relatedBook, backing: false, cache: routed)
        precondition(alias == recovered && routed.track(sop)?.source == legacySource.audio)
        precondition(SourceProtocol.serviceRequests.map(\.host) == ["11.40012122.xyz", "23.40012122.xyz"])
        precondition(SourceProtocol.serviceRequests.allSatisfy {
            $0.scheme == "https" && $0.port == 9000 && $0.query?.hasPrefix("id=12696&") == true
        })
        print("PASS: certificate error switches routes, keeps the recording ID and reuses a single cache entry")
        let python = temporary.appendingPathComponent("engines/network/bin/python")
        try FileManager.default.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: python, withDestinationURL: URL(fileURLWithPath: "/usr/bin/python3"))
        let broken = temporary.appendingPathComponent("unreachable.py")
        try """
        import pathlib, sys
        with pathlib.Path(__file__).with_suffix('.calls').open('a') as log:
            log.write('s' if '--serve-state' in sys.argv else 'f')
        sys.exit(1)
        """.write(to: broken, atomically: true, encoding: .utf8)
        let fallbackDownloads = AudioDownloads(session: URLSession(configuration: config), bridgeScript: broken,
                                               networkRoot: temporary)
        let fallbackCache = AudioCache(root: temporary.appendingPathComponent("fallback"))
        let failedStream = try await fallbackDownloads.begin(legacySource)
        precondition(failedStream == nil)
        _ = try await fallbackDownloads.fetch(sop, backing: false, cache: fallbackCache, afterStreamAttempt: legacySource)
        _ = try await fallbackDownloads.fetch(ling, backing: true, cache: fallbackCache)
        let calls = try String(contentsOf: temporary.appendingPathComponent("unreachable.calls"), encoding: .utf8)
        precondition(calls == "sf" && fallbackCache.track(sop)?.source == legacySource.audio)
        precondition(fallbackCache.track(ling, backing: true)?.source == alternate.audio)
        precondition(AudioDownloadError.network(URLError(.serverCertificateHasBadDate)) == .certificate)
        precondition(AudioDownloadError.network(URLError(.notConnectedToInternet)) == .offline)
        precondition(AudioDownloadError.network(URLError(.timedOut)) == .timedOut)
        print("PASS: failed stream startup and file requests use native downloads once with the exact recording")
        let stale = ["date": 0, "source": ["audio": "https://w247.net/files/songs/expired.mp3",
                                           "page": vocal.page.absoluteString]] as [String: Any]
        try JSONSerialization.data(withJSONObject: ["1-1-false": stale])
            .write(to: temporary.appendingPathComponent("resolved.json"))
        let refresh = AudioDownloads(session: URLSession(configuration: config), networkRoot: temporary)
        SourceProtocol.paths = []
        _ = try await refresh.fetch(song, backing: false, cache: routed, metadata: info)
        precondition(SourceProtocol.paths == ["/files/songs/expired.mp3", vocal.page.path, vocal.audio.path])
        precondition(routed.track(song)?.source == vocal.audio)
        print("PASS: a stale official MP3 refreshes from its bound song page and recovers on the same download")
        SourceProtocol.recording = try Data(contentsOf: compressed)
        downloads.quality = .original
        let originalAAC = try await downloads.fetch(ling, backing: false, cache: routed)
        precondition(originalAAC.pathExtension == "m4a")
        let cachedAAC = try Data(contentsOf: originalAAC)
        precondition(cachedAAC == SourceProtocol.recording)
        print("PASS: original AAC served as audio/mpeg retains its M4A container and bytes")
        downloads.quality = .standard
        let download = temporary.appendingPathComponent("download.tmp")
        try FileManager.default.copyItem(at: low, to: download)
        try AudioStorage.validateNative(download)
        try Data("invalid".utf8).write(to: download)
        do {
            try AudioStorage.validateNative(download)
            fatalError("native validation accepted invalid audio")
        } catch { }
        print("PASS: system audio decoder accepts a temporary MP3 download and rejects corrupt data")
        let compact = try await Task.detached { try AudioStorage.prepare(original,directory:temporary,quality:.compact) }.value
        let compactSize = try compact.resourceValues(forKeys: [.fileSizeKey]).fileSize!
        let compactPlayer = try AVAudioPlayer(contentsOf: compact)
        precondition(compactSize < size && abs(compactPlayer.duration - player.duration) < 0.15)
        print("PASS: 299s recording bytes, standard \(size), compact \(compactSize)")
        let unchanged = try AudioStorage.prepare(low,directory:temporary,quality:.compact)
        precondition(unchanged == low)
        print("PASS: AAC cache fully decodes, preserves duration, saves over half on the 320 kbps fixture; low bitrate stays unchanged")

        try FileManager.default.createSymbolicLink(at:temporary.appendingPathComponent("db"),withDestinationURL:HymnDatabase.defaultRoot.appendingPathComponent("db"))
        let database = try HymnDatabase(root:temporary)
        let timed = database.songs(ids:[895]).first!
        precondition(!database.timedLyrics(timed).isEmpty)
        try FileManager.default.createDirectory(at:database.audioCache.root,withIntermediateDirectories:true)
        let target = database.audioCache.root.appendingPathComponent("test.m4a")
        try FileManager.default.copyItem(at:compressed,to:target)
        try database.audioCache.save(DownloadedTrack(songID:timed.id,backing:false,filename:"test.m4a",provider:"Test",page:vocal.page,source:vocal.audio,sourceBytes:11961198,cachedBytes:size))
        precondition(database.audioURL(timed) == target && database.timedLyrics(timed).isEmpty)
        precondition(database.downloadedSongs().contains { $0.id == timed.id })
        precondition(AudioCache(root:database.audioCache.root).url(timed) == target)
        precondition(database.audioCache.track(source:vocal.audio,backing:false)?.filename == "test.m4a")
        try database.audioCache.pin(timed, backing: false, keep: true)
        SourceProtocol.fail = false
        let reused = try await downloads.fetch(song,backing:false,cache:database.audioCache)
        precondition(reused == target && database.audioCache.url(song) == target)
        precondition(database.audioCache.track(song)?.keepOffline != true)
        precondition(database.audioCache.cleanupPreview().count == 0)
        print("PASS: cache persists, appears in downloads and never reuses original LRC for another recording")
        print("PASS: repeated official source URLs share one cached recording")
        let invalid = temporary.appendingPathComponent("bad.mp3"); try Data("<html>error</html>".utf8).write(to:invalid)
        do { _ = try AudioStorage.prepare(invalid,directory:temporary,quality:.standard); fatalError("HTML accepted as audio") } catch { }
        print("PASS: HTML/error responses cannot become playable cache entries")
    }
}
