import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isListDropTargeted = false; @State private var isDropZoneHovered = false
    @State private var isDropZoneTargeted = false; @State private var isSettingsExpanded = false
    private let panelSpring = Animation.spring(response: 0.24, dampingFraction: 0.92)
    private var isEmpty: Bool { appState.pendingFiles.isEmpty && appState.tasks.isEmpty }

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                headerBar
                if isSettingsExpanded { settingsPanel.clipped() }
                if isEmpty { emptyContent } else { fileListView; outputDestinationBar; bottomBar }
            }
            if let toast = appState.toastMessage {
                Text(toast).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textPrimary)
                    .padding(.horizontal, 12).padding(.vertical, 6).roundedSurface(ThemeColors.backgroundSecondary, border: ThemeColors.borderNormal)
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3).padding(.bottom, 56).transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(theme.isDarkMode ? .dark : .light).background(ThemeColors.backgroundPrimary)
        .ignoresSafeArea(.container, edges: .top).background(BorderlessWindowConfigurator())
        .fileImporter(isPresented: $appState.showFilePicker, allowedContentTypes: [.pdf, .folder], allowsMultipleSelection: true) {
            if case .success(let urls) = $0 { appState.addFiles(urls) } else if case .failure(let e) = $0 { appState.showError(e.localizedDescription) }
        }
        .sheet(isPresented: Binding(get: { appState.passwordPromptTaskID != nil }, set: { if !$0 { appState.cancelPasswordPrompt() } })) {
            if let id = appState.passwordPromptTaskID {
                PasswordPromptSheet(fileName: appState.passwordPromptFileName, isWrongAttempt: appState.passwordPromptWrongAttempt, onUnlock: { appState.submitPassword($0, for: id) }, onCancel: appState.cancelPasswordPrompt)
                    .preferredColorScheme(theme.isDarkMode ? .dark : .light)
            }
        }
        .alert(lang.localized("error.title"), isPresented: $appState.showError) { Button(lang.localized("error.ok"), role: .cancel) {} } message: { Text(appState.errorMessage ?? lang.localized("error.unknown")) }
        .alert(lang.localized("overwrite.title"), isPresented: $appState.showOverwriteConfirm) {
            Button(lang.localized("overwrite.cancel"), role: .cancel, action: appState.cancelOverwriteConfirm)
            Button(lang.localized("overwrite.confirm"), role: .destructive, action: appState.confirmOverwriteAndConvert)
        } message: { Text(lang.format("overwrite.message", appState.filesToOverwrite.joined(separator: "\n"))) }
    }

    private var headerBar: some View {
        VStack(spacing: isEmpty ? 12 : 0) {
            HStack(spacing: 8) {
                MacControlButtons(onBeforeClose: appState.cancelConversion)
                if !isEmpty { Text(lang.localized("titleBar.title")).font(.system(size: 13, weight: .semibold)).foregroundColor(ThemeColors.textPrimary) }
                Spacer()
                IconToggleButton(systemName: "globe", fontSize: 13, helpText: lang.localized(lang.isChinese ? "language.switchToEnglish" : "language.switchToChinese"), action: lang.toggleLanguage)
                IconToggleButton(systemName: theme.isDarkMode ? "sun.max.fill" : "moon.fill", helpText: lang.localized(theme.isDarkMode ? "theme.switchToLight" : "theme.switchToDark")) { withAnimation(.easeOut(duration: 0.18)) { theme.toggleTheme() } }
                IconToggleButton(systemName: "gearshape.fill", rotation: isSettingsExpanded ? 90 : 0, active: isSettingsExpanded, helpText: lang.localized(isSettingsExpanded ? "theme.collapse" : "theme.expand")) { withAnimation(panelSpring) { isSettingsExpanded.toggle() } }
            }.padding(.horizontal, 16).padding(.top, isEmpty ? 12 : 10).padding(.bottom, isEmpty ? 0 : 10)
            if isEmpty {
                Text(lang.localized("app.title")).font(.system(size: 22, weight: .medium)).tracking(4).foregroundColor(ThemeColors.textPrimary)
                Text(lang.localized("app.subtitle")).font(.system(size: 12)).foregroundColor(ThemeColors.textSecondary).padding(.bottom, isSettingsExpanded ? 10 : 18)
            } else {
                Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1)
            }
        }
    }

    private var emptyContent: some View {
        VStack(spacing: 0) {
            Button { appState.showFilePicker = true } label: {
                ZStack {
                    Rectangle().fill(isDropZoneTargeted ? ThemeColors.accentHover : ThemeColors.accent)
                    if isDropZoneHovered && !isDropZoneTargeted { Rectangle().fill(Color.white.opacity(0.12)) }
                    if isDropZoneTargeted { RoundedRectangle(cornerRadius: 10).strokeBorder(ThemeColors.onAccent.opacity(0.55), style: StrokeStyle(lineWidth: 2, dash: [6, 5])).padding(12) }
                    Image(systemName: isDropZoneTargeted ? "arrow.down.doc.fill" : (isDropZoneHovered ? "plus" : "arrow.down"))
                        .font(.system(size: isDropZoneTargeted ? 44 : (isDropZoneHovered ? 46 : 38), weight: .light))
                        .foregroundColor(ThemeColors.onAccent).scaleEffect(isDropZoneTargeted ? 1.06 : 1.0).animation(panelSpring, value: isDropZoneTargeted)
                }.frame(maxWidth: .infinity, minHeight: isSettingsExpanded ? 112 : 164, maxHeight: isSettingsExpanded ? 136 : 196).contentShape(Rectangle())
            }
            .buttonStyle(.plain).onHover { h in withAnimation(.easeOut(duration: 0.14)) { isDropZoneHovered = h } }
            .onDrop(of: PDFDropHelper.acceptedTypes, isTargeted: $isDropZoneTargeted) { PDFDropHelper.handleDrop(providers: $0, onURLs: appState.addFiles) }

            VStack(spacing: 4) {
                Text(lang.localized(isDropZoneTargeted ? "app.dropRelease" : "app.dropHint1")).font(.system(size: 13, weight: isDropZoneTargeted ? .medium : .regular)).foregroundColor(ThemeColors.textPrimary)
                if !isDropZoneTargeted { Text(lang.localized("app.dropHint2")).font(.system(size: 12)).foregroundColor(ThemeColors.textMuted) }
            }.padding(.horizontal, 16).padding(.top, isSettingsExpanded ? 12 : 18).padding(.bottom, 12)
            Spacer(minLength: 4)
            if !isSettingsExpanded {
                Button { withAnimation(panelSpring) { isSettingsExpanded.toggle() } } label: {
                    HStack(spacing: 6) {
                        Text("\(lang.localized(appState.settings.qualityFirst ? "settings.qualityFirst" : "settings.sizeLimit")) · \(modeSpecText)").font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(ThemeColors.textSecondary)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundColor(ThemeColors.textMuted)
                    }.padding(.horizontal, 12).padding(.vertical, 6).roundedSurface(ThemeColors.backgroundSecondary, border: ThemeColors.borderSubtle)
                }.buttonStyle(PressScaleButtonStyle()).padding(.bottom, 16)
            }
        }
    }

    private var settingsPanel: some View {
        let isQ = appState.settings.qualityFirst, alpha = appState.settings.transparentBackground
        return VStack(spacing: 10) {
            HStack(spacing: 2) {
                modeChip(lang.localized("settings.qualityFirst"), active: isQ) { clearFocus(); appState.settings.qualityFirst = true }
                modeChip(lang.localized("settings.sizeLimit"), active: !isQ) { clearFocus(); appState.settings.qualityFirst = false }
            }.padding(2.5).background(ThemeColors.controlTrough).cornerRadius(8)

            VStack(spacing: 8) {
                HStack(spacing: 10) {
                    if isQ {
                        Slider(value: Binding(get: { Double(appState.settings.maxDPI) }, set: { appState.settings.maxDPI = ConversionSettings.clampDPI(Int(($0 / 10).rounded()) * 10) }),
                               in: Double(ConversionSettings.minAllowedDPI)...Double(ConversionSettings.maxAllowedDPI)).controlSize(.small).tint(ThemeColors.pickerAccent)
                        CompactNumericField(value: $appState.settings.maxDPI, unit: lang.localized("settings.dpi"), format: { "\($0)" }, parse: { Int($0).map(ConversionSettings.clampDPI) }).frame(width: 82, height: 28)
                    } else {
                        Slider(value: Binding(get: { min(20, max(1, appState.settings.maxSizeMB)) }, set: { appState.settings.maxSizeMB = ConversionSettings.clampSizeMB(($0 * 2).rounded() / 2) }), in: 1...20).controlSize(.small).tint(ThemeColors.pickerAccent)
                        CompactNumericField(value: $appState.settings.maxSizeMB, unit: lang.localized("settings.mb"), format: ConversionSettings.formatSizeMB, parse: { Double($0).flatMap { $0.isFinite ? ConversionSettings.clampSizeMB($0) : nil } }).frame(width: 82, height: 28)
                    }
                }
                HStack(spacing: 6) {
                    if isQ {
                        ForEach([150, 300, 600, 1200, 2400], id: \.self) { d in presetChip("\(d)", active: appState.settings.maxDPI == d) { clearFocus(); appState.settings.maxDPI = d } }
                    } else {
                        ForEach([1.0, 2.0, 5.0, 10.0], id: \.self) { m in presetChip("\(ConversionSettings.formatSizeMB(m)) MB", active: abs(appState.settings.maxSizeMB - m) < 0.001) { clearFocus(); appState.settings.maxSizeMB = m } }
                    }
                }
            }

            HStack(spacing: 8) {
                PageRangeField(pageRange: $appState.settings.pageRange)
                Button { clearFocus(); appState.settings.transparentBackground.toggle() } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkerboard.rectangle").font(.system(size: 11))
                        Text(lang.localized("settings.transparent")).font(.system(size: 11, weight: alpha ? .semibold : .medium))
                    }.foregroundColor(alpha ? ThemeColors.inkActiveFg : ThemeColors.textSecondary).padding(.horizontal, 10).frame(height: 28)
                    .roundedSurface(alpha ? ThemeColors.inkActiveBg : ThemeColors.controlElevated, border: alpha ? ThemeColors.inkActiveBg : ThemeColors.borderSubtle)
                }.buttonStyle(PressScaleButtonStyle()).help(lang.localized("settings.transparentHint"))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).background(ThemeColors.backgroundSecondary.opacity(0.45))
        .overlay(Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1), alignment: .bottom).transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func clearFocus() { NSApp.keyWindow?.makeFirstResponder(nil) }
    private func modeChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium)).foregroundColor(active ? ThemeColors.textPrimary : ThemeColors.textSecondary)
                .frame(maxWidth: .infinity).padding(.vertical, 5).background(active ? ThemeColors.controlElevated : .clear).cornerRadius(6)
                .shadow(color: active ? Color.black.opacity(theme.isDarkMode ? 0.35 : 0.10) : .clear, radius: 2, y: 1)
        }.buttonStyle(PressScaleButtonStyle())
    }
    private func presetChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium).monospacedDigit()).foregroundColor(active ? ThemeColors.inkActiveFg : ThemeColors.textSecondary)
                .frame(maxWidth: .infinity).padding(.vertical, 5).roundedSurface(active ? ThemeColors.inkActiveBg : ThemeColors.controlElevated, border: active ? ThemeColors.inkActiveBg : ThemeColors.borderSubtle, radius: 6)
        }.buttonStyle(PressScaleButtonStyle())
    }
    private var modeSpecText: String {
        let s = appState.settings, base = s.qualityFirst ? "\(s.maxDPI) \(lang.localized("settings.dpi"))" : "\(s.formattedMaxSizeMB) \(lang.localized("settings.mb"))"
        let pr = s.pageRange.trimmingCharacters(in: .whitespacesAndNewlines)
        return ([base] + (pr.isEmpty ? [] : ["p.\(pr)"]) + (s.transparentBackground ? ["α"] : [])).joined(separator: " · ")
    }

    private var fileListView: some View {
        VStack(spacing: 0) {
            HStack {
                Text(lang.localized("fileList.title")).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted); Spacer()
                Text(appState.isConverting ? lang.format("status.batchProgress", appState.completedTaskCount, appState.tasks.count) : lang.format("fileList.summary", appState.pendingFiles.count + appState.tasks.count, modeSpecText))
                    .font(.system(size: 11).monospacedDigit()).foregroundColor(ThemeColors.textMuted)
            }.padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)
            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(appState.pendingFiles) { f in FileItemView(url: f.url, fileSizeFormatted: f.fileSizeFormatted, status: nil, onRemove: { appState.removeFile(f.url) }, onReveal: nil, onCopy: nil, onRetry: nil) }
                    ForEach(appState.tasks) { t in
                        let locked = appState.passwordRequiredTaskIDs.contains(t.id)
                        FileItemView(url: t.sourceURL, fileSizeFormatted: t.fileSizeFormatted, status: t.status, onRemove: nil, onReveal: appState.revealInFinder, onCopy: { _ = appState.copyImageToClipboard($0) }, onRetry: { locked ? appState.promptPassword(for: t.id) : appState.retryTask(t.id) }, needsPassword: locked)
                    }
                }.padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .background(ThemeColors.backgroundPrimary)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(ThemeColors.accent, style: StrokeStyle(lineWidth: isListDropTargeted ? 2 : 0, dash: [6, 4])).padding(6))
        .onDrop(of: PDFDropHelper.acceptedTypes, isTargeted: $isListDropTargeted) { PDFDropHelper.handleDrop(providers: $0, onURLs: appState.addFiles) }
    }

    private var outputDestinationBar: some View {
        HStack {
            Menu {
                Button { appState.settings.outputDirectory = nil } label: {
                    if appState.settings.outputDirectory == nil { Label(lang.localized("output.sameAsSource"), systemImage: "checkmark") } else { Text(lang.localized("output.sameAsSource")) }
                }
                Button(lang.localized("output.chooseFolder"), action: appState.chooseOutputDirectory)
                if let dir = appState.settings.outputDirectory { Divider(); Button(lang.localized("action.revealInFinder")) { appState.revealInFinder([dir]) } }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 11)).foregroundColor(ThemeColors.pickerAccent)
                    Text("\(lang.localized("output.label")): \(appState.outputDirectoryLabel)").font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textSecondary).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .medium)).foregroundColor(ThemeColors.textMuted)
                }.padding(.horizontal, 10).padding(.vertical, 6).roundedSurface(ThemeColors.backgroundSecondary, border: ThemeColors.borderSubtle, radius: 6)
            }.menuStyle(.borderlessButton).disabled(appState.isConverting)
        }.padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4).overlay(Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1), alignment: .top)
    }

    private var bottomBar: some View {
        HStack(spacing: 8) {
            barButton(lang.localized("button.add"), disabled: appState.isConverting) { appState.showFilePicker = true }
            barButton(lang.localized("button.clear"), disabled: appState.isConverting, action: appState.clearFiles)
            Spacer()
            if !appState.isConverting && !appState.completedOutputURLs.isEmpty { barButton(lang.localized("output.openFolder"), disabled: false) { appState.revealInFinder(appState.completedOutputURLs) } }
            if appState.isConverting { barButton(lang.localized("button.cancel"), filled: true, disabled: false, action: appState.cancelConversion) }
            else {
                let key = !appState.pendingFiles.isEmpty ? "button.startConvert" : (appState.hasFailedOrCancelledTasks ? "action.retryFailed" : (appState.hasRestartableTasks ? "button.restart" : "button.startConvert"))
                Button(action: appState.triggerPrimaryAction) {
                    Text(lang.localized(key)).font(.system(size: 12, weight: .semibold)).foregroundColor(ThemeColors.onAccent)
                        .padding(.horizontal, 14).frame(height: 30).background(appState.canStartConversion ? ThemeColors.accent : ThemeColors.accent.opacity(0.45)).cornerRadius(7)
                }.buttonStyle(PressScaleButtonStyle()).disabled(!appState.canStartConversion)
            }
        }.padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func barButton(_ title: String, filled: Bool = false, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textSecondary)
                .padding(.horizontal, 10).frame(height: 30).roundedSurface(filled ? ThemeColors.backgroundSecondary : .clear, border: ThemeColors.borderNormal, radius: 7)
        }.buttonStyle(PressScaleButtonStyle()).disabled(disabled).opacity(disabled ? 0.5 : 1)
    }
}
