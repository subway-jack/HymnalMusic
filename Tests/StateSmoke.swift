import Foundation

@main
enum StateSmoke {
    @MainActor
    static func main() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at:temporary) }
        let store = LibraryStore(stateDirectory:temporary)
        store.automaticLyrics = false
        try await waitFor { store.database != nil && !store.loading }
        guard let sheep = store.books.first(where:{$0.name == "小羊诗歌"}), let mud = store.books.first(where:{$0.name == "泥土音乐"}) else { fatalError("Required installed-library fixtures missing") }
        store.navigate(.book(sheep.id))
        try await waitFor { !store.songs.isEmpty && store.songs.allSatisfy { $0.bookID == sheep.id } }
        store.navigate(.book(mud.id))
        try await waitFor { !store.songs.isEmpty && store.songs.allSatisfy { $0.bookID == mud.id } }
        print("PASS: changing books loads the selected book, without falling one selection behind")

        store.search = "親愛的"
        try await waitFor { store.songs.contains { $0.id == 86519 } }
        store.search = "a%' OR 1=1 --"
        try await waitFor { !store.loading && store.songs.isEmpty }
        print("PASS: search reads the latest value, debounces and handles no results")

        let song = store.database!.songs(ids:[86519]).first!
        store.toggleFavorite(song)
        store.navigate(.favorites)
        try await waitFor { store.songs.count == 1 && store.songs.first?.id == song.id }
        let data = try Data(contentsOf:temporary.appendingPathComponent("library.json"))
        let state = try JSONSerialization.jsonObject(with:data) as! [String:Any]
        precondition((state["favorites"] as? [Int])?.contains(song.id) == true)
        store.toggleFavorite(song)
        try await waitFor { !store.loading && store.songs.isEmpty }
        print("PASS: favorite changes persist to the independent library and refresh the list")
        precondition(store.featuredBooks.map(\.name) == ["赞美之泉","灵栖清泉","小羊诗歌"])
        print("PASS: personal library defaults to the three requested books")
        let other=store.database!.sameTitle(song).first {$0.id != song.id}!
        store.read(song)
        store.chooseScore(other)
        precondition(store.selected?.id == other.id && store.player.song?.id == song.id)
        store.player.chooseRecording(other)
        precondition(store.selected?.id == other.id && store.player.song?.id == other.id)
        precondition(!store.automaticLyrics && !store.alignment.working)
        store.player.stop()
        print("PASS: score and recording selections are independent; browsing never launches recognition")
        store.alignment.cancel()
    }

    @MainActor
    static func waitFor(_ predicate:() -> Bool) async throws {
        for _ in 0..<150 {
            if predicate() { return }
            try await Task.sleep(nanoseconds:100_000_000)
        }
        fatalError("Timed out waiting for library state")
    }
}
