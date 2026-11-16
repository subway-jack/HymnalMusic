import SwiftUI
import AppKit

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
                        Text("HYMN COLLECTION").font(.system(size:max(7,w * 0.043),weight:.medium,design:.rounded)).tracking(w * 0.012).opacity(0.66)
                        Spacer(minLength:4)
                        Text(name).font(.system(size:w * (name.count > 6 ? 0.13 : 0.17),weight:.semibold,design:.serif))
                            .tracking(w * 0.015).lineLimit(3).minimumScaleFactor(0.6)
                        Spacer(minLength:4)
                        HStack {
                            Text("诗歌本").font(.system(size:max(9,w * 0.06),weight:.medium)).opacity(0.8)
                            Spacer()
                            Image(systemName:"music.note").font(.system(size:w * 0.085))
                        }
                    }.padding(w * 0.12).foregroundStyle(Color(white:0.96))
                } else {
                    Text(String(name.prefix(1))).font(.system(size:w * 0.44,weight:.medium,design:.serif))
                        .foregroundStyle(.white.opacity(0.92)).frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
        }.aspectRatio(1,contentMode:.fit).clipShape(RoundedRectangle(cornerRadius:compact ? 5 : 8))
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
                                case .books: BooksPage()
                                case .settings: SettingsPage()
                                default: SongListPage()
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
        .alert("播放提示",isPresented:Binding(get:{player.failure != nil},set:{if !$0 {player.failure = nil}})) {
            Button("知道了",role:.cancel) { player.failure = nil }
        } message: { Text(player.failure ?? "") }
        .alert("保存提示",isPresented:Binding(get:{store.message != nil},set:{if !$0 {store.message = nil}})) {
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
            } else {
                Text(store.title).font(.system(size:14,weight:.semibold))
            }
            Spacer()
            if store.loading { ProgressView().controlSize(.small) }
            if store.database != nil {
                Label("本地资料库",systemImage:"internaldrive").font(.system(size:11)).foregroundStyle(.tertiary)
            }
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
                TextField("搜索诗歌、歌本、编号",text:$store.search).textFieldStyle(.plain)
                    .font(.system(size:12)).focused(searchFocused).accessibilityLabel("搜索诗歌、歌本、编号")
                if !store.search.isEmpty {
                    Button { store.search = "" } label: { Image(systemName:"xmark.circle.fill").foregroundStyle(.secondary) }.buttonStyle(.plain).accessibilityLabel("清除搜索")
                }
            }.padding(9).background(.primary.opacity(0.055),in:RoundedRectangle(cornerRadius:7)).padding(.horizontal,14).padding(.bottom,22)
            nav("现在聆听",symbol:"play.square",route:.listen)
            section("资料库")
            nav("歌本",symbol:"square.stack",route:.books)
            nav("全部诗歌",symbol:"music.note.list",route:.songs)
            nav("喜爱的诗歌",symbol:"heart",route:.favorites)
            nav("最近浏览",symbol:"clock",route:.recent)
            nav("已下载",symbol:"arrow.down.circle",route:.downloads)
            section("常用歌本")
            ForEach(store.featuredBooks.prefix(5)) { book in
                nav(book.name,symbol:"book.closed",route:.book(book.id),small:true)
            }
            Spacer(minLength:16)
            nav("设置",symbol:"gearshape",route:.settings)
            HStack(spacing:6) {
                Circle().fill(.green.opacity(0.75)).frame(width:6,height:6)
                Text("离线也能赞美").font(.system(size:10)).foregroundStyle(.tertiary)
            }.padding(.leading,23).padding(.top,14).padding(.bottom,20)
        }.frame(maxHeight:.infinity).background(.bar)
    }
    private func section(_ title: String) -> some View {
        Text(title).font(.system(size:11,weight:.semibold)).foregroundStyle(.tertiary)
            .padding(.leading,23).padding(.top,24).padding(.bottom,8)
    }
    private func nav(_ title: String, symbol: String, route: Destination, small: Bool = false) -> some View {
        let selected = store.route == route && store.search.isEmpty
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
            VStack(alignment:.leading,spacing:30) {
                VStack(alignment:.leading,spacing:8) {
                    Text("现在聆听").font(.system(size:32,weight:.bold))
                    Text("让熟悉的旋律，陪伴每一天。").font(.system(size:14)).foregroundStyle(.secondary)
                }.padding(.top,5)
                HStack(spacing:18) {
                    feature(title:"此刻，安静聆听",subtitle:"灵栖清泉",eyebrow:"精选歌本",bookName:"灵栖清泉",color:Color(red:0.19,green:0.31,blue:0.36),symbol:"waveform")
                    feature(title:"把赞美带在身边",subtitle:"你的离线诗歌与歌谱",eyebrow:"随时赞美",bookName:nil,color:Color(red:0.66,green:0.39,blue:0.29),symbol:"music.note")
                }.frame(height:230)
                VStack(alignment:.leading,spacing:16) {
                    sectionTitle("常用歌本",action:"查看全部") { store.navigate(.books) }
                    LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:18),count:max(3,min(5,store.featuredBooks.count))),alignment:.leading,spacing:22) {
                        ForEach(store.featuredBooks.prefix(5)) { book in BookTile(book:book) }
                    }
                }
                VStack(alignment:.leading,spacing:10) {
                    sectionTitle("最近浏览",action:"查看全部") { store.navigate(.recent) }
                    if store.recent.isEmpty {
                        Text("打开一首诗歌，从这里继续。").font(.system(size:13)).foregroundStyle(.secondary).padding(.vertical,20)
                    } else {
                        ForEach(Array(store.recent.prefix(5).enumerated()),id:\.element.id) { index,song in SongRow(song:song,index:index,queue:store.recent) }
                    }
                }
            }.padding(.horizontal,34).padding(.top,22).padding(.bottom,40)
        }
    }
    private func feature(title:String,subtitle:String,eyebrow:String,bookName:String?,color:Color,symbol:String) -> some View {
        Button {
            if let name = bookName, let book = store.books.first(where:{$0.name == name}) { store.navigate(.book(book.id)) }
            else { store.navigate(.downloads) }
        } label: {
            ZStack(alignment:.leading) {
                color
                GeometryReader { geometry in
                    Canvas { context,size in
                        for i in 0..<12 {
                            var path = Path()
                            path.addEllipse(in:CGRect(x:size.width * 0.47 + CGFloat(i) * 12,y:32 + CGFloat(i) * 2,width:size.height * 1.6,height:size.height * 1.6))
                            context.stroke(path,with:.color(.white.opacity(0.09)),lineWidth:1)
                        }
                    }
                    Image(systemName:symbol).font(.system(size:86,weight:.ultraLight)).foregroundStyle(.white.opacity(0.15))
                        .position(x:geometry.size.width * 0.82,y:geometry.size.height * 0.48)
                }
                VStack(alignment:.leading,spacing:0) {
                    Text(eyebrow).font(.system(size:11,weight:.semibold)).tracking(1.5).opacity(0.75)
                    Spacer()
                    Text(title).font(.system(size:27,weight:.semibold)).lineLimit(1).minimumScaleFactor(0.7)
                    HStack {
                        Text(subtitle).font(.system(size:13)).opacity(0.8)
                        Spacer()
                        Image(systemName:"arrow.right").font(.system(size:16,weight:.medium))
                    }.padding(.top,9)
                }.padding(25).foregroundStyle(Color(white:0.98))
            }.clipShape(RoundedRectangle(cornerRadius:10)).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel("\(title)，\(subtitle)")
    }
    private func sectionTitle(_ title:String,action:String,perform:@escaping ()->Void) -> some View {
        HStack(alignment:.firstTextBaseline) {
            Text(title).font(.system(size:21,weight:.bold)); Spacer()
            Button(action,action:perform).buttonStyle(.plain).font(.system(size:12)).foregroundStyle(MusicStyle.accent)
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
    private var visibleSongs:[Hymn] {
        guard store.combineTitles else {return store.songs}
        var seen=Set<String>()
        return store.songs.filter {song in
            let title=song.name.applyingTransform(StringTransform("Traditional-Simplified"),reverse:false) ?? song.name
            return seen.insert(title).inserted
        }
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:0,pinnedViews:[]) {
                if let book = store.currentBook, store.search.isEmpty { bookHeader(book) }
                else { listHeader }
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
                    ForEach(Array(visibleSongs.enumerated()),id:\.element.id) { index,song in
                        SongRow(song:song,index:index,queue:store.songs)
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
        default: return ""
        }
    }
    private var emptyTitle: String { !store.search.isEmpty ? "没有找到相关诗歌" : store.route == .favorites ? "留下你喜爱的诗歌" : "这里还没有诗歌" }
    private var emptyDetail: String { !store.search.isEmpty ? "试试歌名、歌本名、编号或拼音首字母。" : store.route == .favorites ? "点按诗歌旁的爱心，就能在这里找到它。" : "你可以先浏览歌本，或在原诗歌本中下载资源后重新读取。" }
    private func bookHeader(_ book: HymnBook) -> some View {
        HStack(alignment:.bottom,spacing:27) {
            BookArtwork(name:book.name,id:book.id).frame(width:166,height:166).shadow(color:.black.opacity(0.12),radius:10,y:4)
            VStack(alignment:.leading,spacing:12) {
                Text("歌本").font(.system(size:11,weight:.semibold)).foregroundStyle(MusicStyle.accent)
                Text(book.name).font(.system(size:31,weight:.bold))
                Text("\(book.count.formatted()) 首诗歌").font(.system(size:13)).foregroundStyle(.secondary)
                HStack(spacing:10) {
                    Button {
                        let playable = store.songs.filter { store.database?.audioURL($0) != nil || (store.automaticDownloads && AudioDownloads.supports($0)) }
                        if let first = playable.first { store.select(first,play:true,queue:playable) }
                        else { store.message = "这个歌本暂时没有已下载的音频，可以先选择诗歌阅读。" }
                    } label: { Label("播放",systemImage:"play.fill").frame(width:74) }.buttonStyle(.borderedProminent)
                    Button { if let first = store.songs.first { store.read(first) } } label: { Label("阅读歌谱",systemImage:"book") }.buttonStyle(.bordered)
                }.padding(.top,8)
            }
            Spacer()
        }.padding(.bottom,28)
    }
}

struct SongRow: View {
    @EnvironmentObject var store: LibraryStore
    let song: Hymn
    let index: Int
    let queue: [Hymn]
    @State private var hovering = false
    var body: some View {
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
                    BookArtwork(name:song.book,id:song.bookID,compact:true).frame(width:36,height:36)
                    VStack(alignment:.leading,spacing:4) {
                        Text(song.name).font(.system(size:13,weight:.medium)).lineLimit(1)
                            .foregroundStyle(store.selected?.id == song.id ? MusicStyle.accent : .primary)
                        Text("\(song.numberLabel)\(song.category.isEmpty ? "" : " · " + song.category)").font(.system(size:10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength:0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("阅读\(song.name)，\(song.book)\(song.numberLabel)")
            Text(song.book).font(.system(size:12)).foregroundStyle(.secondary).lineLimit(1).frame(width:140,alignment:.leading)
            HStack(spacing:8) {
                Image(systemName:"waveform").opacity(store.database?.audioURL(song) != nil ? 1 : 0.15).help(store.database?.audioURL(song) != nil ? "已有本地音频" : "尚无本地音频")
                Image(systemName:"doc.richtext").opacity(store.database?.scoreURL(song) != nil ? 1 : 0.15).help(store.database?.scoreURL(song) != nil ? "已有本地歌谱" : "尚无本地歌谱")
            }.font(.system(size:11)).foregroundStyle(.secondary).frame(width:60,alignment:.leading)
            IconButton(symbol:store.favorites.contains(song.id) ? "heart.fill" : "heart",help:store.favorites.contains(song.id) ? "取消喜爱" : "加入喜爱",size:13,active:store.favorites.contains(song.id)) { store.toggleFavorite(song) }
            Menu {
                Button("阅读歌谱") { store.read(song) }
                Button("显示歌词") { store.read(song); store.detailMode = "歌词" }
                Button(store.favorites.contains(song.id) ? "取消喜爱" : "加入喜爱") { store.toggleFavorite(song) }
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
                    BookArtwork(name:song.book,id:song.bookID,compact:true).frame(width:40,height:40)
                    VStack(alignment:.leading,spacing:4) {
                        Text(song.name).font(.system(size:22,weight:.bold)).lineLimit(1)
                        Text("\(song.book) · 第 \(song.numberLabel) 首").font(.system(size:12)).foregroundStyle(.secondary)
                    }
                    Spacer(minLength:8)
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
                            Text((store.database?.assets.score(song) == url ? "导入 / 官网谱 · " : "原谱 · ")+ScoreImage.dimensions(url))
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
                            let active = alignment.active(at:player.elapsed) == line.id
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
        .onChange(of:alignment.active(at:player.elapsed)) { _,id in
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
                Text("待播列表").font(.system(size:17,weight:.semibold)); Spacer()
                IconButton(symbol:"xmark",help:"关闭待播列表",size:12) { store.showQueue = false }
            }.padding(20)
            let queue = player.queue.filter { store.database?.audioURL($0) != nil }
            if queue.isEmpty { EmptyLibrary(symbol:"list.bullet",title:"暂无待播诗歌",detail:"从已下载的诗歌开始播放。") }
            ScrollView {
                LazyVStack(spacing:2) {
                    ForEach(queue) { song in
                        Button { store.select(song,play:true,queue:queue) } label: {
                            HStack(spacing:10) {
                                BookArtwork(name:song.book,id:song.bookID,compact:true).frame(width:38,height:38)
                                VStack(alignment:.leading,spacing:4) {
                                    Text(song.name).font(.system(size:12,weight:.medium)).lineLimit(1)
                                    Text(song.book).font(.system(size:10)).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if player.song?.id == song.id { Image(systemName:"waveform").foregroundStyle(MusicStyle.accent) }
                            }.padding(10).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal,10)
            }
        }
    }
}

struct PlayerBar: View {
    @EnvironmentObject var store: LibraryStore
    @ObservedObject var player: HymnPlayer
    var body: some View {
        HStack(spacing:22) {
            HStack(spacing:13) {
                Button { if store.selected != nil { store.showReader = true } } label: {
                    BookArtwork(name:player.song?.book ?? "诗",id:player.song?.bookID ?? 47,compact:true).frame(width:52,height:52)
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
                HStack(spacing:8) {
                    Text(HymnPlayer.time(player.elapsed)).frame(width:30,alignment:.trailing)
                    Slider(value:Binding(get:{player.elapsed},set:{player.seek($0)}),in:0...max(player.duration,1)).controlSize(.mini).disabled(player.duration == 0).accessibilityLabel("播放进度")
                    Text(HymnPlayer.time(player.duration)).frame(width:30,alignment:.leading)
                }.font(.system(size:9)).monospacedDigit().foregroundStyle(.secondary)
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
    @EnvironmentObject var store: LibraryStore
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
                VStack(alignment:.leading,spacing:18) {
                    Text("我的离线歌本").font(.system(size:18,weight:.semibold))
                    ForEach(store.featuredBooks) { book in
                        let counts = store.resourceCounts(book)
                        HStack(spacing:14) {
                            BookArtwork(name:book.name,id:book.id,compact:true).frame(width:44,height:44)
                            VStack(alignment:.leading,spacing:5) {
                                Text(book.name).font(.system(size:14,weight:.medium))
                                Text("\(book.count) 条诗歌 · \(counts.unique) 个原唱音频 ID").font(.system(size:11)).foregroundStyle(.secondary)
                                Text("已关联本地音频 \(counts.audio) 条 · 本地歌谱 \(counts.score) 条").font(.system(size:11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("浏览") { store.navigate(.book(book.id)) }.buttonStyle(.bordered)
                        }.padding(.vertical,5)
                    }
                    Text("点播放时缓存可用音频，阅读歌谱不会下载整首。小羊诗歌接入官网，赞美之泉与灵栖清泉使用原服务；缺失音源可导入本地文件。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                }
                Divider()
                VStack(alignment:.leading,spacing:16) {
                    Text("音频下载与空间").font(.system(size:18,weight:.semibold))
                    Toggle("播放时自动缓存可用的官网音频",isOn:$store.automaticDownloads).onChange(of:store.automaticDownloads) { _,value in
                        store.player.automaticDownloads = value
                        UserDefaults.standard.set(value,forKey:"HymnalMusic.autoDownloads")
                    }
                    Toggle("高码率音频使用 AAC 128 kbps 缓存",isOn:$store.compressAudio).onChange(of:store.compressAudio) { _,value in
                        store.downloader.compress = value
                        UserDefaults.standard.set(value,forKey:"HymnalMusic.compressAudio")
                    }
                    Text("AAC 为有损压缩，320 kbps 音频通常可减少约 60% 体积。已是 128 kbps 或更低的音频保留原文件。关闭此选项后，新下载的音频保存原版。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                    Text("音频边下载边缓冲播放，完整下载后再校验与压缩。同一官网音源共用文件，不同演唱版本分别保留。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                    if !store.downloader.status.isEmpty { Text(store.downloader.status).font(.system(size:12)).foregroundStyle(.secondary) }
                }
                Divider()
                VStack(alignment:.leading,spacing:16) {
                    Text("缓存与离线保留").font(.system(size:18,weight:.semibold))
                    HStack {
                        Text("自动音频缓存上限"); Spacer()
                        Picker("缓存上限",selection:$store.cacheLimitMB) {
                            Text("500 MB").tag(500); Text("1 GB").tag(1000); Text("2 GB").tag(2000); Text("5 GB").tag(5000)
                        }.labelsHidden().frame(width:140).onChange(of:store.cacheLimitMB) {_,value in store.updateCacheLimit(value)}
                    }
                    Text("当前音频缓存："+ByteCountFormatter.string(fromByteCount:Int64(store.cacheBytes),countStyle:.file)).font(.system(size:12)).foregroundStyle(.secondary)
                    HStack {
                        Text("当前录音").font(.system(size:12))
                        Spacer()
                        let track=store.player.song.flatMap {store.database?.audioCache.track($0,backing:store.player.backing)}
                        Button(track?.keepOffline == true ? "取消离线保留" : "保留离线") {store.pinCurrentAudio()}.disabled(track == nil)
                    }
                    Text("新下载超出上限时，回收最久未使用的自动缓存；正在播放、离线保留与手动导入的文件会保留。调低上限不会立即删除文件。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                    Text("这里仅统计自动音频缓存。原曲库、歌谱、手动导入与历史实验模型分别存放。").font(.system(size:11)).foregroundStyle(.secondary)
                }
                Divider()
                VStack(alignment:.leading,spacing:12) {
                    Text("歌谱阅读").font(.system(size:18,weight:.semibold))
                    Text("使用原谱阅读，不运行歌词识别或时间轴对齐。可导入高清图片 / PDF，小羊诗歌可下载官网 PDF。图片清晰化只改善显示，不重写音符；保留原图切换。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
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
                VStack(alignment:.leading,spacing:12) {
                    Text("关于这个版本").font(.system(size:18,weight:.semibold))
                    Text("诗歌本 · Music  0.7.2").font(.system(size:13,weight:.medium))
                    Text("以 Apple Music 的布局重新组织听歌与读谱体验。支持本地歌本、搜索、歌词、歌谱、音频播放与独立收藏。").font(.system(size:13)).foregroundStyle(.secondary).lineSpacing(5)
                    Text("小羊诗歌从官网下载；赞美之泉、灵栖清泉按原库录音 ID 从诗歌本服务获取。支持边下边播、空间受限的缓存、官网 PDF 与本地音频／歌谱导入。").font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(4)
                }
            }.frame(maxWidth:680,alignment:.leading).padding(34).frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}
