import SwiftUI
import AppKit

/// Synchronous entry router: separates CLI and GUI before SwiftUI starts, filtering macOS system flags.
@main
@MainActor
enum PDF2PNGEntryPoint {
    private final class ExitBox: @unchecked Sendable { var code: Int32 = 0 }

    /// Synchronously routes CLI vs GUI before SwiftUI starts, filtering macOS system flags.
    static func main() {
        let cliArgs = CLIArgumentParser.filterSystemArguments(CommandLine.arguments)
        guard !cliArgs.isEmpty else { PDF2PNGApp.main(); return }
        let sem = DispatchSemaphore(value: 0), box = ExitBox()
        Task.detached(priority: .userInitiated) { box.code = await CLIHandler.run(arguments: cliArgs); sem.signal() }
        sem.wait(); Foundation.exit(box.code)
    }
}

struct PDF2PNGApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState(attachToInbox: true)
    var body: some Scene {
        Window("PDF2PNG", id: "main") {
            MainView()
                .environmentObject(appState)
                .frame(minWidth: 340, minHeight: 460)
        }
            .windowStyle(.hiddenTitleBar).defaultSize(width: 360, height: 500)
            .commands { AppMenuCommands(appState: appState) }
        Settings { SettingsView().environmentObject(appState) }
    }
}

struct AppMenuCommands: Commands {
    @ObservedObject var appState: AppState
    @ObservedObject private var lang = LanguageManager.shared
    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .pasteboard) {
            Button(lang.localized("menu.cut")) { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                .keyboardShortcut("x", modifiers: .command)
            Button(lang.localized("action.copyImage")) {
                if NSApp.keyWindow?.firstResponder is NSTextView {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                } else if let url = appState.completedOutputURLs.first {
                    appState.copyImageToClipboard(url)
                }
            }.keyboardShortcut("c", modifiers: .command)
            Button(lang.localized("menu.paste")) { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }
                .keyboardShortcut("v", modifiers: .command)
            Button(lang.localized("menu.selectAll")) { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
                .keyboardShortcut("a", modifiers: .command)
        }
        CommandGroup(after: .newItem) {
            Button(lang.localized("menu.openPDF")) { appState.showFilePicker = true }.keyboardShortcut("o", modifiers: .command)
            Button(lang.localized("menu.clearList")) { if !appState.isConverting { appState.clearFiles() } }
                .keyboardShortcut("w", modifiers: .command).disabled(appState.isConverting)
            Divider()
            Button(lang.localized("menu.startConvert")) {
                if !appState.pendingFiles.isEmpty && !appState.isConverting { appState.startDirectConversion() }
                else if appState.hasFailedOrCancelledTasks { appState.retryFailedTasks() }
                else if appState.hasRestartableTasks { appState.restartConversion() }
            }.keyboardShortcut(.return, modifiers: .command).disabled(!appState.canStartConversion)
            Button(lang.localized("menu.cancelConvert")) { if appState.isConverting { appState.cancelConversion() } }
                .keyboardShortcut(.escape, modifiers: []).disabled(!appState.isConverting)
        }
    }
}

/// Buffers cold-launch Dock/Finder "Open With" URLs until AppState attaches, then forwards directly.
@MainActor
final class OpenFileInbox {
    static let shared = OpenFileInbox()
    private var bufferedURLs: [URL] = []
    private var handler: (([URL]) -> Void)?

    func enqueue(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let handler { handler(urls) } else { bufferedURLs.append(contentsOf: urls) }
    }

    func attach(_ handler: @escaping ([URL]) -> Void) {
        self.handler = handler
        guard !bufferedURLs.isEmpty else { return }
        let drained = bufferedURLs
        bufferedURLs.removeAll()
        handler(drained)
    }

    func reset() { bufferedURLs.removeAll(); handler = nil }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = LocalizationStore.resourceURL(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            OpenFileInbox.shared.enqueue(urls)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}
