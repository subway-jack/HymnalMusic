import Foundation

@main
enum StateSmoke {
    @MainActor
    static func main() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("HymnalMusic-state-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at:temporary) }
        let library = temporary.appendingPathComponent("LibraryData")
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        for name in ["db", "诗歌本", "Metadata"] {
            let source = HymnDatabase.defaultRoot.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.createSymbolicLink(at: library.appendingPathComponent(name), withDestinationURL: source)
            }
        }
        let store = LibraryStore(stateDirectory: temporary, libraryRoot: library)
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
        store.player.volume = 0
        store.player.select(store.database!.songs(ids: [37772]).first!)
        store.chooseScore(other)
        store.playVersion(song, backing: false, among: [other, song])
        try await waitFor { store.player.elapsed > 0.2 }
        precondition(store.selected?.id == other.id && store.player.song?.id == song.id)
        precondition(store.player.queue == [song] && store.player.isPlaying)
        precondition(!store.automaticLyrics && !store.alignment.working)
        store.player.stop()
        print("PASS: score and recording selections are independent; browsing never launches recognition")
        precondition(store.history.isEmpty)
        checkListeningProgress()
        try await checkRecommendations(store, stateDirectory: temporary, library: library, localSong: song)
        try await checkRadio(store, directory: temporary, library: library, recording: song, score: other)
        store.alignment.cancel()
    }

    @MainActor
    static func checkRadio(_ store: LibraryStore, directory: URL, library: URL, recording: Hymn, score: Hymn) async throws {
        let db = store.database!
        let fixture = HymnDatabase.defaultRoot.appendingPathComponent("诗歌本/赞美之泉/歌谱/101 全然向你.jpg")
        try db.assets.importScore(fixture, song: score)
        store.select(recording, queue: [recording], localOnly: true)
        store.chooseScore(score)
        try await waitFor { store.currentPair != nil }
        let saved = store.currentPair!
        store.togglePair(saved)
        let restored = LibraryStore(stateDirectory: directory, libraryRoot: library)
        try await waitFor { restored.database != nil && !restored.preparingMix }
        restored.player.volume = 0
        restored.select(score, queue: [score], localOnly: true)
        precondition(restored.selected == score && restored.player.song == recording && restored.pairs == [saved])
        restored.togglePair(saved)
        precondition(restored.pairs.isEmpty && restored.player.preferredPairs.isEmpty)
        restored.player.stop()
        print("PASS: explicitly saved score and recording IDs survive relaunch and can be removed")

        store.togglePair(saved)
        store.localMixOnly = true
        store.playRadio()
        try await waitFor { store.player.radioTitle != nil && store.player.elapsed > 0 }
        let player = store.player
        let first = player.song!
        let initial = Set(player.queue.map(\.id))
        precondition(player.localQueue && initial.count == 12)
        for _ in 0..<8 { player.skip(1) }
        try await waitFor { player.queue.count > 4 }
        precondition(!player.queue.contains(first) && player.queue.allSatisfy { db.audioURL($0) != nil })
        precondition(!Set(player.queue.map(\.id)).subtracting(initial).isEmpty)
        player.skip(-1)
        precondition(player.radioTitle != nil && player.song == player.queue.first)
        store.endRadio()
        precondition(player.radioTitle == nil)
        player.stop()
        let engine = SongRecommender(database: db, books: store.featuredBooks)
        let praise = ListeningScene(id: "praise", name: "感恩赞美", symbol: "sun.max", terms: ["赞美", "讚美", "感恩"])
        let results = await engine.mix(preferences: ListeningPreferences(), downloads: store.downloads, scene: praise)
        precondition(results.count == 12)
        for row in results {
            let search = ([row.song.name] + (db.metadata(row.song)?.tags ?? [])).joined(separator: " ")
            precondition(praise.terms.contains(where: search.contains))
        }
        precondition(results.filter { !store.featuredBooks.map(\.id).contains($0.song.bookID) }.count >= 2)
        print("PASS: radio replenishes after skips, stays local, supports previous, and scene discovery matches explicit terms")
    }

    static func checkListeningProgress() {
        var progress = ListeningProgress()
        for tick in 1...10 {
            precondition(!progress.advance(to: Double(tick) / 2, duration: 180, playing: true))
        }
        progress.seek(to: 100)
        precondition(!progress.advance(to: 100, duration: 180, playing: false))
        precondition(!progress.advance(to: 100, duration: 180, playing: true))
        for tick in 1...11 {
            let recorded = progress.advance(to: 100 + Double(tick) / 2, duration: 180, playing: true)
            precondition(recorded == (tick == 10))
        }
        var short = ListeningProgress()
        for tick in 1...8 {
            let recorded = short.advance(to: Double(tick) / 2, duration: 4, playing: true)
            precondition(recorded == (tick == 6))
        }
        print("PASS: listen thresholds ignore browsing, seeking and stalls, and count a play only once")
    }

    @MainActor
    static func checkRecommendations(_ store: LibraryStore, stateDirectory: URL, library: URL, localSong: Hymn) async throws {
        let database = store.database!
        let player = store.player
        player.volume = 0
        store.automaticDownloads = true
        try await waitFor { !store.preparingMix }
        let titles = Set(store.recommendations.map { AudioDownloads.normalized($0.song.name) })
        precondition(titles.count == 12)
        store.refreshRecommendations(replace: true)
        try await waitFor { !store.preparingMix }
        precondition(store.recommendations.count == 12)
        precondition(titles.isDisjoint(with: store.recommendations.map { AudioDownloads.normalized($0.song.name) }))
        store.toggleFavorite(localSong)
        try await waitFor { !store.preparingMix }
        precondition(store.recommendations.first?.id == localSong.id)
        let hidden = store.recommendations[1].song
        store.toggleRecommendation(hidden)
        try await waitFor { !store.preparingMix }
        precondition(!store.recommendations.contains { $0.id == hidden.id })
        precondition(!player.downloading && store.history.isEmpty)
        print("PASS: refreshing finds new titles, favorites influence ranking and hidden tracks stay out")

        let recommended = store.recommendations.map(\.song)
        precondition(store.canQuickPlay && recommended.contains { database.audioURL($0) != nil })
        store.playQuickMix()
        try await waitFor { player.elapsed > 0.2 }
        let opener = player.song!
        precondition(database.audioURL(opener) != nil && !player.downloading)
        precondition(player.queue == [opener] + recommended.filter { $0.id != opener.id })
        player.stop()

        store.automaticDownloads = false
        try await waitFor { store.canQuickPlay }
        store.playQuickMix()
        try await waitFor { player.elapsed > 0.2 }
        let previous = player.song!
        store.playQuickMix()
        try await waitFor { player.elapsed > 0.2 }
        precondition(player.song?.id != previous.id && player.localQueue && !player.downloading)
        precondition(player.queue.allSatisfy { database.audioURL($0) != nil && $0.id != hidden.id })
        let next = player.queue[1]
        player.skip(1)
        try await waitFor { player.elapsed > 0.2 }
        precondition(player.song == next && store.history.isEmpty)
        player.stop()
        store.automaticDownloads = true
        print("PASS: quick play starts with local audio, picks a different opener and continues through an offline queue")

        let first = database.songs(ids: [37772]).first!
        let second = database.songs(ids: [29378]).first!
        player.select(localSong, queue: [localSong, first, second])
        store.enqueue(second, next: true)
        precondition(player.queue.map(\.id) == [localSong.id, second.id, first.id])
        player.skip(1)
        precondition(player.song?.id == second.id && !player.downloading)
        player.skip(-1)
        player.shuffled = true
        store.enqueue(second, next: false)
        precondition(player.queue.map(\.id) == [localSong.id, first.id, second.id])
        player.shuffled = false
        player.removeFromQueue(first)
        precondition(player.queue.map(\.id) == [localSong.id, second.id])
        print("PASS: play-next, append, shuffle, previous and removal respect the displayed queue")

        store.localMixOnly = true
        try await waitFor { !store.preparingMix }
        let local = store.recommendations.map(\.song)
        precondition(local.first?.id == localSong.id && local.allSatisfy { database.audioURL($0) != nil })
        store.playSongs(local, localOnly: store.mixIsLocal)
        try await waitFor { player.elapsed > 0.5 }
        let before = player.elapsed
        store.showQueue = false
        store.playSimilar(to: localSong)
        try await waitFor { store.showQueue }
        precondition(player.song?.id == localSong.id && player.elapsed >= before && player.localQueue)
        precondition(player.queue.count > 1 && player.queue.allSatisfy { database.audioURL($0) != nil })
        precondition(!player.queue.dropFirst().contains { $0.id == localSong.id || $0.id == hidden.id })
        let queue = player.queue
        store.navigate(.history)
        try await waitFor { store.history.first?.id == localSong.id && !store.preparingMix }
        try await waitFor { store.songs == store.history }
        precondition(player.elapsed >= 10 && !player.downloading && player.queue == queue)
        precondition(!store.recommendations.contains { $0.id == localSong.id })
        player.stop()
        print("PASS: muted offline station keeps playing from current position, records real listens and preserves the queue")

        let restored = LibraryStore(stateDirectory: stateDirectory, libraryRoot: library)
        try await waitFor { restored.database != nil && !restored.loading && !restored.preparingMix }
        precondition(restored.history.map(\.id) == [localSong.id] && restored.localMixOnly)
        precondition(restored.hiddenIDs == [hidden.id] && restored.favorites == [localSong.id])
        let alternate = stateDirectory.appendingPathComponent("Alternate")
        try FileManager.default.createDirectory(at: alternate, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: alternate.appendingPathComponent("db"),
                                                   withDestinationURL: library.appendingPathComponent("db"))
        restored.connect(root: alternate)
        try await waitFor { restored.database?.root == alternate && !restored.preparingMix }
        precondition(restored.history.isEmpty && restored.hiddenIDs.isEmpty && !restored.canQuickPlay)
        restored.playQuickMix()
        precondition(!restored.player.isPlaying && !restored.player.downloading)
        restored.connect(root: library)
        try await waitFor { restored.database?.root == library }
        precondition(restored.history.map(\.id) == [localSong.id] && restored.hiddenIDs == [hidden.id])
        restored.restoreRecommendations()
        try await waitFor { !restored.preparingMix }
        precondition(restored.hiddenIDs.isEmpty)
        restored.player.stop()
        print("PASS: listening history and feedback survive relaunch, library switching and restoring hidden songs")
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
