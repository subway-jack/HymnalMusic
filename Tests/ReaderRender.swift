import SwiftUI
import AppKit

@main
enum ReaderRender {
    @MainActor
    static func main() async throws {
        let application=NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let before=NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        let temporary=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-render-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:temporary)}
        let pdfMode=CommandLine.arguments.contains("pdf")
        let settings=CommandLine.arguments.contains("settings")
        let compact=CommandLine.arguments.contains("compact")
        let width:CGFloat=compact ? 960 : 1280
        let height:CGFloat=compact ? 680 : 900
        let store=LibraryStore(stateDirectory:temporary,libraryRoot:pdfMode ? URL(fileURLWithPath:FileManager.default.currentDirectoryPath+"/experiments/audio-score-20261026") : nil)
        for _ in 0..<150 {
            if store.database != nil && !store.loading {break}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        let song=pdfMode ? store.database!.songs(ids:[29800]).first! : store.database!.songs(bookID:47).first {$0.number==101}!
        store.read(song)
        store.scoreAppearance = .original
        if settings {store.navigate(.settings)}
        if CommandLine.arguments.contains("enhanced") {store.enhancedScore=true}
        if CommandLine.arguments.contains("night") {store.scoreAppearance = .night}
        if CommandLine.arguments.contains("paper") {store.scoreAppearance = .parchment}
        if CommandLine.arguments.contains("custom") {
            store.scorePaper=ScoreRGB(0.91,0.95,0.98);store.scoreInk=ScoreRGB(0.10,0.28,0.52);store.scoreAppearance = .custom
        }
        if CommandLine.arguments.contains("width") {store.scoreFit = .width}
        if CommandLine.arguments.contains("colors") {store.detailMode="歌词"}
        let window=NSWindow(contentRect:NSRect(x:0,y:0,width:width,height:height),styleMask:[.borderless],backing:.buffered,defer:false)
        let host=NSHostingView(rootView:RootView(player:store.player).environmentObject(store))
        window.contentView=host
        host.frame=NSRect(x:0,y:0,width:width,height:height)
        for _ in 0..<25 {try await Task.sleep(nanoseconds:100_000_000)}
        host.layoutSubtreeIfNeeded()
        guard let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds) else {fatalError("No render context")}
        host.cacheDisplay(in:host.bounds,to:rep)
        let output=URL(fileURLWithPath:CommandLine.arguments[1])
        try rep.representation(using:.png,properties:[:])!.write(to:output)
        let after=NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        precondition(before==after,"Foreground application changed")
        print("Rendered",output.path,"without showing a window; foreground unchanged:",after)
        store.player.stop(); store.alignment.cancel()
        window.orderOut(nil)
    }
}
