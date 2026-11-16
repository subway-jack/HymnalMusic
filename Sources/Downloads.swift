import Foundation
import AVFoundation
import Combine
import CryptoKit

struct DownloadedTrack: Codable {
    let songID: Int
    let backing: Bool
    let filename: String
    let provider: String
    let page: URL
    let source: URL
    let sourceBytes: Int
    let cachedBytes: Int
    var lastAccess: Date? = nil
    var keepOffline: Bool? = nil
}

/// Public recordings keep their own song/version identity, separate from the old service's IDs.
final class AudioCache: @unchecked Sendable {
    let root: URL
    private let lock = NSLock()
    private var tracks: [String:DownloadedTrack] = [:]
    var limitBytes: Int = 1_000_000_000
    private var protectedFiles = Set<String>()
    init(root: URL) {
        self.root = root
        if let data = try? Data(contentsOf:root.appendingPathComponent("tracks.json")),
           let saved = try? JSONDecoder().decode([String:DownloadedTrack].self,from:data) { tracks = saved }
    }
    private func key(_ id:Int,_ backing:Bool) -> String { "\(id)-\(backing ? "backing" : "vocal")" }
    func track(_ song:Hymn,backing:Bool = false) -> DownloadedTrack? {
        lock.lock(); defer { lock.unlock() }
        guard let track = tracks[key(song.id,backing)], FileManager.default.fileExists(atPath:root.appendingPathComponent(track.filename).path) else { return nil }
        return track
    }
    func url(_ song:Hymn,backing:Bool = false) -> URL? { track(song,backing:backing).map { root.appendingPathComponent($0.filename) } }
    func track(source:URL,backing:Bool) -> DownloadedTrack? {
        lock.lock(); defer { lock.unlock() }
        return tracks.values.first { $0.source == source && $0.backing == backing && FileManager.default.fileExists(atPath:root.appendingPathComponent($0.filename).path) }
    }
    var songIDs:[Int] {
        lock.lock(); defer { lock.unlock() }
        return Array(Set(tracks.values.filter { FileManager.default.fileExists(atPath:root.appendingPathComponent($0.filename).path) }.map(\.songID)))
    }
    var fileURLs:Set<URL> {
        lock.lock(); defer { lock.unlock() }
        return Set(tracks.values.map { root.appendingPathComponent($0.filename) }.filter { FileManager.default.fileExists(atPath:$0.path) })
    }
    func save(_ track:DownloadedTrack) throws {
        lock.lock(); defer { lock.unlock() }
        var updated = tracks; updated[key(track.songID,track.backing)] = track
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try JSONEncoder().encode(updated).write(to:root.appendingPathComponent("tracks.json"),options:.atomic)
        tracks = updated
    }
    var usedBytes: Int {
        fileURLs.reduce(0) { $0 + ((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
    }
    func protect(_ url:URL?) {
        lock.lock(); defer { lock.unlock() }
        protectedFiles = url.map { Set([$0.lastPathComponent]) } ?? []
    }
    func touch(_ song:Hymn,backing:Bool) {
        guard var item = track(song,backing:backing) else { return }
        item.lastAccess = Date(); try? save(item)
    }
    func pin(_ song:Hymn,backing:Bool,keep:Bool) throws {
        guard var item = track(song,backing:backing) else { return }
        item.keepOffline = keep; try save(item)
    }
    /// Only evict this client's reproducible download cache; original/imported files stay outside it.
    @discardableResult
    func makeRoom(for bytes:Int,keeping:Set<String> = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let groups = Dictionary(grouping:tracks.values,by: \.filename)
        var usage = groups.keys.reduce(0) { $0 + ((try? root.appendingPathComponent($1).resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
        let safe = groups.filter { name,items in
            !keeping.contains(name) && !protectedFiles.contains(name) && !items.contains { $0.keepOffline == true }
        }.sorted { a,b in
            (a.value.compactMap(\.lastAccess).max() ?? .distantPast) < (b.value.compactMap(\.lastAccess).max() ?? .distantPast)
        }
        guard usage + bytes - safe.reduce(0, { $0 + ((try? root.appendingPathComponent($1.key).resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }) <= limitBytes else { throw AudioDownloadError.storageFull }
        var removed = 0
        for (name,_) in safe where usage + bytes > limitBytes {
            let file = root.appendingPathComponent(name)
            let size = (try? file.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0
            if FileManager.default.fileExists(atPath:file.path) { try FileManager.default.removeItem(at:file) }
            usage -= size; removed += size
            tracks = tracks.filter { $0.value.filename != name }
        }
        if removed > 0 { try JSONEncoder().encode(tracks).write(to:root.appendingPathComponent("tracks.json"),options:.atomic) }
        return removed
    }
}

enum AudioDownloadError: LocalizedError {
    case unavailable, connection, invalid, missingEncoder, storageFull
    var errorDescription:String? {
        switch self {
        case .unavailable: return "这首诗歌暂未提供所选版本的音源，可以切换原唱／伴奏或导入音频。"
        case .connection: return "音源服务暂时连接失败，请稍后点播放重试。"
        case .invalid: return "下载内容未通过音频校验，未保存到曲库，请重试。"
        case .missingEncoder: return "本机缺少音频转换工具。"
        case .storageFull: return "音频缓存空间不足。请提高缓存上限，或取消部分离线保留。"
        }
    }
}

enum AudioStorage {
    static let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    static let ffprobe = "/opt/homebrew/bin/ffprobe"
    private static func run(_ executable:String,_ args:[String]) throws -> Data {
        let process = Process(); process.executableURL = URL(fileURLWithPath:executable); process.arguments = args
        let output = Pipe(); process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AudioDownloadError.invalid }
        return data
    }
    static func inspect(_ url:URL) throws -> (duration:Double,bitrate:Double) {
        let data = try run(ffprobe,["-v","error","-show_entries","format=duration,bit_rate","-of","json",url.path])
        guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any], let format = json["format"] as? [String:Any],
              let duration = Double(format["duration"] as? String ?? ""),duration > 1,duration.isFinite else { throw AudioDownloadError.invalid }
        return (duration,Double(format["bit_rate"] as? String ?? "") ?? 0)
    }
    /// Re-encode only high bitrate sources; never increase size or accept a truncated result.
    static func prepare(_ source:URL,directory:URL,compress:Bool) throws -> URL {
        let original = try inspect(source)
        _ = try run(ffmpeg,["-v","error","-nostdin","-i",source.path,"-f","null","-"])
        guard compress,original.bitrate > 140_000 else { return source }
        let target = directory.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            _ = try run(ffmpeg,["-v","error","-nostdin","-y","-i",source.path,"-map","0:a:0","-c:a","aac_at","-b:a","128k","-movflags","+faststart",target.path])
            let encoded = try inspect(target)
            guard abs(encoded.duration-original.duration) < 0.15 else { throw AudioDownloadError.invalid }
            _ = try run(ffmpeg,["-v","error","-nostdin","-i",target.path,"-f","null","-"])
            let size = try target.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            let before = try source.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
            if size >= before { try? FileManager.default.removeItem(at:target); return source }
            return target
        } catch {
            // The source was fully validated above. Conversion failure keeps that original.
            try? FileManager.default.removeItem(at:target); return source
        }
    }
}

struct PublicAudioSource: Codable {
    let page:URL
    let audio:URL
    var provider:String { audio.host == "w247.net" ? "小羊诗歌官网" : "诗歌本原服务" }
}
private struct ResolvedSource:Codable {let date:Date; let source:PublicAudioSource}

struct ProgressiveState: Decodable {
    let url:URL
    let received:Int
    let total:Int
    let complete:Bool
    let error:String?
}

final class AudioTransfer: @unchecked Sendable {
    let file:URL
    let state:URL
    let job:HymnNetworkJob
    init(file:URL,state:URL,job:HymnNetworkJob) { self.file=file; self.state=state; self.job=job }
    func snapshot() -> ProgressiveState? { (try? Data(contentsOf:state)).flatMap { try? JSONDecoder().decode(ProgressiveState.self,from:$0) } }
    func cancel() { job.cancel() }
    deinit {
        let job=job; job.cancel()
        let files=[file,state,state.deletingPathExtension().appendingPathExtension("new"),file.appendingPathExtension("partial"),file.appendingPathExtension("log")]
        Task.detached(priority:.utility) {
            for _ in 0..<100 where !job.hasFinished {try? await Task.sleep(nanoseconds:50_000_000)}
            for url in files {try? FileManager.default.removeItem(at:url)}
        }
    }
}

final class HymnNetworkJob: @unchecked Sendable {
    let process:Process
    private let lock=NSLock()
    private var cancelled=false
    private var finished=false
    init(_ process:Process) { self.process=process }
    func run() throws -> Bool {
        lock.lock()
        guard !cancelled else { finished=true; lock.unlock(); return false }
        do { try process.run() } catch { finished=true; lock.unlock(); throw error }
        lock.unlock(); process.waitUntilExit()
        lock.lock(); finished=true; lock.unlock()
        return process.terminationStatus == 0
    }
    var hasFinished:Bool { lock.lock(); defer {lock.unlock()}; return finished }
    func cancel() {
        lock.lock(); defer { lock.unlock() }; cancelled=true
        if process.isRunning { process.terminate() }
    }
}

@MainActor
final class AudioDownloads: ObservableObject {
    @Published var status = ""
    @Published var working = false
    @Published var progress:Double = 0
    var compress = true
    private let session:URLSession
    private let bridgeScript:URL?
    private let networkRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/HymnalMusic")
    private var pages:[URL:(Date,String)] = [:]
    private var resolved:[String:ResolvedSource]=[:]
    init(session:URLSession? = nil,bridgeScript:URL? = nil) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 180
        self.session = session ?? URLSession(configuration:config)
        self.bridgeScript = session == nil ? bridgeScript ?? Bundle.main.url(forResource:"hymnal_network",withExtension:"py") : nil
        if session == nil,let data=try? Data(contentsOf:networkRoot.appendingPathComponent("resolved.json")),let saved=try? JSONDecoder().decode([String:ResolvedSource].self,from:data) {resolved=saved}
    }
    private func resource(_ url:URL,maximum:Int) async throws -> (URL,URLResponse) {
        let python=networkRoot.appendingPathComponent("engines/network/bin/python")
        guard let script=bridgeScript,FileManager.default.isExecutableFile(atPath:python.path) else {
            let request=Self.publicRequest(url)
            let (file,response)=try await session.download(for:request)
            if url.host == "22.400400.icu" {
                guard response.url == request.url,let http=response as? HTTPURLResponse,
                      let canonical=HTTPURLResponse(url:url,statusCode:http.statusCode,httpVersion:nil,
                                                   headerFields:["Content-Type":http.value(forHTTPHeaderField:"Content-Type") ?? ""]) else {
                    try? FileManager.default.removeItem(at:file)
                    throw AudioDownloadError.invalid
                }
                return (file,canonical)
            }
            return (file,response)
        }
        let temporary=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-network-"+UUID().uuidString)
        let metadata=temporary.appendingPathExtension("json")
        let log=temporary.appendingPathExtension("log")
        let process=Process(); process.executableURL=python
        process.arguments=[script.path,"--url",url.absoluteString,"--output",temporary.path,"--cache",networkRoot.appendingPathComponent("network").path,"--max-bytes",String(maximum)]
        var environment=ProcessInfo.processInfo.environment
        environment["PYTHONDONTWRITEBYTECODE"]="1"; process.environment=environment
        let job=HymnNetworkJob(process)
        do {
            let succeeded=try await withTaskCancellationHandler(operation: {
                try await Task.detached(priority:.utility) {
                    FileManager.default.createFile(atPath:metadata.path,contents:nil)
                    FileManager.default.createFile(atPath:log.path,contents:nil)
                    let output=try FileHandle(forWritingTo:metadata); let error=try FileHandle(forWritingTo:log)
                    defer { try? output.close(); try? error.close() }
                    process.standardOutput=output; process.standardError=error
                    return try job.run()
                }.value
            },onCancel:{job.cancel()})
            try Task.checkCancellation()
            guard succeeded,let data=try? Data(contentsOf:metadata),let result=try JSONSerialization.jsonObject(with:data) as? [String:Any],
                  result["status"] as? Int == 200,result["verified_tls"] as? Bool == true,
                  let final=URL(string:result["url"] as? String ?? ""),Self.allowedSource(final),
                  let response=HTTPURLResponse(url:final,statusCode:200,httpVersion:"HTTP/2",headerFields:nil) else { throw AudioDownloadError.connection }
            try? FileManager.default.removeItem(at:metadata); try? FileManager.default.removeItem(at:log)
            return (temporary,response)
        } catch {
            try? FileManager.default.removeItem(at:temporary); try? FileManager.default.removeItem(at:metadata); try? FileManager.default.removeItem(at:log)
            throw error
        }
    }
    static func supportsScore(_ song:Hymn) -> Bool { song.id > 0 && song.id < Int(Int32.max) && song.bookID > 0 }
    static func supports(_ song:Hymn,backing:Bool=false) -> Bool {
        if song.book == "小羊诗歌" { return true }
        return (backing ? song.backingID : song.vocalID) > 0
    }
    static func originalSource(_ song:Hymn,backing:Bool) -> PublicAudioSource? {
        guard song.book != "小羊诗歌" else { return nil }
        let recording=backing ? song.backingID : song.vocalID
        guard recording > 0,recording < Int(Int32.max),let audio=URL(string:"https://22.400400.icu:9003/api/download/music?id=\(recording)") else { return nil }
        return PublicAudioSource(page:URL(string:"https://12180.net/")!,audio:audio)
    }
    static func allowedSource(_ url:URL) -> Bool {
        guard url.scheme == "https",url.user == nil,url.password == nil,url.fragment == nil else { return false }
        if url.host == "w247.net" { return url.port == nil || url.port == 443 }
        guard url.host == "22.400400.icu",url.port == 9003,["/api/download/music","/api/download/image"].contains(url.path),
              let items=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems,items.count == 1,
              items[0].name == "id",let value=items[0].value,let id=Int(value),id > 0,id < Int(Int32.max),String(id) == value else { return false }
        return true
    }
    static func publicRequest(_ url:URL,now:Date=Date()) -> URLRequest {
        var request=URLRequest(url:url)
        guard allowedSource(url),url.host == "22.400400.icu" else { return request }
        func md5(_ value:String) -> String { Insecure.MD5.hash(data:Data(value.utf8)).map {String(format:"%02x",$0)}.joined() }
        var calendar=Calendar(identifier:.gregorian); calendar.timeZone=TimeZone.current
        let epoch=calendar.date(from:DateComponents(year:2010,month:1,day:1))!
        let stamp=Int(now.timeIntervalSince1970)-Int(epoch.timeIntervalSince1970)
        var components=URLComponents(url:url,resolvingAgainstBaseURL:false)!
        let id=components.queryItems![0].value!
        let code=String(md5("\(stamp)\(id)").dropFirst(12).prefix(4))
        components.queryItems! += [URLQueryItem(name:"timestamp",value:String(stamp)),URLQueryItem(name:"code",value:code)]
        request.url=components.url
        let milliseconds=String(Int64(now.timeIntervalSince1970*1000))
        request.setValue("hymn",forHTTPHeaderField:"appid")
        request.setValue(milliseconds,forHTTPHeaderField:"timestamp")
        request.setValue(md5("hymnshigeben"+milliseconds),forHTTPHeaderField:"token")
        return request
    }
    static func normalized(_ text:String) -> String {
        let plain = text.applyingTransform(StringTransform("Traditional-Simplified"),reverse:false) ?? text
        return plain.lowercased().replacingOccurrences(of:"祢",with:"你").filter { $0.isLetter || $0.isNumber }
    }
    static func links(_ html:String,base:URL) -> [(url:URL,label:String)] {
        let regex = try! NSRegularExpression(pattern:"<a\\b[^>]*href=[\"']([^\"']+)[\"'][^>]*>([\\s\\S]*?)</a>",options:.caseInsensitive)
        let ns = html as NSString
        return regex.matches(in:html,range:NSRange(location:0,length:ns.length)).compactMap { match in
            let href = ns.substring(with:match.range(at:1)).replacingOccurrences(of:"&amp;",with:"&")
            let label = ns.substring(with:match.range(at:2)).replacingOccurrences(of:"<[^>]+>",with:"",options:.regularExpression).replacingOccurrences(of:"&nbsp;",with:" ")
            guard let url = URL(string:href,relativeTo:base)?.absoluteURL,url.scheme == "https",url.host == "w247.net" else { return nil }
            return (url,label.trimmingCharacters(in:.whitespacesAndNewlines))
        }
    }
    private func html(_ url:URL) async throws -> String {
        if let (date,text)=pages[url],Date().timeIntervalSince(date) < 86400 { return text }
        do {
            let data:Data; let response:URLResponse
            if bridgeScript != nil {
                let (file,fetched)=try await resource(url,maximum:5_000_000)
                defer { try? FileManager.default.removeItem(at:file) }
                data=try Data(contentsOf:file); response=fetched
            } else { (data,response)=try await session.data(from:url) }
            guard let http = response as? HTTPURLResponse,http.statusCode == 200,data.count < 5_000_000,
                  let text = String(data:data,encoding:.utf8) else { throw AudioDownloadError.connection }
            pages[url]=(Date(),text)
            return text
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw AudioDownloadError.connection }
    }
    /// The loopback player and the cache consume the same verified HTTPS transfer.
    func begin(_ source:PublicAudioSource) async throws -> AudioTransfer? {
        let python=networkRoot.appendingPathComponent("engines/network/bin/python")
        guard let script=bridgeScript,FileManager.default.isExecutableFile(atPath:python.path) else { return nil }
        let file=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-stream-"+UUID().uuidString)
        let state=file.appendingPathExtension("json")
        let process=Process(); process.executableURL=python
        process.arguments=[script.path,"--url",source.audio.absoluteString,"--output",file.path,"--cache",networkRoot.appendingPathComponent("network").path,"--max-bytes","60000000","--serve-state",state.path]
        process.standardOutput=FileHandle.nullDevice; process.standardError=FileHandle.nullDevice
        var environment=ProcessInfo.processInfo.environment; environment["PYTHONDONTWRITEBYTECODE"]="1"; process.environment=environment
        let job=HymnNetworkJob(process)
        let transfer=AudioTransfer(file:file,state:state,job:job)
        Task.detached(priority:.utility) { _ = try? job.run() }
        return try await withTaskCancellationHandler(operation: {
            for _ in 0..<240 {
                try Task.checkCancellation()
                if let snapshot=transfer.snapshot() {
                    if snapshot.error != nil { throw AudioDownloadError.connection }
                    if snapshot.total > 0 { return transfer }
                    if snapshot.complete { return transfer }
                }
                if job.hasFinished { throw AudioDownloadError.connection }
                try await Task.sleep(nanoseconds:100_000_000)
            }
            throw AudioDownloadError.connection
        },onCancel:{job.cancel()})
    }
    func finish(_ transfer:AudioTransfer,source:PublicAudioSource,song:Hymn,backing:Bool,cache:AudioCache) async throws -> URL {
        working=true; defer {working=false}
        while true {
            try Task.checkCancellation()
            if let snapshot=transfer.snapshot() {
                if snapshot.error != nil { throw AudioDownloadError.connection }
                progress=snapshot.total > 0 ? Double(snapshot.received)/Double(snapshot.total) : 0
                status="正在缓存 \(song.name) · \(Int(progress*100))%"
                if snapshot.complete { break }
            }
            if transfer.job.hasFinished { throw AudioDownloadError.connection }
            try await Task.sleep(nanoseconds:250_000_000)
        }
        return try await storeFile(transfer.file,source:source,song:song,backing:backing,cache:cache)
    }
    private func songPage(_ song:Hymn) async throws -> URL {
        guard song.book == "小羊诗歌" else { throw AudioDownloadError.unavailable }
        let catalogURL = URL(string:"https://w247.net/catalog/")!
        let catalog = try await html(catalogURL)
        let candidates = Set(Self.links(catalog,base:catalogURL).filter { $0.url.path.hasPrefix("/songs/") && Self.normalized($0.label) == Self.normalized(song.name) }.map(\.url))
        guard candidates.count == 1,let page = candidates.first else { throw AudioDownloadError.unavailable }
        return page
    }
    func resolve(_ song:Hymn,backing:Bool) async throws -> PublicAudioSource {
        if let source=Self.originalSource(song,backing:backing) { return source }
        guard Self.supports(song,backing:backing) else { throw AudioDownloadError.unavailable }
        let key="\(song.bookID)-\(song.id)-\(backing)"
        if let cached=resolved[key],Date().timeIntervalSince(cached.date) < 86400 {return cached.source}
        let page=try await songPage(song)
        let content = try await html(page)
        let label = backing ? "mp3伴奏音乐" : "mp3原唱音乐"
        guard let source = Self.links(content,base:page).first(where:{ Self.normalized($0.label) == label && $0.url.pathExtension.lowercased() == "mp3" }) else { throw AudioDownloadError.unavailable }
        let result=PublicAudioSource(page:page,audio:source.url)
        resolved[key]=ResolvedSource(date:Date(),source:result)
        if bridgeScript != nil {
            try? FileManager.default.createDirectory(at:networkRoot,withIntermediateDirectories:true)
            try? JSONEncoder().encode(resolved).write(to:networkRoot.appendingPathComponent("resolved.json"),options:.atomic)
        }
        return result
    }
    func fetchScore(_ song:Hymn,assets:LocalAssets,original:Bool=true) async throws {
        if original {
            if assets.originalScore(song) != nil {return}
            guard Self.supportsScore(song),let url=URL(string:"https://22.400400.icu:9003/api/download/image?id=\(song.id)") else {throw AudioDownloadError.unavailable}
            let (file,response)=try await resource(url,maximum:20_000_000)
            defer {try? FileManager.default.removeItem(at:file)}
            guard let http=response as? HTTPURLResponse else {throw AudioDownloadError.invalid}
            if [404,410].contains(http.statusCode) {throw AudioDownloadError.unavailable}
            guard http.statusCode == 200,response.url == url else {throw AudioDownloadError.invalid}
            let work=Task.detached(priority:.utility) {
                try Task.checkCancellation()
                guard (try file.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0) < 20_000_000 else {throw AudioDownloadError.invalid}
                let reader=try FileHandle(forReadingFrom:file)
                let prefix=try reader.read(upToCount:16) ?? Data();try reader.close()
                let type:String
                if prefix.starts(with:[0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) {type="png"}
                else if prefix.starts(with:[0xff,0xd8,0xff]) {type="jpg"}
                else if prefix.starts(with:Data("GIF8".utf8)) {type="gif"}
                else {throw AudioDownloadError.invalid}
                let typed=file.appendingPathExtension(type)
                try FileManager.default.moveItem(at:file,to:typed)
                defer {try? FileManager.default.removeItem(at:typed)}
                try assets.importScore(typed,song:song,original:true)
            }
            try await withTaskCancellationHandler(operation:{try await work.value},onCancel:{work.cancel()})
            return
        }
        guard song.book == "小羊诗歌" else {throw AudioDownloadError.unavailable}
        let page=try await songPage(song)
        let content=try await html(page)
        let links=Self.links(content,base:page).filter {$0.url.pathExtension.lowercased() == "pdf"}
        guard let pdf=links.first(where:{Self.normalized($0.label) == "pdf单页谱"}) ?? links.first(where:{Self.normalized($0.label) == "pdfa5歌谱"}) else {throw AudioDownloadError.unavailable}
        let (file,response)=try await resource(pdf.url,maximum:20_000_000)
        defer {try? FileManager.default.removeItem(at:file)}
        guard let http=response as? HTTPURLResponse,http.statusCode == 200,response.url?.host == "w247.net",response.url?.scheme == "https" else {throw AudioDownloadError.invalid}
        let data=try Data(contentsOf:file)
        guard data.count < 20_000_000,data.starts(with:Data("%PDF-".utf8)) else {throw AudioDownloadError.invalid}
        let temporary=file.appendingPathExtension("pdf")
        try data.write(to:temporary); defer {try? FileManager.default.removeItem(at:temporary)}
        try assets.importScore(temporary,song:song)
    }
    func fetch(_ song:Hymn,backing:Bool,cache:AudioCache) async throws -> URL {
        if let url = cache.url(song,backing:backing) { return url }
        working = true; status = "正在查找 \(song.name) 的官网音源…"
        defer { working = false }
        let source = try await resolve(song,backing:backing)
        try Task.checkCancellation()
        if let existing = cache.track(source:source.audio,backing:backing) {
            try cache.save(DownloadedTrack(songID:song.id,backing:backing,filename:existing.filename,provider:existing.provider,page:source.page,source:source.audio,sourceBytes:existing.sourceBytes,cachedBytes:existing.cachedBytes,lastAccess:Date(),keepOffline:existing.keepOffline))
            status = "已缓存 · \(source.provider)"
            return cache.root.appendingPathComponent(existing.filename)
        }
        status = "正在下载 \(song.name)…"
        let (temporary,response): (URL,URLResponse)
        do { (temporary,response) = try await resource(source.audio,maximum:250_000_000) }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw AudioDownloadError.connection }
        defer { try? FileManager.default.removeItem(at:temporary) }
        guard let http = response as? HTTPURLResponse,http.statusCode == 200,
              let url=response.url,Self.allowedSource(url) else { throw AudioDownloadError.invalid }
        return try await storeFile(temporary,source:source,song:song,backing:backing,cache:cache)
    }
    private func storeFile(_ temporary:URL,source:PublicAudioSource,song:Hymn,backing:Bool,cache:AudioCache) async throws -> URL {
        let bytes = try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard bytes > 1024,bytes < 250_000_000 else { throw AudioDownloadError.invalid }
        let work = cache.root.appendingPathComponent(".work-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:work) }
        let input = work.appendingPathComponent("source.mp3"); try FileManager.default.copyItem(at:temporary,to:input)
        status = compress ? "正在校验音频并优化体积…" : "正在校验音频…"
        let compress = compress
        let result = try await Task.detached(priority:.utility) { try AudioStorage.prepare(input,directory:work,compress:compress) }.value
        try Task.checkCancellation()
        let digest=try await Task.detached(priority:.utility) { SHA256.hash(data:try Data(contentsOf:result)).map {String(format:"%02x",$0)}.joined() }.value
        let filename = "\(digest).\(result.pathExtension)"
        let target = cache.root.appendingPathComponent(filename)
        let exists=FileManager.default.fileExists(atPath:target.path)
        let size=try result.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        try cache.makeRoom(for:exists ? 0 : size,keeping:[filename])
        if !exists { try FileManager.default.moveItem(at:result,to:target) }
        let cachedBytes = try target.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        do {
            try cache.save(DownloadedTrack(songID:song.id,backing:backing,filename:filename,provider:source.provider,page:source.page,source:source.audio,sourceBytes:bytes,cachedBytes:cachedBytes,lastAccess:Date()))
        } catch { if !exists { try? FileManager.default.removeItem(at:target) }; throw error }
        status = "已下载 · \(source.provider)"
        return target
    }
}
