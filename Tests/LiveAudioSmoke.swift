import Foundation
import AVFoundation
import ImageIO

@main
enum LiveAudioSmoke {
    @MainActor
    static func main() async throws {
        setbuf(stdout,nil)
        let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        if !FileManager.default.fileExists(atPath:root.appendingPathComponent("db").path) {
            try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("db"),withDestinationURL:HymnDatabase.defaultRoot.appendingPathComponent("db"))
        }
        let database=try HymnDatabase(root:root)
        let id = CommandLine.arguments.dropFirst(2).compactMap { Int($0) }.first ?? 29800
        guard let song = database.songs(ids: [id]).first else { throw AudioDownloadError.unavailable }
        let bridge = HymnDatabase.defaultRoot.deletingLastPathComponent().appendingPathComponent("engines/network")
        let engines = root.appendingPathComponent("engines")
        if !CommandLine.arguments.contains("--native"), FileManager.default.fileExists(atPath: bridge.path),
           !FileManager.default.fileExists(atPath: engines.path) {
            try FileManager.default.createDirectory(at: engines, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: engines.appendingPathComponent("network"), withDestinationURL: bridge)
        }
        let script = URL(fileURLWithPath: FileManager.default.currentDirectoryPath + "/Scripts/hymnal_network.py")
        let native = CommandLine.arguments.contains("--native")
        let downloads = AudioDownloads(session: native ? .shared : nil, bridgeScript: native ? nil : script,
                                       networkRoot: root)
        let player=HymnPlayer(); player.volume=0; player.database=database; player.downloader=downloads
        var downloaded=false; player.onDownloaded={downloaded=true}
        let began=Date(); var first:Double?; var duringDownload=false
        player.select(song,play:true)
        for tick in 0..<1800 {
            if first == nil,player.elapsed > 0.15 {
                first=Date().timeIntervalSince(began); duringDownload=player.downloading
                print("FIRST PLAY",first!,"while downloading",duringDownload)
            }
            if tick%50 == 0 {print("status",player.downloadStatus,downloads.status,player.elapsed)}
            if let failure=player.failure {throw NSError(domain:failure,code:1)}
            if downloaded && first != nil {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        guard let first,downloaded,let file=database.audioURL(song) else {throw NSError(domain:"Live playback or cache did not complete",code:2)}
        let full=Date().timeIntervalSince(began)
        let elapsedBefore=player.elapsed
        try await Task.sleep(nanoseconds:3_000_000_000)
        precondition(player.elapsed > elapsedBefore+2.5)
        player.stop()
        let cachedBegan=Date(); player.select(song,play:true)
        for _ in 0..<100 {
            if player.elapsed > 0.15 {break}
            try await Task.sleep(nanoseconds:50_000_000)
        }
        guard player.elapsed > 0.15 else {throw NSError(domain:"Cached replay did not advance",code:3)}
        let replay=Date().timeIntervalSince(cachedBegan)
        player.stop()
        var result:[String:Any]=["song":song.name,"book":song.book,"song_id":song.id,"recording_id":song.vocalID,"first_play_seconds":first,"played_during_download":duringDownload,"cache_complete_seconds":full,"cached_replay_seconds":replay,"audio":file.path,"cache_bytes":database.audioCache.usedBytes,"volume":0,"real_network":true]
        if AudioDownloads.supportsScore(song) {
            try await downloads.fetchScore(song,assets:database.assets)
            guard let score = database.assets.originalScore(song),
                  let source = CGImageSourceCreateWithURL(score as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                throw AudioDownloadError.invalid
            }
            result["score"] = score.path
            result["score_pixels"] = [image.width, image.height]
        }
        let output=try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys])
        try output.write(to:root.appendingPathComponent("result.json"))
        print(String(data:output,encoding:.utf8)!)
    }
}
