import AppKit
import SwiftUI
import PDFKit
import CoreImage
import ImageIO

final class ScoreSourceProtocol:URLProtocol,@unchecked Sendable {
    static let stateLock=NSLock()
    static var image=Data()
    static var counts:[Int:Int]=[:]
    static var failures:[Int:Int]=[:]
    static var delays:[Int:Double]=[:]
    private let stopLock=NSLock()
    private var stopped=false
    static func count(_ id:Int) -> Int {stateLock.withLock {counts[id] ?? 0}}
    override class func canInit(with request:URLRequest) -> Bool {true}
    override class func canonicalRequest(for request:URLRequest) -> URLRequest {request}
    override func startLoading() {
        let url=request.url!
        let id=Int(URLComponents(url:url,resolvingAgainstBaseURL:false)!.queryItems!.first {$0.name=="id"}!.value!)!
        let (data,fail,delay)=Self.stateLock.withLock {() -> (Data,Bool,Double) in
            Self.counts[id,default:0]+=1
            let fail = Self.failures[id, default: 0] > 0
            if fail { Self.failures[id, default: 0] -= 1 }
            return (Self.image, fail, Self.delays[id] ?? 0.1)
        }
        DispatchQueue.global().asyncAfter(deadline:.now()+delay) { [self] in
            guard !stopLock.withLock({stopped}) else {return}
            if fail {client?.urlProtocol(self,didFailWithError:URLError(.timedOut));return}
            let response=HTTPURLResponse(url:url,statusCode:200,httpVersion:nil,headerFields:["Content-Type":"image/jpeg"])!
            client?.urlProtocol(self,didReceive:response,cacheStoragePolicy:.notAllowed)
            client?.urlProtocol(self,didLoad:data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {stopLock.withLock {stopped=true}}
}

@main
enum ScoreReaderSmoke {
    @MainActor
    static func main() async throws {
        setbuf(stdout,nil)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-score-reader-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        let source=root.appendingPathComponent("strokes.png")
        let pixels=CGContext(data:nil,width:80,height:120,bitsPerComponent:8,bytesPerRow:0,
                             space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
        pixels.setFillColor(NSColor.white.cgColor);pixels.fill(CGRect(x:0,y:0,width:80,height:120))
        pixels.setFillColor(NSColor.black.cgColor);pixels.fill(CGRect(x:10,y:10,width:10,height:100))
        pixels.setFillColor(NSColor(srgbRed:0.5,green:0.5,blue:0.5,alpha:1).cgColor);pixels.fill(CGRect(x:30,y:10,width:10,height:100))
        pixels.clear(CGRect(x:60,y:10,width:10,height:100))
        let destination=CGImageDestinationCreateWithURL(source as CFURL,"public.png" as CFString,1,nil)!
        CGImageDestinationAddImage(destination,pixels.makeImage()!,nil);precondition(CGImageDestinationFinalize(destination))
        let sourceBytes=try Data(contentsOf:source)
        let palette=ScorePalette(paper:ScoreRGB(0.91,0.95,0.98),ink:ScoreRGB(0.10,0.28,0.52))
        let recolored=ScoreImage.render(source,enhanced:false,palette:palette)!
        var rect=CGRect(origin:.zero,size:recolored.size)
        let image=recolored.cgImage(forProposedRect:&rect,context:nil,hints:nil)!
        func samples(_ image:CGImage) -> [ScoreRGB] {
            let output=CGContext(data:nil,width:image.width,height:image.height,bitsPerComponent:8,bytesPerRow:image.width*4,
                                 space:CGColorSpace(name:CGColorSpace.sRGB)!,
                                 bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)!
            output.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
            let data=output.data!.assumingMemoryBound(to:UInt8.self)
            return (0..<image.width).map {x in
                let offset=60*output.bytesPerRow+x*4
                return ScoreRGB(Double(data[offset])/255,Double(data[offset+1])/255,Double(data[offset+2])/255)
            }
        }
        let imageSamples=samples(image)
        func sample(_ x:Int) -> ScoreRGB {imageSamples[x]}
        func close(_ actual:ScoreRGB,_ expected:ScoreRGB) {
            precondition(abs(actual.red-expected.red)<0.025 && abs(actual.green-expected.green)<0.025 && abs(actual.blue-expected.blue)<0.025,
                         "Color mismatch: \(actual), expected \(expected)")
        }
        close(sample(15),palette.ink);close(sample(50),palette.paper);close(sample(65),palette.paper)
        let gray=sample(35)
        precondition(gray.red > palette.ink.red && gray.red < palette.paper.red)
        for x in 10..<20 {close(sample(x),palette.ink)}
        precondition(image.width == 80 && image.height == 120)
        let fitted = ScoreImage.render(source, enhanced:false, palette:palette, maxEdge:60)!
        precondition(fitted.size == CGSize(width:40, height:60))
        let zoomed = ScoreImage.render(source, enhanced:false, palette:palette, maxEdge:240)!
        precondition(zoomed.size == recolored.size)
        let unchanged=try Data(contentsOf:source);precondition(sourceBytes == unchanged)
        print("PASS: paper/ink mapping preserves stroke pixels, gray edges, transparent paper, dimensions and original bytes")

        for viewport in [CGSize(width:700,height:390),CGSize(width:1020,height:620),CGSize(width:320,height:220)] {
            for page in [CGSize(width:652,height:1077),CGSize(width:1500,height:900)] {
                let fitted=ScoreLayout.size(page:page,viewport:viewport,fit:.page,zoom:1)
                precondition(fitted.width+40 <= viewport.width+0.01 && fitted.height+40 <= viewport.height+0.01)
                precondition(abs(fitted.width/fitted.height-page.width/page.height)<0.001)
            }
        }
        let widthFit=ScoreLayout.size(page:CGSize(width:652,height:1077),viewport:CGSize(width:700,height:390),fit:.width,zoom:1)
        precondition(widthFit.height > 390)
        print("PASS: complete portrait and landscape pages fit both viewport dimensions, while width mode permits scrolling")

        let pdf=root.appendingPathComponent("two-pages.pdf")
        var media=CGRect(x:0,y:0,width:80,height:120)
        let pdfContext=CGContext(pdf as CFURL,mediaBox:&media,nil)!
        for _ in 0..<2 {
            pdfContext.beginPDFPage(nil)
            pdfContext.setFillColor(NSColor.white.cgColor);pdfContext.fill(media)
            pdfContext.setFillColor(NSColor.black.cgColor);pdfContext.fill(CGRect(x:10,y:10,width:10,height:100))
            pdfContext.endPDFPage()
        }
        pdfContext.closePDF()
        let pdfBytes=try Data(contentsOf:pdf)
        let document=PDFDocument(url:pdf)!
        precondition(document.pageCount == 2)
        for index in 0..<2 {
            let output=ScoreImage.render(document.page(at:index)!,size:media.size,palette:palette)!
            let values=samples(output)
            close(values[15],palette.ink)
            close(values[50],palette.paper)
            let retina=ScoreImage.render(document.page(at:index)!,size:CGSize(width:160,height:240),palette:palette)!
            let reduced=CGContext(data:nil,width:80,height:120,bitsPerComponent:8,bytesPerRow:0,
                                  space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            reduced.draw(retina,in:media)
            close(samples(reduced.makeImage()!)[15],palette.ink)
        }
        let pdfAfter=try Data(contentsOf:pdf);precondition(pdfAfter == pdfBytes)
        print("PASS: multipage PDF rendering uses the same paper and ink colors without changing the PDF")

        let library=root.appendingPathComponent("LibraryData")
        try FileManager.default.createDirectory(at:library,withIntermediateDirectories:true)
        for name in ["db","Metadata"] {
            try FileManager.default.createSymbolicLink(at:library.appendingPathComponent(name),withDestinationURL:HymnDatabase.defaultRoot.appendingPathComponent(name))
        }
        let scoreRelative="诗歌本/赞美之泉/歌谱/101 全然向你.jpg"
        let fixture=library.appendingPathComponent(scoreRelative)
        try FileManager.default.createDirectory(at:fixture.deletingLastPathComponent(),withIntermediateDirectories:true)
        try FileManager.default.copyItem(at:HymnDatabase.defaultRoot.appendingPathComponent(scoreRelative),to:fixture)
        let state=root.appendingPathComponent("State")
        let configuration=URLSessionConfiguration.ephemeral
        configuration.protocolClasses=[ScoreSourceProtocol.self]
        ScoreSourceProtocol.image=sourceBytes
        let store=LibraryStore(stateDirectory:state,libraryRoot:library,downloader:AudioDownloads(session:URLSession(configuration:configuration)))
        try await wait {store.database != nil && !store.loading}
        let song=store.database!.songs(ids:[29378]).first!
        store.read(song)
        try await wait {store.sameTitleVersions.count > 1}
        let original=store.readingScoreURL!
        try store.database!.assets.importScore(pdf,song:song)
        precondition(store.scoreVersions.contains {$0.song.id == song.id && !$0.original})
        let imported=store.scoreVersions.first {$0.song.id == song.id && !$0.original}!
        store.chooseScoreVersion(imported)
        precondition(store.readingScoreURL?.pathExtension == "pdf" && store.player.song?.id == song.id)
        let originalVersion=store.scoreVersions.first {$0.song.id == song.id && $0.original}!
        store.chooseScoreVersion(originalVersion)
        precondition(store.readingScoreURL == original)
        store.scoreFit = .width;store.scoreZoom=3;store.read(song)
        precondition(store.scoreFit == .page && store.scoreZoom == 1)

        func hymn(_ id:Int,_ vocal:Int,_ backing:Int) -> Hymn {
            Hymn(id:id,bookID:999,book:"Fixture",name:song.name,number:id,variant:"",category:"",vocalID:vocal,backingID:backing)
        }
        let missing=hymn(9_900_001,0,0),vocal=hymn(9_900_002,123456,0),duplicate=hymn(9_900_003,123456,0),backing=hymn(9_900_004,0,123457)
        store.sameTitleVersions=[missing,vocal,duplicate,backing]
        let versions=store.recordingVersions
        precondition(versions.count == 2 && !versions.contains {$0.song.id == missing.id})
        precondition(versions.contains {$0.song.id == backing.id && $0.backing})
        precondition(store.scoreVersions.isEmpty)
        store.player.chooseRecording(backing,backing:true)
        precondition(store.player.backing && store.player.song?.id == backing.id && store.selected?.id == song.id)
        precondition(store.readingScoreURL == original && !store.player.downloading)
        print("PASS: score sources and vocal/backing are independent; unavailable and duplicate recordings are hidden; opening resets whole-page fit")

        let missingScore=store.database!.songs(ids:[29711]).first!
        store.read(missingScore)
        precondition(store.fetchingScore,"Missing score did not begin downloading")
        store.downloadScore(automatic:true)
        try await wait {store.readingScoreURL != nil && !store.fetchingScore}
        precondition(store.readingScoreURL?.pathExtension == "png","Actual PNG bytes were mislabeled as JPEG")
        precondition(ScoreSourceProtocol.count(missingScore.id) == 1)
        precondition(store.database!.originalScoreURL(missingScore) == store.readingScoreURL)
        store.read(missingScore)
        precondition(!store.fetchingScore && ScoreSourceProtocol.count(missingScore.id) == 1)
        precondition(store.downloads.contains {$0.id == missingScore.id})
        print("PASS: opening a missing score downloads once, displays it automatically, preserves original identity and reuses the cache")

        let cachedOriginal=store.database!.originalScoreURL(missingScore)!
        try Data("broken cached image".utf8).write(to:cachedOriginal,options:.atomic)
        precondition(store.database!.originalScoreURL(missingScore) == nil)
        store.downloadScore()
        try await wait {store.readingScoreURL != nil && !store.fetchingScore}
        let repaired=try Data(contentsOf:store.readingScoreURL!)
        precondition(repaired == sourceBytes && ScoreSourceProtocol.count(missingScore.id) == 2)
        print("PASS: corrupted original cache is rejected and explicit retry repairs the same content-addressed file")

        let retry=store.database!.songs(ids:[29600]).first!
        ScoreSourceProtocol.stateLock.withLock {ScoreSourceProtocol.failures[retry.id] = 2}
        store.read(retry)
        try await wait {store.scoreErrors[retry.id] != nil && !store.fetchingScore}
        store.downloadScore(automatic:true)
        precondition(ScoreSourceProtocol.count(retry.id) == 2 && !store.fetchingScore && store.message == nil)
        ScoreSourceProtocol.stateLock.withLock {ScoreSourceProtocol.failures[retry.id] = 1}
        store.downloadScore()
        try await wait {store.readingScoreURL != nil && !store.fetchingScore}
        precondition(ScoreSourceProtocol.count(retry.id) == 4 && store.scoreErrors[retry.id] == nil)
        print("PASS: both score routes can fail without looping, manual retry succeeds via backup")

        let slow=store.database!.songs(ids:[10846]).first!,fast=store.database!.songs(ids:[66548]).first!
        ScoreSourceProtocol.stateLock.withLock {ScoreSourceProtocol.delays[slow.id]=0.8}
        store.read(slow)
        try await wait {ScoreSourceProtocol.count(slow.id) == 1}
        store.read(fast)
        try await wait {store.readingScoreURL != nil && !store.fetchingScore}
        try await Task.sleep(nanoseconds:1_000_000_000)
        precondition(store.selected?.id == fast.id && store.readingScoreURL == store.database!.originalScoreURL(fast))
        precondition(store.database!.originalScoreURL(slow) == nil,"Cancelled score was published")
        store.read(slow)
        try await wait {store.readingScoreURL != nil && !store.fetchingScore}
        precondition(ScoreSourceProtocol.count(slow.id) == 2)
        print("PASS: switching songs cancels obsolete work; stale results cannot replace the current score, and cancelled songs can retry")

        store.scorePaper=palette.paper;store.scoreInk=palette.ink;store.scoreAppearance = .custom
        store.toggleFavorite(song)
        let restored=LibraryStore(stateDirectory:state,libraryRoot:library)
        precondition(restored.scorePalette == palette,"Restored colors differ: \(String(describing:restored.scorePalette))")
        precondition(restored.favorites.contains(song.id),"Favorite did not persist")
        store.player.stop();restored.player.stop();store.alignment.cancel();restored.alignment.cancel()
        print("PASS: reading colors persist with favorites in isolated state")
    }

    @MainActor static func wait(_ predicate:() -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() {return}
            try await Task.sleep(nanoseconds:100_000_000)
        }
        fatalError("Timed out waiting for reader")
    }
}
