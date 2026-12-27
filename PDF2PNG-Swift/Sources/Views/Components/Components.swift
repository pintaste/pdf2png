import SwiftUI
import AppKit
import UniformTypeIdentifiers

extension View {
    func roundedSurface(_ bg: Color, border: Color, radius: CGFloat = 8, lineWidth: CGFloat = 1) -> some View {
        background(bg).cornerRadius(radius)
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(border, lineWidth: lineWidth))
    }
}

enum PDFDropHelper {
    static let acceptedTypes: [UTType] = [.pdf, .fileURL]
    private final class DropCollector: @unchecked Sendable {
        private let lock = NSLock(); private var urls: [URL?]
        init(count: Int) { urls = Array(repeating: nil, count: count) }
        func set(_ url: URL?, at i: Int) { lock.withLock { urls[i] = url } }
        func results() -> [URL] { lock.withLock { urls.compactMap { $0 } } }
    }

    static func handleDrop(providers: [NSItemProvider], onURLs: @escaping @MainActor ([URL]) -> Void) -> Bool {
        let matched = providers.compactMap { p -> (NSItemProvider, String)? in
            [UTType.fileURL.identifier, UTType.pdf.identifier].first(where: p.hasItemConformingToTypeIdentifier).map { (p, $0) }
        }
        guard !matched.isEmpty else { return false }
        let group = DispatchGroup(), collector = DropCollector(count: matched.count)
        for (idx, (provider, typeID)) in matched.enumerated() {
            group.enter()
            provider.loadItem(forTypeIdentifier: typeID, options: nil) { item, _ in collector.set(extractFileURL(from: item), at: idx); group.leave() }
        }
        group.notify(queue: .main) { let urls = collector.results(); if !urls.isEmpty { Task { @MainActor in onURLs(urls) } } }
        return true
    }

    static func extractFileURL(from item: NSSecureCoding?) -> URL? {
        let raw: URL? = switch item {
        case let u as URL: u
        case let u as NSURL: u as URL
        case let d as Data: URL(dataRepresentation: d, relativeTo: nil)
        case let s as String: URL(fileURLWithPath: s)
        default: nil
        }
        return (raw?.isFileURL == true) ? raw?.standardizedFileURL : nil
    }
}

struct BorderlessWindowConfigurator: NSViewRepresentable {
    var cornerRadius: CGFloat = 12
    func makeNSView(context: Context) -> NSView { HostingView(cornerRadius: cornerRadius) }
    func updateNSView(_ nsView: NSView, context: Context) { (nsView as? HostingView)?.configure() }
    private final class HostingView: NSView {
        let cornerRadius: CGFloat; private weak var configured: NSWindow?
        init(cornerRadius: CGFloat) { self.cornerRadius = cornerRadius; super.init(frame: .zero) }
        @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); configure() }
        func configure() {
            guard let w = window, configured !== w else { return }
            configured = w
            w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
            w.titleVisibility = .hidden; w.titlebarAppearsTransparent = true
            for btn: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] { w.standardWindowButton(btn)?.isHidden = true }
            w.isMovableByWindowBackground = true; w.backgroundColor = .clear; w.isOpaque = false; w.hasShadow = true
            w.contentView?.wantsLayer = true; w.contentView?.layer?.backgroundColor = .clear
            w.contentView?.layer?.cornerRadius = cornerRadius; w.contentView?.layer?.masksToBounds = true
        }
    }
}

struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.9 : 1.0).animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

struct CompactNumericField<Value: Equatable>: View {
    @Binding var value: Value; var unit: String? = nil
    let format: (Value) -> String; let parse: (String) -> Value?
    @ObservedObject private var theme = ThemeManager.shared
    @State private var text = ""; @FocusState private var focused: Bool

    var body: some View {
        let _ = theme.isDarkMode
        HStack(spacing: 4) {
            TextField("", text: $text).textFieldStyle(.plain).multilineTextAlignment(unit == nil ? .center : .trailing)
                .font(.system(size: 12, weight: .semibold).monospacedDigit()).foregroundColor(ThemeColors.textPrimary)
                .focused($focused).onSubmit { commit(); focused = false }
            if let unit { Text(unit).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted) }
        }
        .padding(.horizontal, 8).frame(maxWidth: .infinity, maxHeight: .infinity)
        .roundedSurface(ThemeColors.controlElevated, border: focused ? ThemeColors.accent : ThemeColors.borderNormal, lineWidth: focused ? 1.5 : 1)
        .onAppear { text = format(value) }.onChange(of: value) { if !focused { text = format($0) } }.onChange(of: focused) { if !$0 { commit() } }
    }

    private func commit() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let v = parse(t) { value = v; text = format(v) } else { text = format(value) }
    }
}

struct PageRangeField: View {
    @Binding var pageRange: String; var inlineLabel = true
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        HStack(spacing: 6) {
            if inlineLabel { Text(lang.localized("settings.pages")).font(.system(size: 11, weight: .medium)).foregroundColor(ThemeColors.textMuted) }
            TextField(lang.localized("settings.pagesPlaceholder"), text: $pageRange).textFieldStyle(.plain)
                .font(.system(size: inlineLabel ? 11 : 12, weight: .medium).monospacedDigit()).foregroundColor(ThemeColors.textPrimary)
            if inlineLabel && !pageRange.isEmpty {
                Button { pageRange = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundColor(ThemeColors.textMuted) }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, inlineLabel ? 10 : 8).frame(height: inlineLabel ? 28 : 26)
        .roundedSurface(inlineLabel ? ThemeColors.controlElevated : ThemeColors.backgroundInput,
                        border: PageRangeParser.isValidSyntax(pageRange) ? (inlineLabel ? ThemeColors.borderSubtle : ThemeColors.borderNormal) : ThemeColors.error,
                        radius: inlineLabel ? 8 : 6)
    }
}

struct MacControlButtons: View {
    var onBeforeClose: (() -> Void)?
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isHovering = false
    var body: some View {
        let _ = lang.currentLanguage
        HStack(spacing: 8) {
            dot("#ff5f57", "xmark", "#4d0000", lang.localized("window.close")) {
                onBeforeClose?(); if let w = NSApp.keyWindow ?? NSApp.mainWindow { w.close() } else { NSApp.terminate(nil) }
            }
            dot("#febc2e", "minus", "#5c3b00", lang.localized("window.minimize")) { (NSApp.keyWindow ?? NSApp.mainWindow)?.miniaturize(nil) }
        }.onHover { isHovering = $0 }
    }
    private func dot(_ fill: String, _ glyph: String, _ ink: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Circle().fill(Color(hex: fill)).frame(width: 12, height: 12)
                if isHovering { Image(systemName: glyph).font(.system(size: 7, weight: .bold)).foregroundColor(Color(hex: ink)) }
            }.frame(width: 14, height: 14).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(label)
    }
}

struct IconToggleButton: View {
    let systemName: String; var fontSize: CGFloat = 12; var rotation: Double = 0; var active = false
    let helpText: String; let action: () -> Void
    @ObservedObject private var theme = ThemeManager.shared
    @State private var isHovering = false
    var body: some View {
        let _ = theme.isDarkMode
        Button(action: action) {
            Image(systemName: systemName).font(.system(size: fontSize, weight: .medium))
                .foregroundColor((isHovering || active) ? ThemeColors.pickerAccent : ThemeColors.textSecondary)
                .frame(width: 24, height: 24).background(isHovering ? ThemeColors.surfaceHover : .clear).cornerRadius(6).rotationEffect(.degrees(rotation))
        }.buttonStyle(PressScaleButtonStyle()).onHover { isHovering = $0 }.help(helpText).accessibilityLabel(helpText)
    }
}

struct FileItemView: View {
    let url: URL; let fileSizeFormatted: String; let status: TaskStatus?
    let onRemove: (() -> Void)?; let onReveal: (([URL]) -> Void)?; let onCopy: ((URL) -> Void)?; let onRetry: (() -> Void)?
    var needsPassword = false
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var lang = LanguageManager.shared
    @State private var isHovering = false; @State private var isErrorExpanded = false

    private var completedURLs: [URL]? { if case .completed(let r) = status, !r.outputURLs.isEmpty { return r.outputURLs }; return nil }
    private var dragURL: URL? { completedURLs.map { $0.count == 1 ? $0[0] : $0[0].deletingLastPathComponent() } }
    private var failedMessage: String? { if case .failed(let m) = status { return m }; return nil }

    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        let row = HStack(spacing: 10) {
            Image(systemName: completedURLs != nil ? "photo.fill" : "doc.fill").font(.system(size: 18)).foregroundColor(iconColor).frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent).font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textPrimary).lineLimit(1)
                Text(status?.description ?? fileSizeFormatted).font(.system(size: 11).monospacedDigit()).foregroundColor(statusColor)
                    .lineLimit(isErrorExpanded ? nil : 2).fixedSize(horizontal: false, vertical: isErrorExpanded)
            }.help(failedMessage ?? (completedURLs != nil ? lang.localized("action.revealInFinder") : url.path))
            Spacer(minLength: 4)
            trailingControls
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .roundedSurface(isHovering ? ThemeColors.surfaceHover : ThemeColors.backgroundSecondary, border: isHovering ? ThemeColors.borderNormal : ThemeColors.borderSubtle)
        .contentShape(RoundedRectangle(cornerRadius: 8)).onHover { isHovering = $0 }
        .onTapGesture {
            if let urls = completedURLs { onReveal?(urls) }
            else if failedMessage != nil { withAnimation(.easeOut(duration: 0.16)) { isErrorExpanded.toggle() } }
        }
        if let dragURL { row.onDrag { NSItemProvider(object: dragURL as NSURL) } } else { row }
    }

    @ViewBuilder private var trailingControls: some View {
        if let status {
            switch status {
            case .converting(let p, _, _): ProgressView(value: p).frame(width: 48).tint(ThemeColors.accent)
            case .completed(let r):
                if isHovering, !r.outputURLs.isEmpty {
                    HStack(spacing: 4) {
                        if let onCopy, let first = r.outputURLs.first { rowBtn("doc.on.doc", lang.localized("action.copyImage")) { onCopy(first) } }
                        if let onReveal { rowBtn("folder", lang.localized("action.revealInFinder")) { onReveal(r.outputURLs) } }
                    }
                } else { Image(systemName: "checkmark.circle.fill").font(.system(size: 14)).foregroundColor(ThemeColors.success) }
            case .failed, .cancelled:
                HStack(spacing: 4) {
                    if let onRetry { rowBtn(needsPassword ? "lock.fill" : "arrow.clockwise", lang.localized(needsPassword ? "action.unlock" : "action.retry"), action: onRetry) }
                    Image(systemName: failedMessage != nil ? "exclamationmark.circle.fill" : "xmark.circle.fill").font(.system(size: 14)).foregroundColor(failedMessage != nil ? ThemeColors.error : ThemeColors.textMuted)
                }
            case .pending: EmptyView()
            }
        }
        if let onRemove { rowBtn("xmark", lang.localized("action.remove"), action: onRemove) }
    }

    private func rowBtn(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .semibold)).foregroundColor(ThemeColors.textSecondary)
                .frame(width: 24, height: 24).background(ThemeColors.backgroundPrimary.opacity(0.65)).cornerRadius(6)
        }.buttonStyle(PressScaleButtonStyle()).help(help).accessibilityLabel(help)
    }

    private var iconColor: Color { switch status { case .completed: ThemeColors.statusTextSuccess; case .failed: ThemeColors.statusTextError; default: ThemeColors.fileIcon } }
    private var statusColor: Color {
        switch status {
        case .none, .cancelled: ThemeColors.textMuted; case .pending: ThemeColors.textSecondary
        case .converting: ThemeColors.statusTextProgress; case .completed: ThemeColors.statusTextSuccess; case .failed: ThemeColors.statusTextError
        }
    }
}

struct PasswordPromptSheet: View {
    let fileName: String; let isWrongAttempt: Bool; let onUnlock: (String) -> Void; let onCancel: () -> Void
    @ObservedObject private var theme = ThemeManager.shared; @ObservedObject private var lang = LanguageManager.shared
    @State private var password = ""; @FocusState private var isFocused: Bool
    var body: some View {
        let _ = (theme.isDarkMode, lang.currentLanguage)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.fill").font(.system(size: 16, weight: .semibold)).foregroundColor(ThemeColors.pickerAccent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(lang.localized("password.title")).font(.system(size: 14, weight: .semibold)).foregroundColor(ThemeColors.textPrimary)
                    Text(lang.format("password.message", fileName)).font(.system(size: 11)).foregroundColor(ThemeColors.textSecondary).lineLimit(1)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SecureField(lang.localized("password.placeholder"), text: $password).textFieldStyle(.plain)
                    .font(.system(size: 12)).foregroundColor(ThemeColors.textPrimary).padding(.horizontal, 10).padding(.vertical, 8)
                    .roundedSurface(ThemeColors.backgroundInput, border: isWrongAttempt ? ThemeColors.error : ThemeColors.borderNormal, radius: 7)
                    .focused($isFocused).onSubmit { if !password.isEmpty { onUnlock(password) } }
                if isWrongAttempt { Text(lang.localized("password.wrongHint")).font(.system(size: 11)).foregroundColor(ThemeColors.statusTextError) }
            }
            HStack(spacing: 8) {
                Spacer()
                Button(lang.localized("button.cancel"), action: onCancel).buttonStyle(PressScaleButtonStyle())
                    .font(.system(size: 12, weight: .medium)).foregroundColor(ThemeColors.textSecondary).padding(.horizontal, 12).frame(height: 28)
                    .roundedSurface(.clear, border: ThemeColors.borderNormal, radius: 6).keyboardShortcut(.cancelAction)
                Button(lang.localized("password.unlock")) { onUnlock(password) }.buttonStyle(PressScaleButtonStyle())
                    .font(.system(size: 12, weight: .semibold)).foregroundColor(ThemeColors.onAccent).padding(.horizontal, 14).frame(height: 28)
                    .background(password.isEmpty ? ThemeColors.accent.opacity(0.45) : ThemeColors.accent).cornerRadius(6).disabled(password.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(18).frame(width: 310).background(ThemeColors.backgroundPrimary).onAppear { isFocused = true }
    }
}
