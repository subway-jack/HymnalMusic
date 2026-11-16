import Foundation
import AVFoundation

final class SourceProtocol: URLProtocol, @unchecked Sendable {
    static var fail = false
    override class func canInit(with request:URLRequest) -> Bool { true }
    override class func canonicalRequest(for request:URLRequest) -> URLRequest { request }
    override func startLoading() {
        if Self.fail { client?.urlProtocol(self,didFailWithError:URLError(.timedOut)); return }
        let url = request.url!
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

        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-download-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:temporary) }
        let original = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers/cz.hymn/Data/Documents/诗歌本/music/51/u51889.mp3")
        let compressed = try await Task.detached { try AudioStorage.prepare(original,directory:temporary,compress:true) }.value
        let size = try compressed.resourceValues(forKeys:[.fileSizeKey]).fileSize!
        precondition(size < 5_000_000)
        let player = try AVAudioPlayer(contentsOf:compressed)
        precondition(abs(player.duration-299) < 0.15)
        let low = HymnDatabase.defaultRoot.appendingPathComponent("诗歌本/music/51/u51688.mp3")
        let unchanged = try AudioStorage.prepare(low,directory:temporary,compress:true)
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
        SourceProtocol.fail = false
        let reused = try await downloads.fetch(song,backing:false,cache:database.audioCache)
        precondition(reused == target && database.audioCache.url(song) == target)
        print("PASS: cache persists, appears in downloads and never reuses original LRC for another recording")
        print("PASS: repeated official source URLs share one cached recording")
        let invalid = temporary.appendingPathComponent("bad.mp3"); try Data("<html>error</html>".utf8).write(to:invalid)
        do { _ = try AudioStorage.prepare(invalid,directory:temporary,compress:true); fatalError("HTML accepted as audio") } catch { }
        print("PASS: HTML/error responses cannot become playable cache entries")
    }
}
