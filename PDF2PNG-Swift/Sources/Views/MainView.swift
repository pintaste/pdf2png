import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isListDropTargeted = false
    @State private var isDropZoneHovered = false
    @State private var isDropZoneTargeted = false
    @State private var isSettingsExpanded = false

    private let panelSpring = Animation.spring(response: 0.24, dampingFraction: 0.92)

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        ZStack(alignment: .bottom) {
            Group {
                if appState.pendingFiles.isEmpty && appState.tasks.isEmpty { emptyStateView } else { workingStateView }
            }
            if let toast = appState.toastMessage {
                Text(toast)
                    .font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textPrimary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ThemeColors.backgroundSecondary).cornerRadius(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeColors.borderNormal, lineWidth: 1))
                    .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
                    .padding(.bottom, 56)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .preferredColorScheme(theme.isDarkMode ? .dark : .light)
        .background(ThemeColors.backgroundPrimary)
        .ignoresSafeArea(.container, edges: .top)
        .background(BorderlessWindowConfigurator())
        .fileImporter(isPresented: $appState.showFilePicker, allowedContentTypes: [.pdf, .folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { appState.addFiles(urls) }
            else if case .failure(let err) = result { appState.showError(err.localizedDescription) }
        }
        .sheet(isPresented: Binding(get: { appState.passwordPromptTaskID != nil }, set: { if !$0 { appState.cancelPasswordPrompt() } })) {
            if let taskID = appState.passwordPromptTaskID {
                PasswordPromptSheet(
                    fileName: appState.passwordPromptFileName,
                    isWrongAttempt: appState.passwordPromptWrongAttempt,
                    onUnlock: { appState.submitPassword($0, for: taskID) },
                    onCancel: { appState.cancelPasswordPrompt() }
                )
                .preferredColorScheme(theme.isDarkMode ? .dark : .light)
            }
        }
        .alert(lang.localized("error.title"), isPresented: $appState.showError) {
            Button(lang.localized("error.ok"), role: .cancel) {}
        } message: { Text(appState.errorMessage ?? lang.localized("error.unknown")) }
        .alert(lang.localized("overwrite.title"), isPresented: $appState.showOverwriteConfirm) {
            Button(lang.localized("overwrite.cancel"), role: .cancel) { appState.cancelOverwriteConfirm() }
            Button(lang.localized("overwrite.confirm"), role: .destructive) { appState.confirmOverwriteAndConvert() }
        } message: { Text(lang.format("overwrite.message", appState.filesToOverwrite.joined(separator: "\n"))) }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 12) {
                HStack { MacControlButtons(onBeforeClose: appState.cancelConversion); Spacer(); toolbarControls }
                Text(lang.localized("app.title"))
                    .font(.system(size: 22, weight: .medium)).tracking(4).foregroundColor(ThemeColors.textPrimary)
                Text(lang.localized("app.subtitle"))
                    .font(.system(size: 12, weight: .regular)).foregroundColor(ThemeColors.textSecondary)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, isSettingsExpanded ? 10 : 18)

            if isSettingsExpanded { settingsPanel.clipped() }

            Button(action: { appState.showFilePicker = true }) {
                ZStack {
                    Rectangle().fill(isDropZoneTargeted ? ThemeColors.accentHover : ThemeColors.accent)
                    if isDropZoneHovered && !isDropZoneTargeted { Rectangle().fill(Color.white.opacity(0.12)) }
                    if isDropZoneTargeted {
                        RoundedRectangle(cornerRadius: 10)
                            .strokeBorder(ThemeColors.onAccent.opacity(0.55), style: StrokeStyle(lineWidth: 2, dash: [6, 5]))
                            .padding(12)
                    }
                    Image(systemName: isDropZoneTargeted ? "arrow.down.doc.fill" : (isDropZoneHovered ? "plus" : "arrow.down"))
                        .font(.system(size: isDropZoneTargeted ? 44 : (isDropZoneHovered ? 46 : 38), weight: .light))
                        .foregroundColor(ThemeColors.onAccent)
                        .scaleEffect(isDropZoneTargeted ? 1.06 : 1.0)
                        .animation(panelSpring, value: isDropZoneTargeted)
                }
                .frame(maxWidth: .infinity, minHeight: isSettingsExpanded ? 112 : 164, maxHeight: isSettingsExpanded ? 136 : 196)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { h in withAnimation(.easeOut(duration: 0.14)) { isDropZoneHovered = h } }
            .onDrop(of: PDFDropHelper.acceptedTypes, isTargeted: $isDropZoneTargeted) {
                PDFDropHelper.handleDrop(providers: $0, onURLs: appState.addFiles)
            }

            VStack(spacing: 4) {
                Text(lang.localized(isDropZoneTargeted ? "app.dropRelease" : "app.dropHint1"))
                    .font(.system(size: 13, weight: isDropZoneTargeted ? .medium : .regular)).foregroundColor(ThemeColors.textPrimary)
                if !isDropZoneTargeted {
                    Text(lang.localized("app.dropHint2")).font(.system(size: 12)).foregroundColor(ThemeColors.textMuted)
                }
            }
            .padding(.horizontal, 16).padding(.top, isSettingsExpanded ? 12 : 18).padding(.bottom, 12)

            Spacer(minLength: 4)

            // Current mode pill lets users verify or toggle settings before dropping files (hidden while panel is open)
            if !isSettingsExpanded {
                Button { withAnimation(panelSpring) { isSettingsExpanded.toggle() } } label: {
                    HStack(spacing: 6) {
                        Text(currentModeSummary).font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(ThemeColors.textSecondary)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundColor(ThemeColors.textMuted)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(ThemeColors.backgroundSecondary).cornerRadius(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(ThemeColors.borderSubtle, lineWidth: 1))
                }
                .buttonStyle(PressScaleButtonStyle())
                .padding(.bottom, 16)
            }
        }
    }

    // MARK: - Working State

    private var workingStateView: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    MacControlButtons(onBeforeClose: appState.cancelConversion)
                    Text(lang.localized("titleBar.title")).font(.system(size: 13, weight: .semibold)).foregroundColor(ThemeColors.textPrimary)
                    Spacer()
                    toolbarControls
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1)
            }
            if isSettingsExpanded { settingsPanel.clipped() }
            fileListView
            outputDestinationBar
            bottomBar
        }
    }

    @ViewBuilder private var toolbarControls: some View {
        IconToggleButton(systemName: "globe", fontSize: 13, helpText: lang.localized(lang.isChinese ? "language.switchToEnglish" : "language.switchToChinese"), action: lang.toggleLanguage)
        IconToggleButton(systemName: theme.isDarkMode ? "sun.max.fill" : "moon.fill", helpText: lang.localized(theme.isDarkMode ? "theme.switchToLight" : "theme.switchToDark")) {
            withAnimation(.easeOut(duration: 0.18)) { theme.toggleTheme() }
        }
        IconToggleButton(systemName: "gearshape.fill", rotation: isSettingsExpanded ? 90 : 0, active: isSettingsExpanded, helpText: lang.localized(isSettingsExpanded ? "theme.collapse" : "theme.expand")) {
            withAnimation(panelSpring) { isSettingsExpanded.toggle() }
        }
    }

    // MARK: - Settings Panel (Proposal D: Recessed Segmented + Isomorphic Slider + Ink-Inverted Presets)

    private var settingsPanel: some View {
        VStack(spacing: 10) {
            // Row 1: Proper recessed trough + elevated active thumb
            HStack(spacing: 2) {
                modeChip(lang.localized("settings.qualityFirst"), active: appState.settings.qualityFirst) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    appState.settings.qualityFirst = true
                }
                modeChip(lang.localized("settings.sizeLimit"), active: !appState.settings.qualityFirst) {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    appState.settings.qualityFirst = false
                }
            }
            .padding(2.5)
            .background(ThemeColors.controlTrough).cornerRadius(8)

            // Row 2 & 3: Isomorphic smooth slider + integrated unit box + restrained ink-inverted presets
            if appState.settings.qualityFirst {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Slider(value: Binding(get: { Double(appState.settings.maxDPI) }, set: { v in
                            appState.settings.maxDPI = ConversionSettings.clampDPI(Int((v / 10).rounded()) * 10)
                        }), in: Double(ConversionSettings.minAllowedDPI)...Double(ConversionSettings.maxAllowedDPI))
                            .controlSize(.small).tint(ThemeColors.pickerAccent)
                        CompactNumericField(
                            value: $appState.settings.maxDPI,
                            unit: lang.localized("settings.dpi"),
                            format: { "\($0)" },
                            parse: { Int($0).map(ConversionSettings.clampDPI) }
                        ).frame(width: 82, height: 28)
                    }
                    HStack(spacing: 6) {
                        ForEach([150, 300, 600, 1200, 2400], id: \.self) { dpi in
                            presetChip("\(dpi)", active: appState.settings.maxDPI == dpi) {
                                NSApp.keyWindow?.makeFirstResponder(nil)
                                appState.settings.maxDPI = dpi
                            }
                        }
                    }
                }
            } else {
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        Slider(value: Binding(
                            get: { min(20.0, max(1.0, appState.settings.maxSizeMB)) },
                            set: { v in appState.settings.maxSizeMB = ConversionSettings.clampSizeMB((v * 2).rounded() / 2) }
                        ), in: 1.0...20.0)
                            .controlSize(.small).tint(ThemeColors.pickerAccent)
                        CompactNumericField(
                            value: $appState.settings.maxSizeMB,
                            unit: lang.localized("settings.mb"),
                            format: ConversionSettings.formatSizeMB,
                            parse: { Double($0).flatMap { $0.isFinite ? ConversionSettings.clampSizeMB($0) : nil } }
                        ).frame(width: 82, height: 28)
                    }
                    HStack(spacing: 6) {
                        ForEach([1.0, 2.0, 5.0, 10.0], id: \.self) { mb in
                            presetChip("\(ConversionSettings.formatSizeMB(mb)) MB", active: abs(appState.settings.maxSizeMB - mb) < 0.001) {
                                NSApp.keyWindow?.makeFirstResponder(nil)
                                appState.settings.maxSizeMB = mb
                            }
                        }
                    }
                }
            }

            // Row 4: Uniform 28pt utility row (Pages + Ink-inverted Transparent toggle)
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Text(lang.localized("settings.pages"))
                        .font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted)
                    TextField(lang.localized("settings.pagesPlaceholder"), text: $appState.settings.pageRange)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, weight: .medium).monospacedDigit()).foregroundColor(ThemeColors.textPrimary)
                    if !appState.settings.pageRange.isEmpty {
                        Button { appState.settings.pageRange = "" } label: {
                            Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundColor(ThemeColors.textMuted)
                        }.buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10).frame(height: 28)
                .background(ThemeColors.controlElevated).cornerRadius(8)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                    PageRangeParser.isValidSyntax(appState.settings.pageRange) ? ThemeColors.borderSubtle : ThemeColors.error,
                    lineWidth: 1
                ))

                Button {
                    NSApp.keyWindow?.makeFirstResponder(nil)
                    appState.settings.transparentBackground.toggle()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "checkerboard.rectangle").font(.system(size: 11))
                        Text(lang.localized("settings.transparent")).font(.system(size: 11, weight: appState.settings.transparentBackground ? .semibold : .medium))
                    }
                    .foregroundColor(appState.settings.transparentBackground ? ThemeColors.inkActiveFg : ThemeColors.textSecondary)
                    .padding(.horizontal, 10).frame(height: 28)
                    .background(appState.settings.transparentBackground ? ThemeColors.inkActiveBg : ThemeColors.controlElevated)
                    .cornerRadius(8)
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(
                        appState.settings.transparentBackground ? ThemeColors.inkActiveBg : ThemeColors.borderSubtle,
                        lineWidth: 1
                    ))
                }
                .buttonStyle(PressScaleButtonStyle())
                .help(lang.localized("settings.transparentHint"))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(ThemeColors.backgroundSecondary.opacity(0.45))
        .overlay(Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1), alignment: .bottom)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private func modeChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundColor(active ? ThemeColors.textPrimary : ThemeColors.textSecondary)
                .frame(maxWidth: .infinity).padding(.vertical, 5)
                .background(active ? ThemeColors.controlElevated : .clear).cornerRadius(6)
                .shadow(color: active ? Color.black.opacity(theme.isDarkMode ? 0.35 : 0.10) : .clear, radius: 2, y: 1)
        }.buttonStyle(PressScaleButtonStyle())
    }

    private func presetChip(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 11, weight: active ? .semibold : .medium).monospacedDigit())
                .foregroundColor(active ? ThemeColors.inkActiveFg : ThemeColors.textSecondary)
                .frame(maxWidth: .infinity).padding(.vertical, 5)
                .background(active ? ThemeColors.inkActiveBg : ThemeColors.controlElevated).cornerRadius(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? ThemeColors.inkActiveBg : ThemeColors.borderSubtle, lineWidth: 1))
        }.buttonStyle(PressScaleButtonStyle())
    }

    // MARK: - File List & Output Bar

    private var modeExtrasSuffix: String {
        var parts: [String] = []
        let pr = appState.settings.pageRange.trimmingCharacters(in: .whitespacesAndNewlines)
        if !pr.isEmpty { parts.append("p.\(pr)") }
        if appState.settings.transparentBackground { parts.append("α") }
        return parts.isEmpty ? "" : " · " + parts.joined(separator: " · ")
    }

    private var currentModeSummary: String {
        let base = appState.settings.qualityFirst
            ? "\(lang.localized("settings.qualityFirst")) · \(appState.settings.maxDPI) \(lang.localized("settings.dpi"))"
            : "\(lang.localized("settings.sizeLimit")) · \(appState.settings.formattedMaxSizeMB) \(lang.localized("settings.mb"))"
        return base + modeExtrasSuffix
    }

    private var headerRightSummary: String {
        if appState.isConverting {
            return lang.format("status.batchProgress", appState.completedTaskCount, appState.tasks.count)
        }
        let count = appState.pendingFiles.count + appState.tasks.count
        let mode = (appState.settings.qualityFirst
            ? "\(appState.settings.maxDPI) \(lang.localized("settings.dpi"))"
            : "\(appState.settings.formattedMaxSizeMB) \(lang.localized("settings.mb"))") + modeExtrasSuffix
        return lang.format("fileList.summary", count, mode)
    }

    private var fileListView: some View {
        VStack(spacing: 0) {
            HStack {
                Text(lang.localized("fileList.title")).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted)
                Spacer()
                Text(headerRightSummary).font(.system(size: 11).monospacedDigit()).foregroundColor(ThemeColors.textMuted)
            }
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)

            ScrollView {
                LazyVStack(spacing: 6) {
                    ForEach(appState.pendingFiles) { f in
                        FileItemView(url: f.url, fileSizeFormatted: f.fileSizeFormatted, status: nil, onRemove: { appState.removeFile(f.url) }, onReveal: nil, onCopy: nil, onRetry: nil)
                    }
                    ForEach(appState.tasks) { t in
                        let locked = appState.passwordRequiredTaskIDs.contains(t.id)
                        FileItemView(
                            url: t.sourceURL,
                            fileSizeFormatted: t.fileSizeFormatted,
                            status: t.status,
                            onRemove: nil,
                            onReveal: { appState.revealInFinder($0) },
                            onCopy: { appState.copyImageToClipboard($0) },
                            onRetry: { locked ? appState.promptPassword(for: t.id) : appState.retryTask(t.id) },
                            needsPassword: locked
                        )
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 12)
            }
        }
        .background(ThemeColors.backgroundPrimary)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(ThemeColors.accent, style: StrokeStyle(lineWidth: isListDropTargeted ? 2 : 0, dash: [6, 4]))
                .padding(6)
        )
        .onDrop(of: PDFDropHelper.acceptedTypes, isTargeted: $isListDropTargeted) {
            PDFDropHelper.handleDrop(providers: $0, onURLs: appState.addFiles)
        }
    }

    private var outputDestinationBar: some View {
        HStack(spacing: 8) {
            Menu {
                Button { appState.settings.outputDirectory = nil } label: {
                    if appState.settings.outputDirectory == nil { Label(lang.localized("output.sameAsSource"), systemImage: "checkmark") }
                    else { Text(lang.localized("output.sameAsSource")) }
                }
                Button(lang.localized("output.chooseFolder"), action: appState.chooseOutputDirectory)
                if let dir = appState.settings.outputDirectory {
                    Divider()
                    Button(lang.localized("action.revealInFinder")) { appState.revealInFinder([dir]) }
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder").font(.system(size: 11)).foregroundColor(ThemeColors.pickerAccent)
                    Text("\(lang.localized("output.label")): \(appState.outputDirectoryLabel)")
                        .font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textSecondary).lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .medium)).foregroundColor(ThemeColors.textMuted)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(ThemeColors.backgroundSecondary).cornerRadius(6)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeColors.borderSubtle, lineWidth: 1))
            }
            .menuStyle(.borderlessButton).disabled(appState.isConverting)
        }
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
        .overlay(Rectangle().fill(ThemeColors.borderSubtle).frame(height: 1), alignment: .top)
    }

    // MARK: - Bottom Bar

    private var bottomBar: some View {
        HStack(spacing: 8) {
            barButton(lang.localized("button.add"), disabled: appState.isConverting) { appState.showFilePicker = true }
            barButton(lang.localized("button.clear"), disabled: appState.isConverting, action: appState.clearFiles)
            Spacer()
            if !appState.isConverting && !appState.completedOutputURLs.isEmpty {
                barButton(lang.localized("output.openFolder"), disabled: false) { appState.revealInFinder(appState.completedOutputURLs) }
            }
            if appState.isConverting {
                barButton(lang.localized("button.cancel"), filled: true, disabled: false, action: appState.cancelConversion)
            } else {
                primaryActionButton
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private var primaryActionButton: some View {
        let titleKey: String = if !appState.pendingFiles.isEmpty { "button.startConvert" }
            else if appState.hasFailedOrCancelledTasks { "action.retryFailed" }
            else if appState.hasRestartableTasks { "button.restart" }
            else { "button.startConvert" }

        return Button {
            if !appState.pendingFiles.isEmpty { appState.startDirectConversion() }
            else if appState.hasFailedOrCancelledTasks { appState.retryFailedTasks() }
            else if appState.hasRestartableTasks { appState.restartConversion() }
        } label: {
            Text(lang.localized(titleKey))
                .font(.system(size: 12, weight: .semibold)).foregroundColor(ThemeColors.onAccent)
                .padding(.horizontal, 14).frame(height: 30)
                .background(appState.canStartConversion ? ThemeColors.accent : ThemeColors.accent.opacity(0.45))
                .cornerRadius(7)
        }
        .buttonStyle(PressScaleButtonStyle()).disabled(!appState.canStartConversion)
    }

    private func barButton(_ title: String, filled: Bool = false, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textSecondary)
                .padding(.horizontal, 10).frame(height: 30)
                .background(filled ? ThemeColors.backgroundSecondary : .clear).cornerRadius(7)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(ThemeColors.borderNormal, lineWidth: 1))
        }
        .buttonStyle(PressScaleButtonStyle()).disabled(disabled).opacity(disabled ? 0.5 : 1)
    }
}
