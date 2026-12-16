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
    private var accessTimesChanged = false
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
    func reuse(_ source: PublicAudioSource, for song: Hymn, backing: Bool) throws -> URL? {
        if let url = url(song, backing: backing) { return url }
        guard let existing = track(source: source.audio, backing: backing) else { return nil }
        let alias = DownloadedTrack(songID: song.id, backing: backing, filename: existing.filename,
                                    provider: existing.provider, page: source.page, source: source.audio,
                                    sourceBytes: existing.sourceBytes, cachedBytes: existing.cachedBytes,
                                    lastAccess: Date())
        try save(alias)
        return root.appendingPathComponent(alias.filename)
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
        accessTimesChanged = false
    }
    var usedBytes: Int {
        fileURLs.reduce(0) { $0 + ((try? $1.resourceValues(forKeys:[.fileSizeKey]).fileSize) ?? 0) }
    }
    func protect(_ url:URL?) {
        lock.lock(); defer { lock.unlock() }
        protectedFiles = url.map { Set([$0.lastPathComponent]) } ?? []
    }
    func touch(_ song: Hymn, backing: Bool) {
        lock.lock(); defer { lock.unlock() }
        let id = key(song.id, backing)
        guard tracks[id] != nil else { return }
        // Eviction sees the new timestamp immediately. Batch disk writes
        // during rapid skips and always serialize the latest pin/file state.
        tracks[id]?.lastAccess = Date()
        guard !accessTimesChanged else { return }
        accessTimesChanged = true
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.flushAccessTimes()
        }
    }
    func flushAccessTimes() {
        lock.lock(); defer { lock.unlock() }
        guard accessTimesChanged else { return }
        accessTimesChanged = false
        try? JSONEncoder().encode(tracks).write(to: root.appendingPathComponent("tracks.json"), options: .atomic)
    }
    func pin(_ song:Hymn,backing:Bool,keep:Bool) throws {
        guard var item = track(song,backing:backing) else { return }
        item.keepOffline = keep; try save(item)
    }
    struct Cleanup {
        fileprivate var files: [String] = []
        fileprivate(set) var bytes = 0
        fileprivate(set) var remainingBytes = 0
        let targetBytes: Int?
        var count: Int { files.count }
    }

    /// A file is reclaimable only when every alias is eligible.
    private func cleanupPlan(keeping: Set<String>, budget: Int?) -> Cleanup {
        let groups = Dictionary(grouping: tracks.values, by: \.filename)
        var usage = 0
        var eligible: [(name: String, bytes: Int, lastAccess: Date)] = []
        for (name, items) in groups {
            let file = root.appendingPathComponent(name)
            guard file.lastPathComponent == name, ["mp3", "m4a", "wav"].contains(file.pathExtension.lowercased()),
                  let info = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  let size = info.fileSize, info.isRegularFile == true, info.isSymbolicLink != true else { continue }
            usage += size
            guard !keeping.contains(name), !protectedFiles.contains(name),
                  !items.contains(where: { $0.keepOffline == true }) else { continue }
            eligible.append((name, size, items.compactMap(\.lastAccess).max() ?? .distantPast))
        }
        var plan = Cleanup(remainingBytes: usage, targetBytes: budget)
        for file in eligible.sorted(by: { ($0.lastAccess, $0.name) < ($1.lastAccess, $1.name) }) {
            if let budget, plan.remainingBytes <= budget { break }
            plan.files.append(file.name)
            plan.bytes += file.bytes
            plan.remainingBytes -= file.bytes
        }
        return plan
    }

    func cleanupPreview(to targetBytes: Int? = nil) -> Cleanup {
        lock.lock(); defer { lock.unlock() }
        return cleanupPlan(keeping: [], budget: targetBytes)
    }

    func clear(_ preview: Cleanup) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        // Check pins and playback again, and exclude files added after the preview.
        let keeping = Set(tracks.values.map(\.filename)).subtracting(preview.files)
        return try remove(cleanupPlan(keeping: keeping, budget: preview.targetBytes))
    }

    @discardableResult
    func makeRoom(for bytes: Int, keeping: Set<String> = []) throws -> Int {
        lock.lock(); defer { lock.unlock() }
        let budget = limitBytes - bytes
        let plan = cleanupPlan(keeping: keeping, budget: budget)
        guard plan.remainingBytes <= budget else { throw AudioDownloadError.storageFull }
        return try remove(plan)
    }

    private func remove(_ plan: Cleanup) throws -> Int {
        guard !plan.files.isEmpty else { return 0 }
        let manager = FileManager.default
        let staging = root.appendingPathComponent(".evict-" + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        var moved = Set<String>()
        do {
            for name in plan.files {
                try manager.moveItem(at: root.appendingPathComponent(name), to: staging.appendingPathComponent(name))
                moved.insert(name)
            }
            let updated = tracks.filter { !moved.contains($0.value.filename) }
            try JSONEncoder().encode(updated).write(to: root.appendingPathComponent("tracks.json"), options: .atomic)
            tracks = updated
            accessTimesChanged = false
        } catch {
            for name in moved {
                try manager.moveItem(at: staging.appendingPathComponent(name), to: root.appendingPathComponent(name))
            }
            try? manager.removeItem(at: staging)
            throw error
        }
        try manager.removeItem(at: staging)
        return plan.bytes
    }
}

enum AudioDownloadError: LocalizedError {
    case unavailable, connection, offline, timedOut, certificate, invalid, missingEncoder, storageFull
    static func network(_ error: Error) -> AudioDownloadError {
        if let error = error as? AudioDownloadError { return error }
        guard let error = error as? URLError else { return .connection }
        switch error.code {
        case .notConnectedToInternet: return .offline
        case .timedOut: return .timedOut
        case .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateUntrusted, .serverCertificateHasUnknownRoot: return .certificate
        default: return .connection
        }
    }
    var errorDescription:String? {
        switch self {
        case .unavailable: return "这首诗歌暂未提供所选版本的音源，可以切换原唱／伴奏或导入音频。"
        case .connection: return "音源服务暂时连接失败，请稍后点播放重试。"
        case .offline: return "当前没有网络连接。连接网络后可重试，已缓存的歌曲可以离线播放。"
        case .timedOut: return "连接音源服务超时，请稍后重试。"
        case .certificate: return "音源服务的证书验证失败。请检查系统日期和时间，或稍后重试。"
        case .invalid: return "下载内容未通过音频校验，未保存到曲库，请重试。"
        case .missingEncoder: return "本机缺少音频转换工具。"
        case .storageFull: return "音频缓存空间不足。请提高缓存上限，或取消部分离线保留。"
        }
    }
}

enum CacheQuality: Int, CaseIterable {
    case compact = 96, standard = 128, original = 0

    var title: String {
        switch self {
        case .compact: return "节省空间 · AAC 96 kbps"
        case .standard: return "标准 · AAC 128 kbps"
        case .original: return "原始音质"
        }
    }
}

enum AudioStorage {
    static let ffmpeg = "/opt/homebrew/bin/ffmpeg"
    static let ffprobe = "/opt/homebrew/bin/ffprobe"
    static let canTranscode = [ffmpeg, ffprobe].allSatisfy { FileManager.default.isExecutableFile(atPath: $0) }
    static func fileExtension(_ prefix: Data) -> String? {
        if prefix.starts(with: "ID3".utf8) || (prefix.count >= 2 && prefix[0] == 255 && prefix[1] & 224 == 224) {
            return "mp3"
        }
        guard prefix.count >= 12, prefix[4..<8].elementsEqual("ftyp".utf8) else { return nil }
        let size = prefix.prefix(4).reduce(0) { $0 * 256 + Int($1) }
        let brand = String(decoding: prefix[8..<12], as: UTF8.self)
        guard (16...4096).contains(size), ["M4A ", "mp42", "mp41", "isom"].contains(brand) else { return nil }
        return "m4a"
    }

    private static func run(_ executable:String,_ args:[String]) throws -> Data {
        let process = Process(); process.executableURL = URL(fileURLWithPath:executable); process.arguments = args
        let output = Pipe(); process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw AudioDownloadError.invalid }
        return data
    }
    private static func input(_ url: URL) throws -> [String] {
        if url.isFileURL { return ["-i", url.path] }
        // Only read from our local player. The bridge owns the single remote transfer.
        guard url.scheme == "http", url.host == "127.0.0.1", url.port != nil,
              url.user == nil, url.password == nil, url.lastPathComponent == "audio.mp3" else {
            throw AudioDownloadError.invalid
        }
        return ["-protocol_whitelist", "http,tcp", "-http_proxy", "", "-rw_timeout", "15000000",
                "-f", "mp3", "-i", url.absoluteString]
    }

    static func inspect(_ url:URL) throws -> (duration:Double,bitrate:Double) {
        let data = try run(ffprobe,["-v","error","-show_entries","format=duration,bit_rate","-of","json"] + input(url))
        guard let json = try JSONSerialization.jsonObject(with:data) as? [String:Any], let format = json["format"] as? [String:Any],
              let duration = Double(format["duration"] as? String ?? ""),duration > 1,duration.isFinite else { throw AudioDownloadError.invalid }
        return (duration,Double(format["bit_rate"] as? String ?? "") ?? 0)
    }
    private static func validateAudio(_ url: URL, duration: Double) throws {
        let output = try run(ffmpeg, ["-v", "error", "-xerror", "-nostdin"] + input(url)
                             + ["-map", "0:a:0", "-progress", "pipe:1", "-f", "null", "-"])
        if !url.isFileURL {
            let time = String(decoding: output, as: UTF8.self).split(separator: "\n").last { $0.hasPrefix("out_time_us=") }
            guard let time, let micros = Double(time.dropFirst("out_time_us=".count)),
                  abs(micros / 1_000_000 - duration) < 0.15 else { throw AudioDownloadError.invalid }
        }
    }

    static func prepareStream(_ transfer: AudioTransfer?, directory: URL, quality: CacheQuality) async -> URL? {
        guard canTranscode, let transfer, let state = transfer.snapshot(), state.total > 0,
              state.error == nil, !state.complete, state.url.pathExtension == "mp3" else { return nil }
        // A failed or interrupted local read falls back to validating the completed file.
        guard let result = try? prepare(state.url, directory: directory, quality: quality, streamBytes: state.total) else {
            return nil
        }
        return result == state.url ? transfer.file : result
    }

    static func validateNative(_ source: URL) throws {
        let file = try AVAudioFile(forReading: source)
        let format = file.processingFormat
        let length = file.length
        guard Double(length) > format.sampleRate,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw AudioDownloadError.invalid
        }
        var frames: Int64 = 0
        while frames < length {
            try Task.checkCancellation()
            let count = min(Int64(buffer.frameCapacity), length - frames)
            try file.read(into: buffer, frameCount: AVAudioFrameCount(count))
            guard buffer.frameLength > 0 else { throw AudioDownloadError.invalid }
            frames += Int64(buffer.frameLength)
        }
    }

    static func prepare(_ source: URL, directory: URL, quality: CacheQuality, streamBytes: Int? = nil) throws -> URL {
        guard canTranscode else {
            try validateNative(source)
            return source
        }
        let original = try inspect(source)
        guard quality != .original, original.bitrate > Double(quality.rawValue * 1000 + 12_000) else {
            try validateAudio(source, duration: original.duration)
            return source
        }

        let target = directory.appendingPathComponent(UUID().uuidString + ".m4a")
        do {
            // Encoding reads and decodes the entire input. Fail on the first bad frame.
            _ = try run(ffmpeg, ["-v", "error", "-xerror", "-nostdin", "-y"] + input(source)
                                 + ["-map", "0:a:0", "-c:a", "aac_at", "-aac_at_quality", "2",
                                 "-b:a", "\(quality.rawValue)k", "-movflags", "+faststart", target.path])
            let encoded = try inspect(target)
            let size = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let before = try streamBytes ?? source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard abs(encoded.duration - original.duration) < 0.15, size > 0, size < before else {
                throw AudioDownloadError.invalid
            }
            try validateAudio(target, duration: encoded.duration)
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            guard source.isFileURL else { throw error }
            // Only keep the source on an encoder failure if it independently decodes.
            try validateAudio(source, duration: original.duration)
            return source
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
    let retries: Int?
}

final class AudioTransfer: @unchecked Sendable {
    let started = ProcessInfo.processInfo.systemUptime
    let file:URL
    let state:URL
    let job:HymnNetworkJob
    init(file:URL,state:URL,job:HymnNetworkJob) { self.file=file; self.state=state; self.job=job }
    func snapshot() -> ProgressiveState? { (try? Data(contentsOf:state)).flatMap { try? JSONDecoder().decode(ProgressiveState.self,from:$0) } }
    private var temporaryFiles: [URL] {
        [file, state, state.deletingPathExtension().appendingPathExtension("new"),
         file.appendingPathExtension("partial"), file.appendingPathExtension("log")]
    }
    func cancel() {
        job.cancel()
        // App termination can end the process before a detached cleanup runs.
        for url in temporaryFiles { try? FileManager.default.removeItem(at: url) }
    }
    deinit {
        let job = job
        let files = temporaryFiles
        cancel()
        // Catch any last write from an in-flight bridge process after termination.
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
    var quality: CacheQuality = .standard
    private let session:URLSession
    private let bridgeScript:URL?
    private let networkRoot: URL
    private var pages:[URL:(Date,String)] = [:]
    private var resolved:[String:ResolvedSource]=[:]
    init(session: URLSession? = nil, bridgeScript: URL? = nil, networkRoot root: URL? = nil) {
        networkRoot = root ?? HymnDatabase.defaultRoot.deletingLastPathComponent()
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15; config.timeoutIntervalForResource = 180
        self.session = session ?? URLSession(configuration:config)
        self.bridgeScript = bridgeScript ?? (session == nil ? Bundle.main.url(forResource:"hymnal_network",withExtension:"py") : nil)
        if session == nil || root != nil,
           let data = try? Data(contentsOf: networkRoot.appendingPathComponent("resolved.json")),
           let saved = try? JSONDecoder().decode([String: ResolvedSource].self, from: data) {
            resolved = saved
        }
    }
    private func resource(_ url: URL, maximum: Int, nativeOnly: Bool = false) async throws -> (URL, URLResponse) {
        try Task.checkCancellation()
        guard Self.allowedSource(url) else { throw AudioDownloadError.invalid }
        let python=networkRoot.appendingPathComponent("engines/network/bin/python")
        if !nativeOnly, let script = bridgeScript, FileManager.default.isExecutableFile(atPath: python.path) {
            do {
                return try await bridgeResource(url, maximum: maximum, python: python, script: script)
            } catch AudioDownloadError.connection where url.host == "22.400400.icu" {
                try Task.checkCancellation()
            }
        }
        if url.host == "w247.net" { return try await session.download(from: url) }
        do {
            return try await downloadOriginal(url, backup: false, maximum: maximum)
        } catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            return try await downloadOriginal(url, backup: true, maximum: maximum)
        }
    }

    private func bridgeResource(_ url: URL, maximum: Int, python: URL, script: URL) async throws -> (URL, URLResponse) {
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
    // The old URL is the cache identity. Only the host used on the wire rotates.
    private func downloadOriginal(_ url: URL, backup: Bool, maximum: Int) async throws -> (URL, URLResponse) {
        let request = Self.publicRequest(url, backup: backup)
        let (file, response) = try await session.download(for: request)
        do {
            try Task.checkCancellation()
            guard response.url == request.url, let http = response as? HTTPURLResponse,
                  let canonical = HTTPURLResponse(url: url, statusCode: http.statusCode, httpVersion: nil,
                                                  headerFields: nil) else { throw AudioDownloadError.invalid }
            if http.statusCode != 200 {
                guard backup, [404, 410].contains(http.statusCode) else { throw AudioDownloadError.connection }
            } else {
                let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size > 0, size < maximum,
                      response.expectedContentLength < 0 || size == response.expectedContentLength else {
                    throw AudioDownloadError.invalid
                }
                let reader = try FileHandle(forReadingFrom: file)
                defer { try? reader.close() }
                let prefix = try reader.read(upToCount: 12) ?? Data()
                if url.lastPathComponent == "music" {
                    guard size > 1024, AudioStorage.fileExtension(prefix) != nil else {
                        throw AudioDownloadError.invalid
                    }
                } else if Self.imageExtension(prefix) == nil {
                    throw AudioDownloadError.invalid
                }
            }
            return (file, canonical)
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    nonisolated private static func imageExtension(_ prefix: Data) -> String? {
        if prefix.starts(with: [0x89,0x50,0x4e,0x47,0x0d,0x0a,0x1a,0x0a]) { return "png" }
        if prefix.starts(with: [0xff,0xd8,0xff]) { return "jpg" }
        if prefix.starts(with: Data("GIF8".utf8)) { return "gif" }
        return nil
    }

    static func supportsScore(_ song:Hymn) -> Bool { song.id > 0 && song.id < Int(Int32.max) && song.bookID > 0 }
    nonisolated static func supports(_ song:Hymn,backing:Bool=false) -> Bool {
        if song.book == "小羊诗歌" { return true }
        return (backing ? song.backingID : song.vocalID) > 0
    }
    static func originalSource(_ song:Hymn,backing:Bool) -> PublicAudioSource? {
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
    static func publicRequest(_ url:URL,now:Date=Date(),backup:Bool=false) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        guard allowedSource(url),url.host == "22.400400.icu" else { return request }
        func md5(_ value:String) -> String { Insecure.MD5.hash(data:Data(value.utf8)).map {String(format:"%02x",$0)}.joined() }
        var calendar=Calendar(identifier:.gregorian); calendar.timeZone=TimeZone.current
        let epoch=calendar.date(from:DateComponents(year:2010,month:1,day:1))!
        let stamp=Int(now.timeIntervalSince1970)-Int(epoch.timeIntervalSince1970)
        var components=URLComponents(url:url,resolvingAgainstBaseURL:false)!
        components.host = backup ? "23.40012122.xyz" : "11.40012122.xyz"
        components.port = 9000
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
    nonisolated static func normalized(_ text:String) -> String {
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
        try Task.checkCancellation()
        guard Self.allowedSource(source.audio) else { throw AudioDownloadError.invalid }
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
        do {
            return try await withTaskCancellationHandler(operation: {
                for _ in 0..<600 {
                    try Task.checkCancellation()
                    if let snapshot = transfer.snapshot() {
                        if snapshot.error != nil { throw AudioDownloadError.connection }
                        if snapshot.total > 0 || snapshot.complete { return transfer }
                    }
                    if job.hasFinished { throw AudioDownloadError.connection }
                    try await Task.sleep(nanoseconds: 40_000_000)
                }
                throw AudioDownloadError.timedOut
            }, onCancel: { transfer.cancel() })
        } catch AudioDownloadError.connection where source.audio.host == "22.400400.icu" {
            // No loopback URL has reached AVPlayer yet. Fall back to the system
            // downloader once, without restarting an already playing stream.
            transfer.cancel()
            try Task.checkCancellation()
            return nil
        }
    }
    func finish(_ transfer:AudioTransfer,source:PublicAudioSource,song:Hymn,backing:Bool,cache:AudioCache) async throws -> URL {
        working=true; defer {working=false}
        return try await storeFile(transfer.file, source: source, song: song, backing: backing, cache: cache, transfer: transfer)
    }

    private func waitForDownload(_ transfer: AudioTransfer) async throws {
        while true {
            try Task.checkCancellation()
            if let snapshot=transfer.snapshot() {
                if snapshot.error != nil { throw AudioDownloadError.connection }
                if snapshot.complete {
                    guard snapshot.received == snapshot.total, snapshot.total > 0,
                          try transfer.file.resourceValues(forKeys: [.fileSizeKey]).fileSize == snapshot.total else {
                        throw AudioDownloadError.invalid
                    }
                    progress = 1
                    return
                }
                progress=snapshot.total > 0 ? Double(snapshot.received)/Double(snapshot.total) : 0
                if let retry = snapshot.retries, retry > 0 {
                    status = "网络中断，正在重试 \(retry)/2 · \(Int(progress * 100))%"
                } else if snapshot.received > 0 {
                    let elapsed = max(0.001, ProcessInfo.processInfo.systemUptime - transfer.started)
                    let rate = ByteCountFormatter.string(fromByteCount: Int64(Double(snapshot.received) / elapsed), countStyle: .file)
                    status = "正在下载 · \(Int(progress * 100))% · 平均 \(rate)/秒"
                } else {
                    status = "正在缓冲…"
                }
            }
            if transfer.job.hasFinished { throw AudioDownloadError.connection }
            try await Task.sleep(nanoseconds:100_000_000)
        }
    }
    private func songPage(_ song:Hymn) async throws -> URL {
        guard song.book == "小羊诗歌" else { throw AudioDownloadError.unavailable }
        let catalogURL = URL(string:"https://w247.net/catalog/")!
        let catalog = try await html(catalogURL)
        let candidates = Set(Self.links(catalog,base:catalogURL).filter { $0.url.path.hasPrefix("/songs/") && Self.normalized($0.label) == Self.normalized(song.name) }.map(\.url))
        guard candidates.count == 1,let page = candidates.first else { throw AudioDownloadError.unavailable }
        return page
    }
    private func publishedPage(_ song: Hymn, metadata: HymnMetadata?) -> URL? {
        guard song.book == "小羊诗歌", let metadata,
              metadata.fields["catalog_book"] as? String == song.book,
              metadata.fields["catalog_number"] as? Int == song.number,
              let provenance = metadata.provenance["title"] as? [String: Any],
              provenance["provider"] as? String == "lamb_official",
              let address = provenance["source"] as? String, let page = URL(string: address),
              page.host == "w247.net", page.path.hasPrefix("/songs/"), Self.allowedSource(page) else { return nil }
        return page
    }

    func invalidateSource(_ song: Hymn, backing: Bool) {
        if let previous = resolved.removeValue(forKey: "\(song.bookID)-\(song.id)-\(backing)") {
            pages.removeValue(forKey: previous.source.page)
            saveResolved()
        }
    }

    private func saveResolved() {
        guard bridgeScript != nil else { return }
        try? FileManager.default.createDirectory(at: networkRoot, withIntermediateDirectories: true)
        try? JSONEncoder().encode(resolved).write(to: networkRoot.appendingPathComponent("resolved.json"), options: .atomic)
    }

    // A published song page may replace its MP3 without changing its own URL.
    func refreshLink(_ failed: PublicAudioSource, song: Hymn, backing: Bool, metadata: HymnMetadata?,
                     error: AudioDownloadError) async throws -> PublicAudioSource {
        try Task.checkCancellation()
        guard failed.audio.host == "w247.net", [.connection, .invalid, .timedOut].contains(error) else { throw error }
        if resolved["\(song.bookID)-\(song.id)-\(backing)"]?.source.audio == failed.audio {
            invalidateSource(song, backing: backing)
        }
        let updated = try await resolve(song, backing: backing, metadata: metadata)
        guard updated.audio != failed.audio else { throw error }
        return updated
    }

    func resolve(_ song:Hymn,backing:Bool,metadata:HymnMetadata? = nil) async throws -> PublicAudioSource {
        if song.book != "小羊诗歌", let source = Self.originalSource(song, backing: backing) { return source }
        guard Self.supports(song,backing:backing) else { throw AudioDownloadError.unavailable }
        let key="\(song.bookID)-\(song.id)-\(backing)"
        let knownPage = publishedPage(song, metadata: metadata)
        if let cached = resolved[key] {
            let page = cached.source.page
            let audio = cached.source.audio
            let fresh = Date().timeIntervalSince(cached.date) < 86400
            // Batch results can outlive the page cache. Only reuse a permanent URL
            // when the current version's official page still matches the index.
            let permanent = knownPage == page && audio.path.hasPrefix("/files/songs/") && audio.query == nil
            if (fresh || permanent), knownPage == nil || knownPage == page,
               page.host == "w247.net", Self.allowedSource(page),
               audio.host == "w247.net", Self.allowedSource(audio), audio.pathExtension.lowercased() == "mp3" {
                return cached.source
            }
        }
        let label = backing ? "mp3伴奏音乐" : "mp3原唱音乐"
        func recording(at page: URL) async throws -> PublicAudioSource {
            let content = try await html(page)
            guard let link = Self.links(content, base: page).first(where: {
                Self.normalized($0.label) == label && $0.url.pathExtension.lowercased() == "mp3" && Self.allowedSource($0.url)
            }) else { throw AudioDownloadError.unavailable }
            return PublicAudioSource(page: page, audio: link.url)
        }
        func officialRecording() async throws -> PublicAudioSource {
            guard let page = knownPage else { return try await recording(at: songPage(song)) }
            do { return try await recording(at: page) }
            catch {
                try Task.checkCancellation()
                let refreshed = try await songPage(song)
                guard refreshed != page else { throw error }
                return try await recording(at: refreshed)
            }
        }
        let result: PublicAudioSource
        do { result = try await officialRecording() }
        catch AudioDownloadError.unavailable {
            // An unlisted title can still have its own explicit recording ID.
            try Task.checkCancellation()
            guard let source = Self.originalSource(song, backing: backing) else { throw AudioDownloadError.unavailable }
            return source
        }
        resolved[key]=ResolvedSource(date:Date(),source:result)
        saveResolved()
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
                guard let type = Self.imageExtension(prefix) else { throw AudioDownloadError.invalid }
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
    func fetch(_ song:Hymn,backing:Bool,cache:AudioCache,metadata:HymnMetadata? = nil,
               afterStreamAttempt: PublicAudioSource? = nil) async throws -> URL {
        if let url = cache.url(song,backing:backing) { return url }
        working = true; status = "正在查找 \(song.name) 的官网音源…"
        defer { working = false }
        let source: PublicAudioSource
        if let afterStreamAttempt { source = afterStreamAttempt }
        else { source = try await resolve(song,backing:backing,metadata:metadata) }
        do {
            return try await fetch(source, song: song, backing: backing, cache: cache, nativeOnly: afterStreamAttempt != nil)
        } catch let error as AudioDownloadError {
            let updated = try await refreshLink(source, song: song, backing: backing, metadata: metadata, error: error)
            return try await fetch(updated, song: song, backing: backing, cache: cache)
        }
    }
    private func fetch(_ source: PublicAudioSource, song: Hymn, backing: Bool, cache: AudioCache,
                       nativeOnly: Bool = false) async throws -> URL {
        try Task.checkCancellation()
        if let cached = try cache.reuse(source, for: song, backing: backing) {
            status = "已缓存 · \(source.provider)"
            return cached
        }
        status = "正在下载 \(song.name)…"
        let (temporary,response): (URL,URLResponse)
        let maximum = source.audio.host == "w247.net" ? 250_000_000 : 60_000_000
        do { (temporary,response) = try await resource(source.audio, maximum: maximum, nativeOnly: nativeOnly) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw CancellationError() }
        catch { throw AudioDownloadError.network(error) }
        defer { try? FileManager.default.removeItem(at:temporary) }
        if source.audio.host == "22.400400.icu", let http = response as? HTTPURLResponse,
           [404, 410].contains(http.statusCode) { throw AudioDownloadError.unavailable }
        guard let http = response as? HTTPURLResponse,http.statusCode == 200,
              let url=response.url,Self.allowedSource(url) else { throw AudioDownloadError.invalid }
        return try await storeFile(temporary,source:source,song:song,backing:backing,cache:cache)
    }
    private func storeFile(_ temporary: URL, source: PublicAudioSource, song: Hymn, backing: Bool,
                           cache: AudioCache, transfer: AudioTransfer? = nil) async throws -> URL {
        let work = cache.root.appendingPathComponent(".work-" + UUID().uuidString)
        try FileManager.default.createDirectory(at:work,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:work) }
        let quality = AudioStorage.canTranscode ? quality : .original
        async let candidate = AudioStorage.prepareStream(transfer, directory: work, quality: quality)
        if let transfer {
            do { try await waitForDownload(transfer) }
            catch { transfer.cancel(); throw error }
        }
        let bytes = try temporary.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        guard bytes > 1024, bytes < 250_000_000 else { throw AudioDownloadError.invalid }
        status = quality == .original ? "正在校验音频…" : "正在校验音频并优化体积…"
        let prepared = await candidate
        try Task.checkCancellation()
        let (result, filename) = try await Task.detached(priority: .utility) {
            let result = try prepared ?? AudioStorage.prepare(temporary, directory: work, quality: quality)
            let data = try Data(contentsOf: result, options: .mappedIfSafe)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let ext = AudioStorage.fileExtension(data.prefix(12)) ?? (result == temporary ? "mp3" : "m4a")
            return (result, digest + "." + ext)
        }.value
        try Task.checkCancellation()
        let target = cache.root.appendingPathComponent(filename)
        let exists=FileManager.default.fileExists(atPath:target.path)
        let size=try result.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        try cache.makeRoom(for:exists ? 0 : size,keeping:[filename])
        if !exists {
            if result == temporary {
                // The progressive player still needs the original path until playback stops.
                do { try FileManager.default.linkItem(at: temporary, to: target) }
                catch {
                    let staged = work.appendingPathComponent(filename)
                    try FileManager.default.copyItem(at: temporary, to: staged)
                    try FileManager.default.moveItem(at: staged, to: target)
                }
            } else {
                try FileManager.default.moveItem(at: result, to: target)
            }
        }
        let cachedBytes = try target.resourceValues(forKeys:[.fileSizeKey]).fileSize ?? 0
        do {
            try cache.save(DownloadedTrack(songID:song.id,backing:backing,filename:filename,provider:source.provider,page:source.page,source:source.audio,sourceBytes:bytes,cachedBytes:cachedBytes,lastAccess:Date()))
        } catch { if !exists { try? FileManager.default.removeItem(at:target) }; throw error }
        status = "已下载 · \(source.provider)"
        return target
    }
}
