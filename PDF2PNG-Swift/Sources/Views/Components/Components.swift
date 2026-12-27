import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum PDFDropHelper {
    static let acceptedTypes: [UTType] = [.pdf, .fileURL]

    private final class DropCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL?]
        init(count: Int) { self.urls = Array(repeating: nil, count: count) }
        func set(_ url: URL?, at index: Int) { lock.lock(); urls[index] = url; lock.unlock() }
        func results() -> [URL] { lock.lock(); defer { lock.unlock() }; return urls.compactMap { $0 } }
    }

    static func handleDrop(providers: [NSItemProvider], onURLs: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let matched: [(provider: NSItemProvider, typeID: String)] = providers.compactMap { p in
            guard let id = [UTType.fileURL.identifier, UTType.pdf.identifier].first(where: p.hasItemConformingToTypeIdentifier) else { return nil }
            return (p, id)
        }
        guard !matched.isEmpty else { return false }
        let group = DispatchGroup()
        let collector = DropCollector(count: matched.count)
        for (idx, entry) in matched.enumerated() {
            group.enter()
            entry.provider.loadItem(forTypeIdentifier: entry.typeID, options: nil) { item, _ in
                collector.set(extractFileURL(from: item), at: idx)
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = collector.results()
            guard !urls.isEmpty else { return }
            Task { @MainActor in onURLs(urls) }
        }
        return true
    }

    /// Extracts any dropped local file URL so AppState can filter PDFs and surface skipped-file feedback.
    static func extractFileURL(from item: NSSecureCoding?) -> URL? {
        let raw: URL? = switch item {
        case let u as URL: u
        case let u as NSURL: u as URL
        case let d as Data: URL(dataRepresentation: d, relativeTo: nil)
        case let s as String: URL(fileURLWithPath: s)
        default: nil
        }
        guard let url = raw, url.isFileURL else { return nil }
        return url.standardizedFileURL
    }

    static func extractPDFURL(from item: NSSecureCoding?) -> URL? {
        guard let url = extractFileURL(from: item), url.pathExtension.lowercased() == "pdf" else { return nil }
        return url
    }
}

struct BorderlessWindowConfigurator: NSViewRepresentable {
    var cornerRadius: CGFloat = 12
    func makeNSView(context: Context) -> NSView { HostingView(cornerRadius: cornerRadius) }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? HostingView)?.configure() }

    private final class HostingView: NSView {
        let cornerRadius: CGFloat
        private weak var configuredWindow: NSWindow?
        init(cornerRadius: CGFloat) { self.cornerRadius = cornerRadius; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); configure() }
        func configure() {
            guard let w = window, configuredWindow !== w else { return }
            configuredWindow = w
            // Keep .titled + .fullSizeContentView so NSWindow.canBecomeKey stays true for TextField focus & shortcuts.
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.standardWindowButton(.closeButton)?.isHidden = true
            w.standardWindowButton(.miniaturizeButton)?.isHidden = true
            w.standardWindowButton(.zoomButton)?.isHidden = true
            w.isMovableByWindowBackground = true; w.backgroundColor = .clear; w.isOpaque = false; w.hasShadow = true
            w.contentView?.wantsLayer = true; w.contentView?.layer?.backgroundColor = .clear
            w.contentView?.layer?.cornerRadius = cornerRadius; w.contentView?.layer?.masksToBounds = true
        }
    }
}

/// Crisp ease-out press feedback (Emil Kowalski motion craft: 120ms, scale 0.97).
struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.9 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Native SwiftUI compact numeric input with tabular digits, optional inline unit, focus ring, clamping, and rollback.
struct CompactNumericField<Value: Equatable>: View {
    @Binding var value: Value
    var unit: String? = nil
    let format: (Value) -> String; let parse: (String) -> Value?
    @ObservedObject private var theme = ThemeManager.shared
    @State private var text = ""; @FocusState private var focused: Bool

    var body: some View {
        let _ = theme.isDarkMode
        HStack(spacing: 4) {
            TextField("", text: $text).textFieldStyle(.plain)
                .multilineTextAlignment(unit == nil ? .center : .trailing)
                .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundColor(ThemeColors.textPrimary)
                .focused($focused)
                .onSubmit { commit(); focused = false }
            if let unit {
                Text(unit).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted)
            }
        }
        .padding(.horizontal, 8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(ThemeColors.controlElevated).cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? ThemeColors.accent : ThemeColors.borderNormal, lineWidth: focused ? 1.5 : 1))
        .onAppear { text = format(value) }
        .onChange(of: value) { if !focused { text = format($0) } }
        .onChange(of: focused) { if !$0 { commit() } }
    }

    private func commit() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsed = parse(trimmed) { value = parsed; text = format(parsed) } else { text = format(value) }
    }
}

/// Accessible macOS traffic-light buttons with authentic hover glyphs (× / −).
struct MacControlButtons: View {
    var onBeforeClose: (() -> Void)?
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isHovering = false

    var body: some View {
        let _ = lang.currentLanguage
        HStack(spacing: 8) {
            dot(fill: "#ff5f57", glyph: "xmark", glyphColor: "#4d0000", label: lang.localized("window.close")) {
                onBeforeClose?()
                if let w = NSApp.keyWindow ?? NSApp.mainWindow { w.close() } else { NSApp.terminate(nil) }
            }
            dot(fill: "#febc2e", glyph: "minus", glyphColor: "#5c3b00", label: lang.localized("window.minimize")) {
                (NSApp.keyWindow ?? NSApp.mainWindow)?.miniaturize(nil)
            }
        }
        .onHover { isHovering = $0 }
    }

    private func dot(fill: String, glyph: String, glyphColor: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color(hex: fill)).frame(width: 12, height: 12)
                if isHovering {
                    Image(systemName: glyph).font(.system(size: 7, weight: .bold)).foregroundColor(Color(hex: glyphColor))
                }
            }
            .frame(width: 14, height: 14).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct IconToggleButton: View {
    let systemName: String
    var fontSize: CGFloat = 12
    var rotation: Double = 0
    var active: Bool = false
    let helpText: String
    let action: () -> Void
    @ObservedObject private var theme = ThemeManager.shared
    @State private var isHovering = false

    var body: some View {
        let _ = theme.isDarkMode
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: fontSize, weight: .medium))
                .foregroundColor((isHovering || active) ? ThemeColors.pickerAccent : ThemeColors.textSecondary)
                .frame(width: 24, height: 24)
                .background(isHovering ? ThemeColors.surfaceHover : .clear).cornerRadius(6)
                .rotationEffect(.degrees(rotation))
        }
        .buttonStyle(PressScaleButtonStyle())
        .onHover { isHovering = $0 }
        .help(helpText)
        .accessibilityLabel(helpText)
    }
}

struct FileItemView: View {
    let url: URL
    let fileSizeFormatted: String
    let status: TaskStatus?
    let onRemove: (() -> Void)?
    let onReveal: (([URL]) -> Void)?
    let onCopy: ((URL) -> Void)?
    let onRetry: (() -> Void)?
    var needsPassword: Bool = false

    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isHovering = false
    @State private var isErrorExpanded = false

    private var completedURLs: [URL]? {
        if case .completed(let r) = status, !r.outputURLs.isEmpty { return r.outputURLs }
        return nil
    }

    private var dragTargetURL: URL? {
        guard let urls = completedURLs else { return nil }
        return urls.count == 1 ? urls[0] : urls[0].deletingLastPathComponent()
    }

    private var failedMessage: String? {
        if case .failed(let msg) = status { return msg }
        return nil
    }

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        let row = HStack(spacing: 10) {
            Image(systemName: completedURLs != nil ? "photo.fill" : "doc.fill")
                .font(.system(size: 18)).foregroundColor(iconColor).frame(width: 22)

            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textPrimary).lineLimit(1)
                Text(status?.description ?? fileSizeFormatted)
                    .font(.system(size: 11).monospacedDigit()).foregroundColor(statusColor)
                    .lineLimit(isErrorExpanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: isErrorExpanded)
            }
            .help(failedMessage ?? (completedURLs != nil ? lang.localized("action.revealInFinder") : url.path))
            Spacer(minLength: 4)
            trailingControls
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(isHovering ? ThemeColors.surfaceHover : ThemeColors.backgroundSecondary)
        .cornerRadius(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(isHovering ? ThemeColors.borderNormal : ThemeColors.borderSubtle, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .onHover { isHovering = $0 }
        .onTapGesture {
            if let urls = completedURLs { onReveal?(urls) }
            else if failedMessage != nil { withAnimation(.easeOut(duration: 0.16)) { isErrorExpanded.toggle() } }
        }

        if let dragURL = dragTargetURL {
            row.onDrag { NSItemProvider(object: dragURL as NSURL) }
        } else {
            row
        }
    }

    @ViewBuilder private var trailingControls: some View {
        if let status {
            switch status {
            case .converting(let p, _, _):
                ProgressView(value: p).frame(width: 48).tint(ThemeColors.accent)
            case .completed(let r):
                if isHovering, !r.outputURLs.isEmpty {
                    HStack(spacing: 4) {
                        if let onCopy, let first = r.outputURLs.first {
                            rowIconButton("doc.on.doc", help: lang.localized("action.copyImage")) { onCopy(first) }
                        }
                        if let onReveal {
                            rowIconButton("folder", help: lang.localized("action.revealInFinder")) { onReveal(r.outputURLs) }
                        }
                    }
                } else {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundColor(ThemeColors.success)
                }
            case .failed, .cancelled:
                HStack(spacing: 4) {
                    if let onRetry {
                        rowIconButton(
                            needsPassword ? "lock.fill" : "arrow.clockwise",
                            help: lang.localized(needsPassword ? "action.unlock" : "action.retry"),
                            action: onRetry
                        )
                    }
                    Image(systemName: failedMessage != nil ? "exclamationmark.circle.fill" : "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundColor(failedMessage != nil ? ThemeColors.error : ThemeColors.textMuted)
                }
            case .pending:
                EmptyView()
            }
        }
        if let onRemove {
            rowIconButton("xmark", help: lang.localized("action.remove"), action: onRemove)
        }
    }

    private func rowIconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundColor(ThemeColors.textSecondary)
                .frame(width: 24, height: 24).background(ThemeColors.backgroundPrimary.opacity(0.65)).cornerRadius(6)
        }
        .buttonStyle(PressScaleButtonStyle()).help(help).accessibilityLabel(help)
    }

    private var iconColor: Color {
        switch status {
        case .completed: ThemeColors.statusTextSuccess
        case .failed: ThemeColors.statusTextError
        default: ThemeColors.fileIcon
        }
    }

    private var statusColor: Color {
        switch status {
        case .none, .cancelled: ThemeColors.textMuted
        case .pending: ThemeColors.textSecondary
        case .converting: ThemeColors.statusTextProgress
        case .completed: ThemeColors.statusTextSuccess
        case .failed: ThemeColors.statusTextError
        }
    }
}

/// Modal unlock prompt for user-password-encrypted PDFs (passwords stay strictly in memory).
struct PasswordPromptSheet: View {
    let fileName: String
    let isWrongAttempt: Bool
    let onUnlock: (String) -> Void
    let onCancel: () -> Void

    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var password = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 16, weight: .semibold)).foregroundColor(ThemeColors.pickerAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(lang.localized("password.title"))
                        .font(.system(size: 14, weight: .semibold)).foregroundColor(ThemeColors.textPrimary)
                    Text(lang.format("password.message", fileName))
                        .font(.system(size: 11)).foregroundColor(ThemeColors.textSecondary).lineLimit(1)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                SecureField(lang.localized("password.placeholder"), text: $password)
                    .textFieldStyle(.plain).font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary)
                    .padding(.horizontal, 10).padding(.vertical, 8)
                    .background(ThemeColors.backgroundInput).cornerRadius(7)
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(isWrongAttempt ? ThemeColors.error : ThemeColors.borderNormal, lineWidth: 1))
                    .focused($isFocused)
                    .onSubmit { if !password.isEmpty { onUnlock(password) } }

                if isWrongAttempt {
                    Text(lang.localized("password.wrongHint"))
                        .font(.system(size: 11)).foregroundColor(ThemeColors.statusTextError)
                }
            }

            HStack(spacing: 8) {
                Spacer()
                Button(lang.localized("button.cancel"), action: onCancel)
                    .buttonStyle(PressScaleButtonStyle())
                    .font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textSecondary)
                    .padding(.horizontal, 12).frame(height: 28)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(ThemeColors.borderNormal, lineWidth: 1))
                    .keyboardShortcut(.cancelAction)

                Button(lang.localized("password.unlock")) { onUnlock(password) }
                    .buttonStyle(PressScaleButtonStyle())
                    .font(.system(size: 12, weight: .semibold)).foregroundColor(ThemeColors.onAccent)
                    .padding(.horizontal, 14).frame(height: 28)
                    .background(password.isEmpty ? ThemeColors.accent.opacity(0.45) : ThemeColors.accent)
                    .cornerRadius(6)
                    .disabled(password.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 310)
        .background(ThemeColors.backgroundPrimary)
        .onAppear { isFocused = true }
    }
}
