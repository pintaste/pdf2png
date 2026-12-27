import Foundation

enum AppInfo {
    static let fallbackVersion = "5.0.0"
    static let repositoryURL = URL(string: "https://github.com/pintaste/pdf2png")!
    static var displayVersion: String {
        let info = Bundle.main.infoDictionary
        if (info?["CFBundleName"] as? String) == "PDF2PNG", let v = info?["CFBundleShortVersionString"] as? String, !v.isEmpty { return "v\(v)" }
        return "v\(fallbackVersion)"
    }
}

/// Pure parser for 1-based PDF page range expressions ("1, 3-5", "2-", "-3"). Empty means all pages.
enum PageRangeParser {
    enum ParseError: Equatable, Error, Sendable { case invalidSyntax(String), outOfBounds(spec: String, pageCount: Int) }
    struct Token: Equatable, Sendable { let start: Int; let end: Int? }

    static func parseTokens(_ raw: String) throws -> [Token] {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let norm = trimmed.replacingOccurrences(of: "，", with: ",").replacingOccurrences(of: "–", with: "-").replacingOccurrences(of: "—", with: "-")
        return try norm.split(separator: ",", omittingEmptySubsequences: false).map { part in
            let tok = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tok.isEmpty else { throw ParseError.invalidSyntax(raw) }
            if !tok.contains("-") {
                guard let page = Int(tok), page >= 1 else { throw ParseError.invalidSyntax(raw) }
                return Token(start: page, end: page)
            }
            let b = tok.split(separator: "-", omittingEmptySubsequences: false)
            guard b.count == 2 else { throw ParseError.invalidSyntax(raw) }
            let lhs = b[0].trimmingCharacters(in: .whitespaces), rhs = b[1].trimmingCharacters(in: .whitespaces)
            guard !(lhs.isEmpty && rhs.isEmpty) else { throw ParseError.invalidSyntax(raw) }
            let start = lhs.isEmpty ? 1 : (Int(lhs) ?? 0), end: Int? = rhs.isEmpty ? nil : Int(rhs)
            guard start >= 1, rhs.isEmpty || (end != nil && end! >= start) else { throw ParseError.invalidSyntax(raw) }
            return Token(start: start, end: end)
        }
    }

    static func isValidSyntax(_ raw: String) -> Bool { (try? parseTokens(raw)) != nil }

    static func resolve(_ raw: String, pageCount: Int) throws -> [Int] {
        guard pageCount > 0 else { throw ParseError.outOfBounds(spec: raw, pageCount: pageCount) }
        let tokens = try parseTokens(raw)
        guard !tokens.isEmpty else { return Array(0..<pageCount) }
        var indices = Set<Int>()
        for t in tokens {
            guard t.start <= pageCount else { throw ParseError.outOfBounds(spec: raw, pageCount: pageCount) }
            for p in t.start...min(t.end ?? pageCount, pageCount) { indices.insert(p - 1) }
        }
        return indices.sorted()
    }
}

/// Safe recursive folder expander (skips symlinks, hidden items, and macOS packages; enforces cap).
enum PDFFileExpander {
    struct Result: Equatable, Sendable { let pdfURLs: [URL]; let skippedCount: Int; let truncated: Bool }

    static func containsDirectory(_ urls: [URL]) -> Bool {
        urls.contains { let v = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]); return v?.isDirectory == true && v?.isPackage != true }
    }

    static func expand(_ urls: [URL], maxFiles: Int = 500) -> Result {
        let fm = FileManager.default, limit = max(1, maxFiles), keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isPackageKey, .isSymbolicLinkKey]
        var pdfs: [URL] = [], seen = Set<URL>(), visitedDirs = Set<String>(), skipped = 0, truncated = false
        func record(_ u: URL) -> Bool {
            let std = u.standardizedFileURL
            if seen.contains(std) { return true }
            guard pdfs.count < limit else { truncated = true; return false }
            seen.insert(std); pdfs.append(std); return true
        }
        for url in urls {
            let v = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if v?.isDirectory == true && v?.isPackage != true {
                guard visitedDirs.insert(url.resolvingSymlinksInPath().path).inserted else { continue }
                guard let it = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { skipped += 1; continue }
                var found: [URL] = []
                for case let item as URL in it {
                    let iv = try? item.resourceValues(forKeys: Set(keys))
                    if iv?.isSymbolicLink == true { if iv?.isDirectory == true { it.skipDescendants() }; continue }
                    if iv?.isDirectory == true { if !visitedDirs.insert(item.resolvingSymlinksInPath().path).inserted { it.skipDescendants() } }
                    else if iv?.isRegularFile == true && item.pathExtension.lowercased() == "pdf" { found.append(item.standardizedFileURL) }
                }
                found.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                if found.isEmpty { skipped += 1; continue }
                for pdf in found where !record(pdf) { break }
            } else if url.pathExtension.lowercased() == "pdf" { _ = record(url) }
            else { skipped += 1 }
        }
        return Result(pdfURLs: pdfs, skippedCount: skipped, truncated: truncated)
    }
}

struct ConversionSettings: Codable, Equatable, Sendable {
    static let minAllowedDPI = 72, maxAllowedDPI = 2400, minAllowedSizeMB = 0.01, maxAllowedSizeMB = 100.0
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
    var qualityFirst: Bool; var sizeCalculationMode: SizeCalculationMode; var outputDirectory: URL?
    var transparentBackground: Bool; var pageRange: String
    private enum CodingKeys: String, CodingKey { case maxSizeMB, minDPI, maxDPI, qualityFirst, sizeCalculationMode, outputDirectory, transparentBackground, pageRange }

    init(maxSizeMB: Double = 5.0, minDPI: Int = 150, maxDPI: Int = 600, qualityFirst: Bool = false, sizeCalculationMode: SizeCalculationMode = .safe, outputDirectory: URL? = nil, transparentBackground: Bool = false, pageRange: String = "") {
        self.maxSizeMB = Self.clampSizeMB(maxSizeMB); self.minDPI = Self.clampDPI(minDPI); self.maxDPI = Self.clampDPI(maxDPI)
        self.qualityFirst = qualityFirst; self.sizeCalculationMode = sizeCalculationMode; self.outputDirectory = outputDirectory
        self.transparentBackground = transparentBackground; self.pageRange = pageRange
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        maxSizeMB = try c.decode(Double.self, forKey: .maxSizeMB); minDPI = try c.decode(Int.self, forKey: .minDPI); maxDPI = try c.decode(Int.self, forKey: .maxDPI)
        qualityFirst = try c.decode(Bool.self, forKey: .qualityFirst); sizeCalculationMode = try c.decode(SizeCalculationMode.self, forKey: .sizeCalculationMode)
        outputDirectory = try c.decodeIfPresent(URL.self, forKey: .outputDirectory)
        transparentBackground = try c.decodeIfPresent(Bool.self, forKey: .transparentBackground) ?? false
        pageRange = try c.decodeIfPresent(String.self, forKey: .pageRange) ?? ""
    }

    var maxSizeBytes: Int { max(1, Int((maxSizeMB * sizeCalculationMode.bytesPerMB).rounded(.towardZero))) }
    var effectiveMinDPI: Int { min(minDPI, maxDPI) }
    var formattedMaxSizeMB: String { Self.formatSizeMB(maxSizeMB) }
    var isValid: Bool {
        let ok = (Self.minAllowedDPI...Self.maxAllowedDPI).contains(minDPI) && (Self.minAllowedDPI...Self.maxAllowedDPI).contains(maxDPI)
            && maxSizeMB.isFinite && (Self.minAllowedSizeMB...Self.maxAllowedSizeMB).contains(maxSizeMB) && PageRangeParser.isValidSyntax(pageRange)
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
    static func formatSizeMB(_ v: Double) -> String { String(format: "%.2f", v).replacingOccurrences(of: "\\.?0+$", with: "", options: .regularExpression) }
    static let `default` = ConversionSettings(), highQuality = ConversionSettings(maxSizeMB: 10.0, minDPI: 300, maxDPI: 1200, qualityFirst: true)

    static func load(from defaults: UserDefaults = .standard) -> ConversionSettings {
        guard let d = defaults.data(forKey: userDefaultsKey), var s = try? JSONDecoder().decode(Self.self, from: d) else { return .default }
        s.validate(); return s
    }
    func save(to defaults: UserDefaults = .standard) { if let d = try? JSONEncoder().encode(self) { defaults.set(d, forKey: Self.userDefaultsKey) } }
}

struct PendingFile: Identifiable, Equatable, Sendable {
    var id: URL { url }; let url: URL; let fileSizeFormatted: String
    init(url: URL, fileSizeFormatted: String? = nil) { self.url = url; self.fileSizeFormatted = fileSizeFormatted ?? Self.computeFileSize(for: url) }
    static func computeFileSize(for url: URL) -> String {
        guard let sz = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int64 else { return "" }
        return ByteCountFormatter.string(fromByteCount: sz, countStyle: .file)
    }
}

struct ConversionTask: Identifiable, Sendable {
    let id: UUID; let sourceURL: URL; var status: TaskStatus; let fileSizeFormatted: String; let outputBaseName: String?
    init(id: UUID = UUID(), sourceURL: URL, status: TaskStatus, fileSizeFormatted: String? = nil, outputBaseName: String? = nil) {
        self.id = id; self.sourceURL = sourceURL; self.status = status
        self.fileSizeFormatted = fileSizeFormatted ?? PendingFile.computeFileSize(for: sourceURL); self.outputBaseName = outputBaseName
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
        case .pending: L10n.string("status.pending")
        case .converting(_, let cur, let tot): tot > 1 ? L10n.format("status.page", cur, tot) : L10n.string("status.converting")
        case .completed(let r): "\(L10n.string("status.completed")) (\(ByteCountFormatter.string(fromByteCount: Int64(r.totalSizeBytes), countStyle: .file)), \(r.dpiDisplay) DPI, \(r.renderTimeMs < 1000 ? "\(Int(r.renderTimeMs))ms" : String(format: "%.1fs", r.renderTimeMs / 1000)))"
        case .failed(let e): "\(L10n.string("status.failed")): \(e)"
        case .cancelled: L10n.string("status.cancelled")
        }
    }
}
