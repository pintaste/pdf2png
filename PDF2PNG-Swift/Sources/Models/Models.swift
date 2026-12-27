import Foundation

enum AppInfo {
    static let fallbackVersion = "5.0.0"
    static let repositoryURL = URL(string: "https://github.com/pintaste/pdf2png")!
    static var displayVersion: String {
        let info = Bundle.main.infoDictionary
        if (info?["CFBundleName"] as? String) == "PDF2PNG",
           let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty { return "v\(v)" }
        return "v\(fallbackVersion)"
    }
}

/// Pure parser for 1-based PDF page range expressions ("1, 3-5", "2-", "-3"). Empty means all pages.
enum PageRangeParser {
    enum ParseError: Equatable, Error, Sendable {
        case invalidSyntax(String)
        case outOfBounds(spec: String, pageCount: Int)
    }

    struct Token: Equatable, Sendable { let start: Int; let end: Int? }

    static func parseTokens(_ raw: String) throws -> [Token] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let normalized = trimmed
            .replacingOccurrences(of: "，", with: ",")
            .replacingOccurrences(of: "–", with: "-")
            .replacingOccurrences(of: "—", with: "-")
        let parts = normalized.split(separator: ",", omittingEmptySubsequences: false)
        var tokens: [Token] = []
        for part in parts {
            let tok = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tok.isEmpty else { throw ParseError.invalidSyntax(raw) }
            if tok.contains("-") {
                let bounds = tok.split(separator: "-", omittingEmptySubsequences: false)
                guard bounds.count == 2 else { throw ParseError.invalidSyntax(raw) }
                let lhs = bounds[0].trimmingCharacters(in: .whitespaces)
                let rhs = bounds[1].trimmingCharacters(in: .whitespaces)
                guard !(lhs.isEmpty && rhs.isEmpty) else { throw ParseError.invalidSyntax(raw) }
                let start: Int
                if lhs.isEmpty { start = 1 }
                else if let v = Int(lhs), v >= 1 { start = v }
                else { throw ParseError.invalidSyntax(raw) }
                let end: Int?
                if rhs.isEmpty { end = nil }
                else if let v = Int(rhs), v >= start { end = v }
                else { throw ParseError.invalidSyntax(raw) }
                tokens.append(Token(start: start, end: end))
            } else {
                guard let page = Int(tok), page >= 1 else { throw ParseError.invalidSyntax(raw) }
                tokens.append(Token(start: page, end: page))
            }
        }
        return tokens
    }

    static func isValidSyntax(_ raw: String) -> Bool { (try? parseTokens(raw)) != nil }

    /// Resolves a range spec into sorted, deduplicated 0-based page indices.
    static func resolve(_ raw: String, pageCount: Int) throws -> [Int] {
        guard pageCount > 0 else { throw ParseError.outOfBounds(spec: raw, pageCount: pageCount) }
        let tokens = try parseTokens(raw)
        guard !tokens.isEmpty else { return Array(0..<pageCount) }
        var indices = Set<Int>()
        for token in tokens {
            guard token.start <= pageCount else { throw ParseError.outOfBounds(spec: raw, pageCount: pageCount) }
            let hi = min(token.end ?? pageCount, pageCount)
            for p in token.start...hi { indices.insert(p - 1) }
        }
        guard !indices.isEmpty else { throw ParseError.outOfBounds(spec: raw, pageCount: pageCount) }
        return indices.sorted()
    }
}

/// Safe recursive directory expander for dropped folders (skips symlinks, hidden items, and macOS bundles).
enum PDFFileExpander {
    struct Result: Equatable, Sendable { let pdfURLs: [URL]; let skippedCount: Int; let truncated: Bool }

    static func containsDirectory(_ urls: [URL]) -> Bool {
        urls.contains { url in
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]) else { return false }
            return vals.isDirectory == true && vals.isPackage != true
        }
    }

    static func expand(_ urls: [URL], maxFiles: Int = 500) -> Result {
        let fm = FileManager.default
        let limit = max(1, maxFiles)
        var pdfs: [URL] = [], seenPDFs = Set<URL>(), visitedDirs = Set<String>()
        var skipped = 0, truncated = false

        func recordPDF(_ url: URL) -> Bool {
            let std = url.standardizedFileURL
            if seenPDFs.contains(std) { return true }
            guard pdfs.count < limit else { truncated = true; return false }
            seenPDFs.insert(std); pdfs.append(std)
            return true
        }

        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey])
            if vals?.isDirectory == true && vals?.isPackage != true {
                let canonical = url.resolvingSymlinksInPath().path
                guard visitedDirs.insert(canonical).inserted else { continue }
                let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
                guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                    skipped += 1; continue
                }
                var discovered: [URL] = []
                for case let item as URL in enumerator {
                    let iv = try? item.resourceValues(forKeys: Set(keys))
                    if iv?.isSymbolicLink == true {
                        if iv?.isDirectory == true { enumerator.skipDescendants() }
                        continue
                    }
                    if iv?.isDirectory == true {
                        let subCanon = item.resolvingSymlinksInPath().path
                        if !visitedDirs.insert(subCanon).inserted { enumerator.skipDescendants() }
                        continue
                    }
                    if iv?.isRegularFile == true && item.pathExtension.lowercased() == "pdf" {
                        discovered.append(item.standardizedFileURL)
                    }
                }
                discovered.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                if discovered.isEmpty { skipped += 1; continue }
                for pdf in discovered {
                    if !recordPDF(pdf) { break }
                }
            } else if url.pathExtension.lowercased() == "pdf" {
                _ = recordPDF(url)
            } else {
                skipped += 1
            }
        }
        return Result(pdfURLs: pdfs, skippedCount: skipped, truncated: truncated)
    }
}

struct ConversionSettings: Codable, Equatable, Sendable {
    static let minAllowedDPI = 72, maxAllowedDPI = 2400
    static let minAllowedSizeMB = 0.01, maxAllowedSizeMB = 100.0
    private static let userDefaultsKey = "ConversionSettings"

    enum SizeCalculationMode: String, Codable, CaseIterable, Sendable {
        case safe = "Safe (1000)", aggressive = "Aggressive (1024)"
        var bytesPerMB: Double { self == .safe ? 1_000_000.0 : 1_048_576.0 }
    }

    enum DPIPreset: String, CaseIterable, Identifiable, Sendable {
        case standard = "preset.dpi.standard", high = "preset.dpi.high", ultra = "preset.dpi.ultra", custom = "preset.dpi.custom"
        var id: String { rawValue }
        var maxDPI: Int { switch self { case .standard, .custom: 600; case .high: 1200; case .ultra: 2400 } }
    }

    var maxSizeMB: Double { didSet { maxSizeMB = Self.clampSizeMB(maxSizeMB) } }
    var minDPI: Int { didSet { minDPI = Self.clampDPI(minDPI) } }
    var maxDPI: Int { didSet { maxDPI = Self.clampDPI(maxDPI) } }
    var qualityFirst: Bool
    var sizeCalculationMode: SizeCalculationMode
    var outputDirectory: URL?
    var transparentBackground: Bool
    var pageRange: String

    private enum CodingKeys: String, CodingKey {
        case maxSizeMB, minDPI, maxDPI, qualityFirst, sizeCalculationMode, outputDirectory, transparentBackground, pageRange
    }

    init(
        maxSizeMB: Double = 5.0,
        minDPI: Int = 150,
        maxDPI: Int = 600,
        qualityFirst: Bool = false,
        sizeCalculationMode: SizeCalculationMode = .safe,
        outputDirectory: URL? = nil,
        transparentBackground: Bool = false,
        pageRange: String = ""
    ) {
        self.maxSizeMB = Self.clampSizeMB(maxSizeMB); self.minDPI = Self.clampDPI(minDPI); self.maxDPI = Self.clampDPI(maxDPI)
        self.qualityFirst = qualityFirst; self.sizeCalculationMode = sizeCalculationMode; self.outputDirectory = outputDirectory
        self.transparentBackground = transparentBackground; self.pageRange = pageRange
    }

    /// Backward-compatible decoder: safely defaults v5 fields when loading older persisted settings.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.maxSizeMB = try c.decode(Double.self, forKey: .maxSizeMB)
        self.minDPI = try c.decode(Int.self, forKey: .minDPI)
        self.maxDPI = try c.decode(Int.self, forKey: .maxDPI)
        self.qualityFirst = try c.decode(Bool.self, forKey: .qualityFirst)
        self.sizeCalculationMode = try c.decode(SizeCalculationMode.self, forKey: .sizeCalculationMode)
        self.outputDirectory = try c.decodeIfPresent(URL.self, forKey: .outputDirectory)
        self.transparentBackground = try c.decodeIfPresent(Bool.self, forKey: .transparentBackground) ?? false
        self.pageRange = try c.decodeIfPresent(String.self, forKey: .pageRange) ?? ""
    }

    var maxSizeBytes: Int { max(1, Int((maxSizeMB * sizeCalculationMode.bytesPerMB).rounded(.towardZero))) }
    var effectiveMinDPI: Int { min(minDPI, maxDPI) }
    var formattedMaxSizeMB: String { Self.formatSizeMB(maxSizeMB) }

    var isValid: Bool {
        let ok = (Self.minAllowedDPI...Self.maxAllowedDPI).contains(minDPI)
            && (Self.minAllowedDPI...Self.maxAllowedDPI).contains(maxDPI)
            && maxSizeMB.isFinite && (Self.minAllowedSizeMB...Self.maxAllowedSizeMB).contains(maxSizeMB)
            && PageRangeParser.isValidSyntax(pageRange)
        return qualityFirst ? ok : (ok && minDPI <= maxDPI)
    }

    mutating func validate() {
        maxSizeMB = Self.clampSizeMB(maxSizeMB); minDPI = Self.clampDPI(minDPI); maxDPI = Self.clampDPI(maxDPI)
        pageRange = pageRange.trimmingCharacters(in: .whitespacesAndNewlines)
        if !qualityFirst && minDPI > maxDPI { minDPI = maxDPI }
    }

    func validated() -> ConversionSettings { var c = self; c.validate(); return c }
    static func clampDPI(_ v: Int) -> Int { max(minAllowedDPI, min(maxAllowedDPI, v)) }
    static func clampSizeMB(_ v: Double) -> Double { v.isFinite ? max(minAllowedSizeMB, min(maxAllowedSizeMB, v)) : 5.0 }
    static func formatSizeMB(_ v: Double) -> String {
        String(format: "%.2f", v).replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression)
    }

    static let `default` = ConversionSettings()
    static let highQuality = ConversionSettings(maxSizeMB: 10.0, minDPI: 300, maxDPI: 1200, qualityFirst: true)

    static func load(from defaults: UserDefaults = .standard) -> ConversionSettings {
        guard let d = defaults.data(forKey: userDefaultsKey), var s = try? JSONDecoder().decode(Self.self, from: d) else { return .default }
        s.validate(); return s
    }
    func save(to defaults: UserDefaults = .standard) {
        if let d = try? JSONEncoder().encode(self) { defaults.set(d, forKey: Self.userDefaultsKey) }
    }
}

struct PendingFile: Identifiable, Equatable, Sendable {
    var id: URL { url }
    let url: URL; let fileSizeFormatted: String
    init(url: URL, fileSizeFormatted: String? = nil) {
        self.url = url; self.fileSizeFormatted = fileSizeFormatted ?? Self.computeFileSize(for: url)
    }
    static func computeFileSize(for url: URL) -> String {
        guard let sz = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 else { return "" }
        return ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
    }
}

struct ConversionTask: Identifiable, Sendable {
    let id: UUID; let sourceURL: URL; var status: TaskStatus; let fileSizeFormatted: String; let outputBaseName: String?
    init(id: UUID = UUID(), sourceURL: URL, status: TaskStatus, fileSizeFormatted: String? = nil, outputBaseName: String? = nil) {
        self.id = id; self.sourceURL = sourceURL; self.status = status
        self.fileSizeFormatted = fileSizeFormatted ?? PendingFile.computeFileSize(for: sourceURL)
        self.outputBaseName = outputBaseName
    }
}

enum TaskStatus: Sendable {
    case pending, cancelled
    case converting(progress: Double, currentPage: Int, totalPages: Int)
    case completed(result: PDFConverter.ConversionResult)
    case failed(error: String)

    var isCompleted: Bool { switch self { case .completed, .failed, .cancelled: true; case .pending, .converting: false } }
    var progress: Double { switch self { case .pending: 0; case .converting(let p, _, _): p; case .completed, .failed, .cancelled: 1 } }

    var description: String {
        switch self {
        case .pending: return L10n.string("status.pending")
        case .converting(_, let cur, let tot): return tot > 1 ? L10n.format("status.page", cur, tot) : L10n.string("status.converting")
        case .completed(let r):
            let sz = ByteCountFormatter.string(fromByteCount: Int64(r.totalSizeBytes), countStyle: .file)
            let t = r.renderTimeMs < 1000 ? "\(Int(r.renderTimeMs))ms" : String(format: "%.1fs", r.renderTimeMs / 1000)
            return "\(L10n.string("status.completed")) (\(sz), \(r.dpiDisplay) DPI, \(t))"
        case .failed(let e): return "\(L10n.string("status.failed")): \(e)"
        case .cancelled: return L10n.string("status.cancelled")
        }
    }
}
