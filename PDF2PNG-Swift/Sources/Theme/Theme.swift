import SwiftUI
import AppKit

extension Color {
    init(hex: String) {
        let clean = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var n: UInt64 = 0; Scanner(string: clean).scanHexInt64(&n)
        let (a, r, g, b): (UInt64, UInt64, UInt64, UInt64) = switch clean.count {
        case 6: (255, n >> 16, n >> 8 & 0xFF, n & 0xFF)
        case 8: (n >> 24, n >> 16 & 0xFF, n >> 8 & 0xFF, n & 0xFF)
        default: (255, 0, 0, 0)
        }
        self.init(.sRGB, red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255, opacity: Double(a) / 255)
    }
}

@MainActor
final class ThemeManager: ObservableObject {
    static let shared = ThemeManager()
    @Published var isDarkMode = true
    @Published var isManualOverride = false
    private var observer: NSObjectProtocol?

    init() {
        updateTheme()
        observer = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil, queue: .main
        ) { [weak self] _ in Task { @MainActor [weak self] in guard let self, !self.isManualOverride else { return }; self.updateTheme() } }
    }
    deinit { if let observer { DistributedNotificationCenter.default().removeObserver(observer) } }

    private func updateTheme() {
        if let app = NSApp, let m = app.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) { isDarkMode = m == .darkAqua }
        else { isDarkMode = UserDefaults.standard.string(forKey: "AppleInterfaceStyle")?.caseInsensitiveCompare("Dark") == .orderedSame }
    }
    func toggleTheme() { isManualOverride = true; isDarkMode.toggle() }
}

@MainActor
enum ThemeColors {
    private static func pick(_ dark: String, _ light: String) -> Color { Color(hex: ThemeManager.shared.isDarkMode ? dark : light) }
    static var backgroundPrimary: Color { pick("#302723", "#f5f0eb") }
    static var backgroundSecondary: Color { pick("#3d322e", "#ebe4dc") }
    static var surfaceHover: Color { pick("#473b36", "#e2d9ce") }
    static var backgroundInput: Color { pick("#251e1b", "#ffffff") }
    static var controlTrough: Color { pick("#221b18", "#e4ddd4") }
    static var controlElevated: Color { pick("#3b302b", "#ffffff") }
    static var inkActiveBg: Color { pick("#f5efe8", "#261e1a") }
    static var inkActiveFg: Color { pick("#261e1a", "#f7f4f1") }
    static var borderNormal: Color { pick("#574b46", "#d0c7bc") }
    static var borderSubtle: Color { pick("#483d38", "#e2dad0") }
    static var textPrimary: Color { pick("#f7f4f1", "#261e1a") }
    static var textSecondary: Color { pick("#ddd2cc", "#4e443e") }
    static var textMuted: Color { pick("#b6a9a2", "#6e625a") }
    static let accent = Color(hex: "#ffd34d"), accentHover = Color(hex: "#ffde73"), onAccent = Color(hex: "#261e1a")
    static let success = Color(hex: "#4ade80"), error = Color(hex: "#f87171")
    static var pickerAccent: Color { pick("#ffd34d", "#a67500") }
    static var fileIcon: Color { pick("#ffd34d", "#5c4d44") }
    static var statusTextSuccess: Color { pick("#8fd4a0", "#2f6e3d") }
    static var statusTextError: Color { pick("#f09a9a", "#b03636") }
    static var statusTextProgress: Color { pick("#e5c46a", "#8f6916") }
}
