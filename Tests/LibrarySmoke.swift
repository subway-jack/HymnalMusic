import Foundation
import AppKit
import AVFoundation

@main
enum LibrarySmoke {
    static func main() throws {
        let database = try HymnDatabase()
        let books = database.books()
        precondition(!books.isEmpty, "No books were loaded")
        print("Books: \(books.count); catalog entries: \(books.reduce(0) { $0 + $1.count })")

        guard let hymn = database.songs(ids:[86519]).first else { fatalError("Expected installed-library fixture was not found") }
        precondition(hymn.name == "亲爱的，要记得" && hymn.book == "灵栖清泉")
        precondition(database.songs(search:"亲爱的").contains { $0.id == hymn.id })
        precondition(database.songs(search:"親愛的").contains { $0.id == hymn.id })
        precondition(database.songs(bookID:172).contains { $0.id == hymn.id })
        precondition(database.songs(search:"2605").contains { $0.id == 29508 })
        precondition(database.songs(search:"a%' OR 1=1 --").isEmpty)
        print("PASS: catalog, book filter, simplified/traditional search, numeric search, parameter binding")

        let empty = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: empty) }
        let fresh = try HymnDatabase(root: empty, fallback: HymnDatabase.defaultRoot)
        precondition(fresh.books().count == books.count && fresh.songs(ids: [hymn.id]).first?.name == hymn.name)
        precondition(fresh.audioCache.root.deletingLastPathComponent().path == empty.path)
        precondition(fresh.recent().isEmpty && fresh.downloadedSongs().isEmpty)
        print("PASS: bundled catalog keeps media, cache and personal state in a separate writable library")

        guard let score = database.scoreURL(hymn), let image = NSImage(contentsOf:score) else { fatalError("Score cannot be decoded") }
        precondition(image.size.width > 0 && image.size.height > 0)
        guard let audio = database.audioURL(hymn) else { fatalError("Audio cannot be resolved") }
        let player = try AVAudioPlayer(contentsOf:audio)
        precondition(player.prepareToPlay() && player.duration > 1)
        let lyrics = database.lyrics(hymn)
        precondition(!lyrics.text.isEmpty && lyrics.source != nil)
        print("PASS: score image decoded, audio decoded (\(Int(player.duration))s), alternate-version lyrics labelled")

        guard let syncedSong = database.songs(ids:[895]).first else { fatalError("Missing local timed-lyrics fixture") }
        let synced = database.timedLyrics(syncedSong)
        precondition(synced.count > 5 && synced.contains { $0.text.contains("一生") })
        let parsed = TimedLyric.parseLRC("[offset:100]\n[00:01.25][00:10.000]重复歌词\n[00:20.5]下一句")
        precondition(parsed.count == 3 && abs(parsed[0].start - 1.35) < 0.001 && abs(parsed[1].start - 10.1) < 0.001)
        print("PASS: timestamps match the audio ID; repeated LRC timestamps, offsets and fractions parsed")

        let downloads = database.downloadedSongs()
        precondition(!downloads.isEmpty && Set(downloads.map(\.id)).count == downloads.count)
        precondition(downloads.allSatisfy { database.audioURL($0) != nil || database.scoreURL($0) != nil })
        precondition(!database.recent().isEmpty)
        print("PASS: \(downloads.count) offline entries resolve to actual files; original recent history readable")

        do {
            _ = try HymnDatabase(root:URL(fileURLWithPath:"/nonexistent/hymnal-fixture"))
            fatalError("Missing data did not produce an error")
        } catch { print("PASS: missing-library error") }
    }
}
