import Foundation
import AVFoundation
import PDFKit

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
        let song=database.songs(ids:[CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2])! : 29800]).first!
        let downloads=AudioDownloads(bridgeScript:URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/Scripts/hymnal_network.py"))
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
            let score=database.scoreURL(song)!
            let pdf=PDFDocument(url:score)!
            precondition(pdf.pageCount > 0)
            result["pdf"]=score.path; result["pdf_pages"]=pdf.pageCount
        }
        let output=try JSONSerialization.data(withJSONObject:result,options:[.prettyPrinted,.sortedKeys])
        try output.write(to:root.appendingPathComponent("result.json"))
        print(String(data:output,encoding:.utf8)!)
    }
}
