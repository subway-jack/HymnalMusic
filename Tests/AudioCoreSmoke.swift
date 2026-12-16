import Foundation
import AVFoundation
import Combine
import AppKit
import PDFKit

@main
enum AudioCoreSmoke {
    @MainActor
    static func main() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-audio-test-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("db"),withDestinationURL:HymnDatabase.defaultRoot.appendingPathComponent("db"))
        let database=try HymnDatabase(root:root)
        let first=database.songs(ids:[86519]).first!
        let other=database.sameTitle(first).first {$0.id != first.id}!
        let fixture=try HymnDatabase().audioURL(first)!
        try database.assets.importAudio(fixture,song:first,backing:false)
        let imported=database.audioURL(first)!
        precondition(imported.path.hasPrefix(database.assets.root.path))
        let importedBytes=try Data(contentsOf:imported); let fixtureBytes=try Data(contentsOf:fixture)
        precondition(importedBytes == fixtureBytes)
        precondition(LocalAssets(root:database.assets.root).audio(first,backing:false) == imported)
        let score=HymnDatabase.defaultRoot.appendingPathComponent("诗歌本/赞美之泉/歌谱/101 全然向你.jpg")
        try database.assets.importScore(score,song:first)
        precondition(database.scoreURL(first) != nil)
        let image=ScoreImage.render(score,enhanced:true)!
        precondition(image.size.width > 652 && image.size.height > 1077)
        print("PASS: imported recording and score persist separately, preserve source bytes, and image enhancement decodes")

        let player=HymnPlayer(); player.database=database; player.volume=0
        player.select(first)
        precondition(!player.downloading && player.song?.id == first.id)
        player.toggle()
        for _ in 0..<50 {
            if player.elapsed > 0.2 {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        precondition(player.elapsed > 0.2 && player.duration > 1)
        player.toggle(); let paused=player.elapsed
        try await Task.sleep(nanoseconds:400_000_000)
        precondition(!player.isPlaying && abs(player.elapsed-paused) < 0.15)
        var invalidations = 0
        let observer = player.objectWillChange.sink { invalidations += 1 }
        try await Task.sleep(nanoseconds: 550_000_000)
        precondition(invalidations == 0, "A paused player must not periodically redraw its subscribers")
        observer.cancel()
        print("PASS: paused playback produces no periodic whole-player updates")
        player.seek(100); player.toggle()
        for _ in 0..<50 {
            if player.elapsed > 100.2 {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        precondition(player.elapsed > 100.2)
        player.toggle()
        var selectedID=first.id
        player.onSelection={selectedID=$0.id}
        player.chooseRecording(other)
        precondition(player.song?.id == other.id && selectedID == first.id)
        player.stop()
        print("PASS: muted local AVPlayer plays, pauses, seeks with advancing playback, and switches recording without replacing the selected score")

        try await checkPreload(player, database: database, root: root, first: first, fixture: imported)

        let cache=AudioCache(root:root.appendingPathComponent("cache"))
        try FileManager.default.createDirectory(at:cache.root,withIntermediateDirectories:true)
        let source=URL(string:"https://w247.net/files/test.mp3")!
        for (id,file) in [(1,"shared.mp3"),(2,"shared.mp3"),(3,"recent.mp3"),(4,"playing.mp3")] {
            try Data(repeating:1,count:100).write(to:cache.root.appendingPathComponent(file))
            try cache.save(DownloadedTrack(songID:id,backing:false,filename:file,provider:"Fixture",page:source,source:source,sourceBytes:100,cachedBytes:100,lastAccess:Date(timeIntervalSince1970:Double(id))))
        }
        precondition(cache.usedBytes == 300)
        cache.limitBytes=250
        cache.protect(cache.root.appendingPathComponent("playing.mp3"))
        let preview = cache.cleanupPreview()
        precondition(preview.count == 2 && preview.bytes == 200)
        let trim = cache.cleanupPreview(to: 250)
        precondition(trim.count == 1 && trim.bytes == 100 && trim.remainingBytes == 200 && cache.usedBytes == 300)
        let trimmed = try cache.clear(trim)
        precondition(trimmed == 100 && cache.cleanupPreview(to: 250).count == 0)
        let repeated = try cache.clear(trim)
        precondition(repeated == 0)
        try cache.makeRoom(for:50)
        precondition(cache.usedBytes == 200 && cache.songIDs.sorted()==[3,4])
        let pin=Hymn(id:3,bookID:1,book:"Test",name:"Test",number:1,variant:"",category:"",vocalID:0,backingID:0)
        cache.touch(pin, backing: false)
        let lastUse = cache.track(pin)?.lastAccess
        precondition((lastUse ?? .distantPast) > Date(timeIntervalSince1970: 3))
        cache.flushAccessTimes()
        precondition(AudioCache(root: cache.root).track(pin)?.lastAccess == lastUse)
        cache.touch(pin, backing: false)
        try cache.pin(pin,backing:false,keep:true)
        cache.flushAccessTimes()
        precondition(AudioCache(root: cache.root).track(pin)?.keepOffline == true)
        let protected = cache.cleanupPreview(to: 100)
        precondition(protected.count == 0 && protected.remainingBytes == 200)
        do {try cache.makeRoom(for:100); fatalError("protected files were evicted")}
        catch AudioDownloadError.storageFull {}
        precondition(cache.usedBytes == 200)
        precondition(AudioCache(root:cache.root).songIDs.sorted()==[3,4])
        print("PASS: aliases count one file; LRU evicts all stale aliases; playing and pinned files survive capacity pressure")
        let afterPin = try cache.clear(preview)
        precondition(afterPin == 0 && cache.usedBytes == 200)
        cache.protect(nil)
        let removable = cache.cleanupPreview()
        precondition(removable.count == 1 && removable.bytes == 100)
        let index = cache.root.appendingPathComponent("tracks.json")
        let backup = cache.root.appendingPathComponent("tracks.backup")
        try FileManager.default.moveItem(at: index, to: backup)
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: false)
        do {
            _ = try cache.clear(removable)
            fatalError("Invalid index target accepted")
        } catch {
            precondition(cache.usedBytes == 200)
        }
        try FileManager.default.removeItem(at: index)
        try FileManager.default.moveItem(at: backup, to: index)
        let removed = try cache.clear(removable)
        precondition(removed == 100 && AudioCache(root: cache.root).songIDs == [3])
        precondition(FileManager.default.fileExists(atPath: imported.path))
        try cache.pin(pin, backing: false, keep: false)
        let evicted = try cache.makeRoom(for: 200)
        precondition(evicted == 100 && cache.usedBytes == 0)
        print("PASS: cleanup rechecks pins, rolls back failed publication and deletes only confirmed cache files")
    }

    @MainActor
    static func checkPreload(_ player: HymnPlayer, database: HymnDatabase, root: URL,
                             first: Hymn, fixture: URL) async throws {
        let second = Hymn(id: 900001, bookID: 1, book: "Fixture", name: "Next", number: 2,
                          variant: "", category: "", vocalID: 900002, backingID: 0)
        let python = root.appendingPathComponent("engines/network/bin/python")
        let script = root.appendingPathComponent("bridge.py")
        let counter = root.appendingPathComponent("requests")
        let files = FileManager.default
        try files.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.createSymbolicLink(at: python, withDestinationURL: URL(fileURLWithPath: "/usr/bin/python3"))
        try files.copyItem(at: fixture, to: root.appendingPathComponent("sample.mp3"))
        // Hold the first response until the foreground player takes over the request.
        let bridge = """
        import json, pathlib, shutil, sys, time
        root = pathlib.Path(__file__).parent
        with (root / 'requests').open('a') as log:
            log.write('1')
        for _ in range(500):
            if (root / 'release').exists():
                break
            time.sleep(0.01)
        sample = root / 'sample.mp3'
        shutil.copyfile(sample, sys.argv[sys.argv.index('--output') + 1])
        size = sample.stat().st_size
        state = pathlib.Path(sys.argv[sys.argv.index('--serve-state') + 1])
        state.write_text(json.dumps(dict(url=sample.as_uri(), received=size, total=size, complete=True)))
        """
        try bridge.write(to: script, atomically: true, encoding: .utf8)
        player.downloader = AudioDownloads(bridgeScript: script, networkRoot: root)
        player.downloader?.quality = .original
        player.select(first, play: true, queue: [first, second])
        defer { player.stop() }
        player.duration = 180
        player.elapsed = 100
        player.prepareUpcoming()
        precondition(player.preloadingID == nil)
        player.elapsed = 165
        player.preloadEnabled = false
        player.prepareUpcoming()
        precondition(player.preloadingID == nil)
        player.preloadEnabled = true
        player.prepareUpcoming()
        player.prepareUpcoming()
        precondition(player.preloadingID == second.id)
        for _ in 0..<100 where !files.fileExists(atPath: counter.path) {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        precondition(files.fileExists(atPath: counter.path))
        player.skip(1)
        try Data().write(to: root.appendingPathComponent("release"))
        for _ in 0..<100 where player.downloading {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let requests = try String(contentsOf: counter, encoding: .utf8)
        precondition(requests == "1" && player.song == second && player.preloadingID == nil)
        precondition(player.failure == nil && database.audioCache.url(second) != nil)
        print("PASS: next-track preloading respects the time window and setting, then hands off one in-flight request")
    }
}
