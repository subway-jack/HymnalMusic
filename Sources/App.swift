import SwiftUI
import AppKit
import Sparkle

@MainActor
final class AppUpdates: ObservableObject {
    private let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = false
    @Published private(set) var downloads = false

    init() {
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
        updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automatic)
        updater.publisher(for: \.automaticallyDownloadsUpdates).assign(to: &$downloads)
    }

    func check() { controller.checkForUpdates(nil) }
    func setAutomatic(_ enabled: Bool) { controller.updater.automaticallyChecksForUpdates = enabled }
    func setDownloads(_ enabled: Bool) { controller.updater.automaticallyDownloadsUpdates = enabled }
}

@main
struct HymnalMusicApp: App {
    @StateObject private var store = LibraryStore()
    @StateObject private var updates = AppUpdates()
    init() {
        if let icon=Bundle.main.url(forResource:"AppIcon",withExtension:"icns"),let image=NSImage(contentsOf:icon) {
            NSApplication.shared.applicationIconImage=image
        }
    }
    var body: some Scene {
        WindowGroup("诗歌本 · Music") {
            RootView(player:store.player).environmentObject(store).environmentObject(updates)
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    store.alignment.cancel()
                    store.player.stop()
                    store.flushPendingSave()
                }
        }
        .defaultSize(width:1280,height:900)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing:.newItem) {}
            CommandGroup(after: .appInfo) {
                Button("检查更新…", action: updates.check).disabled(!updates.canCheck)
            }
            CommandMenu("播放") {
                Button("随便听听") { store.playQuickMix() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!store.canQuickPlay)
                Button("播放／暂停") { store.player.toggle() }.keyboardShortcut("p",modifiers:[.command])
                Button("下一首") { store.player.skip(1) }.keyboardShortcut(.rightArrow,modifiers:.command)
                Button("上一首") { store.player.skip(-1) }.keyboardShortcut(.leftArrow,modifiers:.command)
            }
            CommandMenu("资料库") {
                Button("现在聆听") { store.navigate(.listen) }.keyboardShortcut("1",modifiers:.command)
                Button("歌本") { store.navigate(.books) }.keyboardShortcut("2",modifiers:.command)
                Button("喜爱的诗歌") { store.navigate(.favorites) }.keyboardShortcut("3",modifiers:.command)
                Button("为你推荐") { store.navigate(.recommendations) }.keyboardShortcut("4",modifiers:.command)
                Button("最近播放") { store.navigate(.history) }.keyboardShortcut("5",modifiers:.command)
                Divider()
                Button("设置") { store.navigate(.settings) }.keyboardShortcut(",",modifiers:.command)
            }
        }
    }
}
