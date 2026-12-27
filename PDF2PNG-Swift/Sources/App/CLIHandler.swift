import Foundation

struct CLIConfiguration: Equatable, Sendable {
    let inputURLs: [URL]
    let settings: ConversionSettings
    /// Transient unlock password for encrypted PDFs; never persisted or printed.
    let password: String?
    init(inputURLs: [URL], settings: ConversionSettings, password: String? = nil) {
        self.inputURLs = inputURLs; self.settings = settings; self.password = password
    }
}
enum CLICommand: Equatable, Sendable { case help, version, convert(CLIConfiguration) }

enum CLIParseError: LocalizedError, Equatable, Sendable {
    case missingInputFiles, invalidInputFile(String), unknownOption(String), missingOptionValue(String)
    case invalidOptionValue(option: String, value: String, expected: String), invalidDPIRange(min: Int, max: Int)

    var errorDescription: String? {
        switch self {
        case .missingInputFiles: "No PDF input file specified. Use --help for usage."
        case .invalidInputFile(let p): "Unsupported input file (expected .pdf): \(p)"
        case .unknownOption(let o): "Unknown option: \(o)"
        case .missingOptionValue(let o): "Missing value for option: \(o)"
        case .invalidOptionValue(let o, let v, let e): "Invalid value '\(v)' for \(o) (\(e))."
        case .invalidDPIRange(let lo, let hi): "Invalid DPI range: --min-dpi (\(lo)) cannot exceed --max-dpi (\(hi))."
        }
    }
}

enum CLIArgumentParser {
    static func filterSystemArguments(_ rawArguments: [String]) -> [String] {
        let args = Array(rawArguments.dropFirst())
        var out: [String] = [], i = 0, literal = false
        while i < args.count {
            let a = args[i]
            if a == "--" { literal = true; out.append(a); i += 1; continue }
            if !literal {
                if a.hasPrefix("-psn_") { i += 1; continue }
                if !a.hasPrefix("--") && (a.hasPrefix("-NS") || a.hasPrefix("-Apple")) {
                    i += (i + 1 < args.count && !args[i + 1].hasPrefix("-")) ? 2 : 1; continue
                }
            }
            out.append(a); i += 1
        }
        return out
    }

    static func shouldRunCLI(rawArguments: [String] = CommandLine.arguments) -> Bool { !filterSystemArguments(rawArguments).isEmpty }

    static func parse(arguments: [String]) -> Result<CLICommand, CLIParseError> {
        var inputs: [URL] = [], settings = ConversionSettings.default
        var explicitMin: Int?, explicitMax: Int?, password: String?, literal = false, i = 0

        func consumeValue(_ flag: String) throws -> String {
            guard i + 1 < arguments.count else { throw CLIParseError.missingOptionValue(flag) }
            defer { i += 2 }; return arguments[i + 1]
        }

        do {
            while i < arguments.count {
                let arg = arguments[i]
                if !literal {
                    switch arg {
                    case "-h", "--help": return .success(.help)
                    case "-v", "--version": return .success(.version)
                    case "-q", "--quality-first": settings.qualityFirst = true; i += 1; continue
                    case "--transparent": settings.transparentBackground = true; i += 1; continue
                    case "--": literal = true; i += 1; continue
                    case "--max-dpi", "--min-dpi":
                        let raw = try consumeValue(arg), bounds = ConversionSettings.minAllowedDPI...ConversionSettings.maxAllowedDPI
                        guard let v = Int(raw), bounds.contains(v) else { throw CLIParseError.invalidOptionValue(option: arg, value: raw, expected: "integer \(bounds.lowerBound)-\(bounds.upperBound)") }
                        if arg == "--max-dpi" { explicitMax = v } else { explicitMin = v }; continue
                    case "--max-size":
                        let raw = try consumeValue(arg), lo = ConversionSettings.minAllowedSizeMB, hi = ConversionSettings.maxAllowedSizeMB
                        guard let v = Double(raw), v.isFinite, v >= lo, v <= hi else { throw CLIParseError.invalidOptionValue(option: arg, value: raw, expected: "number \(lo)-\(hi)") }
                        settings.maxSizeMB = v; continue
                    case "-o", "--output":
                        settings.outputDirectory = URL(fileURLWithPath: (try consumeValue(arg) as NSString).expandingTildeInPath, isDirectory: true); continue
                    case "--pages":
                        let raw = try consumeValue(arg)
                        guard PageRangeParser.isValidSyntax(raw) else { throw CLIParseError.invalidOptionValue(option: arg, value: raw, expected: "page range e.g. '1,3-5'") }
                        settings.pageRange = raw.trimmingCharacters(in: .whitespacesAndNewlines); continue
                    case "--password":
                        password = try consumeValue(arg); continue
                    case "--mode":
                        let raw = try consumeValue(arg)
                        switch raw.lowercased() {
                        case "safe": settings.sizeCalculationMode = .safe
                        case "aggressive": settings.sizeCalculationMode = .aggressive
                        default: throw CLIParseError.invalidOptionValue(option: arg, value: raw, expected: "'safe' or 'aggressive'")
                        }
                        continue
                    default: if arg.hasPrefix("-") { throw CLIParseError.unknownOption(arg) }
                    }
                }
                let url = URL(fileURLWithPath: (arg as NSString).expandingTildeInPath)
                if PDFFileExpander.containsDirectory([url]) {
                    let expanded = PDFFileExpander.expand([url])
                    guard !expanded.pdfURLs.isEmpty else { throw CLIParseError.invalidInputFile(arg) }
                    for pdf in expanded.pdfURLs where !inputs.contains(pdf) { inputs.append(pdf) }
                } else {
                    guard url.pathExtension.lowercased() == "pdf" else { throw CLIParseError.invalidInputFile(arg) }
                    if !inputs.contains(url) { inputs.append(url) }
                }
                i += 1
            }
        } catch let err as CLIParseError { return .failure(err) } catch { return .failure(.missingInputFiles) }

        guard !inputs.isEmpty else { return .failure(.missingInputFiles) }
        if let hi = explicitMax { settings.maxDPI = hi }
        if let lo = explicitMin { settings.minDPI = lo }
        if !settings.qualityFirst {
            if let lo = explicitMin, lo > settings.maxDPI { return .failure(.invalidDPIRange(min: lo, max: settings.maxDPI)) }
            if explicitMin == nil && settings.minDPI > settings.maxDPI { settings.minDPI = ConversionSettings.minAllowedDPI }
        }
        return .success(.convert(CLIConfiguration(inputURLs: inputs, settings: settings, password: password)))
    }
}

enum CLIHandler {
    static func run(arguments: [String]) async -> Int32 {
        switch CLIArgumentParser.parse(arguments: arguments) {
        case .success(.help):
            print("PDF2PNG \(AppInfo.displayVersion) — Usage: PDF2PNG <file.pdf|dir> [...] [-q] [--max-dpi 72-2400] [--min-dpi 72-2400] [--max-size 0.01-100] [--mode safe|aggressive] [--pages 1,3-5] [--transparent] [--password <pw>] [-o <dir>] [-v|-h]")
            return 0
        case .success(.version): print("PDF2PNG \(AppInfo.displayVersion)"); return 0
        case .failure(let err): writeStderr("Error: \(err.localizedDescription)\n"); return 2
        case .success(.convert(let cfg)): return await execute(cfg)
        }
    }

    private static func execute(_ cfg: CLIConfiguration) async -> Int32 {
        let s = cfg.settings, converter = PDFConverter()
        let baseNames = PDFConverter.resolveOutputBaseNames(for: cfg.inputURLs, sharedOutputDirectory: s.outputDirectory)
        var failed = 0
        let extras = [
            s.pageRange.isEmpty ? nil : "Pages \(s.pageRange)",
            s.transparentBackground ? "Transparent" : nil
        ].compactMap { $0 }.joined(separator: ", ")
        let suffix = extras.isEmpty ? "" : " | \(extras)"
        print("PDF2PNG \(AppInfo.displayVersion) | \(cfg.inputURLs.count) file(s) | "
            + (s.qualityFirst ? "Quality-First \(s.maxDPI) DPI" : "Size-Limit \(s.formattedMaxSizeMB) MB (\(s.effectiveMinDPI)-\(s.maxDPI) DPI, \(s.sizeCalculationMode.rawValue))") + suffix)
        for (url, base) in zip(cfg.inputURLs, baseNames) {
            do {
                let r = try await converter.convert(pdfURL: url, settings: s, outputBaseName: base, password: cfg.password) { info in
                    print("  [\(url.lastPathComponent)] \(info.currentPage)/\(info.totalPages) (\(Int(info.progress * 100))%)")
                }
                print("Done \(url.lastPathComponent): \(r.outputURLs.count) file(s), \(r.dpiDisplay) DPI, \(formatBytes(r.totalSizeBytes)), \(String(format: "%.1f", r.renderTimeMs)) ms")
            } catch {
                failed += 1; writeStderr("Failed (\(url.lastPathComponent)): \(error.localizedDescription)\n")
            }
        }
        return failed == 0 ? 0 : 1
    }

    private static func writeStderr(_ text: String) { if let d = text.data(using: .utf8) { FileHandle.standardError.write(d) } }
    static func formatBytes(_ b: Int) -> String {
        let kb = Double(b) / 1024.0
        return kb >= 1024 ? String(format: "%.2f MB", kb / 1024.0) : (kb >= 1 ? String(format: "%.2f KB", kb) : "\(b) B")
    }
}
