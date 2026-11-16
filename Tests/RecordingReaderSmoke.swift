import Foundation

@main
enum RecordingReaderSmoke {
    static func main() throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-recordings-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:root.appendingPathComponent("Metadata"),withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:root)}
        try FileManager.default.createSymbolicLink(at:root.appendingPathComponent("db"),withDestinationURL:HymnDatabase.defaultRoot.appendingPathComponent("db"))
        let raw=try HymnDatabase(root:root)
        let missing=raw.songs(ids:[87012]).first!
        let existing=raw.songs(ids:[29378]).first!
        precondition(missing.vocalID == 0 && existing.vocalID == 12696)
        func mapping(_ song:Hymn,id:Int) -> [String:Any] {
            ["schema_version":1,"identity":["id":song.id,"book_id":song.bookID,"book":song.book,"title":song.name,"number":song.number,"variant":song.variant],
             "vocal_id":id,"backing_id":0,"options":[["recording_id":id,"image_id":song.id,"book_id":song.bookID,"kind":"vocal","probe":["passed":true,"verified_tls":true]]]]
        }
        func read(_ value:[String:Any],song:Hymn?=nil,provider:String="hymn_service") throws -> Hymn {
            let song=song ?? missing
            let document:[String:Any]=["schema_version":1,"entities":["song:\(song.id)":["fields":["custom.hymn_audio":value],"provenance":["custom.hymn_audio":["provider":provider]]]]]
            try JSONSerialization.data(withJSONObject:document).write(to:root.appendingPathComponent("Metadata/manifest.json"))
            return try HymnDatabase(root:root).songs(ids:[song.id]).first!
        }
        func expect(_ value:[String:Any],song:Hymn?=nil,provider:String="hymn_service",id:Int) throws {
            let found=try read(value,song:song,provider:provider)
            precondition(found.vocalID == id)
        }
        let good=mapping(missing,id:52280)
        try expect(good,id:52280)
        try expect(good,provider:"catalog",id:0)
        var changed=good
        var identity=changed["identity"] as! [String:Any]
        identity["title"]="另一首歌"; changed["identity"]=identity
        try expect(changed,id:0)
        identity["title"]=missing.name;identity["variant"]="b";changed["identity"]=identity
        try expect(changed,id:0)
        changed=good
        changed["options"]=[["recording_id":52280,"image_id":missing.id,"book_id":47,"kind":"vocal","probe":["passed":true,"verified_tls":true]]]
        try expect(changed,id:0)
        changed["options"]=[["recording_id":52280,"image_id":missing.id,"book_id":missing.bookID,"kind":"vocal","probe":["passed":true,"verified_tls":false]]]
        try expect(changed,id:0)
        changed=good;changed["vocal_id"]=true
        try expect(changed,id:0)
        try expect(mapping(existing,id:52280),song:existing,id:12696)
        print("PASS: native recording metadata fills exact missing IDs; rejects upstream ID reuse, wrong variant/book, unverified TLS and boolean IDs; preserves original recording selections")
    }
}
