import SwiftUI
import AppKit

/// Theme-unified macOS Settings view aligned with MainView's warm espresso / paper + golden palette.
struct SettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var outputPath = ""
    @State private var useCustomOutput = false

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        ScrollView {
            VStack(spacing: 14) {
                card(lang.localized("settingsView.outputSettings")) {
                    Toggle(lang.localized("settingsView.useCustomOutput"), isOn: $useCustomOutput)
                        .font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                    if useCustomOutput {
                        HStack(spacing: 8) {
                            TextField(lang.localized("settingsView.outputDirectory"), text: $outputPath)
                                .textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                                .padding(.horizontal, 8).padding(.vertical, 6)
                                .background(ThemeColors.backgroundInput).cornerRadius(6)
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeColors.borderNormal, lineWidth: 1))
                                .onSubmit(applyOutputPath)
                            Button(lang.localized("settingsView.selectDirectory"), action: selectOutputDirectory)
                                .buttonStyle(PressScaleButtonStyle())
                                .font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textPrimary)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(ThemeColors.surfaceHover).cornerRadius(6)
                        }
                    } else {
                        Text(lang.localized("settingsView.outputToSource")).font(.system(size: 11)).foregroundColor(ThemeColors.textMuted)
                    }
                }

                card(lang.localized("settingsView.qualitySettings")) {
                    Picker(lang.localized("settingsView.outputMode"), selection: $appState.settings.qualityFirst) {
                        Text(lang.localized("settings.qualityFirst")).tag(true)
                        Text(lang.localized("settings.sizeLimit")).tag(false)
                    }.pickerStyle(.segmented).labelsHidden()

                    if !appState.settings.qualityFirst {
                        HStack {
                            Text(lang.localized("settingsView.maxFileSize")).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                            Spacer()
                            CompactNumericField(value: $appState.settings.maxSizeMB, format: ConversionSettings.formatSizeMB, parse: { Double($0).flatMap { $0.isFinite ? ConversionSettings.clampSizeMB($0) : nil } }).frame(width: 68, height: 26)
                            Text(lang.localized("settings.mb")).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text(lang.localized("settings.calculationMode")).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textSecondary)
                            Picker(lang.localized("settings.calculationMode"), selection: $appState.settings.sizeCalculationMode) {
                                Text(lang.localized("settings.size.safeHint")).tag(ConversionSettings.SizeCalculationMode.safe)
                                Text(lang.localized("settings.size.aggressiveHint")).tag(ConversionSettings.SizeCalculationMode.aggressive)
                            }.pickerStyle(.segmented).labelsHidden()
                            if appState.settings.sizeCalculationMode == .aggressive {
                                Text(lang.localized("settings.size.warning")).font(.system(size: 11)).foregroundColor(ThemeColors.statusTextProgress)
                            }
                        }
                    }

                    dpiSlider(label: lang.localized("settingsView.maxDPI"), valueText: "\(appState.settings.maxDPI)") {
                        Slider(value: Binding(get: { Double(appState.settings.maxDPI) }, set: { v in
                            let dpi = ConversionSettings.clampDPI(Int((v / 10).rounded()) * 10); appState.settings.maxDPI = dpi
                            if !appState.settings.qualityFirst && appState.settings.minDPI > dpi { appState.settings.minDPI = dpi }
                        }), in: Double(ConversionSettings.minAllowedDPI)...Double(ConversionSettings.maxAllowedDPI))
                    }

                    if !appState.settings.qualityFirst {
                        dpiSlider(label: lang.localized("settingsView.minDPI"), valueText: "\(appState.settings.effectiveMinDPI)") {
                            Slider(value: Binding(get: { Double(appState.settings.effectiveMinDPI) }, set: {
                                appState.settings.minDPI = min(ConversionSettings.clampDPI(Int(($0 / 10).rounded()) * 10), appState.settings.maxDPI)
                            }), in: Double(ConversionSettings.minAllowedDPI)...Double(max(ConversionSettings.minAllowedDPI + 1, appState.settings.maxDPI)))
                                .disabled(appState.settings.maxDPI <= ConversionSettings.minAllowedDPI)
                        }
                    }

                    Toggle(lang.localized("settings.transparentHint"), isOn: $appState.settings.transparentBackground)
                        .font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)

                    HStack(spacing: 8) {
                        Text(lang.localized("settings.pages")).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                        Spacer()
                        TextField(lang.localized("settings.pagesPlaceholder"), text: $appState.settings.pageRange)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12).monospacedDigit()).foregroundColor(ThemeColors.textPrimary)
                            .padding(.horizontal, 8).padding(.vertical, 5).frame(width: 150)
                            .background(ThemeColors.backgroundInput).cornerRadius(6)
                            .overlay(RoundedRectangle(cornerRadius: 6).stroke(
                                PageRangeParser.isValidSyntax(appState.settings.pageRange) ? ThemeColors.borderNormal : ThemeColors.error,
                                lineWidth: 1
                            ))
                    }
                }

                card(lang.localized("settingsView.presets")) {
                    HStack(spacing: 8) {
                        preset("settingsView.standard", minDPI: 150, maxDPI: 600, sizeMB: 5, qualityFirst: false)
                        preset("settingsView.hd", minDPI: 200, maxDPI: 1200, sizeMB: 10, qualityFirst: false)
                        preset("settingsView.ultra", minDPI: 300, maxDPI: 2400, sizeMB: 20, qualityFirst: true)
                    }
                }

                card(lang.localized("settingsView.about")) {
                    HStack {
                        Text(lang.localized("settingsView.nativeVersion")).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                        Spacer()
                        Text(AppInfo.displayVersion).font(.system(size: 12).monospacedDigit()).foregroundColor(ThemeColors.textMuted)
                    }
                    Link(lang.localized("settingsView.githubRepo"), destination: AppInfo.repositoryURL)
                        .font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.pickerAccent)
                }
            }
            .padding(16)
        }
        .frame(width: 440, height: 520)
        .navigationTitle(lang.localized("settings.title"))
        .background(ThemeColors.backgroundPrimary)
        .tint(ThemeColors.pickerAccent)
        .preferredColorScheme(theme.isDarkMode ? .dark : .light)
        .onAppear { syncOutputState() }
        .onChange(of: appState.settings.outputDirectory) { _ in syncOutputState() }
        .onChange(of: useCustomOutput) { if $0 { applyOutputPath() } else { appState.settings.outputDirectory = nil } }
    }

    private func card<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(ThemeColors.textMuted)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(ThemeColors.backgroundSecondary).cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeColors.borderSubtle, lineWidth: 1))
    }

    private func dpiSlider<S: View>(label: String, valueText: String, @ViewBuilder slider: () -> S) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                Spacer()
                Text("\(valueText) DPI").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(ThemeColors.textSecondary)
            }
            slider().controlSize(.small)
        }
    }

    private func syncOutputState() {
        if let d = appState.settings.outputDirectory { outputPath = d.path; useCustomOutput = true }
        else { outputPath = ""; useCustomOutput = false }
    }

    private func applyOutputPath() {
        let trimmed = outputPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { appState.settings.outputDirectory = nil; return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        outputPath = expanded; appState.settings.outputDirectory = URL(fileURLWithPath: expanded, isDirectory: true)
    }

    private func selectOutputDirectory() {
        appState.chooseOutputDirectory()
        syncOutputState()
    }

    private func preset(_ key: String, minDPI: Int, maxDPI: Int, sizeMB: Double, qualityFirst: Bool) -> some View {
        Button {
            appState.settings.maxDPI = maxDPI; appState.settings.minDPI = minDPI
            appState.settings.maxSizeMB = sizeMB; appState.settings.qualityFirst = qualityFirst
        } label: {
            Text(lang.localized(key)).font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textPrimary)
                .frame(maxWidth: .infinity).padding(.vertical, 6)
                .background(ThemeColors.backgroundInput).cornerRadius(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeColors.borderNormal, lineWidth: 1))
        }.buttonStyle(PressScaleButtonStyle())
    }
}
