import SwiftUI
import AppKit

@main
@MainActor
enum PDF2PNGEntryPoint {
    private final class ExitBox: @unchecked Sendable { var code: Int32 = 0 }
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
        Window("PDF2PNG", id: "main") { MainView().environmentObject(appState).frame(minWidth: 340, minHeight: 460) }
            .windowStyle(.hiddenTitleBar).defaultSize(width: 360, height: 500)
            .commands { AppMenuCommands(appState: appState) }
        Settings { SettingsView().environmentObject(appState) }
    }
}

struct AppMenuCommands: Commands {
    @ObservedObject var appState: AppState; @ObservedObject private var lang = LanguageManager.shared
    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandGroup(replacing: .pasteboard) {
            Button(lang.localized("menu.cut")) { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }.keyboardShortcut("x", modifiers: .command)
            Button(lang.localized("action.copyImage")) {
                if NSApp.keyWindow?.firstResponder is NSTextView { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
                else if let url = appState.completedOutputURLs.first { appState.copyImageToClipboard(url) }
            }.keyboardShortcut("c", modifiers: .command)
            Button(lang.localized("menu.paste")) { NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil) }.keyboardShortcut("v", modifiers: .command)
            Button(lang.localized("menu.selectAll")) { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }.keyboardShortcut("a", modifiers: .command)
        }
        CommandGroup(after: .newItem) {
            Button(lang.localized("menu.openPDF")) { appState.showFilePicker = true }.keyboardShortcut("o", modifiers: .command)
            Button(lang.localized("menu.clearList")) { if !appState.isConverting { appState.clearFiles() } }.keyboardShortcut("w", modifiers: .command).disabled(appState.isConverting)
            Divider()
            Button(lang.localized("menu.startConvert")) { appState.triggerPrimaryAction() }.keyboardShortcut(.return, modifiers: .command).disabled(!appState.canStartConversion)
            Button(lang.localized("menu.cancelConvert")) { if appState.isConverting { appState.cancelConversion() } }.keyboardShortcut(.escape, modifiers: []).disabled(!appState.isConverting)
        }
    }
}

@MainActor
final class OpenFileInbox {
    static let shared = OpenFileInbox()
    private var buffered: [URL] = [], handler: (([URL]) -> Void)?
    func enqueue(_ urls: [URL]) { guard !urls.isEmpty else { return }; if let handler { handler(urls) } else { buffered.append(contentsOf: urls) } }
    func attach(_ handler: @escaping ([URL]) -> Void) { self.handler = handler; guard !buffered.isEmpty else { return }; let d = buffered; buffered.removeAll(); handler(d) }
    func reset() { buffered.removeAll(); handler = nil }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let u = LocalizationStore.resourceURL(forResource: "AppIcon", withExtension: "icns"), let i = NSImage(contentsOf: u) { NSApp.applicationIconImage = i }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { OpenFileInbox.shared.enqueue(urls); NSApp.activate(ignoringOtherApps: true) }
    }
}
