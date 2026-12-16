import Foundation

struct ListeningScene: Decodable, Identifiable {
    let id: String
    let name: String
    let symbol: String
    let terms: [String]

    static let all: [ListeningScene] = {
        guard let url = Bundle.main.url(forResource: "listening-scenes", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([ListeningScene].self, from: data)) ?? []
    }()
}

struct SongRecommendation: Identifiable, Codable {
    let song: Hymn
    let reason: String
    var id: Int { song.id }
}

struct ListeningPreferences {
    var favorites: Set<Int> = []
    var plays: [Int] = []
    var hidden: Set<Int> = []
    var localOnly = false
    var unavailable: Set<String> = []
    var skipped: [Int] = []
    var completed: [Int] = []
    var recommended: [Int] = []
}

/// Keep the content index in memory. Availability is checked again for each mix.
actor SongRecommender {
    private struct SemanticNeighbors: Decodable {
        let schema_version: Int
        let algorithm: String
        let identities: [String: [String]]
        let edges: [String: [Int]]

        func matches(_ song: Hymn) -> Bool {
            identities[String(song.id)] == [String(song.bookID), String(song.number), song.variant, song.name]
        }
    }

    private static let neighbors: SemanticNeighbors? = {
        guard let url = Bundle.main.url(forResource: "neighbors", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let index = try? JSONDecoder().decode(SemanticNeighbors.self, from: data),
              index.schema_version == 1, index.algorithm == "rrf" else { return nil }
        return index
    }()

    private enum Feature: Hashable {
        case topic(String), artist(String), album(String), section(Int, String), phrase(String), lyric(String), book(Int)

        var weight: Double {
            switch self {
            case .topic: return 3
            case .album: return 4
            case .artist, .section: return 2.5
            case .phrase: return 1.5
            case .lyric: return 0.35
            case .book: return 2
            }
        }

        var reason: String {
            switch self {
            case .topic(let tag): return "相同主题 · \(tag)"
            case .artist(let name): return "共同演唱者 · \(name)"
            case .album: return "来自同一张专辑"
            case .section(_, let name): return "同一分类 · \(name)"
            case .phrase(let text): return "歌名都有「\(text)」"
            case .lyric(let text): return "歌词都有「\(text)」"
            case .book: return "来自同一歌本"
            }
        }
    }

    private typealias Term = (feature: Int, weight: Double)

    private struct Identity {
        let recording: Int
        let title: String
    }

    private struct Track {
        let song: Hymn
        let title: String
        var identity: Identity { Identity(recording: song.vocalID, title: title) }
        let sceneText: String
        let hasSourceTitle: Bool
        var vector: [Term]

        static func signals(_ song: Hymn, title: String, metadata: HymnMetadata?, lyrics: String?) -> [Feature: Int] {
            var signals = [Feature.book(song.bookID)]
            if !song.category.isEmpty { signals.append(.section(song.bookID, song.category)) }
            if let id = metadata?.albumID, id.hasPrefix("album:") { signals.append(.album(id)) }
            for tag in metadata?.tags ?? [] where !tag.isEmpty { signals.append(.topic(tag)) }
            for artist in metadata?.artists ?? [] where !artist.isEmpty { signals.append(.artist(artist)) }
            // Titles also cover books with no published album, artist or topic data.
            for (first, second) in zip(title, title.dropFirst()) where !first.isASCII && !second.isASCII {
                signals.append(.phrase(String([first, second])))
            }
            for word in song.name.lowercased().split(whereSeparator: { !$0.isASCII || !$0.isLetter }) where word.count >= 4 {
                signals.append(.phrase(String(word)))
            }
            if let lyrics {
                let simplified = lyrics.applyingTransform(.init("Traditional-Simplified"), reverse: false) ?? lyrics
                for line in simplified.split(whereSeparator: { !$0.isLetter || $0.isASCII }) {
                    for (first, second) in zip(line, line.dropFirst()) {
                        signals.append(.lyric(String([first, second])))
                    }
                }
            }
            return signals.reduce(into: [:]) { counts, signal in counts[signal, default: 0] += 1 }
        }

        mutating func normalize(factors: [Double]) {
            vector.removeAll { factors[$0.feature] == 0 }
            var squaredLength = 0.0
            for i in vector.indices {
                let weight = vector[i].weight * factors[vector[i].feature]
                vector[i].weight = weight
                squaredLength += weight * weight
            }
            let length = sqrt(squaredLength)
            if length > 0 {
                for i in vector.indices { vector[i].weight /= length }
            }
        }
    }

    // Sparse TF-IDF with square-root term frequencies, smoothed IDF and field weights.
    // Intern repeated words once. Only compact (feature ID, weight) pairs survive
    // per track, and the temporary lookup table is released after indexing.
    private func indexSongs(_ songs: [Hymn]) {
        indexedBooks = nil
        discoveryOffsets.removeAll()
        index.removeAll()
        features.removeAll()
        let lyrics = database.indexedLyrics(ids: songs.map(\.id))
        var vocabulary: [Feature: Int] = [:]
        var frequency: [Int] = []
        for song in songs {
            if Task.isCancelled { return }
            let title = AudioDownloads.normalized(song.versionTitle.base)
            let metadata = database.metadata(song)
            let sceneText = ([song.name] + (metadata?.tags ?? [])).joined(separator: "\n")
            let counts = Track.signals(song, title: title, metadata: metadata, lyrics: lyrics[song.id])
            let vector: [Term] = counts.map { signal, occurrences in
                let id = vocabulary[signal] ?? features.count
                if id == features.count {
                    vocabulary[signal] = id
                    features.append(signal)
                    frequency.append(0)
                }
                frequency[id] += 1
                return (id, sqrt(Double(occurrences)))
            }
            index[song.id] = Track(song: song, title: title, sceneText: sceneText,
                                   hasSourceTitle: metadata?.provenance["title"] != nil, vector: vector)
        }
        let count = Double(index.count)
        let factors = features.enumerated().map { id, signal -> Double in
            let documents = Double(frequency[id])
            if case .lyric = signal, documents < 2 { return 0 }
            return signal.weight * (1 + log((count + 1) / (documents + 1)))
        }
        for song in songs { index[song.id]?.normalize(factors: factors) }
    }

    private let database: HymnDatabase
    private let books: [HymnBook]
    private var index: [Int: Track] = [:]
    private var features: [Feature] = []
    private var indexedBooks: Set<Int>?
    private var discovery: [String: [Int: [Int]]] = [:]
    private var discovered: [Int: Identity] = [:]
    private var recentIDs: [Int] = []
    private var recentTitles: [String: Int] = [:]
    private var recentRecordings: [Int: Int] = [:]
    private var recentFiles: [URL: Int] = [:]
    private var indexedFiles: [Int: URL] = [:]
    private var discoveryOffsets: [String: [Int: Int]] = [:]

    init(database: HymnDatabase, books: [HymnBook]) {
        self.database = database
        self.books = books
    }

    private func identity(_ id: Int) -> Identity? {
        index[id]?.identity ?? discovered[id]
    }

    // Share lookups between discovery and history. At the end of a rotation
    // many books contain only other versions of titles already encountered.
    private func loadIdentities(_ ids: [Int]) {
        let missing = ids.filter { index[$0] == nil && discovered[$0] == nil }
        for offset in stride(from: 0, to: missing.count, by: 500) {
            if Task.isCancelled { return }
            let batch = Array(missing[offset...].prefix(500))
            for song in database.songs(ids: batch, limit: batch.count) {
                discovered[song.id] = Identity(recording: song.vocalID,
                                                title: AudioDownloads.normalized(song.versionTitle.base))
            }
        }
    }

    // Ages count from the oldest entry. A newly accepted page prepends IDs,
    // so the existing ages and the already-seen prefix of each book stay valid.
    private func updateHistory(_ recent: [Int], files: [Int: URL]) {
        let sameFiles = files == indexedFiles
        let extendsHistory = sameFiles && recent.suffix(recentIDs.count).elementsEqual(recentIDs)
        let retained = extendsHistory ? recentIDs.count : 0
        let additions = recent.prefix(recent.count - retained)
        loadIdentities(Array(additions))
        guard !Task.isCancelled else { return }
        if !extendsHistory {
            // A repeat moves an ID to the front. Its rank changes but the
            // book prefixes remain seen unless an ID or a file disappeared.
            if !discoveryOffsets.isEmpty && (!sameFiles || !Set(recent).isSuperset(of: recentIDs)) {
                discoveryOffsets.removeAll()
            }
            recentTitles.removeAll(keepingCapacity: true)
            recentRecordings.removeAll(keepingCapacity: true)
            recentFiles.removeAll(keepingCapacity: true)
            indexedFiles = files
        }
        for (offset, id) in additions.reversed().enumerated() {
            guard let item = identity(id) else { continue }
            let age = retained + offset + 1
            recentTitles[item.title] = age
            if item.recording > 0 { recentRecordings[item.recording] = age }
            if let file = files[id] { recentFiles[file] = age }
        }
        recentIDs = recent
    }

    func page(preferences: ListeningPreferences, downloads: [Hymn], seed: Hymn? = nil,
              replacing: Set<Int> = [], scene: ListeningScene? = nil,
              avoiding queued: [Hymn] = [], recentQueue: [Hymn] = []) -> [SongRecommendation] {
        // Exclude the actual upcoming queue at all times. In a small collection,
        // relax the back stack and then skips before running out of music.
        let avoid = recentQueue.isEmpty ? queued : recentQueue
        var result = mix(preferences: preferences, downloads: downloads, seed: seed,
                         replacing: replacing, scene: scene, avoiding: avoid)
        if result.isEmpty, avoid.count > queued.count {
            result = mix(preferences: preferences, downloads: downloads, seed: seed,
                         replacing: replacing, scene: scene, avoiding: queued)
        }
        if result.isEmpty, !preferences.skipped.isEmpty {
            var relaxed = preferences
            relaxed.skipped = []
            result = mix(preferences: relaxed, downloads: downloads, seed: seed,
                         replacing: replacing, scene: scene, avoiding: queued)
        }
        return result
    }

    func mix(preferences: ListeningPreferences, downloads: [Hymn], seed: Hymn? = nil,
             replacing: Set<Int> = [], limit: Int = 12, scene: ListeningScene? = nil,
             avoiding: [Hymn] = []) -> [SongRecommendation] {
        guard limit > 0, !Task.isCancelled else { return [] }
        var scope = preferences.localOnly ? [] : Set(books.map(\.id))
        if let seed, !preferences.localOnly { scope.insert(seed.bookID) }
        let files = Dictionary(downloads.compactMap { song in
            database.audioURL(song).map { (song.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        var personal = preferences.favorites.union(preferences.plays).union(files.keys)
        // Offline ranking needs the playable files and taste anchors only.
        if preferences.localOnly {
            personal.formUnion(preferences.completed.prefix(20))
            if let seed { personal.insert(seed.id) }
        }
        if indexedBooks != scope || personal.contains(where: { index[$0] == nil }) {
            var songs = scope.flatMap { database.songs(bookID: $0, limit: Int.max) }
            let extra = personal.subtracting(songs.map(\.id))
            if !extra.isEmpty { songs += database.songs(ids: Array(extra), limit: extra.count) }
            indexSongs(songs)
            guard !Task.isCancelled else { return [] }
            indexedBooks = scope
        }

        var strengths: [Int: Double] = [:]
        for id in preferences.favorites { strengths[id] = 3 }
        for id in preferences.completed.prefix(20) { strengths[id, default: 0] += 0.8 }
        for (position, id) in preferences.plays.enumerated() {
            strengths[id, default: 0] += 1 / (1 + Double(position) / 12)
        }
        var affinity = [Double](repeating: 0, count: features.count)
        if let seed, let track = index[seed.id] {
            for term in track.vector { affinity[term.feature] = term.weight }
        } else {
            for (id, strength) in strengths where !preferences.hidden.contains(id) {
                guard let track = index[id] else { continue }
                for term in track.vector { affinity[term.feature] += term.weight * sqrt(strength) }
            }
            let length = sqrt(affinity.reduce(0) { $0 + $1 * $1 })
            if length > 0 {
                for i in affinity.indices { affinity[i] /= length }
            }
        }
        var semantic: [Int: Double] = [:]
        if let graph = Self.neighbors {
            let anchors = seed.map { [$0.id: 3.0] } ?? strengths
            for (id, strength) in anchors where !preferences.hidden.contains(id) {
                guard let anchor = index[id], graph.matches(anchor.song),
                      let links = graph.edges[String(id)] else { continue }
                for (rank, neighbor) in links.prefix(12).enumerated() {
                    guard let match = index[neighbor], graph.matches(match.song) else { continue }
                    let bonus = 0.26 * min(1, sqrt(strength / 3)) / (1 + Double(rank) / 5)
                    semantic[neighbor] = max(semantic[neighbor] ?? 0, bonus)
                }
            }
        }

        let blocked = preferences.hidden.union(preferences.skipped.prefix(24))
        // Rank fresh choices first, even when an old favorite has a high affinity.
        // For small libraries relax the oldest recommendations before the latest plays.
        var seenPlays = Set<Int>()
        let plays = preferences.plays.filter { seenPlays.insert($0).inserted }.prefix(48)
        let extra = replacing.isEmpty ? [] : Array(replacing.subtracting(preferences.recommended))
        updateHistory(extra + preferences.recommended + plays, files: files)
        loadIdentities(Array(blocked))
        if Task.isCancelled { return [] }
        func recency(_ id: Int, _ item: Identity) -> Int {
            let recording = recentRecordings[item.recording] ?? 0
            return max(recentTitles[item.title] ?? 0, recording, files[id].flatMap { recentFiles[$0] } ?? 0)
        }

        var ranked: [(track: Track, recency: Int, score: Double, reason: String, redundancy: Double)] = []
        let seedTitle = seed.flatMap { index[$0.id]?.title }
        // A recording can appear in multiple books. Never use a title to transfer preferences.
        var usedFiles = Set<URL>()
        var usedRecordings = Set<Int>()
        func remember(_ id: Int, _ recording: Int) {
            if let file = files[id] { usedFiles.insert(file) }
            if recording > 0 { usedRecordings.insert(recording) }
        }
        if let seed { remember(seed.id, seed.vocalID) }
        for song in avoiding { remember(song.id, song.vocalID) }
        for id in blocked { if let item = identity(id) { remember(id, item.recording) } }
        var titles = Set(avoiding.map { AudioDownloads.normalized($0.versionTitle.base) })
        func available(_ id: Int, _ item: Identity) -> Bool {
            if titles.contains(item.title) { return false }
            if let file = files[id], usedFiles.contains(file) { return false }
            return !usedRecordings.contains(item.recording)
        }
        let explore = seed == nil && !preferences.localOnly && limit >= 5
        var repeats: [(age: Int, id: Int)] = []
        for track in index.values {
            if Task.isCancelled { return [] }
            let song = track.song
            guard scope.contains(song.bookID) || personal.contains(song.id),
                  !blocked.contains(song.id), track.title != seedTitle else { continue }
            if let scene, !scene.terms.contains(where: track.sceneText.contains) { continue }
            let offline = files[song.id] != nil
            if !offline {
                guard !preferences.localOnly, AudioDownloads.supports(song),
                      !preferences.unavailable.contains("\(song.id)-vocal") else { continue }
                if song.book == "小羊诗歌", song.vocalID <= 0, !track.hasSourceTitle { continue }
            }
            let age = recency(song.id, track.identity)
            if explore && age > 0 {
                repeats.append((age, song.id))
                continue
            }
            var best = 0.0
            var score = 0.0
            var reason = offline ? "已下载，可离线听" : "来自常用歌本"
            for (feature, weight) in track.vector {
                let match = weight * affinity[feature]
                score += match
                if match > best { best = match; reason = features[feature].reason }
            }
            if let bonus = semantic[song.id] {
                score += bonus
                if bonus > best { reason = "歌名或歌词语义相近" }
            } else if seed != nil && best == 0 { continue }
            if seed == nil && preferences.favorites.contains(song.id) {
                reason = "你喜爱的诗歌"
            } else if seed == nil && strengths[song.id] != nil {
                reason = "你听过的诗歌"
            }
            if offline { score += strengths.isEmpty && seed == nil ? 0.01 : 0.06 }
            if let scene { reason = scene.name }
            ranked.append((track, age, score + Double.random(in: 0..<0.04), reason, 0))
        }
        // Greedy maximal marginal relevance (MMR). Keep a running maximum,
        // rather than materializing a song-by-song similarity matrix.
        var result: [SongRecommendation] = []
        var bookCounts: [Int: Int] = [:]
        var previous = [Double](repeating: 0, count: features.count)
        // With no taste history, give each book an equal chance to open.
        let openingBook = seed == nil && strengths.isEmpty
            ? Set(ranked.filter { !titles.contains($0.track.title) && $0.recency == 0 }
                .map { $0.track.song.bookID }).randomElement() : nil
        while result.count < limit && !ranked.isEmpty {
            if Task.isCancelled { return [] }
            var winner: Int?
            // Keep a local opener available for quick play without recycling a recent song.
            let preferLocal = seed == nil && result.count == 1 && files[result[0].id] == nil
            var best = (Int.max, Int.max, Double.infinity)
            for position in ranked.indices {
                let row = ranked[position]
                let song = row.track.song
                guard available(song.id, row.track.identity) else { continue }
                if !result.isEmpty {
                    let similarity = row.track.vector.reduce(0.0) { $0 + $1.weight * previous[$1.feature] }
                    ranked[position].redundancy = max(row.redundancy, similarity)
                }
                let repeatBook = result.last?.song.bookID == row.track.song.bookID
                let opener = result.isEmpty && openingBook == song.bookID
                let bookPenalty = Double(bookCounts[song.bookID, default: 0]) * 0.035 + (repeatBook ? 0.04 : 0)
                let adjusted = 0.75 * row.score - 0.25 * ranked[position].redundancy - bookPenalty + (opener ? 0.2 : 0)
                let priority = (row.recency, preferLocal && files[song.id] == nil ? 1 : 0, -adjusted)
                if priority < best {
                    best = priority
                    winner = position
                }
            }
            guard let winner else { break }
            let row = ranked[winner]
            bookCounts[row.track.song.bookID, default: 0] += 1
            titles.insert(row.track.title)
            remember(row.track.song.id, row.track.song.vocalID)
            if let last = result.last, let track = index[last.id] {
                for term in track.vector { previous[term.feature] = 0 }
            }
            for term in row.track.vector { previous[term.feature] = term.weight }
            result.append(SongRecommendation(song: row.track.song, reason: row.reason))
        }
        guard explore, !Task.isCancelled else { return result }
        let key = scene?.id ?? "all"
        if discovery[key] == nil {
            // Keep a random order per book for this session. Recent titles
            // and recordings advance the selection without reshuffling the catalog.
            var ids = database.discoveryIDs(terms: scene?.terms ?? [])
            guard !Task.isCancelled else { return [] }
            for book in Array(ids.keys) { ids[book]?.shuffle() }
            discovery[key] = ids
        }
        guard let pool = discovery[key] else { return result }
        var candidates = pool.keys.filter { !scope.contains($0) }.shuffled()
        // A favorite outside the three default books can lead to more songs from that book.
        if let book = personal.compactMap({ index[$0]?.song.bookID }).filter({ !scope.contains($0) && pool[$0] != nil }).randomElement() {
            candidates.removeAll { $0 == book }
            candidates.insert(book, at: 0)
        }
        let required = max(2, limit - result.count)
        var fresh: [Int] = []
        // Take one per book for variety, then revisit productive books before
        // allowing any repeat, even when all remaining songs are in one book.
        while !candidates.isEmpty && fresh.count < required {
            var nextBooks: [Int] = []
            for book in candidates {
                guard !Task.isCancelled else { return [] }
                guard let ids = pool[book] else { continue }
                var start = discoveryOffsets[key]?[book] ?? 0
                search: for offset in stride(from: start, to: ids.count, by: 12) {
                    if Task.isCancelled { return [] }
                    let batch = Array(ids[offset...].prefix(12))
                    loadIdentities(batch)
                    for (position, id) in batch.enumerated() {
                        guard let item = identity(id) else { continue }
                        if recency(id, item) > 0 {
                            if offset + position == start { start += 1 }
                            continue
                        }
                        // A queued, hidden or tentative pick can become eligible
                        // on the next request. Only accepted history advances start.
                        guard !blocked.contains(id), available(id, item),
                              preferences.unavailable.isEmpty || !preferences.unavailable.contains("\(id)-vocal")
                        else { continue }
                        remember(id, item.recording)
                        titles.insert(item.title)
                        fresh.append(id)
                        nextBooks.append(book)
                        break search
                    }
                }
                discoveryOffsets[key, default: [:]][book] = start
                if fresh.count == required { break }
            }
            candidates = nextBooks
        }
        // Only keep IDs while rotating older titles across all books. The
        // discovery query already restricts candidates to valid vocal IDs.
        var rotated: [Int] = []
        let remaining = limit - result.count - fresh.count
        if remaining > 0 {
            // Only the exhausted rotation needs older entries, including the
            // prefixes skipped above. All these identities are already loaded.
            for (book, ids) in pool where !scope.contains(book) {
                guard !Task.isCancelled else { return [] }
                for id in ids where !personal.contains(id) && !blocked.contains(id) {
                    guard let item = identity(id),
                          preferences.unavailable.isEmpty || !preferences.unavailable.contains("\(id)-vocal")
                    else { continue }
                    let age = recency(id, item)
                    if age > 0 { repeats.append((age, id)) }
                }
            }
            repeats.sort { $0.age < $1.age }
            for (_, id) in repeats {
                guard let item = identity(id), available(id, item) else { continue }
                remember(id, item.recording)
                titles.insert(item.title)
                rotated.append(id)
                if rotated.count == remaining { break }
            }
        }
        // Materialize just the selected page, in recommendation order.
        let ids = fresh + rotated
        let songs = database.songs(ids: ids, limit: ids.count)
        let selected = Dictionary(uniqueKeysWithValues: songs.map { ($0.id, $0) })
        for (offset, id) in fresh.enumerated() {
            guard let song = selected[id] else { continue }
            let slot = min(result.count, offset == 0 ? 4 : 9)
            result.insert(SongRecommendation(song: song, reason: scene?.name ?? "发现其他歌本"), at: slot)
        }
        for id in rotated {
            guard let song = selected[id] else { continue }
            result.append(SongRecommendation(song: song, reason: scene?.name ?? "再次发现"))
        }
        return Array(result.prefix(limit))
    }
}
