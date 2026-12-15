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
            let document: [String: Any] = ["schema_version": schema, "entities": [
                "song:29800": [
                    "fields": ["tags": ["敬拜"], "artists": ["Original Artist"], "custom.meter": "4/4",
                               "album_id": "album:test:a", "album": "測試專輯永遠"],
                    "provenance": ["tags": ["provider": "manual"]], "conflicts": [:],
                    "cover": ["filename": filename, "sha256": checksum]
                ],
                "song:4538": ["fields": ["album_id": "album:test:b", "album": "測試專輯永遠"]],
                "song:29731": ["fields": ["album": "測試專輯永遠"]],
                "song:86519": ["fields": ["catalog_book": "其他歌本", "tags": ["敬拜"]]]
            ]]
            try JSONSerialization.data(withJSONObject:document).write(to:root.appendingPathComponent("Metadata/manifest.json"))
        }
        try save()
        let database = try HymnDatabase(root:root)
        let song = database.songs(ids:[29800]).first!
        precondition(database.metadata(song)?.tags == ["敬拜"])
        precondition(database.metadata(song)?.value("custom.meter") as? String == "4/4")
        precondition(database.coverURL(song) == path)
        let other = database.songs(ids: [4538]).first!
        precondition(other.name == song.name && database.coverURL(other) == nil)
        precondition(database.albums.map { $0.songs.map(\.id) } == [[29800], [4538]])
        precondition(database.topics.map(\.songs) == [[song]])
        precondition(database.searchSongs("测试专辑").map(\.id) == [4538, 29731, 29800])
        precondition(database.searchSongs("original artist") == [song])
        precondition(database.searchSongs("敬拜", limit: 1) == [song])
        precondition(database.searchSongs(song.name).filter { $0.id == song.id }.count == 1)
        let initials = database.searchSongs("ylmz")
        precondition(initials.contains { $0.id == 37772 && $0.name == "一粒麦子" })
        precondition(database.searchSongs("YLMZ") == initials)
        let wheat = initials.first { $0.id == 37772 }!
        let versions = database.sameTitle(wheat, includeKeyVariants: true)
        let dMajor = versions.first { $0.id == 133286 }!
        precondition(dMajor.versionTitle.key == "D调")
        precondition(!database.sameTitle(wheat).contains(dMajor))
        precondition(database.sameTitle(dMajor, includeKeyVariants: true) == versions)
        precondition(!versions.contains { $0.name == "一粒麦子的呼召" })
        print("PASS: distinct album IDs and song versions, explicit tags, metadata search and limiting")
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
        precondition(missingMetadata.albums.isEmpty && missingMetadata.topics.isEmpty)
        precondition(missingMetadata.searchSongs("親愛的") == missingMetadata.songs(search: "親愛的", limit: 250))
        print("PASS: native metadata reader preserves extension fields; rejects corrupt/traversal covers and unsupported schema without breaking library access")
    }
}
