import Foundation
import SQLite3
import CryptoKit
import CoreFoundation

/// Sidecar metadata stays extensible without changing Hymn's recording identity.
struct HymnMetadata {
    let fields: [String:Any]
    let provenance: [String:Any]
    let conflicts: [String:Any]
    let cover: [String:Any]?
    var tags: [String] { fields["tags"] as? [String] ?? [] }
    var artists: [String] { fields["artists"] as? [String] ?? [] }
    var album: String? { fields["album"] as? String }
    func value(_ key:String) -> Any? { fields[key] }
}

struct HymnBook: Identifiable, Hashable {
    let id: Int
    let name: String
    let count: Int
    let color: String
}

struct Hymn: Identifiable, Hashable, Codable {
    let id: Int
    let bookID: Int
    let book: String
    let name: String
    let number: Int
    let variant: String
    let category: String
    let vocalID: Int
    let backingID: Int
    var numberLabel: String { "\(number)\(variant)" }
}

struct Lyrics {
    let text: String
    let source: String?
}

enum LibraryError: LocalizedError {
    case unavailable(String)
    var errorDescription: String? {
        switch self { case .unavailable(let reason): return reason }
    }
}

/// The original application's databases are always opened SQLITE_OPEN_READONLY.
final class HymnDatabase: @unchecked Sendable {
    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/HymnalMusic/LibraryData")
    let root: URL
    let audioCache: AudioCache
    let assets: LocalAssets
    private var catalog: OpaquePointer?
    private var offline: OpaquePointer?
    private var personal: OpaquePointer?
    private var metadataEntries: [String:[String:Any]] = [:]
    private let lock = NSRecursiveLock()
    private(set) var audio: [Int: URL] = [:]
    private(set) var scores: [String: [Int: [URL]]] = [:]

    init(root: URL = HymnDatabase.defaultRoot) throws {
        self.root = root
        self.audioCache = AudioCache(root:root.appendingPathComponent("AudioCache"))
        self.assets = LocalAssets(root:root.appendingPathComponent("LocalAssets"))
        do {
            catalog = try Self.open(root.appendingPathComponent("db/booksV5.db"))
            offline = try Self.open(root.appendingPathComponent("db/offline.db"))
            personal = try? Self.open(root.appendingPathComponent("db/personal.db"))
            if let data = try? Data(contentsOf:root.appendingPathComponent("Metadata/manifest.json")),
               let document = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
               document["schema_version"] as? Int == 1,
               let entities = document["entities"] as? [String:[String:Any]] { metadataEntries=entities }
            scanResources()
        } catch {
            if let catalog { sqlite3_close(catalog) }
            if let offline { sqlite3_close(offline) }
            throw error
        }
    }

    deinit {
        if let catalog { sqlite3_close(catalog) }
        if let offline { sqlite3_close(offline) }
        if let personal { sqlite3_close(personal) }
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let pointer = db else {
            let detail = db.map { String(cString: sqlite3_errmsg($0)) } ?? "无法打开数据库"
            if let db { sqlite3_close(db) }
            throw LibraryError.unavailable("未能读取本地曲库。请先安装诗歌本并下载数据，或在设置中选择数据目录。\n\(detail)")
        }
        sqlite3_busy_timeout(pointer, 2500)
        return pointer
    }

    private func query(_ db: OpaquePointer?, _ sql: String, _ args: [String] = []) -> [[String]] {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { return [] }
        defer { sqlite3_finalize(statement) }
        for (index, value) in args.enumerated() {
            _ = value.withCString { sqlite3_bind_text(statement, Int32(index + 1), $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        }
        var result: [[String]] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(statement)).map { column in
                sqlite3_column_text(statement, column).map { String(cString: $0) } ?? ""
            })
        }
        return result
    }

    func books() -> [HymnBook] {
        query(catalog, "SELECT b.id,b.name,COUNT(i.id),COALESCE(b.bookcolor,'') FROM Book b LEFT JOIN Image i ON i.bookid=b.id GROUP BY b.id ORDER BY b.id")
            .map { HymnBook(id: Int($0[0]) ?? 0, name: $0[1], count: Int($0[2]) ?? 0, color: $0[3]) }
    }

    private let columns = "i.id,i.bookid,b.name,i.n,i.no,COALESCE(i.mt,''),COALESCE(i.category,''),COALESCE(i.gid,0),COALESCE(i.bid,0)"

    private func hymns(_ rows: [[String]]) -> [Hymn] {
        rows.map { r in
            let id=Int(r[0]) ?? 0, bookID=Int(r[1]) ?? 0, number=Int(r[4]) ?? 0
            let originalVocal=Int(r[7]) ?? 0, originalBacking=Int(r[8]) ?? 0
            var vocal=originalVocal, backing=originalBacking
            if let entry=metadataEntries["song:\(id)"],
               let provenance=entry["provenance"] as? [String:[String:Any]],
               let provider=provenance["custom.hymn_audio"]?["provider"] as? String,
               ["hymn_service","manual"].contains(provider),
               let fields=entry["fields"] as? [String:Any],
               let mapping=fields["custom.hymn_audio"] as? [String:Any],
               Self.metadataInteger(mapping["schema_version"]) == 1,
               let identity=mapping["identity"] as? [String:Any],
               Self.metadataInteger(identity["id"]) == id, Self.metadataInteger(identity["book_id"]) == bookID,
               identity["book"] as? String == r[2], identity["title"] as? String == r[3],
               Self.metadataInteger(identity["number"]) == number, identity["variant"] as? String == r[5],
               let options=mapping["options"] as? [[String:Any]] {
                func selected(_ kind:String) -> Int? {
                    guard let wanted=Self.metadataInteger(mapping[kind+"_id"]),wanted > 0,wanted < Int(Int32.max),
                          options.contains(where: { item in
                              guard let probe=item["probe"] as? [String:Any] else {return false}
                              return Self.metadataInteger(item["recording_id"]) == wanted && item["kind"] as? String == kind
                                  && Self.metadataInteger(item["image_id"]) == id && Self.metadataInteger(item["book_id"]) == bookID
                                  && probe["passed"] as? Bool == true && probe["verified_tls"] as? Bool == true
                          }) else {return nil}
                    return wanted
                }
                if originalVocal <= 0,let recovered=selected("vocal") {vocal=recovered}
                if originalBacking <= 0,let recovered=selected("backing") {backing=recovered}
            }
            return Hymn(id:id,bookID:bookID,book:r[2],name:r[3],number:number,variant:r[5],category:r[6],vocalID:vocal,backingID:backing)
        }
    }

    private static func metadataInteger(_ value:Any?) -> Int? {
        guard let number=value as? NSNumber,CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue == Double(number.intValue) else {return nil}
        return number.intValue
    }

    func songs(bookID: Int? = nil, search: String = "", ids: [Int]? = nil, limit: Int = 600) -> [Hymn] {
        var clauses: [String] = []; var args: [String] = []
        if let bookID { clauses.append("i.bookid=?"); args.append(String(bookID)) }
        if let ids {
            guard !ids.isEmpty else { return [] }
            clauses.append("i.id IN (\(ids.map { _ in "?" }.joined(separator: ",")))")
            args += ids.map(String.init)
        }
        if !search.isEmpty {
            let simplified = search.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? search
            let traditional = search.applyingTransform(StringTransform("Simplified-Traditional"), reverse: false) ?? search
            clauses.append("(i.n LIKE ? ESCAPE '\\' OR i.n LIKE ? ESCAPE '\\' OR b.name LIKE ? ESCAPE '\\' OR i.firstletter LIKE ? ESCAPE '\\' OR CAST(i.no AS TEXT)=?)")
            func escaped(_ s: String) -> String { s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_") }
            args += ["%\(escaped(simplified))%", "%\(escaped(traditional))%", "%\(escaped(simplified))%", "\(escaped(search.uppercased()))%", search]
        }
        let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
        return hymns(query(catalog, "SELECT \(columns) FROM Image i JOIN Book b ON b.id=i.bookid\(whereSQL) ORDER BY b.id,i.no,i.mt LIMIT \(max(1,limit))", args))
    }

    func recent() -> [Hymn] {
        let records = query(personal, "SELECT bn,no,COALESCE(mt,'') FROM History ORDER BY id DESC LIMIT 60")
        var result: [Hymn] = []; var seen = Set<Int>()
        for r in records {
            let found = hymns(query(catalog, "SELECT \(columns) FROM Image i JOIN Book b ON b.id=i.bookid WHERE b.name=? AND i.no=? AND COALESCE(i.mt,'')=? LIMIT 1", r))
            if let hymn = found.first, seen.insert(hymn.id).inserted { result.append(hymn) }
        }
        return result
    }

    func downloadedSongs() -> [Hymn] {
        let audioIDs = audio.keys.map(String.init)
        let scoreBooks = Set(scores.keys)
        var rows: [Hymn] = []
        rows += songs(ids:audioCache.songIDs,limit:10000)
        rows += songs(ids:assets.songIDs,limit:10000)
        if !audioIDs.isEmpty {
            let marks = audioIDs.map { _ in "?" }.joined(separator: ",")
            rows += hymns(query(catalog, "SELECT \(columns) FROM Image i JOIN Book b ON b.id=i.bookid WHERE i.gid IN (\(marks)) OR i.bid IN (\(marks))", audioIDs + audioIDs))
        }
        for book in scoreBooks {
            let numbers = (scores[book] ?? [:]).keys.map(String.init)
            guard !numbers.isEmpty else { continue }
            rows += hymns(query(catalog, "SELECT \(columns) FROM Image i JOIN Book b ON b.id=i.bookid WHERE b.name=? AND i.no IN (\(numbers.map { _ in "?" }.joined(separator: ",")))", [book] + numbers))
        }
        var seen = Set<Int>()
        return rows.filter { seen.insert($0.id).inserted && (audioURL($0) != nil || scoreURL($0) != nil) }.sorted { $0.book == $1.book ? $0.number < $1.number : $0.book < $1.book }
    }

    func lyrics(_ song: Hymn) -> Lyrics {
        let original = query(offline, "SELECT content FROM words WHERE id=? LIMIT 1", [String(song.id)]).first?.first ?? ""
        if !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Lyrics(text: original, source: nil) }
        // Same-title versions are explicitly labelled; they are never silently treated as exact lyrics.
        for other in songs(search: song.name, limit: 80) where other.name == song.name && other.id != song.id {
            let text = query(offline, "SELECT content FROM words WHERE id=? LIMIT 1", [String(other.id)]).first?.first ?? ""
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return Lyrics(text: text, source: "同名版本歌词 · \(other.book) \(other.numberLabel)，请核对歌谱") }
        }
        return Lyrics(text: "", source: nil)
    }

    func timedLyrics(_ song: Hymn, backing: Bool = false) -> [TimedLyric] {
        // A public source can be another recording. Old service timestamps never cross versions.
        if audioCache.url(song,backing:backing) != nil { return [] }
        let audioID = backing ? song.backingID : song.vocalID
        guard audioID > 0 else { return [] }
        let content = query(offline, "SELECT content FROM lrc WHERE id=? LIMIT 1", [String(audioID)]).first?.first ?? ""
        return TimedLyric.parseLRC(content)
    }

    func audioURL(_ song: Hymn, backing: Bool = false) -> URL? {
        assets.audio(song,backing:backing) ?? audioCache.url(song,backing:backing) ?? audio[backing ? song.backingID : song.vocalID]
    }
    var localAudioCount:Int { Set(audio.values).union(audioCache.fileURLs).union(assets.audioURLs).count }

    func scoreURL(_ song: Hymn) -> URL? {
        if let preferred=assets.score(song) { return preferred }
        return originalScoreURL(song)
    }
    func originalScoreURL(_ song:Hymn) -> URL? {
        if let downloaded=assets.originalScore(song) {return downloaded}
        let files = scores[song.book]?[song.number] ?? []
        let prefix = song.numberLabel + " "
        return files.first { $0.lastPathComponent.hasPrefix(prefix) } ?? (song.variant.isEmpty ? files.first { $0.lastPathComponent.hasPrefix("\(song.number) ") } : nil)
    }
    func sameTitle(_ song:Hymn) -> [Hymn] {
        let simple=song.name.applyingTransform(StringTransform("Traditional-Simplified"),reverse:false) ?? song.name
        let traditional=song.name.applyingTransform(StringTransform("Simplified-Traditional"),reverse:false) ?? song.name
        return hymns(query(catalog,"SELECT \(columns) FROM Image i JOIN Book b ON b.id=i.bookid WHERE i.n IN (?,?,?) ORDER BY b.id,i.no,i.mt",[song.name,simple,traditional]))
    }

    func metadata(_ song:Hymn) -> HymnMetadata? {
        guard let entry=metadataEntries["song:\(song.id)"],
              let fields=entry["fields"] as? [String:Any] else {return nil}
        return HymnMetadata(fields:fields,provenance:entry["provenance"] as? [String:Any] ?? [:],
                            conflicts:entry["conflicts"] as? [String:Any] ?? [:],cover:entry["cover"] as? [String:Any])
    }

    func coverURL(_ song:Hymn) -> URL? {
        guard let cover=metadata(song)?.cover,let filename=cover["filename"] as? String,
              !filename.isEmpty,(filename as NSString).lastPathComponent == filename,
              let expected=cover["sha256"] as? String else {return nil}
        let url=root.appendingPathComponent("Metadata/Covers").appendingPathComponent(filename)
        guard let properties=try? url.resourceValues(forKeys:[.isSymbolicLinkKey]),properties.isSymbolicLink != true,
              let data=try? Data(contentsOf:url),
              SHA256.hash(data:data).map({String(format:"%02x",$0)}).joined() == expected else {return nil}
        return url
    }

    private func scanResources() {
        let resources = root.appendingPathComponent("诗歌本")
        let regex = try! NSRegularExpression(pattern: "^(\\d+)[a-z]*\\s")
        guard let iterator = FileManager.default.enumerator(at: resources, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return }
        for case let url as URL in iterator {
            let ext = url.pathExtension.lowercased()
            if ["mp3", "m4a", "wav"].contains(ext), url.path.contains("/music/") {
                let stem = url.deletingPathExtension().lastPathComponent
                if let id = Int(stem.hasPrefix("u") ? String(stem.dropFirst()) : stem), id > 0 {
                    // Both naming conventions occur in the existing download cache.
                    if audio[id] == nil || stem.hasPrefix("u") { audio[id] = url }
                }
            } else if ["jpg", "jpeg", "png"].contains(ext), url.deletingLastPathComponent().lastPathComponent == "歌谱" {
                let name = url.lastPathComponent
                let ns = name as NSString
                if let match = regex.firstMatch(in: name, range: NSRange(location: 0, length: ns.length)), let number = Int(ns.substring(with: match.range(at: 1))) {
                    let book = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    scores[book, default: [:]][number, default: []].append(url)
                }
            }
        }
    }
}
