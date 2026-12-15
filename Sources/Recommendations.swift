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

struct SongRecommendation: Identifiable {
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

    private typealias Vector = [Feature: Double]

    private struct Track {
        let song: Hymn
        let title: String
        let sceneText: String
        var vector: Vector

        init(_ song: Hymn, metadata: HymnMetadata?, lyrics: String?) {
            self.song = song
            title = AudioDownloads.normalized(song.versionTitle.base)
            sceneText = ([song.name] + (metadata?.tags ?? [])).joined(separator: "\n")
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
            vector = signals.reduce(into: [:]) { counts, signal in counts[signal, default: 0] += 1 }
        }
    }

    private static func normalized(_ vector: Vector) -> Vector {
        let length = sqrt(vector.values.reduce(0) { $0 + $1 * $1 })
        guard length > 0 else { return [:] }
        return vector.mapValues { $0 / length }
    }

    // Sparse TF-IDF with square-root term frequencies, smoothed IDF and field weights.
    // See Recommenders' TfidfRecommender and implicit.nearest_neighbours.tfidf_weight.
    private func indexSongs(_ songs: [Hymn]) -> [Int: Track] {
        let lyrics = database.indexedLyrics(ids: songs.map(\.id))
        var tracks: [Int: Track] = [:]
        var frequency: [Feature: Int] = [:]
        for song in songs {
            if Task.isCancelled { return [:] }
            let track = Track(song, metadata: database.metadata(song), lyrics: lyrics[song.id])
            for signal in track.vector.keys { frequency[signal, default: 0] += 1 }
            tracks[song.id] = track
        }
        let count = Double(tracks.count)
        for id in tracks.keys {
            guard var track = tracks[id] else { continue }
            var weights = Vector()
            for (signal, occurrences) in track.vector {
                let documents = Double(frequency[signal] ?? 0)
                if case .lyric = signal, documents < 2 { continue }
                let idf = 1 + log((count + 1) / (documents + 1))
                weights[signal] = signal.weight * sqrt(occurrences) * idf
            }
            track.vector = Self.normalized(weights)
            tracks[id] = track
        }
        return tracks
    }

    private let database: HymnDatabase
    private let books: [HymnBook]
    private var index: [Int: Track] = [:]
    private var indexedBooks = Set<Int>()
    private var discovery: [String: [Int: [Int]]] = [:]

    init(database: HymnDatabase, books: [HymnBook]) {
        self.database = database
        self.books = books
    }

    func mix(preferences: ListeningPreferences, downloads: [Hymn], seed: Hymn? = nil,
             replacing: Set<Int> = [], limit: Int = 12, scene: ListeningScene? = nil,
             avoiding: [Hymn] = []) -> [SongRecommendation] {
        guard limit > 0, !Task.isCancelled else { return [] }
        var scope = Set(books.map(\.id))
        if let seed { scope.insert(seed.bookID) }
        let files = Dictionary(downloads.compactMap { song in
            database.audioURL(song).map { (song.id, $0) }
        }, uniquingKeysWith: { first, _ in first })
        let personal = preferences.favorites.union(preferences.plays).union(files.keys)
        let missing = personal.subtracting(index.keys)
        if indexedBooks != scope || !missing.isEmpty {
            var songs = scope.flatMap { database.songs(bookID: $0, limit: Int.max) }
            let extra = personal.subtracting(songs.map(\.id))
            if !extra.isEmpty { songs += database.songs(ids: Array(extra), limit: extra.count) }
            let updated = indexSongs(songs)
            guard !Task.isCancelled else { return [] }
            index = updated
            indexedBooks = scope
        }

        var strengths: [Int: Double] = [:]
        for id in preferences.favorites { strengths[id] = 3 }
        for id in preferences.completed.prefix(20) { strengths[id, default: 0] += 0.8 }
        for (position, id) in preferences.plays.enumerated() {
            strengths[id, default: 0] += 1 / (1 + Double(position) / 12)
        }
        var profile = Vector()
        for (id, strength) in strengths where !preferences.hidden.contains(id) {
            guard let track = index[id] else { continue }
            for (feature, weight) in track.vector { profile[feature, default: 0] += weight * sqrt(strength) }
        }
        let affinity = seed.flatMap { index[$0.id]?.vector } ?? Self.normalized(profile)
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

        let recent = Set(preferences.plays.prefix(12))
        var ranked: [(track: Track, score: Double, reason: String, redundancy: Double)] = []
        let seedTitle = seed.flatMap { index[$0.id]?.title }
        var previousTitles = Set(replacing.compactMap { index[$0]?.title })
        let outsideIndex = replacing.subtracting(index.keys)
        for song in database.songs(ids: Array(outsideIndex), limit: outsideIndex.count) {
            previousTitles.insert(AudioDownloads.normalized(song.versionTitle.base))
        }
        let skipped = Set(preferences.skipped.prefix(24))
        // A recording can appear in multiple books. Never use a title to transfer preferences.
        var usedFiles = Set<URL>()
        var usedRecordings = Set<Int>()
        func remember(_ song: Hymn) {
            if let file = files[song.id] { usedFiles.insert(file) }
            if song.book != "小羊诗歌", song.vocalID > 0 { usedRecordings.insert(song.vocalID) }
        }
        if let seed { remember(seed) }
        for song in avoiding { remember(song) }
        let blocked = preferences.hidden.union(skipped)
        for id in blocked { if let track = index[id] { remember(track.song) } }
        for song in database.songs(ids: Array(blocked.subtracting(index.keys)), limit: blocked.count) { remember(song) }
        var titles = Set(avoiding.map { AudioDownloads.normalized($0.versionTitle.base) })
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
                if song.book == "小羊诗歌", database.metadata(song)?.provenance["title"] == nil { continue }
            }
            var best = 0.0
            var score = 0.0
            var reason = offline ? "已下载，可离线听" : "来自常用歌本"
            for (feature, weight) in track.vector {
                guard let amount = affinity[feature] else { continue }
                let match = weight * amount
                score += match
                if match > best { best = match; reason = feature.reason }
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
            if offline { score += 0.06 }
            if recent.contains(song.id) { score -= 1.1 }
            if previousTitles.contains(track.title) { score -= 2 }
            if let scene { reason = scene.name }
            ranked.append((track, score + Double.random(in: 0..<0.04), reason, 0))
        }
        // Greedy maximal marginal relevance (MMR). Keep a running maximum,
        // rather than materializing a song-by-song similarity matrix.
        var result: [SongRecommendation] = []
        var previous = Vector()
        // With no taste history, give each book an equal chance to open.
        let openingBook = seed == nil && strengths.isEmpty
            ? Set(ranked.filter { !titles.contains($0.track.title) && !previousTitles.contains($0.track.title) }
                .map { $0.track.song.bookID }).randomElement() : nil
        while result.count < limit && !ranked.isEmpty {
            if Task.isCancelled { return [] }
            var winner: Int?
            var best = -Double.infinity
            for position in ranked.indices {
                let row = ranked[position]
                if titles.contains(row.track.title) { continue }
                let song = row.track.song
                if let file = files[song.id], usedFiles.contains(file) { continue }
                if song.book != "小羊诗歌", usedRecordings.contains(song.vocalID) { continue }
                if !previous.isEmpty {
                    let similarity = row.track.vector.reduce(0.0) { $0 + $1.value * (previous[$1.key] ?? 0) }
                    ranked[position].redundancy = max(row.redundancy, similarity)
                }
                let repeatBook = result.last?.song.bookID == row.track.song.bookID
                let opener = result.isEmpty && openingBook == song.bookID
                let adjusted = 0.75 * row.score - 0.25 * ranked[position].redundancy - (repeatBook ? 0.04 : 0) + (opener ? 0.2 : 0)
                if adjusted > best { best = adjusted; winner = position }
            }
            guard let winner else { break }
            let row = ranked[winner]
            titles.insert(row.track.title)
            remember(row.track.song)
            previous = row.track.vector
            result.append(SongRecommendation(song: row.track.song, reason: row.reason))
        }
        guard seed == nil, !preferences.localOnly, limit >= 5, !Task.isCancelled else { return result }
        let key = scene?.id ?? "all"
        if discovery[key] == nil {
            let ids = database.discoveryIDs(terms: scene?.terms ?? [])
            guard !Task.isCancelled else { return [] }
            discovery[key] = ids
        }
        guard let pool = discovery[key] else { return result }
        var candidates = pool.keys.filter { !scope.contains($0) }.shuffled()
        // A favorite outside the three default books can lead to more songs from that book.
        if let book = personal.compactMap({ index[$0]?.song.bookID }).filter({ !scope.contains($0) && pool[$0] != nil }).randomElement() {
            candidates.removeAll { $0 == book }
            candidates.insert(book, at: 0)
        }
        let required = min(limit, max(2, limit - result.count))
        let avoidIDs = blocked.union(replacing).union(preferences.plays.prefix(12))
        var inserted = 0
        for book in candidates.prefix(32) {
            if Task.isCancelled { return [] }
            guard let ids = pool[book] else { continue }
            let samples = Set((0..<6).compactMap { _ in ids.randomElement() }).subtracting(avoidIDs)
            let songs = database.songs(ids: Array(samples), limit: samples.count).shuffled()
            guard let pick = songs.first(where: { song in
                let title = AudioDownloads.normalized(song.versionTitle.base)
                return !titles.contains(title) && !previousTitles.contains(title) && !usedRecordings.contains(song.vocalID)
                    && !preferences.unavailable.contains("\(song.id)-vocal") && AudioDownloads.supports(song)
                    && !(files[song.id].map { usedFiles.contains($0) } ?? false)
            }) else { continue }
            remember(pick)
            titles.insert(AudioDownloads.normalized(pick.versionTitle.base))
            let slot = min(result.count, inserted == 0 ? 4 : 9)
            result.insert(SongRecommendation(song: pick, reason: scene?.name ?? "发现其他歌本"), at: slot)
            inserted += 1
            if inserted == required { break }
        }
        return Array(result.prefix(limit))
    }
}
