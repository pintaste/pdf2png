import Foundation
import CoreGraphics

/// Stateless, thread-safe PDF-to-PNG converter with per-task isolated CGPDFDocument handles,
/// parallel-strip PNG encoding, and low-probe-first log-log secant DPI search.
struct PDFConverter: Sendable {
    struct ConversionResult: Equatable, Sendable {
        let outputURLs: [URL]; let minDPI: Int; let maxDPI: Int; let totalSizeBytes: Int; let renderTimeMs: Double
        var dpiDisplay: String { minDPI == maxDPI ? "\(minDPI)" : "\(minDPI)-\(maxDPI)" }
    }

    struct ProgressInfo: Equatable, Sendable { let currentPage: Int; let totalPages: Int; let progress: Double }

    struct RenderGeometry: Equatable, Sendable {
        let cropBox: CGRect; let rotationAngle: Int; let pixelWidth: Int; let pixelHeight: Int; let scaleX: CGFloat; let scaleY: CGFloat
    }

    enum ConversionError: LocalizedError, Equatable, Sendable {
        case fileNotFound(String), invalidPDF, passwordRequired, wrongPassword, invalidPageRange(String)
        case renderFailed(String), saveFailed(String), cancelled
        case sizeLimitExceeded(currentSizeMB: Double, limitMB: Double, minDPI: Int)
        case minDPIConflict(minDPI: Int, minDPISizeMB: Double, limitMB: Double, suggestion: String)

        var errorDescription: String? {
            switch self {
            case .fileNotFound(let p): L10n.format("error.fileNotFound", p)
            case .invalidPDF: L10n.string("error.invalidPDF")
            case .passwordRequired: L10n.string("error.passwordRequired")
            case .wrongPassword: L10n.string("error.wrongPassword")
            case .invalidPageRange(let r): L10n.format("error.invalidPageRange", r)
            case .renderFailed(let r): L10n.format("error.renderFailed", r)
            case .saveFailed(let r): L10n.format("error.saveFailed", r)
            case .cancelled: L10n.string("error.conversionCancelled")
            case .sizeLimitExceeded(let cur, let lim, let d): L10n.format("error.sizeLimitExceeded", lim, cur, d)
            case .minDPIConflict(let d, let cur, let lim, let tip): L10n.format("error.minDPIConflict", d, cur, lim, tip)
            }
        }
    }

    static let pdfBaseDPI: CGFloat = 72.0
    let maxConcurrentPages: Int
    init(maxConcurrentPages: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)) {
        self.maxConcurrentPages = max(1, maxConcurrentPages)
    }

    /// Deduplicates output basenames case-insensitively per destination directory across a batch.
    static func resolveOutputBaseNames(
        for urls: [URL],
        sharedOutputDirectory: URL?,
        reservedPerDir: [String: Set<String>] = [:]
    ) -> [String] {
        var usedPerDir = reservedPerDir
        return urls.map { url in
            let dirKey = (sharedOutputDirectory ?? url.deletingLastPathComponent()).standardizedFileURL.path.lowercased()
            let raw = url.deletingPathExtension().lastPathComponent
            var used = usedPerDir[dirKey] ?? []
            var name = raw, suffix = 2
            while used.contains(name.lowercased()) { name = "\(raw) (\(suffix))"; suffix += 1 }
            used.insert(name.lowercased()); usedPerDir[dirKey] = used
            return name
        }
    }

    func convert(
        pdfURL: URL,
        settings: ConversionSettings,
        outputBaseName: String? = nil,
        password: String? = nil,
        progress: @escaping @Sendable (ProgressInfo) -> Void
    ) async throws -> ConversionResult {
        do { return try await performConversion(pdfURL: pdfURL, settings: settings, outputBaseName: outputBaseName, password: password, progress: progress) }
        catch is CancellationError { throw ConversionError.cancelled }
    }

    private struct PageOutcome: Sendable { let index: Int; let url: URL; let sizeBytes: Int; let dpi: Int }

    private func performConversion(
        pdfURL: URL,
        settings: ConversionSettings,
        outputBaseName: String?,
        password: String?,
        progress: @escaping @Sendable (ProgressInfo) -> Void
    ) async throws -> ConversionResult {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: pdfURL.path) else { throw ConversionError.fileNotFound(pdfURL.path) }
        let pdfData: Data
        do { pdfData = try Data(contentsOf: pdfURL, options: .mappedIfSafe) } catch { throw ConversionError.invalidPDF }

        let pageCount = try Self.openDocument(from: pdfData, password: password).numberOfPages
        guard pageCount > 0 else { throw ConversionError.invalidPDF }

        let validated = settings.validated()
        let selectedPages: [Int]
        do { selectedPages = try PageRangeParser.resolve(validated.pageRange, pageCount: pageCount) }
        catch PageRangeParser.ParseError.invalidSyntax(let spec) { throw ConversionError.invalidPageRange(spec) }
        catch PageRangeParser.ParseError.outOfBounds(let spec, let total) {
            throw ConversionError.invalidPageRange("\(spec) (1-\(total))")
        }

        let start = CFAbsoluteTimeGetCurrent()
        let outDir = validated.outputDirectory ?? pdfURL.deletingLastPathComponent()
        let baseName = outputBaseName ?? pdfURL.deletingPathExtension().lastPathComponent
        let totalSelected = selectedPages.count
        let actualDir = totalSelected > 1 ? outDir.appendingPathComponent(baseName, isDirectory: true) : outDir
        do { try FileManager.default.createDirectory(at: actualDir, withIntermediateDirectories: true) }
        catch { throw ConversionError.saveFailed(error.localizedDescription) }

        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let pageURL: @Sendable (Int) -> URL = { pageIdx in
            actualDir.appendingPathComponent(totalSelected == 1 ? "\(baseName).png" : "page\(pageIdx + 1).png")
        }

        let concurrency = min(maxConcurrentPages, totalSelected)
        let stripsPerPage = max(1, cores / concurrency)
        var outcomes: [PageOutcome] = []
        outcomes.reserveCapacity(totalSelected)

        if totalSelected == 1 {
            let pageIdx = selectedPages[0]
            let one = try Self.processPage(pdfData: pdfData, pageIndex: pageIdx, outputURL: pageURL(pageIdx), settings: validated, password: password, strips: cores)
            outcomes.append(one)
            progress(ProgressInfo(currentPage: 1, totalPages: 1, progress: 1.0))
        } else {
            var completed = 0
            try await withThrowingTaskGroup(of: PageOutcome.self) { group in
                var next = 0
                func enqueueNext() {
                    guard next < totalSelected else { return }
                    let pageIdx = selectedPages[next]; next += 1
                    group.addTask { try Self.processPage(pdfData: pdfData, pageIndex: pageIdx, outputURL: pageURL(pageIdx), settings: validated, password: password, strips: stripsPerPage) }
                }
                for _ in 0..<concurrency { enqueueNext() }
                while let outcome = try await group.next() {
                    try Task.checkCancellation()
                    outcomes.append(outcome); completed += 1
                    progress(ProgressInfo(currentPage: completed, totalPages: totalSelected, progress: Double(completed) / Double(totalSelected)))
                    enqueueNext()
                }
            }
            try Task.checkCancellation()
            outcomes.sort { $0.index < $1.index }
        }

        let dpis = outcomes.map(\.dpi)
        return ConversionResult(
            outputURLs: outcomes.map(\.url),
            minDPI: dpis.min() ?? validated.maxDPI,
            maxDPI: dpis.max() ?? validated.maxDPI,
            totalSizeBytes: outcomes.reduce(0) { $0 + $1.sizeBytes },
            renderTimeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000
        )
    }

    private static func openDocument(from pdfData: Data, password: String? = nil) throws -> CGPDFDocument {
        guard let provider = CGDataProvider(data: pdfData as CFData), let doc = CGPDFDocument(provider) else { throw ConversionError.invalidPDF }
        if doc.isEncrypted && !doc.unlockWithPassword("") {
            guard let pw = password, !pw.isEmpty else { throw ConversionError.passwordRequired }
            guard doc.unlockWithPassword(pw) else { throw ConversionError.wrongPassword }
        }
        return doc
    }

    private static func processPage(pdfData: Data, pageIndex: Int, outputURL: URL, settings: ConversionSettings, password: String?, strips: Int) throws -> PageOutcome {
        try Task.checkCancellation()
        guard let cgPage = try openDocument(from: pdfData, password: password).page(at: pageIndex + 1) else {
            throw ConversionError.renderFailed(L10n.format("error.cannotGetPage", pageIndex + 1))
        }
        let (data, dpi): (Data, Int) = settings.qualityFirst
            ? (try renderPage(cgPage: cgPage, dpi: settings.maxDPI, transparentBackground: settings.transparentBackground, strips: strips), settings.maxDPI)
            : try renderWithSizeLimit(cgPage: cgPage, settings: settings, strips: strips)
        try Task.checkCancellation()
        if !settings.qualityFirst && data.count > settings.maxSizeBytes {
            throw ConversionError.sizeLimitExceeded(currentSizeMB: Double(data.count) / settings.sizeCalculationMode.bytesPerMB, limitMB: settings.maxSizeMB, minDPI: dpi)
        }
        do { try data.write(to: outputURL, options: .atomic) } catch { throw ConversionError.saveFailed(error.localizedDescription) }
        return PageOutcome(index: pageIndex, url: outputURL, sizeBytes: data.count, dpi: dpi)
    }

    /// Low-probe-first + log-log secant search with periodic binary-midpoint guard (O(log Δ) worst-case, exact safety <= limit).
    private static func renderWithSizeLimit(cgPage: CGPDFPage, settings: ConversionSettings, strips: Int) throws -> (Data, Int) {
        let limit = settings.maxSizeBytes, bytesPerMB = settings.sizeCalculationMode.bytesPerMB
        let minDPI = settings.effectiveMinDPI, maxDPI = settings.maxDPI, alpha = settings.transparentBackground

        try Task.checkCancellation()
        let minData = try renderPage(cgPage: cgPage, dpi: minDPI, transparentBackground: alpha, strips: strips)
        if minData.count > limit {
            let curMB = Double(minData.count) / bytesPerMB
            throw ConversionError.minDPIConflict(minDPI: minDPI, minDPISizeMB: curMB, limitMB: settings.maxSizeMB, suggestion: L10n.format("error.minDPIConflictSuggestion", max(1, Int(ceil(curMB)))))
        }
        if minDPI >= maxDPI { return (minData, minDPI) }

        var low = minDPI, high = maxDPI, lowSize = max(1, minData.count), highSize: Int? = nil
        var bestData = minData, bestDPI = minDPI, iter = 0

        while high - low > 1 || highSize == nil {
            try Task.checkCancellation()
            let probe: Int
            if highSize == nil {
                let est = Double(low) * pow(Double(limit) / Double(lowSize), 1.0 / 1.8)
                probe = (!est.isFinite || est >= Double(high)) ? high : max(low + 1, min(high - 1, Int(est.rounded())))
            } else if let hs = highSize, hs > lowSize, iter % 3 != 2 {
                let ratio = log(Double(limit) / Double(lowSize)) / log(Double(hs) / Double(lowSize))
                let clamped = ratio.isFinite ? max(0.15, min(0.85, ratio)) : 0.5
                probe = max(low + 1, min(high - 1, Int((Double(low) * pow(Double(high) / Double(low), clamped)).rounded())))
            } else {
                probe = low + (high - low) / 2
            }
            iter += 1
            let data = try renderPage(cgPage: cgPage, dpi: probe, transparentBackground: alpha, strips: strips)
            if data.count <= limit {
                low = probe; lowSize = max(1, data.count); bestData = data; bestDPI = probe
                if probe == high { return (bestData, bestDPI) }
            } else {
                high = probe; highSize = data.count
            }
        }
        return (bestData, bestDPI)
    }

    static func renderGeometry(for cgPage: CGPDFPage, dpi: Int) throws -> RenderGeometry {
        let media = cgPage.getBoxRect(.mediaBox), rawCrop = cgPage.getBoxRect(.cropBox)
        let clipped = (rawCrop.isEmpty || rawCrop.isNull || rawCrop.isInfinite) ? media : rawCrop.intersection(media)
        let box = (clipped.isEmpty || clipped.isNull || clipped.isInfinite) ? media : clipped
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { throw ConversionError.renderFailed(L10n.string("error.invalidPDF")) }
        let rot = ((Int(cgPage.rotationAngle) % 360) + 360) % 360, quarter = (rot == 90 || rot == 270)
        let displayW = quarter ? box.height : box.width, displayH = quarter ? box.width : box.height
        let scale = CGFloat(dpi) / pdfBaseDPI
        let pxW = max(1, Int((displayW * scale).rounded())), pxH = max(1, Int((displayH * scale).rounded()))
        return RenderGeometry(cropBox: box, rotationAngle: rot, pixelWidth: pxW, pixelHeight: pxH, scaleX: CGFloat(pxW) / displayW, scaleY: CGFloat(pxH) / displayH)
    }

    static func renderPage(
        cgPage: CGPDFPage,
        dpi: Int,
        transparentBackground: Bool = false,
        strips: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)
    ) throws -> Data {
        let g = try renderGeometry(for: cgPage, dpi: dpi)
        let (bpr, o1) = g.pixelWidth.multipliedReportingOverflow(by: 4), (bytes, o2) = bpr.multipliedReportingOverflow(by: g.pixelHeight)
        guard !o1, !o2, bytes > 0, let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw ConversionError.renderFailed(L10n.string("error.cannotCreateContext")) }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes); defer { buf.deallocate() }
        memset(buf, transparentBackground ? 0x00 : 0xFF, bytes)
        let alphaInfo = transparentBackground ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(data: buf, width: g.pixelWidth, height: g.pixelHeight, bitsPerComponent: 8, bytesPerRow: bpr, space: cs, bitmapInfo: alphaInfo) else {
            throw ConversionError.renderFailed(L10n.string("error.cannotCreateContext"))
        }
        ctx.interpolationQuality = .high; ctx.setShouldAntialias(true); ctx.saveGState(); ctx.scaleBy(x: g.scaleX, y: g.scaleY)
        switch g.rotationAngle {
        case 90: ctx.translateBy(x: 0, y: g.cropBox.width); ctx.rotate(by: -.pi / 2)
        case 180: ctx.translateBy(x: g.cropBox.width, y: g.cropBox.height); ctx.rotate(by: .pi)
        case 270: ctx.translateBy(x: g.cropBox.height, y: 0); ctx.rotate(by: .pi / 2)
        default: break
        }
        ctx.translateBy(x: -g.cropBox.minX, y: -g.cropBox.minY); ctx.clip(to: g.cropBox); ctx.drawPDFPage(cgPage); ctx.restoreGState()
        guard let png = FastPNGEncoder.encodeRGBA(buf, width: g.pixelWidth, height: g.pixelHeight, bytesPerRow: bpr, dpi: dpi, includeAlpha: transparentBackground, maxStrips: strips) else {
            throw ConversionError.renderFailed(L10n.string("error.cannotGeneratePNG"))
        }
        return png
    }
}
