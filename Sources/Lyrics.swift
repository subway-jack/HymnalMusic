import Foundation
import CryptoKit
import Combine

struct TimedLyric: Identifiable, Codable, Equatable {
    let id: Int
    let start: Double
    let end: Double
    let text: String

    static func parseLRC(_ content: String) -> [TimedLyric] {
        let timestamp = try! NSRegularExpression(pattern:"\\[(\\d{1,3}):(\\d{2})(?:[.:](\\d{1,3}))?\\]")
        let offsetPattern = try! NSRegularExpression(pattern:"\\[offset:([+-]?\\d+)\\]",options:.caseInsensitive)
        let nsContent = content as NSString
        var offset = 0.0
        if let match = offsetPattern.firstMatch(in:content,range:NSRange(location:0,length:nsContent.length)) {
            offset = (Double(nsContent.substring(with:match.range(at:1))) ?? 0) / 1000
        }
        var entries: [(Double,String)] = []
        for line in content.components(separatedBy:.newlines) {
            let ns = line as NSString
            let matches = timestamp.matches(in:line,range:NSRange(location:0,length:ns.length))
            guard let last = matches.last else { continue }
            let text = ns.substring(from:NSMaxRange(last.range)).trimmingCharacters(in:.whitespacesAndNewlines)
            for match in matches {
                let minutes = Double(ns.substring(with:match.range(at:1))) ?? 0
                let seconds = Double(ns.substring(with:match.range(at:2))) ?? 0
                var fraction = 0.0
                if match.range(at:3).location != NSNotFound {
                    let digits = ns.substring(with:match.range(at:3))
                    fraction = (Double(digits) ?? 0) / pow(10,Double(digits.count))
                }
                entries.append((max(0,minutes * 60 + seconds + fraction + offset),text))
            }
        }
        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { index,entry in
            TimedLyric(id:index,start:entry.0,end:index+1 < entries.count ? entries[index+1].0 : .greatestFiniteMagnitude,text:entry.1)
        }
    }
}

struct RecognizedLyrics: Codable {
    struct Segment: Codable { let start:Double; let end:Double; let text:String }
    let segments: [Segment]
    let schema: Int?
    let method: String?
    var lines: [TimedLyric] {
        segments.enumerated().compactMap { index,segment in
            let text = segment.text.trimmingCharacters(in:.whitespacesAndNewlines)
            guard !text.isEmpty, segment.start >= 0, segment.end > segment.start else { return nil }
            return TimedLyric(id:index,start:segment.start,end:segment.end,text:text)
        }
    }
}

private final class RecognitionJob: @unchecked Sendable {
    let process: Process
    private let lock = NSLock()
    private var cancelled = false
    init(_ process:Process) { self.process = process }
    func run() throws -> Bool {
        lock.lock()
        guard !cancelled else { lock.unlock(); return false }
        do { try process.run() } catch { lock.unlock(); throw error }
        lock.unlock()
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
    func cancel() {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        if process.isRunning { process.terminate() }
    }
}

@MainActor
final class LyricAlignment: ObservableObject {
    @Published var lines: [TimedLyric] = []
    @Published var status = ""
    @Published var isAutomatic = false
    @Published var working = false
    private var task: Task<Void,Never>?
    private var runningJob: RecognitionJob?
    private var generation = UUID()
    private let cache: URL
    private let modelDirectory: URL
    private let recognizer: URL?

    init(cacheRoot:URL? = nil) {
        let base = cacheRoot ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/HymnalMusic")
        cache = base.appendingPathComponent("aligned-lyrics")
        modelDirectory = base.appendingPathComponent("models")
        recognizer = ["/opt/homebrew/opt/python@3.13/bin/python3.13","/usr/local/bin/python3.13"].first { FileManager.default.isExecutableFile(atPath:$0) }.map { URL(fileURLWithPath:$0) }
    }

    func cancel() {
        generation = UUID(); task?.cancel(); runningJob?.cancel(); runningJob = nil
        working = false
    }

    func load(song:Hymn,database:HymnDatabase,audioURL:URL?,knownText:String,automatic:Bool,backing:Bool = false,force:Bool = false) {
        cancel(); lines = []; status = ""; isAutomatic = false
        let provided = database.timedLyrics(song,backing:backing)
        if !provided.isEmpty { lines = provided; status = "同步歌词"; return }
        guard !backing else { status = "伴奏模式下显示静态歌词"; return }
        guard let audioURL else { status = "下载音频后可自动识别同步歌词"; return }
        guard let bytes = try? Data(contentsOf:audioURL,options:.mappedIfSafe) else { status = "无法读取本地音频"; return }
        let digest = SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
        let directory = cache.appendingPathComponent(digest)
        let textDigest = SHA256.hash(data:Data(knownText.utf8)).prefix(8).map { String(format:"%02x",$0) }.joined()
        let output = directory.appendingPathComponent("lyrics-v2-\(textDigest).json")
        let failed = directory.appendingPathComponent("lyrics-v2-\(textDigest).failed")
        if let data = try? Data(contentsOf:output), let result = try? JSONDecoder().decode(RecognizedLyrics.self,from:data), result.schema == 2, !result.lines.isEmpty {
            lines = result.lines; isAutomatic = true; status = result.method == "aligned" ? "自动对齐歌词 · 待核对" : "自动识别歌词 · 待核对"; return
        }
        if !force && FileManager.default.fileExists(atPath:failed.path) { status = "未获得可靠时间轴，保留静态歌词"; return }
        guard automatic else { status = "暂无同步歌词"; return }
        guard let recognizer, let script = Bundle.main.url(forResource:"hymnal_lyrics",withExtension:"py") else { status = "自动识别尚未就绪，请在设置中查看说明"; return }
        working = true; status = knownText.isEmpty ? "正在本机识别歌词，首次需下载模型…" : "正在对齐现有歌词，首次需下载模型…"
        let currentGeneration = generation
        let process = Process()
        let job = RecognitionJob(process); runningJob = job
        process.executableURL = recognizer
        let textFile = directory.appendingPathComponent("lyrics-\(textDigest).txt")
        process.arguments = [script.path,"--audio",audioURL.path,"--text",textFile.path,"--output",output.path,"--models",modelDirectory.path]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        environment["PYTHONUNBUFFERED"] = "1"
        environment["PYTHONDONTWRITEBYTECODE"] = "1"
        process.environment = environment
        task = Task {
            let succeeded = await Task.detached(priority:.utility) {
                do {
                    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
                    try knownText.write(to:textFile,atomically:true,encoding:.utf8)
                    let log = directory.appendingPathComponent("recognition.log")
                    FileManager.default.createFile(atPath:log.path,contents:nil)
                    let handle = try FileHandle(forWritingTo:log)
                    defer { try? handle.close() }
                    process.standardOutput = handle; process.standardError = handle
                    return try job.run()
                } catch { return false }
            }.value
            guard !Task.isCancelled, generation == currentGeneration else { return }
            working = false; runningJob = nil
            if succeeded, let data = try? Data(contentsOf:output), let result = try? JSONDecoder().decode(RecognizedLyrics.self,from:data), result.schema == 2, !result.lines.isEmpty {
                lines = result.lines; isAutomatic = true; status = result.method == "aligned" ? "自动对齐歌词 · 待核对" : "自动识别歌词 · 待核对"
            } else {
                status = "未获得可靠时间轴，保留静态歌词"
                try? Date().ISO8601Format().write(to:failed,atomically:true,encoding:.utf8)
            }
        }
    }

    func active(at time:Double) -> Int? {
        lines.last { $0.start <= time && time < $0.end }?.id
    }
}
