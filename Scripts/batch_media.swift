import Foundation
import ImageIO
import CoreImage
import PDFKit

// A headless helper: no NSApplication, windows, or model downloads.
let operation = CommandLine.arguments.dropFirst().first ?? "inspect"
let input = FileHandle.standardInput.readDataToEndOfFile()
let paths = try JSONDecoder().decode([String].self, from: input)
if operation == "normalize" {
    let result = paths.map { text in
        let simplified = text.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) ?? text
        return simplified.precomposedStringWithCompatibilityMapping.lowercased()
            .replacingOccurrences(of: "祢", with: "你").filter { $0.isLetter || $0.isNumber }
    }
    FileHandle.standardOutput.write(try JSONEncoder().encode(result))
} else {
    var result: [[String: Any]] = []
    let context = CIContext()
    for path in paths {
        var row: [String: Any] = ["path": path, "valid": false]
        let url = URL(fileURLWithPath: path)
        if url.pathExtension.lowercased() == "pdf" {
            if let pdf = PDFDocument(url: url), pdf.pageCount > 0, !pdf.isLocked {
                row["valid"] = true; row["format"] = "pdf"; row["pages"] = pdf.pageCount
                // A PDF container does not establish the resolution of its contents.
                row["quality"] = "pdf_contents_not_certified"
            }
        } else if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = info[kCGImagePropertyPixelWidth] as? Int,
                  let height = info[kCGImagePropertyPixelHeight] as? Int,
                  width > 0, height > 0, Int64(width) * Int64(height) <= 40_000_000,
                  CGImageSourceCreateImageAtIndex(source, 0, nil) != nil {
            row["valid"] = true; row["format"] = "image"
            row["image_type"] = CGImageSourceGetType(source) as String?
            row["width"] = width; row["height"] = height
            row["quality"] = width < 1600 ? "needs_better_source" : "resolution_only_not_note_accuracy"
            if operation == "thumbnail", let directory = CommandLine.arguments.dropFirst(2).first,
               let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 512,
                kCGImageSourceCreateThumbnailWithTransform: true
               ] as CFDictionary) {
                let target = URL(fileURLWithPath: directory).appendingPathComponent(url.lastPathComponent + ".preview.png")
                if let writer = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) {
                    CGImageDestinationAddImage(writer, image, nil)
                    if CGImageDestinationFinalize(writer) { row["thumbnail"] = target.path }
                }
            }
            if operation == "enhance", let directory = CommandLine.arguments.dropFirst(2).first,
               let image = CIImage(contentsOf: url) {
                let scale = min(2, max(1, 2200 / image.extent.width))
                let enlarged = image.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale, kCIInputAspectRatioKey: 1])
                let enhanced = enlarged.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: 0.7, kCIInputIntensityKey: 0.35])
                if let cg = context.createCGImage(enhanced, from: enhanced.extent) {
                    let target = URL(fileURLWithPath: directory).appendingPathComponent(url.lastPathComponent + ".png")
                    if let writer = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) {
                        CGImageDestinationAddImage(writer, cg, nil)
                        if CGImageDestinationFinalize(writer) { row["enhanced"] = target.path }
                    }
                }
            }
        }
        result.append(row)
    }
    FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]))
}
