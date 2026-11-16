import SwiftUI
import AppKit

@main
struct HymnalMusicApp: App {
    @StateObject private var store = LibraryStore()
    init() {
        if let icon=Bundle.main.url(forResource:"AppIcon",withExtension:"icns"),let image=NSImage(contentsOf:icon) {
            NSApplication.shared.applicationIconImage=image
        }
    }
    var body: some Scene {
        WindowGroup("诗歌本 · Music") {
            RootView(player:store.player).environmentObject(store)
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in store.alignment.cancel(); store.player.stop() }
        }
        .defaultSize(width:1280,height:900)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing:.newItem) {}
            CommandMenu("播放") {
                Button("播放／暂停") { store.player.toggle() }.keyboardShortcut("p",modifiers:[.command])
                Button("下一首") { store.player.skip(1) }.keyboardShortcut(.rightArrow,modifiers:.command)
                Button("上一首") { store.player.skip(-1) }.keyboardShortcut(.leftArrow,modifiers:.command)
            }
            CommandMenu("资料库") {
                Button("现在聆听") { store.navigate(.listen) }.keyboardShortcut("1",modifiers:.command)
                Button("歌本") { store.navigate(.books) }.keyboardShortcut("2",modifiers:.command)
                Button("喜爱的诗歌") { store.navigate(.favorites) }.keyboardShortcut("3",modifiers:.command)
                Divider()
                Button("设置") { store.navigate(.settings) }.keyboardShortcut(",",modifiers:.command)
            }
        }
    }
}
