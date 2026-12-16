import SwiftUI
import AppKit
import ImageIO

enum MusicStyle {
    static let accent = Color(red:0.93,green:0.16,blue:0.29)
    static let palette: [Color] = [
        Color(red:0.17,green:0.28,blue:0.35), Color(red:0.62,green:0.29,blue:0.27),
        Color(red:0.45,green:0.51,blue:0.43), Color(red:0.52,green:0.46,blue:0.57),
        Color(red:0.70,green:0.46,blue:0.32), Color(red:0.28,green:0.43,blue:0.44)
    ]
    static func cover(_ id: Int) -> Color { palette[abs(id) % palette.count] }
}

struct IconButton: View {
    let symbol: String
    let help: String
    var size: CGFloat = 16
    var active = false
    let action: () -> Void
    var body: some View {
        Button(action:action) {
            Image(systemName:symbol).font(.system(size:size,weight:.medium))
                .foregroundStyle(active ? MusicStyle.accent : Color.secondary)
                .frame(width:32,height:32).contentShape(Rectangle())
        }.buttonStyle(.plain).help(help).accessibilityLabel(help)
    }
}

struct BookArtwork: View {
    let name: String
    let id: Int
    var compact = false
    var body: some View {
        GeometryReader { geometry in
            let w = geometry.size.width
            ZStack(alignment:.topLeading) {
                MusicStyle.cover(id)
                Canvas { context, size in
                    for i in 0..<9 {
                        var path = Path()
                        let x = size.width * 0.36 + CGFloat(i) * size.width * 0.09
                        path.addEllipse(in:CGRect(x:x,y:size.height * 0.28,width:size.width * 0.95,height:size.height * 1.12))
                        context.stroke(path,with:.color(.white.opacity(0.10)),lineWidth:1)
                    }
                    var staff = Path()
                    for i in 0..<5 {
                        let y = size.height * 0.73 + CGFloat(i) * size.height * 0.035
                        staff.move(to:CGPoint(x:size.width * 0.12,y:y))
                        staff.addLine(to:CGPoint(x:size.width * 0.9,y:y))
                    }
                    context.stroke(staff,with:.color(.white.opacity(0.13)),lineWidth:0.8)
                }
                if !compact {
                    VStack(alignment:.leading,spacing:0) {
                        Spacer(minLength:4)
                        Text(name).font(.system(size:w * (name.count > 6 ? 0.13 : 0.17),weight:.semibold,design:.serif))
                            .tracking(w * 0.015).lineLimit(3).minimumScaleFactor(0.6)
                            .frame(maxWidth:.infinity,alignment:.leading)
                        Spacer(minLength:4)
                    }.padding(w * 0.12).foregroundStyle(Color(white:0.96))
                } else {
                    Text(String(name.prefix(1))).font(.system(size:w * 0.44,weight:.medium,design:.serif))
                        .foregroundStyle(.white.opacity(0.92)).frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
        }.aspectRatio(1,contentMode:.fit).clipShape(RoundedRectangle(cornerRadius:compact ? 5 : 8))
    }
}

private actor CoverImages {
    static let shared = CoverImages()
    private let cache = NSCache<NSString, CGImage>()

    init() {
        cache.countLimit = 48
        cache.totalCostLimit = 8 * 1024 * 1024
    }

    func image(for cover: HymnCover, compact: Bool) -> CGImage? {
        // The largest compact tile is 52 points, including the playback bar.
        let pixels = compact ? 128 : 400
        let key = "\(cover.sha256):\(cover.url.path):\(pixels)" as NSString
        if let image = cache.object(forKey: key) { return image }
        guard !Task.isCancelled, let data = cover.verifiedData(),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        cache.setObject(image, forKey: key, cost: image.bytesPerRow * image.height)
        return image
    }
}

private struct SongArtwork: View {
    @EnvironmentObject var store: LibraryStore
    let song: Hymn
    var compact = true
    @State private var loaded: (cover: HymnCover, image: CGImage)?

    var body: some View {
        let cover = store.database?.covers[song.id]
        Group {
            if let loaded, loaded.cover == cover {
                Image(decorative: loaded.image, scale: 1)
                    .resizable().scaledToFill()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: compact ? 5 : 8))
            } else {
                BookArtwork(name: song.book, id: song.bookID, compact: compact)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .accessibilityHidden(true)
        .task(id: cover) {
            guard let cover else { loaded = nil; return }
            guard let image = await CoverImages.shared.image(for: cover, compact: compact), !Task.isCancelled else { return }
            loaded = (cover, image)
        }
        .onDisappear { loaded = nil }
    }
}

struct RootView: View {
    @EnvironmentObject var store: LibraryStore
    @ObservedObject var player: HymnPlayer
    @State private var sidebarVisible = true
    @FocusState private var searchFocused: Bool
    var body: some View {
        VStack(spacing:0) {
            HStack(spacing:0) {
                if sidebarVisible {
                    SidebarView(searchFocused:$searchFocused).frame(width:218)
                    Divider()
                }
                VStack(spacing:0) {
                    header
                    Divider().opacity(0.65)
                    HStack(spacing:0) {
                        Group {
                            if let error = store.loadError { unavailable(error) }
                            else if store.database == nil { ProgressView("正在读取本地曲库…").frame(maxWidth:.infinity,maxHeight:.infinity) }
                            else if store.showReader { ReaderView() }
                            else if !store.search.isEmpty { SongListPage() }
                            else {
                                switch store.route {
                                case .listen: ListenView()
                                case .recommendations:
                                    ScrollView {
                                        RecommendationSection(compact: false).padding(30)
                                    }
                                case .books: BooksPage()
                                case .discover: DiscoveryPage()
                                case .settings: SettingsPage()
                                default: SongListPage().id(store.route)
                                }
                            }
                        }.frame(maxWidth:.infinity,maxHeight:.infinity)
                        if store.showQueue {
                            Divider()
                            QueueView(player:player).frame(width:270)
                        } else if store.inspector && !store.showReader {
                            Divider()
                            LyricsPanel().frame(width:290)
                        }
                    }
                }.background(Color(nsColor:.windowBackgroundColor))
            }
            Divider()
            PlayerBar(player:player)
        }
        .frame(minWidth:960,minHeight:680)
        .tint(MusicStyle.accent)
        .preferredColorScheme(store.colorScheme)
        .background(.background)
        .sheet(item: $store.versionSong) { song in
            VersionBrowser(song: song, player: player)
        }
        .alert("播放提示",isPresented:Binding(get:{player.failure != nil},set:{if !$0 {player.failure = nil}})) {
            if player.canRetryPlayback {
                Button("重试") {
                    guard player.canRetryPlayback else { return }
                    player.failure = nil
                    player.toggle()
                }
            }
            Button("知道了",role:.cancel) { player.failure = nil }
        } message: { Text(player.failure ?? "") }
        .alert("提示",isPresented:Binding(get:{store.message != nil},set:{if !$0 {store.message = nil}})) {
            Button("知道了",role:.cancel) { store.message = nil }
        } message: { Text(store.message ?? "") }
        .background {
            Button("") { searchFocused = true }.keyboardShortcut("f",modifiers:.command).hidden()
            Button("") { if store.showReader { store.showReader = false } }.keyboardShortcut(.escape,modifiers:[]).hidden()
        }
    }

    private var header: some View {
        HStack(spacing:14) {
            IconButton(symbol:"sidebar.left",help:"显示或隐藏侧栏") { sidebarVisible.toggle() }
            if store.showReader {
                Button { store.showReader = false } label: { Label("返回",systemImage:"chevron.left") }.buttonStyle(.plain).foregroundStyle(.secondary)
            } else if store.search.isEmpty, store.currentCollection != nil {
                Button { store.navigate(.discover) } label: { Label("专辑与主题", systemImage: "chevron.left") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
            } else {
                Text(store.title).font(.system(size:14,weight:.semibold))
            }
            Spacer()
            if store.loading { ProgressView().controlSize(.small) }
            IconButton(symbol:"text.bubble",help:"显示歌词",active:store.inspector) {
                store.inspector.toggle(); store.showQueue = false
            }
            IconButton(symbol:"list.bullet",help:"待播列表",active:store.showQueue) {
                store.showQueue.toggle(); store.inspector = false
            }
        }.padding(.horizontal,24).padding(.top,27).padding(.bottom,12).frame(height:77)
    }

    private func unavailable(_ reason: String) -> some View {
        VStack(spacing:18) {
            Image(systemName:"books.vertical").font(.system(size:48,weight:.light)).foregroundStyle(.secondary)
            Text("连接你的诗歌资料库").font(.title2.bold())
            Text(reason).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth:440)
            Button("选择数据目录") { store.chooseFolder() }.buttonStyle(.borderedProminent)
        }.padding(40).frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

struct SidebarView: View {
    @EnvironmentObject var store: LibraryStore
    var searchFocused: FocusState<Bool>.Binding
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack(spacing:9) {
                if let mark=NSImage(named:"BrandMark") {
                    Image(nsImage:mark).resizable().aspectRatio(contentMode:.fit).frame(width:31,height:27).accessibilityHidden(true)
                } else {
                    Image(systemName:"music.note").font(.system(size:24,weight:.bold)).foregroundStyle(MusicStyle.accent)
                }
                Text("诗歌本").font(.system(size:22,weight:.bold))
            }.padding(.top,52).padding(.bottom,25).padding(.horizontal,22)
            HStack(spacing:7) {
                Image(systemName:"magnifyingglass").foregroundStyle(.secondary)
                TextField("搜索诗歌、专辑、主题",text:$store.search).textFieldStyle(.plain)
                    .font(.system(size:12)).focused(searchFocused)
                    .accessibilityLabel("搜索诗歌、歌本、编号、专辑、主题或演唱者")
                    .help("输入歌名、歌本、编号、拼音首字母、专辑、主题或演唱者")
                if !store.search.isEmpty {
                    Button { store.search = "" } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }.padding(9).background(.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:7)).padding(.horizontal,14).padding(.bottom,22)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    nav("现在聆听",symbol:"play.square",route:.listen)
                    nav("为你推荐", symbol: "sparkles", route: .recommendations)
                    section("资料库")
                    nav("歌本",symbol:"square.stack",route:.books)
                    if store.hasCollections {
                        nav("专辑与主题", symbol: "square.stack.3d.up", route: .discover)
                    }
                    nav("全部诗歌",symbol:"music.note.list",route:.songs)
                    nav("喜爱的诗歌",symbol:"heart",route:.favorites)
                    nav("最近播放", symbol: "play.circle", route: .history)
                    nav("最近浏览",symbol:"clock",route:.recent)
                    nav("已下载",symbol:"arrow.down.circle",route:.downloads)
                    section("常用歌本")
                    ForEach(store.featuredBooks.prefix(5)) { book in
                        nav(book.name,symbol:"book.closed",route:.book(book.id),small:true)
                    }
                }
            }
            .padding(.bottom, 8)
            nav("设置",symbol:"gearshape",route:.settings).padding(.bottom,16)
        }.frame(maxHeight:.infinity).background(.bar)
    }
    private func section(_ title: String) -> some View {
        Text(title).font(.system(size:11,weight:.semibold)).foregroundStyle(.tertiary)
            .padding(.leading,23).padding(.top,24).padding(.bottom,8)
    }
    private func nav(_ title: String, symbol: String, route: Destination, small: Bool = false) -> some View {
        let selected = (store.route == route || (route == .discover && store.route.isDiscovery)) && store.search.isEmpty
        return Button { store.navigate(route) } label: {
            HStack(spacing:11) {
                Image(systemName:symbol).font(.system(size:small ? 13 : 17,weight:.regular)).foregroundStyle(MusicStyle.accent).frame(width:22)
                Text(title).font(.system(size:13,weight:selected ? .semibold : .regular)).lineLimit(1)
                Spacer(minLength:0)
                if route == .favorites && !store.favorites.isEmpty { Text("\(store.favorites.count)").font(.system(size:10)).foregroundStyle(.secondary) }
            }.padding(.horizontal,11).frame(height:35)
                .background(selected ? Color.primary.opacity(0.075) : .clear,in:RoundedRectangle(cornerRadius:7))
                .contentShape(Rectangle())
        }.buttonStyle(.plain).padding(.horizontal,11).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct ListenView: View {
    @EnvironmentObject var store: LibraryStore
    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:24) {
                HStack(spacing: 12) {
                    Button(action: store.playQuickMix) {
                        Label("随便听听", systemImage: "play.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .padding(.horizontal, 20).frame(height: 38)
                            .foregroundStyle(.white)
                            .background(Color(red:0.78,green:0.13,blue:0.28),in:Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(!store.canQuickPlay)
                    .help("从推荐里挑一首开始连播，优先播放本地录音（⌘↩）")
                    RadioControls(player: store.player)
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 8)], spacing: 8) {
                    ForEach(ListeningScene.all) { scene in
                        Button { store.playRadio(scene) } label: {
                            Label(scene.name, systemImage: scene.symbol)
                                .frame(maxWidth: .infinity, minHeight: 30).font(.system(size: 12, weight: .medium))
                        }.buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .disabled(store.database == nil || store.startingRadio)
                    }
                }
                RecommendationSection(compact: true)
                if !store.pairs.isEmpty {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        Text("我的常用版本").font(.system(size: 21, weight: .bold))
                        ForEach(store.pairs) { pair in
                            HStack {
                                Button {
                                    store.select(pair.recording, play: true, queue: [pair.recording])
                                    store.showReader = true
                                    store.detailMode = "歌谱"
                                } label: {
                                    HStack {
                                        SongArtwork(song: pair.recording).frame(width: 38, height: 38)
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(pair.recording.versionTitle.base).font(.headline)
                                            Text("谱 · \(pair.score.versionLabel)    \(pair.backing ? "伴奏" : "演唱") · \(pair.recording.versionLabel)")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                Button("移除") { store.togglePair(pair) }.controlSize(.small)
                            }
                        }
                    }
                }
            }.padding(.horizontal, 34).padding(.top, 26).padding(.bottom, 38)
        }
    }
}

private struct RadioControls: View {
    @EnvironmentObject private var store: LibraryStore
    @ObservedObject var player: HymnPlayer

    var body: some View {
        Button { store.playRadio() } label: {
            Label("私人电台", systemImage: "dot.radiowaves.left.and.right")
        }.controlSize(.large).disabled(store.database == nil || store.startingRadio)
        Spacer(minLength: 8)
        if store.startingRadio { ProgressView().controlSize(.small) }
        if let title = player.radioTitle {
            Text(title).foregroundStyle(.secondary).lineLimit(1)
            Button("结束电台") { store.endRadio() }.controlSize(.small)
        }
    }
}

private struct RecommendationSection: View {
    @EnvironmentObject private var store: LibraryStore
    let compact: Bool

    var body: some View {
        let count = store.recommendationCount
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Text("为你推荐").font(.system(size: compact ? 21 : 32, weight: .bold))
                if store.preparingMix { ProgressView().controlSize(.small) }
                Spacer(minLength: 0)
                if compact {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 20) { localFilter; compactActions }
                        VStack(alignment: .trailing, spacing: 8) { localFilter; compactActions }
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            if !compact {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 14) { playbackActions; Spacer(); localFilter }
                    VStack(alignment: .leading, spacing: 10) { playbackActions; localFilter }
                }
            }
            if count == 0 {
                if !store.preparingMix {
                    Text(store.mixIsLocal ? "暂时没有可推荐的本地录音。" : "暂时没有可推荐的录音，试试其他常用歌本。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 320 : 330), spacing: 24)],
                          alignment: .leading, spacing: 8) {
                    ForEach(0..<(compact ? min(6, count) : count), id: \.self) { index in
                        RecommendationRow(index: index, compact: compact)
                            .onAppear {
                                // Load ahead while the last few cards are still visible.
                                if !compact && index >= count - min(5, max(1, count / 2)) {
                                    store.extendRecommendations(after: count)
                                }
                            }
                    }
                }.id(store.firstRecommendationID)
                if !compact && store.extendingMix { ProgressView().controlSize(.small) }
            }
            if !compact && !store.hiddenIDs.isEmpty {
                Button("恢复已隐藏的 \(store.hiddenIDs.count) 首诗歌") { store.restoreRecommendations() }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var compactActions: some View {
        HStack(spacing: 16) {
            refreshButton
            Button("查看全部") { store.navigate(.recommendations) }
        }
        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(MusicStyle.accent).fixedSize()
    }

    private var refreshButton: some View {
        Button { store.refreshRecommendations(replace: true) } label: {
            Label("换一批", systemImage: "arrow.clockwise")
        }.disabled(store.preparingMix)
    }

    private var playbackActions: some View {
        HStack(spacing: 10) {
            Button {
                store.playRecommendations()
            } label: {
                Label("无限连播", systemImage: "infinity")
            }.buttonStyle(.bordered).disabled(store.recommendations.isEmpty)
            refreshButton.buttonStyle(.bordered)
        }.fixedSize()
    }

    private var localFilter: some View {
        Toggle("只听本地", isOn: Binding(get: { store.mixIsLocal }, set: { store.localMixOnly = $0 }))
            .toggleStyle(.switch).controlSize(.small).fixedSize()
            .disabled(!store.automaticDownloads)
            .help("只为新推荐和相似连播选择本机已有的音频")
    }
}

private struct RecommendationRow: View {
    @EnvironmentObject private var store: LibraryStore
    let index: Int
    let compact: Bool
    @State private var hovering = false

    var body: some View {
        if let pick = store.recommendation(at: index) {
            row(pick)
        }
    }

    private func row(_ pick: SongRecommendation) -> some View {
        let song = pick.song
        let liked = store.favorites.contains(song.id)
        return HStack(spacing: 4) {
            Button {
                store.playRecommendations(at: index)
            } label: {
                HStack(spacing: 12) {
                    SongArtwork(song: song).frame(width: 52, height: 52)
                        .overlay {
                            if hovering {
                                RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.36))
                                Image(systemName: "play.fill").foregroundStyle(.white)
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(song.name).font(.system(size: 14, weight: .semibold)).lineLimit(2)
                        Text("\(song.book) · \(song.numberLabel)").font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                        if !compact {
                            Text(pick.reason).font(.system(size: 11)).foregroundStyle(MusicStyle.accent).lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("播放\(song.name)，\(song.book)，\(pick.reason)")
                .help("播放《\(song.name)》 · \(pick.reason)")
            IconButton(symbol: liked ? "heart.fill" : "heart", help: liked ? "取消喜爱" : "加入喜爱",
                       size: 13, active: liked) { store.toggleFavorite(song) }
            Menu {
                ListeningActions(song: song)
                Divider()
                Button("阅读歌谱") { store.read(song) }
            } label: {
                Image(systemName: "ellipsis").frame(width: 20, height: 30)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).tint(.secondary)
                .fixedSize().accessibilityLabel("\(song.name)的更多操作")
        }
        .padding(7)
        .background(hovering ? Color.primary.opacity(0.055) : .clear, in: RoundedRectangle(cornerRadius: 8))
        .onHover { hovering = $0 }
    }
}

private struct ListeningActions: View {
    @EnvironmentObject private var store: LibraryStore
    let song: Hymn
    var body: some View {
        Button { store.versionSong = song } label: { Label("选歌谱与演唱版本…", systemImage: "square.stack") }
        Button { store.playSimilar(to: song) } label: { Label("相似连播", systemImage: "dot.radiowaves.left.and.right") }
        if store.player.song?.id != song.id {
            Section {
                Button { store.enqueue(song, next: true) } label: { Label("下一首播放", systemImage: "text.line.first.and.arrowtriangle.forward") }
                Button { store.enqueue(song, next: false) } label: { Label("加入队尾", systemImage: "text.append") }
            }.disabled(!store.player.canPlay(song, localOnly: store.player.localQueue))
        }
        Button(store.hiddenIDs.contains(song.id) ? "恢复推荐这首歌" : "不再推荐这首歌") {
            store.toggleRecommendation(song)
        }
    }
}

private struct AlbumTile: View {
    @EnvironmentObject var store: LibraryStore
    let album: HymnCollection
    @State private var hovering = false

    var body: some View {
        Button { store.navigate(.album(album.id)) } label: {
            VStack(alignment: .leading, spacing: 6) {
                if let song = album.songs.first {
                    SongArtwork(song: song, compact: false)
                        .shadow(color: .black.opacity(hovering ? 0.2 : 0.08), radius: hovering ? 8 : 3, y: 2)
                        .overlay {
                            RoundedRectangle(cornerRadius: 8).strokeBorder(.primary.opacity(0.08))
                        }
                    Text(album.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                    Text("\(song.book) · \(album.songs.count) 首")
                        .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("专辑《\(album.title)》，\(album.songs.count) 首诗歌")
    }
}

private struct TopicButton: View {
    @EnvironmentObject var store: LibraryStore
    let topic: HymnCollection

    var body: some View {
        Button { store.navigate(.topic(topic.id)) } label: {
            HStack(spacing: 8) {
                Text(topic.title).lineLimit(1)
                Spacer(minLength: 0)
                Text("\(topic.songs.count)").monospacedDigit().foregroundStyle(.secondary)
            }
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(.primary.opacity(0.055), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("主题\(topic.title)，\(topic.songs.count) 首诗歌")
    }
}

private struct DiscoveryPage: View {
    @EnvironmentObject var store: LibraryStore

    var body: some View {
        if let database = store.database {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !database.albums.isEmpty {
                        Text("专辑").font(.system(size: 28, weight: .bold))
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145, maximum: 200), spacing: 20)],
                                  alignment: .leading, spacing: 24) {
                            ForEach(database.albums) { album in AlbumTile(album: album) }
                        }
                    }
                    if !database.topics.isEmpty {
                        Text("主题").font(.system(size: 28, weight: .bold)).padding(.top, 8)
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 160), spacing: 14)], spacing: 12) {
                            ForEach(database.topics) { topic in TopicButton(topic: topic) }
                        }
                    }
                }.padding(34)
            }
        }
    }
}

struct BookTile: View {
    @EnvironmentObject var store: LibraryStore
    let book: HymnBook
    @State private var hovering = false
    var body: some View {
        Button { store.navigate(.book(book.id)) } label: {
            VStack(alignment:.leading,spacing:8) {
                BookArtwork(name:book.name,id:book.id)
                    .shadow(color:.black.opacity(hovering ? 0.16 : 0.08),radius:hovering ? 10 : 4,y:3)
                    .overlay(alignment:.bottomTrailing) {
                        Image(systemName:"arrow.up.right").font(.system(size:12,weight:.semibold)).padding(10)
                            .background(.ultraThinMaterial,in:Circle()).padding(10).opacity(hovering ? 1 : 0)
                    }
                Text(book.name).font(.system(size:13,weight:.medium)).lineLimit(1)
                Text("\(book.count.formatted()) 首诗歌").font(.system(size:11)).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain).onHover { hovering = $0 }.accessibilityLabel("\(book.name)，\(book.count)首诗歌")
    }
}

struct BooksPage: View {
    @EnvironmentObject var store: LibraryStore
    @State private var filter = ""
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:26) {
                HStack(alignment:.firstTextBaseline) {
                    VStack(alignment:.leading,spacing:7) {
                        Text("歌本").font(.system(size:32,weight:.bold))
                        Text("\(store.books.count) 个歌本 · \(store.totalSongs.formatted()) 条诗歌").font(.system(size:13)).foregroundStyle(.secondary)
                    }
                    Spacer()
                    TextField("筛选歌本",text:$filter).textFieldStyle(.roundedBorder).frame(width:180).accessibilityLabel("筛选歌本")
                }
                LazyVGrid(columns:[GridItem(.adaptive(minimum:145,maximum:200),spacing:22)],alignment:.leading,spacing:28) {
                    ForEach(store.books.filter { filter.isEmpty || $0.name.localizedStandardContains(filter) }) { book in BookTile(book:book) }
                }
                if !filter.isEmpty && !store.books.contains(where:{$0.name.localizedStandardContains(filter)}) {
                    EmptyLibrary(symbol:"magnifyingglass",title:"没有找到歌本",detail:"试试其他歌本名称。")
                }
            }.padding(34)
        }
    }
}

struct SongListPage: View {
    @EnvironmentObject var store: LibraryStore
    private var visibleSongs: (songs: [Hymn], counts: [Int: Int]) {
        guard store.combineTitles else { return (store.songs, [:]) }
        let listing = store.listing
        var songs = listing.first
        if !store.search.isEmpty {
            for (group, row) in listing.alternatives {
                let song = listing.songs[row]
                let preferred = store.player.preferredPairs[song.id]?.recording.id == song.id
                if (preferred || !store.player.canPlay(songs[group])) && store.player.canPlay(song) {
                    songs[group] = song
                }
            }
        }
        return (songs, listing.counts)
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:0,pinnedViews:[]) {
                if let collection = store.currentCollection, store.search.isEmpty {
                    HStack(alignment: .bottom, spacing: 24) {
                        if case .album = store.route, let first = collection.songs.first {
                            SongArtwork(song: first, compact: false).frame(width: 156, height: 156)
                                .shadow(color: .black.opacity(0.12), radius: 8, y: 4)
                        }
                        collectionInfo(title: collection.title, count: collection.songs.count, songs: collection.songs)
                    }.padding(.bottom, 28)
                } else if let book = store.currentBook, store.search.isEmpty {
                    HStack(alignment: .bottom, spacing: 27) {
                        BookArtwork(name:book.name,id:book.id).frame(width:166,height:166).shadow(color:.black.opacity(0.12),radius:10,y:4)
                        collectionInfo(title: book.name, count: book.count, songs: store.songs)
                    }.padding(.bottom, 28)
                } else { listHeader }
                if store.songs.isEmpty && !store.loading {
                    EmptyLibrary(symbol:store.route == .favorites ? "heart" : "music.note",title:emptyTitle,detail:emptyDetail)
                        .padding(.vertical,50)
                } else {
                    HStack {
                        Text("#").frame(width:28)
                        Text("诗歌").frame(maxWidth:.infinity,alignment:.leading)
                        Text("歌本").frame(width:140,alignment:.leading)
                        Toggle("合并同名",isOn:$store.combineTitles).toggleStyle(.checkbox).font(.system(size:10)).frame(width:76,alignment:.leading).help("仅合并列表展示；在阅读页选择不同歌谱与演唱版本")
                        Color.clear.frame(width:64,height:1)
                    }.font(.system(size:11)).foregroundStyle(.tertiary).padding(.horizontal,12).padding(.vertical,12)
                    Divider()
                    let visible = visibleSongs
                    ForEach(Array(visible.songs.enumerated()),id:\.element.id) { index,song in
                        SongRow(song:song,index:index,queue:visible.songs,versionCount:visible.counts[index] ?? 1)
                    }
                    if store.search.isEmpty && (store.route == .songs || store.currentBook != nil) && store.songs.count >= store.limit {
                        Button("显示更多诗歌") { store.limit += 500; store.reload() }.buttonStyle(.bordered).padding(.top,24).frame(maxWidth:.infinity)
                    }
                    if !store.search.isEmpty && store.songs.count == 250 {
                        Text("已显示前 250 条结果，继续输入可以缩小范围。").font(.system(size:12)).foregroundStyle(.secondary).padding(.top,20)
                    }
                }
            }.padding(.horizontal,34).padding(.top,28).padding(.bottom,40)
        }
    }
    private var listHeader: some View {
        VStack(alignment:.leading,spacing:9) {
            Text(store.title).font(.system(size:32,weight:.bold))
            Text(subtitle).font(.system(size:13)).foregroundStyle(.secondary)
        }.padding(.bottom,25)
    }
    private var subtitle: String {
        if !store.search.isEmpty { return "“\(store.search)” · \(store.songs.count) 条结果" }
        switch store.route {
        case .songs: return "\(store.totalSongs.formatted()) 条诗歌，按歌本与编号排列"
        case .favorites: return "把喜爱的诗歌，留在触手可及的地方。"
        case .downloads: return "\(store.downloads.count) 条诗歌有本地音频或歌谱，离线可用。"
        case .recent: return "接着上一次的旋律，继续赞美。"
        case .history: return "按最近实际播放的时间排列。"
        default: return ""
        }
    }
    private var emptyTitle: String { !store.search.isEmpty ? "没有找到相关诗歌" : store.route == .favorites ? "留下你喜爱的诗歌" : "这里还没有诗歌" }
    private var emptyDetail: String {
        if !store.search.isEmpty { return "试试歌名、歌本、编号、拼音首字母、专辑、主题或演唱者。" }
        if store.route == .history { return "听一首诗歌满 10 秒后，就会在这里看到它。" }
        if store.route == .favorites { return "点按诗歌旁的爱心，就能在这里找到它。" }
        return "你可以先浏览歌本，或在原诗歌本中下载资源后重新读取。"
    }
    private func collectionInfo(title: String, count: Int, songs: [Hymn]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.route.title).font(.system(size: 11, weight: .semibold)).foregroundStyle(MusicStyle.accent)
            Text(title).font(.system(size: 31, weight: .bold))
            Text("\(count.formatted()) 首诗歌").font(.system(size: 13)).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { store.playSongs(songs) } label: {
                    Label("播放", systemImage: "play.fill").frame(width: 74)
                }.buttonStyle(.borderedProminent)
                Button { if let first = songs.first { store.read(first) } } label: {
                    Label("阅读歌谱", systemImage: "book")
                }.buttonStyle(.bordered)
            }.disabled(songs.isEmpty).padding(.top, 8)
        }
    }
}

struct SongRow: View {
    @EnvironmentObject var store: LibraryStore
    let song: Hymn
    let index: Int
    let queue: [Hymn]
    var versionCount = 1
    @State private var hovering = false
    var body: some View {
        let info = store.database?.metadata(song)
        let details = [song.numberLabel, info?.artists.joined(separator: "、"), info?.album ?? song.category]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        HStack(spacing:10) {
            Button { store.select(song,play:true,queue:queue) } label: {
                Group {
                    if hovering { Image(systemName:"play.fill").foregroundStyle(MusicStyle.accent) }
                    else if store.selected?.id == song.id { Image(systemName:"waveform").foregroundStyle(MusicStyle.accent) }
                    else { Text("\(index+1)").foregroundStyle(.tertiary).monospacedDigit() }
                }.font(.system(size:12)).frame(width:28,height:42)
            }.buttonStyle(.plain).accessibilityLabel("播放\(song.name)")
            Button { store.read(song) } label: {
                HStack(spacing:11) {
                    SongArtwork(song: song).frame(width:36,height:36)
                    VStack(alignment:.leading,spacing:4) {
                        Text(song.name).font(.system(size:13,weight:.medium)).lineLimit(1)
                            .foregroundStyle(store.selected?.id == song.id ? MusicStyle.accent : .primary)
                        Text(details).font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength:0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("阅读\(song.name)，\(song.book)，\(details)")
                .help(([details] + (info?.tags ?? [])).joined(separator: " · "))
            Text(song.book).font(.system(size:12)).foregroundStyle(.secondary).lineLimit(1).frame(width:140,alignment:.leading)
            if versionCount > 1 {
                Button("\(versionCount) 版") { store.versionSong = song }
                    .controlSize(.small).frame(width:60,alignment:.leading)
                    .help("列表中有 \(versionCount) 条同名记录，查看全部歌谱和演唱")
            } else {
                HStack(spacing:8) {
                    Image(systemName:"waveform").opacity(store.database?.audioURL(song) != nil ? 1 : 0.15).help(store.database?.audioURL(song) != nil ? "已有本地音频" : "尚无本地音频")
                    Image(systemName:"doc.richtext").opacity(store.database?.scoreURL(song) != nil ? 1 : 0.15).help(store.database?.scoreURL(song) != nil ? "已有本地歌谱" : "尚无本地歌谱")
                }.font(.system(size:11)).foregroundStyle(.secondary).frame(width:60,alignment:.leading)
            }
            IconButton(symbol:store.favorites.contains(song.id) ? "heart.fill" : "heart",help:store.favorites.contains(song.id) ? "取消喜爱" : "加入喜爱",size:13,active:store.favorites.contains(song.id)) { store.toggleFavorite(song) }
            Menu {
                ListeningActions(song: song)
                Divider()
                Button("阅读歌谱") { store.read(song) }
                Button("显示歌词") { store.read(song); store.detailMode = "歌词" }
                Button(store.favorites.contains(song.id) ? "取消喜爱" : "加入喜爱") { store.toggleFavorite(song) }
                if let id = info?.albumID, let album = store.database?.albums.first(where: { $0.id == id }) {
                    Button("查看专辑《\(album.title)》") { store.navigate(.album(id)) }
                }
                if let tags = info?.tags, !tags.isEmpty {
                    Menu("按主题浏览") {
                        ForEach(tags, id: \.self) { tag in
                            Button(tag) { store.navigate(.topic(tag)) }
                        }
                    }
                }
                if let url = store.database?.scoreURL(song) { Button("在访达中显示歌谱") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
            } label: { Image(systemName:"ellipsis").frame(width:20,height:30) }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("\(song.name)的更多操作")
        }.padding(.horizontal,10).padding(.vertical,5)
            .background(index.isMultiple(of:2) ? Color.primary.opacity(0.028) : .clear,in:RoundedRectangle(cornerRadius:6))
            .onHover { hovering = $0 }
    }
}

struct EmptyLibrary: View {
    let symbol: String
    let title: String
    let detail: String
    var body: some View {
        VStack(spacing:13) {
            Image(systemName:symbol).font(.system(size:38,weight:.ultraLight)).foregroundStyle(.tertiary)
            Text(title).font(.system(size:19,weight:.semibold))
            Text(detail).font(.system(size:13)).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth:380)
        }.padding(32).frame(maxWidth:.infinity)
    }
}

struct ReaderView: View {
    @EnvironmentObject var store: LibraryStore
    @State private var showingAppearance=false
    var body: some View {
        if let song=store.selected {
            VStack(spacing:0) {
                HStack(spacing:14) {
                    SongArtwork(song: song).frame(width:40,height:40)
                    VStack(alignment:.leading,spacing:4) {
                        Text(song.name).font(.system(size:22,weight:.bold)).lineLimit(1)
                        Text("\(song.book) · 第 \(song.numberLabel) 首").font(.system(size:12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:8)
                    if store.sameTitleVersions.count > 1 {
                        Button("同名版本 · \(store.sameTitleVersions.count)") { store.versionSong = song }
                    }
                    Picker("阅读模式",selection:$store.detailMode) {Text("歌谱").tag("歌谱"); Text("歌词").tag("歌词")}
                        .labelsHidden().pickerStyle(.segmented).frame(width:116)
                    IconButton(symbol:store.favorites.contains(song.id) ? "heart.fill" : "heart",help:"喜爱这首诗歌",active:store.favorites.contains(song.id)) {store.toggleFavorite(song)}
                }.padding(.horizontal,24).padding(.top,16).padding(.bottom,14)
                HStack(alignment:.bottom,spacing:16) {
                    ReaderVersionControls(player:store.player)
                    Spacer(minLength:4)
                    if store.fetchingScore {ProgressView().controlSize(.small).padding(.bottom,7)}
                    IconButton(symbol:"paintpalette",help:"纸张与字迹颜色",active:store.scoreAppearance != .original) {showingAppearance.toggle()}
                        .popover(isPresented:$showingAppearance) {ReaderAppearancePanel().environmentObject(store)}
                    Menu {
                        Button("导入歌谱 / PDF…") {store.importFile(score:true)}
                        Button("导入演唱音频…") {store.importFile(score:false)}
                        if song.book == "小羊诗歌",store.database?.assets.score(song) == nil {
                            Divider()
                            Button("下载官网 PDF") {store.downloadScore(original:false)}.disabled(store.fetchingScore)
                        }
                    } label: {Image(systemName:"ellipsis").frame(width:28,height:32)}
                        .menuStyle(.borderlessButton).fixedSize().help("导入与下载")
                }.padding(.horizontal,24).padding(.bottom,12)
                Divider()
                if store.detailMode == "歌谱" {
                    if let url=store.readingScoreURL {
                        ScoreCanvas(url:url,zoom:store.scoreZoom,enhanced:store.enhancedScore,fit:store.scoreFit,palette:store.scorePalette)
                            .id(url)
                        HStack(spacing:10) {
                            Text(store.database?.assets.score(song) == url ? "导入 / 官网谱" : "原谱")
                                .font(.system(size:10)).foregroundStyle(.secondary).lineLimit(1)
                            Spacer(minLength:4)
                            Picker("歌谱适配",selection:$store.scoreFit) {
                                ForEach(ScoreFit.allCases,id:\.self) {fit in Text(fit.title).tag(fit)}
                            }.labelsHidden().pickerStyle(.segmented).frame(width:142)
                                .onChange(of:store.scoreFit) {_,_ in store.scoreZoom=1}
                            Menu {
                                ForEach([1.0,1.25,1.5,2.0,3.0],id:\.self) {scale in
                                    Button(scale == 1 ? "恢复适配" : "放大 \(Int(scale*100))%") {store.scoreZoom=scale}
                                }
                            } label: {Text("\(Int(store.scoreZoom*100))%").monospacedDigit().frame(width:44)}
                                .menuStyle(.borderlessButton).fixedSize().help("在适配尺寸上放大")
                        }.controlSize(.small).padding(.horizontal,20).padding(.vertical,8)
                    } else {
                        VStack(spacing:12) {
                            if store.fetchingScore {
                                ProgressView("正在下载歌谱…")
                                Text("下载完成后自动显示，并保留供下次阅读。").font(.system(size:12)).foregroundStyle(.secondary)
                            } else {
                                EmptyLibrary(symbol:"doc.richtext",title:store.scoreErrors[song.id] == nil ? "暂未取得这份歌谱" : "歌谱下载未完成",
                                             detail:store.scoreErrors[song.id] ?? "可选择已有歌谱，或导入图片与 PDF。")
                                if store.canDownloadScore(song) {
                                    Button("重新下载") {store.downloadScore()}.buttonStyle(.borderedProminent)
                                }
                                Button("导入歌谱…") {store.importFile(score:true)}.buttonStyle(.bordered)
                            }
                        }.frame(maxWidth:.infinity,maxHeight:.infinity)
                    }
                } else {LyricsReadingView()}
            }.task(id:"\(song.id)-\(store.detailMode)") {
                if store.detailMode == "歌谱" {store.downloadScore(automatic:true)}
            }
        }
    }
}

private struct VersionBrowser: View {
    @EnvironmentObject private var store: LibraryStore
    @Environment(\.dismiss) private var dismiss
    let song: Hymn
    @ObservedObject var player: HymnPlayer
    @State private var versions: [Hymn] = []
    @State private var filter = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(song.versionTitle.base).font(.title2.bold()).lineLimit(1)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("同名诗歌的词曲可能不同。可按歌本和编号分别选谱、试听。")
                .foregroundStyle(.secondary)
            TextField("筛选歌本、编号、调号或演唱者", text: $filter)
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(versions) { version in
                        let artists = store.database?.metadata(version)?.artists.joined(separator: "、") ?? ""
                        let label = version.versionLabel
                        if filter.isEmpty || (label + artists).localizedStandardContains(filter) {
                            HStack(spacing: 12) {
                                SongArtwork(song: version).frame(width: 40, height: 40)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(label).font(.headline).lineLimit(1)
                                    if !artists.isEmpty { Text(artists).font(.caption).lineLimit(1) }
                                    if player.song?.id == version.id {
                                        Text(player.backing ? "当前伴奏" : "当前演唱").foregroundStyle(MusicStyle.accent)
                                    }
                                }
                                Spacer()
                                let local = store.database?.scoreURL(version) != nil
                                Button(store.selected?.id == version.id ? "当前谱" : (local ? "选谱" : "取谱")) {
                                    store.chooseScore(version)
                                    dismiss()
                                }.disabled(!local && !store.canDownloadScore(version))
                                recordingButton(version, backing: false)
                                recordingButton(version, backing: true)
                            }.padding(.vertical, 9)
                            Divider()
                        }
                    }
                }
            }
        }.padding(22).frame(width: 610, height: 510)
        .task(id: song.id) {
            guard let db = store.database else { return }
            let all = await Task.detached { [song] in db.sameTitle(song, includeKeyVariants: true) }.value
            guard !Task.isCancelled else { return }
            versions = [song] + all.filter { $0.id != song.id }
        }
    }

    private func recordingButton(_ version: Hymn, backing: Bool) -> some View {
        let local = store.database?.audioURL(version, backing: backing) != nil
        let key = "\(version.id)-\(backing ? "backing" : "vocal")"
        let online = player.automaticDownloads && !player.localQueue && AudioDownloads.supports(version, backing: backing)
            && !player.unavailableRecordings.contains(key)
        return Button(backing ? "伴奏" : "演唱") {
            store.playVersion(version, backing: backing, among: versions)
        }.disabled(!local && !online).help(local ? "播放本地录音" : (online ? "在线试听" : "暂无可用录音"))
    }
}

struct ReaderVersionControls:View {
    @EnvironmentObject var store:LibraryStore
    @ObservedObject var player:HymnPlayer
    private var recordingID:String {player.song.map {"\($0.id)-\(player.backing ? "backing" : "vocal")"} ?? ""}
    var body:some View {
        let scores=store.scoreVersions
        let recordings=store.recordingVersions
        Group {
            if !scores.isEmpty {
                VStack(alignment:.leading,spacing:4) {
                    Text("歌谱").font(.system(size:10)).foregroundStyle(.secondary)
                    if scores.count == 1,let first=scores.first,first.id == store.selectedScoreVersionID {
                        Text(first.title).font(.system(size:12)).lineLimit(1).frame(height:24,alignment:.leading)
                    } else {
                        Picker("歌谱版本",selection:Binding(get:{store.selectedScoreVersionID},set:{id in
                            if let version=scores.first(where:{$0.id == id}) {store.chooseScoreVersion(version)}
                        })) {
                            if !scores.contains(where:{$0.id == store.selectedScoreVersionID}) {Text("选择歌谱").tag("")}
                            ForEach(scores) {version in Text(version.title).tag(version.id)}
                        }.labelsHidden().pickerStyle(.menu).controlSize(.regular)
                    }
                }.frame(minWidth:120,maxWidth:260,alignment:.leading)
            }
            if !recordings.isEmpty {
                VStack(alignment:.leading,spacing:4) {
                    Text("演唱 / 伴奏").font(.system(size:10)).foregroundStyle(.secondary)
                    if recordings.count == 1,let first=recordings.first,first.id == recordingID {
                        Text(first.title).font(.system(size:12)).lineLimit(1).frame(height:24,alignment:.leading)
                    } else {
                        Picker("演唱版本",selection:Binding(get:{recordingID},set:{id in
                            if let version=recordings.first(where:{$0.id == id}) {player.chooseRecording(version.song,backing:version.backing)}
                        })) {
                            if !recordings.contains(where:{$0.id == recordingID}) {Text("选择演唱或伴奏").tag("")}
                            ForEach(recordings) {version in Text(version.title).tag(version.id)}
                        }.labelsHidden().pickerStyle(.menu).controlSize(.regular)
                    }
                }.frame(minWidth:140,maxWidth:290,alignment:.leading)
            }
            if let pair = store.currentPair {
                let saved = store.pairs.contains(pair)
                Button(saved ? "取消常用" : "记住搭配") { store.togglePair(pair) }
                    .help("歌谱 · \(pair.score.versionLabel)\n\(pair.backing ? "伴奏" : "演唱") · \(pair.recording.versionLabel)")
            }
        }
    }
}

struct ReaderAppearancePanel:View {
    @EnvironmentObject var store:LibraryStore
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text("阅读配色").font(.system(size:15,weight:.semibold))
            Picker("配色",selection:$store.scoreAppearance) {
                ForEach(ScoreAppearance.allCases,id:\.self) {appearance in Text(appearance.title).tag(appearance)}
            }.labelsHidden().pickerStyle(.segmented)
            ColorPicker("纸张颜色",selection:Binding(get:{(store.scorePalette?.paper ?? ScoreRGB(1,1,1)).color},set:{color in
                let previous=store.scorePalette
                store.scorePaper=ScoreRGB(NSColor(color));store.scoreInk=previous?.ink ?? ScoreRGB(0,0,0);store.scoreAppearance = .custom
            }),supportsOpacity:false)
            ColorPicker("字迹颜色",selection:Binding(get:{(store.scorePalette?.ink ?? ScoreRGB(0,0,0)).color},set:{color in
                let previous=store.scorePalette
                store.scoreInk=ScoreRGB(NSColor(color));store.scorePaper=previous?.paper ?? ScoreRGB(1,1,1);store.scoreAppearance = .custom
            }),supportsOpacity:false)
            Text("配色同时作用于图片中的音符与文字，仅改变显示。彩色标注可切回原色查看。")
                .font(.system(size:11)).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if let url=store.readingScoreURL,url.pathExtension.lowercased() != "pdf" {
                Divider()
                Toggle("改善图片边缘",isOn:$store.enhancedScore).toggleStyle(.checkbox).font(.system(size:12))
            }
        }.padding(20).frame(width:300)
    }
}

struct LyricsReadingView: View {
    @EnvironmentObject var store: LibraryStore
    var compact = false
    var body: some View {
        SyncedLyricsView(alignment:store.alignment,player:store.player,compact:compact)
    }
}

struct SyncedLyricsView: View {
    @EnvironmentObject var store: LibraryStore
    @ObservedObject var alignment: LyricAlignment
    @ObservedObject var player: HymnPlayer
    @State private var activeLine: Int?
    var compact: Bool
    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            if !alignment.lines.isEmpty {
                VStack(alignment:.leading,spacing:compact ? 22 : 32) {
                    Text(alignment.status).font(.system(size:11)).foregroundStyle(.secondary).padding(.bottom,12)
                    if let source = store.lyrics.source { Text(source).font(.system(size:11)).foregroundStyle(.secondary) }
                    ForEach(alignment.lines) { line in
                        if !line.text.isEmpty {
                            let active = activeLine == line.id
                            Button { player.seek(line.start) } label: {
                                Text(line.text).font(.system(size:compact ? 21 : store.lyricsSize+4,weight:active ? .bold : .semibold))
                                    .foregroundStyle(active ? Color.primary : Color.secondary.opacity(0.55))
                                    .lineSpacing(9).frame(maxWidth:.infinity,alignment:.leading).contentShape(Rectangle())
                            }.buttonStyle(.plain).id(line.id).help("跳转到 \(HymnPlayer.time(line.start))")
                        }
                    }
                    Color.clear.frame(height:100)
                }.padding(compact ? 24 : 48).frame(maxWidth:740,alignment:.leading).frame(maxWidth:.infinity)
            } else if store.lyrics.text.isEmpty && !alignment.working {
                EmptyLibrary(symbol:"text.bubble",title:"暂无本地歌词",detail:"这首诗歌的歌词尚未收录到本地资料库。")
            } else {
                VStack(alignment:.leading,spacing:23) {
                    if !alignment.status.isEmpty {
                        HStack(alignment:.top,spacing:8) {
                            if alignment.working { ProgressView().controlSize(.small) }
                            Text(alignment.status).font(.system(size:11)).foregroundStyle(.secondary)
                        }.padding(.bottom,8)
                    }
                    if let source = store.lyrics.source {
                        Label(source,systemImage:"info.circle").font(.system(size:11)).foregroundStyle(.secondary).padding(.bottom,5)
                    }
                    Text(store.lyrics.text.replacingOccurrences(of:"\r\n",with:"\n").trimmingCharacters(in:.whitespacesAndNewlines))
                        .font(.system(size:compact ? 19 : store.lyricsSize,weight:.medium))
                        .lineSpacing(compact ? 12 : 20).textSelection(.enabled).fixedSize(horizontal:false,vertical:true)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }.padding(compact ? 24 : 48).frame(maxWidth:700,alignment:.leading).frame(maxWidth:.infinity)
            }
        }
        .foregroundStyle((!compact ? store.scorePalette?.ink.color : nil) ?? .primary)
        .background((!compact ? store.scorePalette?.paper.color : nil) ?? .clear)
        .onReceive(player.timeline.$elapsed) { time in
            let id = alignment.active(at: time)
            if id != activeLine { activeLine = id }
        }
        .onChange(of: alignment.lines) { _, _ in activeLine = alignment.active(at: player.elapsed) }
        .onChange(of:activeLine) { _,id in
            guard let id, player.isPlaying else { return }
            withAnimation(.easeOut(duration:0.35)) { proxy.scrollTo(id,anchor:.center) }
        }
        }
    }
}

struct LyricsPanel: View {
    @EnvironmentObject var store: LibraryStore
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text("歌词").font(.system(size:17,weight:.semibold)); Spacer()
                IconButton(symbol:"xmark",help:"关闭歌词",size:12) { store.inspector = false }
            }.padding(20)
            if let song = store.selected {
                Text(song.name).font(.system(size:13,weight:.medium)).padding(.horizontal,24).padding(.bottom,12)
                LyricsReadingView(compact:true)
            } else { EmptyLibrary(symbol:"music.note",title:"选择一首诗歌",detail:"歌词会显示在这里。") }
        }.background(.primary.opacity(0.015))
    }
}

struct QueueView: View {
    @EnvironmentObject var store: LibraryStore
    @ObservedObject var player: HymnPlayer
    var body: some View {
        VStack(alignment:.leading,spacing:0) {
            HStack {
                Text(player.radioTitle ?? "待播列表").font(.system(size:17,weight:.semibold)); Spacer()
                IconButton(symbol:"xmark",help:"关闭待播列表",size:12) { store.showQueue = false }
            }.padding(20)
            if player.radioTitle != nil {
                Button("结束电台，保留待播") { store.endRadio() }
                    .padding(.horizontal, 20).padding(.bottom, 12)
            }
            if let current = player.song {
                Button { store.playSimilar(to: current) } label: {
                    Label("相似连播", systemImage: "dot.radiowaves.left.and.right")
                }.padding(.horizontal, 20).padding(.bottom, 12).help("从《\(current.name)》开始相似连播")
            }
            if player.queue.isEmpty { EmptyLibrary(symbol:"list.bullet",title:"暂无待播诗歌",detail:"播放一首诗歌，或从歌曲菜单添加。") }
            ScrollView {
                LazyVStack(spacing:2) {
                    ForEach(player.queue) { song in
                        let current = player.song?.id == song.id
                        let backing = current && player.backing
                        let local = store.database?.audioURL(song, backing: backing) != nil
                        let playable = local || player.canPlay(song, localOnly: player.localQueue)
                        let availability = player.preloadingID == song.id ? "预加载" : (local ? "本地" : (playable ? "在线" : "暂无音频"))
                        HStack(spacing: 0) {
                            Button {
                                if current { player.toggle() }
                                else { player.select(song, play: true) }
                            } label: {
                                HStack(spacing: 10) {
                                    SongArtwork(song: song).frame(width: 38, height: 38)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(song.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                        Text("\(song.book) · \(availability)")
                                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                }.padding(10).contentShape(Rectangle())
                            }.buttonStyle(.plain).disabled(!playable)
                                .accessibilityLabel(current && player.isPlaying ? "暂停\(song.name)" : "播放\(song.name)")
                            if current {
                                Image(systemName:"waveform").foregroundStyle(MusicStyle.accent).frame(width: 32)
                                    .accessibilityLabel("当前歌曲")
                            } else {
                                IconButton(symbol: "xmark", help: "从待播列表移除\(song.name)", size: 10) {
                                    player.removeFromQueue(song)
                                }
                            }
                        }
                    }
                }.padding(.horizontal,10)
            }
        }
    }
}

private struct PlaybackScrubber: View {
    @ObservedObject var timeline: PlaybackTimeline
    let seek: (Double) -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(HymnPlayer.time(timeline.elapsed)).frame(width: 30, alignment: .trailing)
            Slider(value: Binding(get: { timeline.elapsed }, set: seek), in: 0...max(timeline.duration, 1))
                .controlSize(.mini).disabled(timeline.duration == 0).accessibilityLabel("播放进度")
            Text(HymnPlayer.time(timeline.duration)).frame(width: 30, alignment: .leading)
        }.font(.system(size: 9)).monospacedDigit().foregroundStyle(.secondary)
    }
}

struct PlayerBar: View {
    @EnvironmentObject var store: LibraryStore
    @ObservedObject var player: HymnPlayer
    var body: some View {
        HStack(spacing:22) {
            HStack(spacing:13) {
                Button { if store.selected != nil { store.showReader = true } } label: {
                    Group {
                        if let song = player.song { SongArtwork(song: song) }
                        else { BookArtwork(name: "诗", id: 47, compact: true) }
                    }.frame(width:52,height:52)
                }.buttonStyle(.plain).help("打开当前诗歌")
                VStack(alignment:.leading,spacing:6) {
                    Text(player.song?.name ?? "选择一首诗歌").font(.system(size:13,weight:.semibold)).lineLimit(1)
                    Text(player.downloading || !player.downloadStatus.isEmpty ? player.downloadStatus : player.song.map { "\($0.book) · \($0.numberLabel)" } ?? "从歌本开始，找到熟悉的旋律").font(.system(size:11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength:0)
                if let song = player.song {
                    IconButton(symbol:store.favorites.contains(song.id) ? "heart.fill" : "heart",help:"喜爱当前诗歌",size:14,active:store.favorites.contains(song.id)) { store.toggleFavorite(song) }
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            VStack(spacing:3) {
                HStack(spacing:19) {
                    IconButton(symbol:"shuffle",help:"随机播放",size:13,active:player.shuffled) { player.shuffled.toggle() }
                    IconButton(symbol:"backward.end.fill",help:"上一首",size:17) { player.skip(-1) }
                    Button { player.toggle() } label: {
                        if player.isBuffering { ProgressView().controlSize(.small).frame(width:38,height:34) }
                        else { Image(systemName:player.isPlaying ? "pause.fill" : "play.fill").font(.system(size:24,weight:.semibold))
                            .foregroundStyle(.primary).frame(width:38,height:34) }
                    }.buttonStyle(.plain).help(player.isPlaying ? "暂停" : "播放").accessibilityLabel(player.isPlaying ? "暂停" : "播放")
                    IconButton(symbol:"forward.end.fill",help:"下一首",size:17) { player.skip(1) }
                    IconButton(symbol:player.repeatOne ? "repeat.1" : "repeat",help:"单曲循环",size:13,active:player.repeatOne) { player.repeatOne.toggle() }
                }
                PlaybackScrubber(timeline: player.timeline, seek: player.seek)
            }.frame(width:350)
            HStack(spacing:12) {
                if let song=player.song {
                    let vocal=store.database?.audioURL(song) != nil || (AudioDownloads.supports(song) && !player.unavailableRecordings.contains("\(song.id)-vocal"))
                    let backing=store.database?.audioURL(song,backing:true) != nil || (AudioDownloads.supports(song,backing:true) && !player.unavailableRecordings.contains("\(song.id)-backing"))
                    if vocal && backing {
                        Picker("演唱或伴奏",selection:Binding(get:{player.backing},set:{player.changeMode($0)})) {
                            Text("演唱").tag(false);Text("伴奏").tag(true)
                        }.labelsHidden().pickerStyle(.menu).fixedSize().controlSize(.small)
                    } else if vocal || backing {
                        Text(backing ? "伴奏" : "演唱").font(.system(size:11)).foregroundStyle(.secondary)
                    }
                }
                Image(systemName:"speaker.wave.2").font(.system(size:13)).foregroundStyle(.secondary)
                Slider(value:$player.volume,in:0...1).controlSize(.small).frame(width:76).accessibilityLabel("音量")
                IconButton(symbol:"doc.richtext",help:"打开歌谱",size:16,active:store.showReader) { if store.selected != nil {store.detailMode="歌谱";store.showReader.toggle()} }
            }.frame(maxWidth:.infinity,alignment:.trailing)
        }.padding(.horizontal,24).frame(height:88).background(.bar)
    }
}

struct SettingsPage: View {
    @EnvironmentObject private var updates: AppUpdates
    @EnvironmentObject var store: LibraryStore
    @State private var cleanup: AudioCache.Cleanup?
    @State private var confirmingCleanup = false
    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:30) {
                Text("设置").font(.system(size:32,weight:.bold))
                VStack(alignment:.leading,spacing:20) {
                    Text("外观").font(.system(size:18,weight:.semibold))
                    HStack {
                        Text("界面主题"); Spacer()
                        Picker("界面主题",selection:$store.theme) {
                            Text("跟随系统").tag("跟随系统"); Text("浅色").tag("浅色"); Text("深色").tag("深色")
                        }.labelsHidden().frame(width:160)
                            .onChange(of:store.theme) { _,value in UserDefaults.standard.set(value,forKey:"HymnalMusic.appearance") }
                    }
                }
                Divider()

                VStack(alignment:.leading,spacing:16) {
                    Text("音频下载与空间").font(.system(size:18,weight:.semibold))
                    Toggle("播放时自动缓存可用的官网音频",isOn:$store.automaticDownloads).onChange(of:store.automaticDownloads) { _,value in
                        UserDefaults.standard.set(value,forKey:"HymnalMusic.autoDownloads")
                    }
                    Toggle("临近曲末时预加载下一首", isOn: $store.preloadNext)
                        .disabled(!store.automaticDownloads)
                    if AudioStorage.canTranscode {
                        HStack {
                            Text("新下载音质")
                            Spacer()
                            Picker("新下载音质", selection: $store.cacheQuality) {
                                ForEach(CacheQuality.allCases, id: \.self) { quality in
                                    Text(quality.title).tag(quality)
                                }
                            }.labelsHidden().frame(width: 210)
                        }
                        Text("AAC 为有损压缩，仅用于新下载的高码率录音。低码率音频或压缩后更大的文件会保留原版。")
                            .font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                    }
                    if !store.downloader.status.isEmpty { Text(store.downloader.status).font(.system(size:12)).foregroundStyle(.secondary) }
                }
                Divider()
                VStack(alignment:.leading,spacing:16) {
                    Text("缓存与离线保留").font(.system(size:18,weight:.semibold))
                    HStack {
                        Text("自动音频缓存上限"); Spacer()
                        Picker("缓存上限",selection:$store.cacheLimitMB) {
                            Text("100 MB").tag(100); Text("250 MB").tag(250)
                            Text("500 MB").tag(500); Text("1 GB").tag(1000); Text("2 GB").tag(2000); Text("5 GB").tag(5000)
                        }.labelsHidden().frame(width:140).onChange(of:store.cacheLimitMB) {_,value in store.updateCacheLimit(value)}
                    }
                    HStack {
                        Text("已用 " + ByteCountFormatter.string(fromByteCount: Int64(store.cacheBytes), countStyle: .file))
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer()
                        if let cache = store.database?.audioCache {
                            HStack {
                                let limit = store.cacheLimitMB * 1_000_000
                                if store.cacheBytes > limit {
                                    Button("清理至上限…") {
                                        cleanup = cache.cleanupPreview(to: limit)
                                        confirmingCleanup = true
                                    }
                                }
                                Button("清理全部缓存…") {
                                    cleanup = cache.cleanupPreview()
                                    confirmingCleanup = true
                                }
                            }
                            .disabled(store.cacheBytes == 0)
                            .alert(cleanup?.targetBytes == nil ? "清理全部可回收音频" : "按上限清理旧缓存",
                                    isPresented: $confirmingCleanup, presenting: cleanup) { plan in
                                if plan.count > 0 {
                                    Button("清理", role: .destructive) { store.clearAudioCache(plan, from: cache) }
                                }
                                Button("取消", role: .cancel) {}
                            } message: { plan in
                                let size = ByteCountFormatter.string(fromByteCount: Int64(plan.bytes), countStyle: .file)
                                let remaining = ByteCountFormatter.string(fromByteCount: Int64(plan.remainingBytes), countStyle: .file)
                                let aboveLimit = plan.targetBytes.map { plan.remainingBytes > $0 } ?? false
                                Text("可清理 \(plan.count) 个文件，释放 \(size)，预计剩余 \(remaining)。正在播放和离线保留的录音会保留。"
                                     + (aboveLimit ? "受保护的录音已超出上限。" : "")
                                     + "再次收听已清理的录音需要联网。")
                            }
                        }
                    }
                    HStack {
                        Text("当前录音").font(.system(size:12))
                        Spacer()
                        let track=store.player.song.flatMap {store.database?.audioCache.track($0,backing:store.player.backing)}
                        Button(track?.keepOffline == true ? "取消离线保留" : "保留离线") {store.pinCurrentAudio()}.disabled(track == nil)
                    }
                    Text("下载超限时，自动清理最久未听的缓存。当前播放、离线保留和手动导入的录音会保留。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                }
                Divider()
                VStack(alignment:.leading,spacing:18) {
                    Text("诗歌资料库").font(.system(size:18,weight:.semibold))
                    Label("\(store.books.count) 个歌本，\(store.totalSongs.formatted()) 条诗歌",systemImage:"books.vertical").font(.system(size:13))
                    Label("\(store.database?.localAudioCount ?? 0) 份本地音频",systemImage:"waveform").font(.system(size:13))
                    Text(store.database?.root.path ?? "尚未连接").font(.system(size:11,design:.monospaced)).foregroundStyle(.secondary).textSelection(.enabled)
                    HStack {
                        Button("重新读取资源") { store.connect() }
                        Button("选择数据目录…") { store.chooseFolder() }
                    }
                    Text("资料库以只读方式连接。新版收藏与浏览记录独立保存在本机。").font(.system(size:12)).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("诗歌本 Music  \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                            .font(.system(size: 16, weight: .semibold))
                        Spacer()
                        Link("GitHub", destination: URL(string: "https://github.com/subway-jack/HymnalMusic/releases/latest")!)
                        Button("检查更新…", action: updates.check).disabled(!updates.canCheck)
                    }
                    Toggle("自动检查更新", isOn: Binding(get: { updates.automatic }, set: updates.setAutomatic))
                    if updates.automatic {
                        Toggle("后台下载，退出时安装", isOn: Binding(get: { updates.downloads }, set: updates.setDownloads))
                    }
                }
            }.frame(maxWidth:680,alignment:.leading).padding(34).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
