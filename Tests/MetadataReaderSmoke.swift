import Foundation
import CryptoKit

@main
enum MetadataReaderSmoke {
    static func main() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("HymnalMusic-metadata-reader-" + UUID().uuidString)
        try manager.createDirectory(at: root.appendingPathComponent("Metadata/Covers"), withIntermediateDirectories: true)
        defer {try? manager.removeItem(at: root)}
        try manager.createSymbolicLink(at: root.appendingPathComponent("db"), withDestinationURL: HymnDatabase.defaultRoot.appendingPathComponent("db"))
        let image = Data("isolated-cover-content".utf8)
        let checksum = SHA256.hash(data:image).map {String(format:"%02x",$0)}.joined()
        let path = root.appendingPathComponent("Metadata/Covers/cover.jpg")
        try image.write(to:path)
        func save(schema:Int = 1, filename:String = "cover.jpg") throws {
            let document:[String:Any] = ["schema_version":schema,"entities":["song:29800":[
                "fields":["tags":["敬拜"],"artists":["Original artist"],"custom.meter":"4/4"],
                "provenance":["tags":["provider":"manual"]],"conflicts":[:],
                "cover":["filename":filename,"sha256":checksum]
            ]]]
            try JSONSerialization.data(withJSONObject:document).write(to:root.appendingPathComponent("Metadata/manifest.json"))
        }
        try save()
        let database = try HymnDatabase(root:root)
        let song = database.songs(ids:[29800]).first!
        precondition(database.metadata(song)?.tags == ["敬拜"])
        precondition(database.metadata(song)?.value("custom.meter") as? String == "4/4")
        precondition(database.coverURL(song) == path)
        try Data("corrupt".utf8).write(to:path)
        precondition(database.coverURL(song) == nil)
        try image.write(to:path)
        try save(filename:"../cover.jpg")
        let invalidCover = try HymnDatabase(root:root)
        precondition(invalidCover.coverURL(song) == nil)
        try save(schema:2)
        let unsupported = try HymnDatabase(root:root)
        precondition(unsupported.metadata(song) == nil)
        try Data("broken-json".utf8).write(to:root.appendingPathComponent("Metadata/manifest.json"))
        let missingMetadata = try HymnDatabase(root:root)
        precondition(missingMetadata.metadata(song) == nil && !missingMetadata.books().isEmpty)
        print("PASS: native metadata reader preserves extension fields; rejects corrupt/traversal covers and unsupported schema without breaking library access")
    }
}
