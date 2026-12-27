import Foundation
import SwiftUI

/// Thread-safe localization store decoupled from @MainActor UI state.
final class LocalizationStore: @unchecked Sendable {
    static let shared = LocalizationStore()
    private let lock = NSLock()
    private var currentCode: String
    private var activeBundle: Bundle

    private init() {
        let saved = (UserDefaults.standard.array(forKey: "AppleLanguages") as? [String])?.first
        let initial = Self.normalize(saved ?? Locale.preferredLanguages.first ?? "en")
        self.currentCode = initial
        self.activeBundle = Self.resolveBundle(for: initial)
    }

    var languageCode: String { lock.withLock { currentCode } }
    var bundle: Bundle { lock.withLock { activeBundle } }

    func setLanguage(_ code: String) {
        let norm = Self.normalize(code)
        let resolved = Self.resolveBundle(for: norm)
        lock.withLock { currentCode = norm; activeBundle = resolved }
    }

    func localized(_ key: String) -> String { lock.withLock { activeBundle }.localizedString(forKey: key, value: nil, table: nil) }

    func format(_ key: String, _ args: [CVarArg]) -> String {
        let (b, code) = lock.withLock { (activeBundle, currentCode) }
        return String(format: b.localizedString(forKey: key, value: nil, table: nil), locale: Locale(identifier: code), arguments: args)
    }

    static func normalize(_ code: String) -> String { code.lowercased().hasPrefix("zh") ? "zh-Hans" : "en" }

    static func resourceBundles() -> [Bundle] {
        var containers: [Bundle] = [.main] + [
            Bundle.main.url(forResource: "PDF2PNG_PDF2PNG", withExtension: "bundle"),
            Bundle.main.bundleURL.appendingPathComponent("PDF2PNG_PDF2PNG.bundle"),
            Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("PDF2PNG_PDF2PNG.bundle")
        ].compactMap { $0.flatMap(Bundle.init(url:)) }
        if !containers.contains(where: { $0.path(forResource: "en", ofType: "lproj") != nil }) { containers.append(.module) }
        return containers
    }

    static func resourceURL(forResource name: String, withExtension ext: String) -> URL? {
        for c in resourceBundles() { if let url = c.url(forResource: name, withExtension: ext) { return url } }
        return nil
    }

    static func resolveBundle(for languageCode: String) -> Bundle {
        let codes = languageCode.lowercased().hasPrefix("zh") ? ["zh-Hans", "zh-hans", "zh"] : ["en"]
        for c in resourceBundles() {
            for code in codes { if let p = c.path(forResource: code, ofType: "lproj"), let b = Bundle(path: p) { return b } }
        }
        return .main
    }
}

enum L10n {
    static func string(_ key: String) -> String { LocalizationStore.shared.localized(key) }
    static func format(_ key: String, _ args: CVarArg...) -> String { LocalizationStore.shared.format(key, args) }
}

@MainActor
final class LanguageManager: ObservableObject {
    static let shared = LanguageManager()
    @Published private(set) var currentLanguage = LocalizationStore.shared.languageCode
    @Published private(set) var bundle = LocalizationStore.shared.bundle
    var isChinese: Bool { currentLanguage.lowercased().hasPrefix("zh") }

    func setLanguage(_ code: String, persist: Bool = true) {
        let norm = LocalizationStore.normalize(code)
        LocalizationStore.shared.setLanguage(norm)
        if persist { UserDefaults.standard.set([norm], forKey: "AppleLanguages") }
        currentLanguage = norm; bundle = LocalizationStore.shared.bundle
    }
    func toggleLanguage() { setLanguage(isChinese ? "en" : "zh-Hans") }
    func localized(_ key: String) -> String { bundle.localizedString(forKey: key, value: nil, table: nil) }
    func format(_ key: String, _ args: CVarArg...) -> String {
        String(format: localized(key), locale: Locale(identifier: currentLanguage), arguments: args)
    }
}
