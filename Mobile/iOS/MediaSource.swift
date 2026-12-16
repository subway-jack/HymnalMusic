import Foundation
import CryptoKit
import AVFoundation

enum MediaSource {
    // The public client protocol mirrors Scripts/hymnal_service.py.
    private static func digest(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func request(id: Int, image: Bool, backup: Bool) throws -> URLRequest {
        guard id > 0 && id < Int32.max else { throw URLError(.badURL) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let epoch = calendar.date(from: DateComponents(year: 2010, month: 1, day: 1))!
        let date = Date()
        let milliseconds = String(Int64(date.timeIntervalSince1970 * 1000))
        let seconds = Int(date.timeIntervalSince(epoch))
        let code = digest("\(seconds)\(id)").dropFirst(12).prefix(4)
        let kind = image ? "image" : "music"
        let host = backup ? "23.40012122.xyz" : "11.40012122.xyz"
        let base = "https://\(host):9000/api/download/\(kind)"
        guard let url = URL(string: "\(base)?id=\(id)&timestamp=\(seconds)&code=\(code)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("hymn", forHTTPHeaderField: "appid")
        request.setValue(milliseconds, forHTTPHeaderField: "timestamp")
        request.setValue(digest("hymnshigeben" + milliseconds), forHTTPHeaderField: "token")
        return request
    }

    static func score(_ id: Int) async throws -> String {
        try await withBackup { backup in
            let query = try request(id: id, image: true, backup: backup)
            let (bytes, response) = try await URLSession.shared.data(for: query)
            guard response.url == query.url, (response as? HTTPURLResponse)?.statusCode == 200,
                  (8...10_000_000).contains(bytes.count), bytes.starts(with: [0x89, 0x50, 0x4e, 0x47]) ||
                  bytes.starts(with: [0xff, 0xd8, 0xff]) || bytes.starts(with: Data("GIF8".utf8)) else {
                throw URLError(.cannotDecodeContentData)
            }
            return bytes.base64EncodedString()
        }
    }

    private static func withBackup<T>(_ fetch: (Bool) async throws -> T) async throws -> T {
        do { return try await fetch(false) }
        catch is CancellationError { throw CancellationError() }
        catch let error as URLError where error.code == .cancelled { throw error }
        catch {
            try Task.checkCancellation()
            return try await fetch(true)
        }
    }

    // AVPlayer streams the public MP3s. The other service requires custom request
    // headers. Cache one copy per recording ID so different scores reuse it.
    static func audio(_ source: String, preloading: Bool = false) async throws -> URL {
        if source.hasPrefix("https://w247.net/files/songs/"), source.hasSuffix(".mp3"),
           let url = URL(string: source), url.host == "w247.net", url.query == nil, url.fragment == nil {
            return url
        }
        guard let id = Int(source), id > 0, id < Int32.max else { throw URLError(.badURL) }
        let files = FileManager.default
        let folder = URL.cachesDirectory.appendingPathComponent("Recordings", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        for ext in ["mp3", "m4a"] {
            let target = folder.appendingPathComponent("\(id).\(ext)")
            guard files.fileExists(atPath: target.path) else { continue }
            try? files.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return target
        }
        let (file, ext) = try await withBackup { backup in
            var query = try request(id: id, image: false, backup: backup)
            if preloading {
                query.allowsCellularAccess = false
                query.allowsExpensiveNetworkAccess = false
                query.allowsConstrainedNetworkAccess = false
            }
            return try await download(query)
        }
        defer { try? files.removeItem(at: file) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        try Task.checkCancellation()
        let target = folder.appendingPathComponent("\(id).\(ext)")
        do { try files.moveItem(at: file, to: target) }
        catch CocoaError.fileWriteFileExists { return target }
        trim(folder, keeping: target, budget: 100_000_000 - size)
        return target
    }

    private static func download(_ query: URLRequest) async throws -> (URL, String) {
        let (file, response) = try await URLSession.shared.download(for: query)
        do {
            let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let prefix = try handle.read(upToCount: 12) ?? Data()
            guard response.url == query.url, (response as? HTTPURLResponse)?.statusCode == 200,
                  (1024...60_000_000).contains(size), response.expectedContentLength < 0 || size == response.expectedContentLength else {
                throw URLError(.cannotDecodeContentData)
            }
            if prefix.starts(with: "ID3".utf8) || (prefix.count >= 2 && prefix[0] == 255 && prefix[1] & 224 == 224) {
                return (file, "mp3")
            }
            // Some responses labeled audio/mpeg contain AAC in an MP4 container.
            guard prefix.count == 12, prefix[4..<8].elementsEqual("ftyp".utf8),
                  try AVAudioFile(forReading: file).length > 0 else {
                throw URLError(.cannotDecodeContentData)
            }
            return (file, "m4a")
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    private static func trim(_ folder: URL, keeping current: URL, budget: Int) {
        let files = FileManager.default
        let keys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        let recordings = (try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys))) ?? []
        let others = recordings.filter { $0 != current && ["mp3", "m4a"].contains($0.pathExtension) }
        let dated = others.map { ($0, try? $0.resourceValues(forKeys: keys)) }
        var remaining = budget
        for (url, values) in dated.sorted(by: {
            ($0.1?.contentModificationDate ?? .distantPast) > ($1.1?.contentModificationDate ?? .distantPast)
        }) {
            let bytes = values?.fileSize ?? 0
            if bytes <= remaining { remaining -= bytes }
            else { try? files.removeItem(at: url) }
        }
    }
}
