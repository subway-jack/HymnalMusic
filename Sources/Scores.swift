import SwiftUI
import PDFKit
import CoreImage
import ImageIO
import CryptoKit

/// User-selected replacements are separate from the original read-only collection and the evictable cache.
final class LocalAssets: @unchecked Sendable {
    let root:URL
    private let lock=NSRecursiveLock()
    private var entries:[String:String]=[:]
    private var validatedOriginals:[URL:(Date,Int,Bool)] = [:]
    init(root:URL) {
        self.root=root
        if let data=try? Data(contentsOf:root.appendingPathComponent("assets.json")),let saved=try? JSONDecoder().decode([String:String].self,from:data) {entries=saved}
    }
    private func url(_ key:String) -> URL? {
        lock.lock(); defer {lock.unlock()}
        guard let file=entries[key] else {return nil}
        let path=root.appendingPathComponent(file)
        return FileManager.default.fileExists(atPath:path.path) ? path : nil
    }
    func score(_ song:Hymn) -> URL? {url("score-\(song.id)")}
    func originalScore(_ song:Hymn) -> URL? {
        lock.lock();defer {lock.unlock()}
        guard let file=url("original-\(song.id)"),
              let properties=try? file.resourceValues(forKeys:[.contentModificationDateKey,.fileSizeKey]),
              let modified=properties.contentModificationDate,let size=properties.fileSize else {return nil}
        if let saved=validatedOriginals[file],saved.0 == modified,saved.1 == size {return saved.2 ? file : nil}
        let data=try? Data(contentsOf:file)
        let valid=data.map {SHA256.hash(data:$0).map {String(format:"%02x",$0)}.joined() == file.deletingPathExtension().lastPathComponent} ?? false
        validatedOriginals[file]=(modified,size,valid)
        return valid ? file : nil
    }
    func audio(_ song:Hymn,backing:Bool) -> URL? {url("audio-\(song.id)-\(backing)")}
    var audioURLs:Set<URL> {
        lock.lock(); defer {lock.unlock()}
        return Set(entries.filter {$0.key.hasPrefix("audio-")}.compactMap {url($0.key)})
    }
    var songIDs:[Int] {
        lock.lock(); defer {lock.unlock()}
        return Array(Set(entries.keys.compactMap {Int($0.split(separator:"-").dropFirst().first ?? "")}))
    }
    @discardableResult
    func store(_ source:URL,song:Hymn,kind:String,key:String?=nil) throws -> URL {
        let data=try Data(contentsOf:source)
        let hash=SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
        let filename=hash+"."+source.pathExtension.lowercased()
        lock.lock(); defer {lock.unlock()}
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let target=root.appendingPathComponent(filename)
        if !FileManager.default.fileExists(atPath:target.path) || (kind == "original" && (try? Data(contentsOf:target)) != data) {
            try data.write(to:target,options:.atomic)
        }
        var updated=entries; updated[key ?? "\(kind)-\(song.id)"]=filename
        try JSONEncoder().encode(updated).write(to:root.appendingPathComponent("assets.json"),options:.atomic)
        entries=updated
        return target
    }
    func importAudio(_ source:URL,song:Hymn,backing:Bool) throws {
        _ = try AudioStorage.prepare(source,directory:root,quality:.original)
        _ = try store(source,song:song,kind:"audio",key:"audio-\(song.id)-\(backing)")
    }
    func importScore(_ source:URL,song:Hymn,original:Bool=false) throws {
        if source.pathExtension.lowercased() == "pdf" {
            guard let document=PDFDocument(url:source),document.pageCount > 0 else {throw AudioDownloadError.invalid}
        } else {
            guard let image=CGImageSourceCreateWithURL(source as CFURL,nil),CGImageSourceCreateImageAtIndex(image,0,nil) != nil else {throw AudioDownloadError.invalid}
        }
        try Task.checkCancellation()
        _ = try store(source,song:song,kind:original ? "original" : "score")
    }
}

enum ScoreFit: String, Codable, CaseIterable {
    case page, width
    var title:String {self == .page ? "整页" : "适合宽度"}
}

enum ScoreLayout {
    static let inset:CGFloat = 20
    static func size(page:CGSize,viewport:CGSize,fit:ScoreFit,zoom:Double) -> CGSize {
        guard page.width > 0,page.height > 0,viewport.width > 0,viewport.height > 0 else {return .zero}
        let width=max(1,viewport.width-2*inset),height=max(1,viewport.height-2*inset)
        let scale=(fit == .page ? min(width/page.width,height/page.height) : width/page.width)*max(0.25,min(4,zoom))
        return CGSize(width:page.width*scale,height:page.height*scale)
    }
}

struct ScoreRGB: Codable, Equatable, Hashable, Sendable {
    var red:Double
    var green:Double
    var blue:Double
    init(_ red:Double,_ green:Double,_ blue:Double) {self.red=red;self.green=green;self.blue=blue}
    init(_ color:NSColor) {
        let color=color.usingColorSpace(.sRGB) ?? .black
        self.init(Double(color.redComponent),Double(color.greenComponent),Double(color.blueComponent))
    }
    var nsColor:NSColor {NSColor(srgbRed:red,green:green,blue:blue,alpha:1)}
    var color:Color {Color(nsColor:nsColor)}
}

struct ScorePalette: Equatable, Hashable, Sendable {
    let paper:ScoreRGB
    let ink:ScoreRGB
    static let parchment=ScorePalette(paper:ScoreRGB(0.97,0.94,0.86),ink:ScoreRGB(0.22,0.18,0.13))
    static let night=ScorePalette(paper:ScoreRGB(0.075,0.085,0.10),ink:ScoreRGB(0.88,0.90,0.92))
}

enum ScoreAppearance:String, Codable, CaseIterable {
    case original, parchment, night, custom
    var title:String {
        switch self {
        case .original:return "原色"
        case .parchment:return "米纸"
        case .night:return "夜读"
        case .custom:return "自选"
        }
    }
    func palette(paper:ScoreRGB,ink:ScoreRGB) -> ScorePalette? {
        switch self {
        case .original:return nil
        case .parchment:return .parchment
        case .night:return .night
        case .custom:return ScorePalette(paper:paper,ink:ink)
        }
    }
}

struct ReaderScoreVersion:Identifiable {
    let song:Hymn
    let url:URL
    let original:Bool
    var id:String {"\(song.id)-\(original ? "original" : "imported")"}
    var title:String {"\(song.versionLabel) · \(original ? "原谱" : "导入 / 官网谱")"}
}

struct ReaderRecordingVersion:Identifiable {
    let song:Hymn
    let backing:Bool
    let local:Bool
    var id:String {"\(song.id)-\(backing ? "backing" : "vocal")"}
    var title:String {"\(song.versionLabel) · \(backing ? "伴奏" : "演唱")\(local ? "（本地）" : "")"}
}

enum ScoreImage {
    private static let colorSpace=CGColorSpace(name:CGColorSpace.sRGB)!
    private static let context=CIContext(options:[.workingColorSpace:colorSpace,.outputColorSpace:colorSpace,.cacheIntermediates:false])

    // Decode oversized scans directly at reading resolution, with a pixel budget for zoomed pages.
    private static func scaledImage(_ url: URL, maxEdge: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int,
              let height = info[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let edge = max(width, height)
        let budget = sqrt(12_000_000 / max(1, Double(width) * Double(height)))
        let limit = min(maxEdge, Int(Double(edge) * min(1, budget)))
        guard edge > limit else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: limit,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    /// Conservative, deterministic resampling; it never reconstructs notes or lyrics.
    static func render(_ url:URL,enhanced:Bool,palette:ScorePalette?=nil,maxEdge:Int?=nil) -> NSImage? {
        let scan = maxEdge.flatMap { scaledImage(url, maxEdge: $0) }
        func original() -> NSImage? {
            guard let scan else { return NSImage(contentsOf:url) }
            return NSImage(cgImage:scan,size:NSSize(width:scan.width,height:scan.height))
        }
        guard enhanced || palette != nil else { return original() }
        guard var filtered = scan.map({ CIImage(cgImage:$0) }) ?? CIImage(contentsOf:url) else { return nil }
        if enhanced {
            let size = filtered.extent.size
            let scale = min(2, 2200 / size.width, sqrt(12_000_000 / (size.width * size.height)))
            if scan == nil && scale > 1 {
                filtered = filtered.applyingFilter("CILanczosScaleTransform",parameters:[kCIInputScaleKey:scale,kCIInputAspectRatioKey:1])
            }
            filtered = filtered.applyingFilter("CIUnsharpMask",parameters:[kCIInputRadiusKey:0.7,kCIInputIntensityKey:0.35])
        }
        if let palette {filtered=recolor(filtered,palette:palette)}
        guard let image=context.createCGImage(filtered,from:filtered.extent) else {return original()}
        return NSImage(cgImage:image,size:NSSize(width:image.width,height:image.height))
    }

    /// A continuous luminance mapping preserves fine strokes and antialiased edges.
    /// Flatten transparent pixels onto paper before changing colors; never threshold or rewrite the file.
    static func recolor(_ input:CIImage,palette:ScorePalette) -> CIImage {
        let opaque=input.composited(over:CIImage(color:.white).cropped(to:input.extent))
        func vector(_ paper:Double,_ ink:Double) -> CIVector {
            let difference=paper-ink
            return CIVector(x:0.2126*difference,y:0.7152*difference,z:0.0722*difference,w:0)
        }
        return opaque.applyingFilter("CIColorMatrix",parameters:[
            "inputRVector":vector(palette.paper.red,palette.ink.red),
            "inputGVector":vector(palette.paper.green,palette.ink.green),
            "inputBVector":vector(palette.paper.blue,palette.ink.blue),
            "inputAVector":CIVector(x:0,y:0,z:0,w:0),
            "inputBiasVector":CIVector(x:palette.ink.red,y:palette.ink.green,z:palette.ink.blue,w:1)
        ]).cropped(to:input.extent)
    }

    static func draw(_ page:PDFPage,in rect:CGRect,context:CGContext) {
        guard let reference=page.pageRef else {return}
        let size=page.bounds(for:.mediaBox).size
        guard size.width > 0,size.height > 0 else {return}
        let scale=min(rect.width/size.width,rect.height/size.height)
        context.saveGState()
        context.translateBy(x:rect.midX-size.width*scale/2,y:rect.midY-size.height*scale/2)
        context.scaleBy(x:scale,y:scale)
        context.concatenate(reference.getDrawingTransform(.mediaBox,rect:CGRect(origin:.zero,size:size),rotate:0,preserveAspectRatio:true))
        context.drawPDFPage(reference)
        context.restoreGState()
    }

    static func render(_ page:PDFPage,size:CGSize,palette:ScorePalette) -> CGImage? {
        let factor=min(1,sqrt(12_000_000/max(1,size.width*size.height)))
        let width=max(1,Int(size.width*factor)),height=max(1,Int(size.height*factor))
        guard let bitmap=CGContext(data:nil,width:width,height:height,bitsPerComponent:8,bytesPerRow:0,
                                   space:colorSpace,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {return nil}
        bitmap.setFillColor(NSColor.white.cgColor);bitmap.fill(CGRect(x:0,y:0,width:width,height:height))
        draw(page,in:CGRect(x:0,y:0,width:width,height:height),context:bitmap)
        guard let image=bitmap.makeImage() else {return nil}
        let filtered=recolor(CIImage(cgImage:image),palette:palette)
        return context.createCGImage(filtered,from:filtered.extent)
    }
}

private final class ScorePageView:NSView {
    var page:PDFPage? {didSet {needsDisplay=true}}
    var palette:ScorePalette? {didSet {if palette != oldValue {needsDisplay=true}}}
    override func draw(_ dirtyRect:NSRect) {
        guard let context=NSGraphicsContext.current?.cgContext,let page else {return}
        context.setFillColor((palette?.paper.nsColor ?? .white).cgColor);context.fill(bounds)
        if let palette {
            let scale=window?.backingScaleFactor ?? 2
            if let image=ScoreImage.render(page,size:CGSize(width:bounds.width*scale,height:bounds.height*scale),palette:palette) {
                context.draw(image,in:bounds)
            }
        } else {ScoreImage.draw(page,in:bounds,context:context)}
    }
}
private struct ScorePDFPage:NSViewRepresentable {
    let page:PDFPage
    let palette:ScorePalette?
    func makeNSView(context:Context) -> ScorePageView {let view=ScorePageView();view.page=page;view.palette=palette;return view}
    func updateNSView(_ view:ScorePageView,context:Context) {
        if view.page !== page {view.page=page};view.palette=palette
    }
}
struct ScorePDFView:View {
    let url:URL
    var zoom:Double
    var fit:ScoreFit = .page
    var palette:ScorePalette? = nil
    @State private var document:PDFDocument?
    @State private var pageIndex=0
    var body:some View {
        VStack(spacing:0) {
            GeometryReader {geometry in
                if let page = document?.page(at:pageIndex) {
                    let size=ScoreLayout.size(page:page.bounds(for:.mediaBox).size,viewport:geometry.size,fit:fit,zoom:zoom)
                    ScrollView([.vertical,.horizontal]) {
                        ScorePDFPage(page:page,palette:palette).frame(width:size.width,height:size.height)
                            .padding(ScoreLayout.inset)
                            .frame(minWidth:geometry.size.width,minHeight:geometry.size.height)
                    }
                } else {ProgressView("正在读取歌谱…").frame(maxWidth:.infinity,maxHeight:.infinity)}
            }
            if let document, document.pageCount > 1 {
                HStack(spacing:18) {
                    Button {pageIndex -= 1} label: {Image(systemName:"chevron.left")}.disabled(pageIndex == 0).accessibilityLabel("上一页歌谱")
                    Text("第 \(pageIndex+1) / \(document.pageCount) 页").monospacedDigit()
                    Button {pageIndex += 1} label: {Image(systemName:"chevron.right")}.disabled(pageIndex == document.pageCount-1).accessibilityLabel("下一页歌谱")
                }.font(.system(size:12)).controlSize(.small).padding(8)
                    .foregroundStyle(palette?.ink.color ?? .primary)
            }
        }.task(id:url) {
            guard let document=PDFDocument(url:url) else {return}
            self.document=document
            pageIndex=0
        }
    }
}

struct ScoreCanvas:View {
    let url:URL
    let zoom:Double
    let enhanced:Bool
    var fit:ScoreFit = .page
    var palette:ScorePalette? = nil
    @State private var image:NSImage?
    private var maxEdge: Int { zoom > 1 || fit != .page ? 6144 : 2560 }
    var body:some View {
        Group {
            if url.pathExtension.lowercased() == "pdf" {ScorePDFView(url:url,zoom:zoom,fit:fit,palette:palette)}
            else if let image {
                GeometryReader {geometry in
                    let size=ScoreLayout.size(page:image.size,viewport:geometry.size,fit:fit,zoom:zoom)
                    ScrollView([.vertical,.horizontal]) {
                        Image(nsImage:image).resizable().interpolation(.high).aspectRatio(contentMode:.fit)
                            .frame(width:size.width,height:size.height)
                            .background(palette?.paper.color ?? .white).padding(ScoreLayout.inset)
                            .frame(minWidth:geometry.size.width,minHeight:geometry.size.height)
                    }
                }
            } else {ProgressView("正在读取歌谱…").frame(maxWidth:.infinity,maxHeight:.infinity)}
        }.background(palette?.paper.color ?? Color.primary.opacity(0.035))
        .task(id:RenderKey(url:url,enhanced:enhanced,palette:palette,maxEdge:maxEdge)) {
            guard url.pathExtension.lowercased() != "pdf" else {return}
            let rendered=await Task.detached(priority:.userInitiated) { [maxEdge] in
                ScoreImage.render(url,enhanced:enhanced,palette:palette,maxEdge:maxEdge)
            }.value
            guard !Task.isCancelled else {return}; image=rendered
        }
    }
    private struct RenderKey:Hashable {let url:URL;let enhanced:Bool;let palette:ScorePalette?;let maxEdge:Int}
}
