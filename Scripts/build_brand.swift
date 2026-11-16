import AppKit
import Foundation
import ImageIO
import CryptoKit

// The editable SVG is the only drawing source. All bitmap and Dock sizes derive from it.
let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
let assets=root.appendingPathComponent("Assets/Brand",isDirectory:true)
let source=try String(contentsOf:assets.appendingPathComponent("Logo.svg"),encoding:.utf8)
let svgStart=source.range(of:">")!.upperBound
let svgEnd=source.range(of:"</svg>")!.lowerBound
let artwork=String(source[svgStart..<svgEnd])
let cream=artwork.replacingOccurrences(of:"#EC304D",with:"#FFF9F0")
let appSVG="""
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="tile" x1="0" y1="0" x2="0.25" y2="1">
      <stop offset="0" stop-color="#F55A6C"/><stop offset="1" stop-color="#E72848"/>
    </linearGradient>
    <linearGradient id="rim" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0" stop-color="white" stop-opacity="0.30"/><stop offset="1" stop-color="white" stop-opacity="0.02"/>
    </linearGradient>
  </defs>
  <rect x="96" y="103" width="832" height="832" rx="186" fill="#8A192E" opacity="0.09"/>
  <rect x="96" y="99" width="832" height="832" rx="186" fill="#A62037" opacity="0.07"/>
  <rect x="96" y="96" width="832" height="832" rx="186" fill="url(#tile)"/>
  <rect x="97" y="97" width="830" height="830" rx="185" fill="none" stroke="url(#rim)" stroke-width="2"/>
  \(cream)
</svg>
"""
try appSVG.write(to:assets.appendingPathComponent("AppIcon.svg"),atomically:true,encoding:.utf8)

func raster(_ svg:String,size:Int) -> CGImage {
    guard let image=NSImage(data:Data(svg.utf8)) else {fatalError("SVG could not be read")}
    guard let bitmap=CGContext(data:nil,width:size,height:size,bitsPerComponent:8,bytesPerRow:0,
                               space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {fatalError("No bitmap context")}
    let graphics=NSGraphicsContext(cgContext:bitmap,flipped:false)
    NSGraphicsContext.saveGraphicsState();NSGraphicsContext.current=graphics
    image.draw(in:NSRect(x:0,y:0,width:size,height:size),from:.zero,operation:.sourceOver,fraction:1)
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.makeImage()!
}
func save(_ image:CGImage,_ target:URL) throws {
    guard let output=CGImageDestinationCreateWithURL(target as CFURL,"public.png" as CFString,1,nil) else {fatalError("No PNG destination")}
    CGImageDestinationAddImage(output,image,nil)
    guard CGImageDestinationFinalize(output) else {fatalError("Could not save PNG")}
}
let iconset=assets.appendingPathComponent("AppIcon.iconset",isDirectory:true)
try FileManager.default.createDirectory(at:iconset,withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    try save(raster(appSVG,size:size),iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try save(raster(appSVG,size:size*2),iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
try save(raster(appSVG,size:1024),assets.appendingPathComponent("AppIcon.png"))
try save(raster(source,size:1024),assets.appendingPathComponent("Logo.png"))
let mark=raster(source,size:1024).cropping(to:CGRect(x:212,y:308,width:600,height:420))!
try save(mark,assets.appendingPathComponent("BrandMark.png"))
let white=source.replacingOccurrences(of:"#EC304D",with:"#FFF9F0")
try white.write(to:assets.appendingPathComponent("Logo-white.svg"),atomically:true,encoding:.utf8)
try save(raster(white,size:1024),assets.appendingPathComponent("Logo-white.png"))

let convert=Process();convert.executableURL=URL(fileURLWithPath:"/usr/bin/iconutil")
convert.arguments=["-c","icns",iconset.path,"-o",assets.appendingPathComponent("AppIcon.icns").path]
try convert.run();convert.waitUntilExit();precondition(convert.terminationStatus == 0)

// In-memory presentation sheet; never opens a window or changes application focus.
let preview=NSImage(size:NSSize(width:1440,height:900))
preview.lockFocus()
NSColor(srgbRed:0.975,green:0.966,blue:0.946,alpha:1).setFill();NSRect(x:0,y:0,width:1440,height:900).fill()
func text(_ value:String,x:CGFloat,y:CGFloat,size:CGFloat,color:NSColor,weight:NSFont.Weight = .regular) {
    (value as NSString).draw(at:NSPoint(x:x,y:y),withAttributes:[.font:NSFont.systemFont(ofSize:size,weight:weight),.foregroundColor:color])
}
let ink=NSColor(srgbRed:0.18,green:0.16,blue:0.15,alpha:1)
let muted=NSColor(srgbRed:0.48,green:0.44,blue:0.42,alpha:1)
text("诗歌本",x:90,y:758,size:34,color:ink,weight:.semibold)
text("展卷成歌",x:92,y:714,size:17,color:muted)
let large=NSImage(cgImage:raster(appSVG,size:1024),size:NSSize(width:560,height:560))
large.draw(in:NSRect(x:70,y:130,width:560,height:560))
text("歌谱 × 旋律",x:730,y:670,size:23,color:ink,weight:.medium)
text("展开的书页，留白里的音符。",x:730,y:627,size:18,color:muted)
let standalone=NSImage(cgImage:raster(source,size:512),size:NSSize(width:250,height:250))
standalone.draw(in:NSRect(x:710,y:350,width:250,height:250))
NSColor(srgbRed:0.12,green:0.13,blue:0.15,alpha:1).setFill()
NSBezierPath(roundedRect:NSRect(x:1032,y:350,width:250,height:250),xRadius:28,yRadius:28).fill()
NSImage(cgImage:raster(white,size:512),size:NSSize(width:250,height:250)).draw(in:NSRect(x:1032,y:350,width:250,height:250))
text("macOS · 实际尺寸",x:730,y:296,size:14,color:muted)
for (x,size) in [(740,16),(810,32),(900,64),(1030,128)] {
    NSImage(cgImage:raster(appSVG,size:size*2),size:NSSize(width:size,height:size)).draw(in:NSRect(x:x,y:140,width:size,height:size))
    text("\(size)",x:CGFloat(x),y:110,size:12,color:muted)
}
preview.unlockFocus()
var bounds=NSRect(x:0,y:0,width:1440,height:900)
try save(preview.cgImage(forProposedRect:&bounds,context:nil,hints:nil)!,assets.appendingPathComponent("Preview.png"))

var hashes:[String:String]=[:]
for name in ["Logo.svg","Logo.png","Logo-white.svg","Logo-white.png","BrandMark.png","AppIcon.svg","AppIcon.png","AppIcon.icns","Preview.png"] {
    hashes[name]=SHA256.hash(data:try Data(contentsOf:assets.appendingPathComponent(name))).map {String(format:"%02x",$0)}.joined()
}
let manifest:[String:Any]=["name":"展卷成歌","method":"editable vector artwork; AppKit SVG rasterization", "master":"Logo.svg",
                           "palette":["accent":"#EC304D","paper":"#FFF9F0"],"icon_sizes":[16,32,64,128,256,512,1024],"sha256":hashes]
try JSONSerialization.data(withJSONObject:manifest,options:[.prettyPrinted,.sortedKeys]).write(to:assets.appendingPathComponent("manifest.json"),options:.atomic)
print("Generated vector logo, 10 iconset images, ICNS, transparent marks and preview:",assets.path)
