import Foundation
import AVFoundation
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
        try cache.makeRoom(for:50)
        precondition(cache.usedBytes == 200 && cache.songIDs.sorted()==[3,4])
        let pin=Hymn(id:3,bookID:1,book:"Test",name:"Test",number:1,variant:"",category:"",vocalID:0,backingID:0)
        try cache.pin(pin,backing:false,keep:true)
        do {try cache.makeRoom(for:100); fatalError("protected files were evicted")}
        catch AudioDownloadError.storageFull {}
        precondition(cache.usedBytes == 200)
        precondition(AudioCache(root:cache.root).songIDs.sorted()==[3,4])
        print("PASS: aliases count one file; LRU evicts all stale aliases; playing and pinned files survive capacity pressure")
    }
}
