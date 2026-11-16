import Foundation

@main
enum CancelSmoke {
    @MainActor
    static func main() async throws {
        let database=try HymnDatabase()
        let song=database.songs(ids:[29751]).first!
        let downloader=AudioDownloads(bridgeScript:URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/Scripts/hymnal_network.py"))
        let source=try await downloader.resolve(song,backing:false)
        var transfer=try await downloader.begin(source)
        guard let job=transfer?.job,let file=transfer?.file,let state=transfer?.state else {fatalError("No streaming bridge")}
        transfer?.cancel(); transfer=nil
        for _ in 0..<100 {
            if job.hasFinished && !FileManager.default.fileExists(atPath:file.path) && !FileManager.default.fileExists(atPath:state.path) {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        precondition(job.hasFinished)
        precondition(!FileManager.default.fileExists(atPath:file.path))
        precondition(!FileManager.default.fileExists(atPath:state.path))
        precondition(!FileManager.default.fileExists(atPath:file.appendingPathExtension("partial").path))
        print("PASS: cancelling a real transfer terminates its Python server and removes partial/temp/state files")
    }
}
