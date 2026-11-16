import Foundation
import PDFKit
import AppKit

/// Read every published batch entry through the application's real models.
/// This performs no playback, activation, or user-library mutation.
@main
enum BatchIntegration {
    static func main() throws {
        let db = try HymnDatabase()
        let trackData = try Data(contentsOf: db.audioCache.root.appendingPathComponent("tracks.json"))
        let tracks = try JSONDecoder().decode([String: DownloadedTrack].self, from: trackData)
        let assetData = try Data(contentsOf: db.assets.root.appendingPathComponent("assets.json"))
        let assets = try JSONDecoder().decode([String: String].self, from: assetData)
        let songs = db.songs(ids: Array(Set(tracks.values.map(\.songID)).union(db.assets.songIDs)), limit: 100000)
        let byID = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        for track in tracks.values {
            guard let song = byID[track.songID], let url = db.audioCache.url(song, backing: track.backing) else {
                fatalError("Batch cache not readable by application: \(track.songID)")
            }
            let inspected = try AudioStorage.inspect(url)
            precondition(inspected.duration > 1)
            precondition(db.audioURL(song, backing: track.backing) != nil)
        }
        for (key, filename) in assets where key.hasPrefix("score-") {
            guard let id = Int(key.dropFirst(6)), let song = byID[id], let url = db.assets.score(song) else {
                fatalError("Batch score not readable by application: \(key)")
            }
            precondition(url.lastPathComponent == filename)
            if url.pathExtension == "pdf" {
                precondition((PDFDocument(url: url)?.pageCount ?? 0) > 0)
            }
        }
        let offline = db.downloadedSongs()
        precondition(offline.allSatisfy { db.audioURL($0) != nil || db.scoreURL($0) != nil })
        let catalog = db.songs(limit:200000)
        let tagged = catalog.filter { !(db.metadata($0)?.tags.isEmpty ?? true) }
        let withCovers = catalog.filter {db.coverURL($0) != nil}
        for song in withCovers {
            precondition(NSImage(contentsOf:db.coverURL(song)!) != nil)
            precondition(db.metadata(song)?.provenance["album_id"] != nil || db.metadata(song)?.provenance["cover_url"] != nil)
        }
        print("PASS: metadata sidecar reads \(tagged.count) tagged songs and \(withCovers.count) verified cover associations")
        print("PASS: application reads \(tracks.count) cached recordings and \(assets.count) imported assets; \(offline.count) available songs; \(db.audioCache.usedBytes) cache bytes")
    }
}
