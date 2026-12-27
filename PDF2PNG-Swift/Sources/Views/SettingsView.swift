import SwiftUI
import AppKit

/// Native grouped macOS Settings view unified with MainView's theme and controls.
struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var useCustomOutput = false

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        Form {
            Section(lang.localized("settingsView.outputSettings")) {
                Toggle(lang.localized("settingsView.useCustomOutput"), isOn: $useCustomOutput)
                if useCustomOutput {
                    HStack {
                        Text(appState.settings.outputDirectory?.path ?? lang.localized("settingsView.outputDirectory")).font(.caption).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(lang.localized("settingsView.selectDirectory"), action: appState.chooseOutputDirectory)
                    }
                } else { Text(lang.localized("settingsView.outputToSource")).font(.caption).foregroundColor(ThemeColors.textMuted) }
            }
            Section(lang.localized("settingsView.qualitySettings")) {
                Picker(lang.localized("settingsView.outputMode"), selection: $appState.settings.qualityFirst) {
                    Text(lang.localized("settings.qualityFirst")).tag(true); Text(lang.localized("settings.sizeLimit")).tag(false)
                }.pickerStyle(.segmented).labelsHidden()
                if !appState.settings.qualityFirst {
                    HStack {
                        Text(lang.localized("settingsView.maxFileSize")); Spacer()
                        CompactNumericField(value: $appState.settings.maxSizeMB, unit: lang.localized("settings.mb"), format: ConversionSettings.formatSizeMB, parse: { Double($0).flatMap { $0.isFinite ? ConversionSettings.clampSizeMB($0) : nil } }).frame(width: 82, height: 26)
                    }
                    Picker(lang.localized("settings.calculationMode"), selection: $appState.settings.sizeCalculationMode) {
                        Text(lang.localized("settings.size.safeHint")).tag(ConversionSettings.SizeCalculationMode.safe)
                        Text(lang.localized("settings.size.aggressiveHint")).tag(ConversionSettings.SizeCalculationMode.aggressive)
                    }.pickerStyle(.segmented).labelsHidden()
                    if appState.settings.sizeCalculationMode == .aggressive { Text(lang.localized("settings.size.warning")).font(.caption).foregroundColor(ThemeColors.statusTextProgress) }
                }
                dpiRow(lang.localized("settingsView.maxDPI"), appState.settings.maxDPI, in: Double(ConversionSettings.minAllowedDPI)...Double(ConversionSettings.maxAllowedDPI)) {
                    let d = ConversionSettings.clampDPI(Int(($0 / 10).rounded()) * 10); appState.settings.maxDPI = d
                    if !appState.settings.qualityFirst && appState.settings.minDPI > d { appState.settings.minDPI = d }
                }
                if !appState.settings.qualityFirst {
                    dpiRow(lang.localized("settingsView.minDPI"), appState.settings.effectiveMinDPI, in: Double(ConversionSettings.minAllowedDPI)...Double(max(ConversionSettings.minAllowedDPI + 1, appState.settings.maxDPI)), disabled: appState.settings.maxDPI <= ConversionSettings.minAllowedDPI) {
                        appState.settings.minDPI = min(ConversionSettings.clampDPI(Int(($0 / 10).rounded()) * 10), appState.settings.maxDPI)
                    }
                }
                Toggle(lang.localized("settings.transparentHint"), isOn: $appState.settings.transparentBackground)
                HStack { Text(lang.localized("settings.pages")); Spacer(); PageRangeField(pageRange: $appState.settings.pageRange, inlineLabel: false).frame(width: 150) }
            }
            Section(lang.localized("settingsView.presets")) {
                HStack(spacing: 8) { preset("settingsView.standard", 150, 600, 5, false); preset("settingsView.hd", 200, 1200, 10, false); preset("settingsView.ultra", 300, 2400, 20, true) }
            }
            Section(lang.localized("settingsView.about")) {
                HStack { Text(lang.localized("settingsView.nativeVersion")); Spacer(); Text(AppInfo.displayVersion).monospacedDigit().foregroundColor(ThemeColors.textMuted) }
                Link(lang.localized("settingsView.githubRepo"), destination: AppInfo.repositoryURL).foregroundColor(ThemeColors.pickerAccent)
            }
        }
        .formStyle(.grouped).frame(width: 440, height: 520).navigationTitle(lang.localized("settings.title"))
        .tint(ThemeColors.pickerAccent).preferredColorScheme(theme.isDarkMode ? .dark : .light)
        .onAppear { useCustomOutput = appState.settings.outputDirectory != nil }
        .onChange(of: appState.settings.outputDirectory) { useCustomOutput = $0 != nil }
        .onChange(of: useCustomOutput) { if !$0 { appState.settings.outputDirectory = nil } else if appState.settings.outputDirectory == nil { appState.chooseOutputDirectory() } }
    }

    private func dpiRow(_ label: String, _ val: Int, in range: ClosedRange<Double>, disabled: Bool = false, set: @escaping (Double) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack { Text(label); Spacer(); Text("\(val) DPI").font(.caption).monospacedDigit().foregroundColor(ThemeColors.textSecondary) }
            Slider(value: Binding(get: { Double(val) }, set: set), in: range).controlSize(.small).disabled(disabled)
        }
    }
    private func preset(_ key: String, _ lo: Int, _ hi: Int, _ mb: Double, _ qf: Bool) -> some View {
        Button(lang.localized(key)) { appState.settings.maxDPI = hi; appState.settings.minDPI = lo; appState.settings.maxSizeMB = mb; appState.settings.qualityFirst = qf }.frame(maxWidth: .infinity)
    }
}
