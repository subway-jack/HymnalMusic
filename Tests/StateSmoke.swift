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
        await checkDiscoveryRotation(store.database!)
        try await checkRecommendations(store, stateDirectory: temporary, library: library, localSong: song)
        try await checkRadio(store, directory: temporary, library: library, recording: song, score: other)
        store.alignment.cancel()
    }

    static func checkDiscoveryRotation(_ database: HymnDatabase) async {
        let scene = ListeningScene(id: "psalms", name: "诗篇", symbol: "book", terms: ["诗篇第"])
        let matches = database.discoveryIDs(terms: scene.terms)
        let book = matches.max { $0.value.count < $1.value.count }!
        let hidden = Set(matches.filter { $0.key != book.key }.values.flatMap { $0 })
        let engine = SongRecommender(database: database, books: [])
        var preferences = ListeningPreferences(hidden: hidden)
        let first = await engine.page(preferences: preferences, downloads: [], scene: scene)
        preferences.recommended = first.map(\.id)
        let second = await engine.page(preferences: preferences, downloads: [], scene: scene)
        let songs = (first + second).map(\.song)
        precondition(first.count == 12 && second.count == 12 && songs.allSatisfy { $0.bookID == book.key })
        precondition(Set(songs.map { AudioDownloads.normalized($0.versionTitle.base) }).count == 24)
        precondition(Set(songs.map(\.vocalID)).count == 24)
        preferences.recommended = second.map(\.id) + preferences.recommended
        let third = await engine.page(preferences: preferences, downloads: [], scene: scene)
        precondition(Set((songs + third.map(\.song)).map(\.vocalID)).count == 36)
        preferences.recommended = []
        let excluding = await engine.page(preferences: preferences, downloads: [], scene: scene, avoiding: first.map(\.song))
        precondition(Set(excluding.map(\.id)).isDisjoint(with: first.map(\.id)))
        let reset = await engine.page(preferences: preferences, downloads: [], scene: scene)
        precondition(reset.map(\.id) == first.map(\.id))
        preferences.recommended = book.value
        let rotated = await engine.page(preferences: preferences, downloads: [], scene: scene, avoiding: first.map(\.song))
        let queued = Set(first.map { $0.song.vocalID })
        precondition(rotated.count == 12 && rotated.allSatisfy {
            $0.song.bookID == book.key && !queued.contains($0.song.vocalID)
        })
        print("PASS: one remaining discovery book fills fresh pages and rotates after exhaustion")

        let aliases = ListeningScene(id: "aliases", name: "荣耀", symbol: "book", terms: ["荣耀都归他", "荣耀都归祂"])
        let linked = await engine.page(preferences: ListeningPreferences(), downloads: [], scene: aliases)
        precondition(linked.filter { $0.song.vocalID == 13148 }.count == 1)
        print("PASS: the same catalog recording in two books with different titles occupies one slot")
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
        let titlesBeforeRefresh = Set(store.recommendations.map { AudioDownloads.normalized($0.song.versionTitle.base) })
        precondition(titlesBeforeRefresh.count == 12)
        store.refreshRecommendations(replace: true)
        try await waitFor { !store.preparingMix }
        precondition(store.recommendations.count == 12)
        precondition(titlesBeforeRefresh.isDisjoint(with: store.recommendations.map { AudioDownloads.normalized($0.song.versionTitle.base) }))
        store.toggleFavorite(localSong)
        try await waitFor { !store.preparingMix }
        precondition(store.recommendations.first?.id == localSong.id)
        let recommended = store.recommendations.map(\.song)
        precondition(store.canQuickPlay && recommended.contains { database.audioURL($0) != nil })
        store.playQuickMix()
        try await waitFor { player.elapsed > 0.2 }
        let opener = player.song!
        precondition(database.audioURL(opener) != nil && !player.downloading)
        precondition(player.queue == [opener] + recommended.filter { $0.id != opener.id })
        store.endRadio()
        player.stop()

        let hidden = store.recommendations[1].song
        store.toggleRecommendation(hidden)
        try await waitFor { !store.preparingMix }
        precondition(!store.recommendations.contains { $0.id == hidden.id })
        precondition(!player.downloading && store.history.isEmpty)
        print("PASS: refreshing finds new titles, favorites influence ranking and hidden tracks stay out")

        store.automaticDownloads = false
        try await waitFor { store.canQuickPlay }
        var openers = Set<Int>()
        for _ in 0..<4 {
            store.playQuickMix()
            try await waitFor { player.elapsed > 0.2 }
            precondition(openers.insert(player.song!.id).inserted && player.localQueue && !player.downloading)
        }
        precondition(player.queue.allSatisfy { database.audioURL($0) != nil && $0.id != hidden.id })
        let next = player.queue[1]
        player.skip(1)
        try await waitFor { player.elapsed > 0.2 }
        precondition(player.song == next && store.history.isEmpty)
        let initialBatch = Set(player.radioExclusions.map(\.id))
        for _ in 0..<7 { player.skip(1, manual: false) }
        try await waitFor { player.queue.count > 4 }
        precondition(player.localQueue && player.queue.allSatisfy { database.audioURL($0) != nil })
        precondition(player.queue.dropFirst(4).allSatisfy { !initialBatch.contains($0.id) })
        store.endRadio()
        player.stop()
        // Press next before the single remaining track's refill has run.
        let last = store.recommendations.count - 1
        store.playRecommendations(at: last)
        let selected = store.recommendations[last].song
        precondition(player.song == selected && player.queue.count == 1)
        player.skip(1, manual: false)
        try await waitFor { player.song != selected && player.elapsed > 0.1 }
        precondition(player.radioTitle != nil && player.failure == nil && player.localQueue)
        store.endRadio()
        player.stop()
        store.automaticDownloads = true
        print("PASS: quick play rotates openers and skipping the final row waits for a fresh local queue")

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
        precondition(!local.isEmpty && local.allSatisfy { database.audioURL($0) != nil })
        let small = Array(local.prefix(3))
        let engine = SongRecommender(database: database, books: [])
        let fallback = await engine.mix(preferences: ListeningPreferences(localOnly: true, recommended: small.map(\.id)),
                                        downloads: small)
        precondition(fallback.map(\.id) == small.reversed().map(\.id))
        let exhausted = ListeningPreferences(hidden: [small[0].id], localOnly: true, skipped: small.map(\.id))
        let continued = await engine.page(preferences: exhausted, downloads: small, avoiding: [small[1]], recentQueue: small)
        precondition(continued.map(\.id) == [small[2].id])
        store.playSongs([localSong] + local.filter { $0 != localSong }, localOnly: store.mixIsLocal)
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
        restored.localMixOnly = false
        var titles = Set<String>()
        var recordings = Set<Int>()
        for batch in 0..<12 {
            if batch > 0 { restored.refreshRecommendations(replace: batch % 2 == 1) }
            try await waitFor { !restored.preparingMix }
            precondition(restored.recommendations.count == 12)
            for pick in restored.recommendations {
                let song = pick.song
                precondition(titles.insert(AudioDownloads.normalized(song.versionTitle.base)).inserted)
                if song.vocalID > 0 {
                    precondition(recordings.insert(song.vocalID).inserted)
                }
            }
        }
        var scrolled = restored.recommendations
        for _ in 0..<24 {
            let count = restored.recommendationCount
            restored.extendRecommendations(after: count)
            restored.extendRecommendations(after: count)
            try await waitFor { !restored.extendingMix }
            precondition(restored.recommendationCount == count + 12)
            precondition(restored.recommendations.count <= 240)
            for pick in restored.recommendations.suffix(12) {
                precondition(titles.insert(AudioDownloads.normalized(pick.song.versionTitle.base)).inserted)
                scrolled.append(pick)
            }
        }
        for (position, expected) in scrolled.enumerated().reversed() {
            let actual = restored.recommendation(at: position)
            precondition(actual?.song == expected.song && actual?.reason == expected.reason)
        }
        precondition(restored.recommendation(at: scrolled.count) == nil)
        restored.extendRecommendations(after: restored.recommendations.count)
        precondition(!restored.extendingMix)
        restored.flushPendingSave()
        let file = try Data(contentsOf: stateDirectory.appendingPathComponent("library.json"))
        let saved = try JSONSerialization.jsonObject(with: file) as! [String: Any]
        let listening = saved["listeningByLibrary"] as! [String: [String: Any]]
        let ids = listening[library.standardizedFileURL.path]?["recommendedIDs"] as! [Int]
        precondition(ids.prefix(12).elementsEqual(scrolled.suffix(12).reversed().map(\.id)))
        let reopened = LibraryStore(stateDirectory: stateDirectory, libraryRoot: library)
        try await waitFor { reopened.database != nil && !reopened.preparingMix }
        precondition(reopened.history == [localSong] && reopened.recommendations.count == 12)
        precondition(reopened.recommendations.allSatisfy {
            !titles.contains(AudioDownloads.normalized($0.song.versionTitle.base))
        })
        reopened.player.stop()
        print("PASS: 432 picks across refreshes and scrolling preserve scrollback, avoid repeats and survive relaunch")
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
