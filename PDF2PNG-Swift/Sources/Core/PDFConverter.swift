import Foundation
import CoreGraphics

/// Stateless PDF-to-PNG converter with fused parallel strip render+encode and log-log secant DPI search.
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
            case .sizeLimitExceeded(let c, let l, let d): L10n.format("error.sizeLimitExceeded", l, c, d)
            case .minDPIConflict(let d, let c, let l, let s): L10n.format("error.minDPIConflict", d, c, l, s)
            }
        }
    }

    static let pdfBaseDPI: CGFloat = 72.0, fusedStripPixelThreshold = 4_000_000
    let maxConcurrentPages: Int
    init(maxConcurrentPages: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)) { self.maxConcurrentPages = max(1, maxConcurrentPages) }

    static func resolveOutputBaseNames(for urls: [URL], sharedOutputDirectory: URL?, reservedPerDir: [String: Set<String>] = [:]) -> [String] {
        var usedPerDir = reservedPerDir
        return urls.map { url in
            let dirKey = (sharedOutputDirectory ?? url.deletingLastPathComponent()).standardizedFileURL.path.lowercased()
            let raw = url.deletingPathExtension().lastPathComponent
            var used = usedPerDir[dirKey] ?? [], name = raw, suffix = 2
            while used.contains(name.lowercased()) { name = "\(raw) (\(suffix))"; suffix += 1 }
            used.insert(name.lowercased()); usedPerDir[dirKey] = used
            return name
        }
    }

    func convert(pdfURL: URL, settings: ConversionSettings, outputBaseName: String? = nil, password: String? = nil, progress: @escaping @Sendable (ProgressInfo) -> Void) async throws -> ConversionResult {
        let cancel = CancelFlag()
        return try await withTaskCancellationHandler {
            do { return try await performConversion(pdfURL: pdfURL, settings: settings, outputBaseName: outputBaseName, password: password, cancel: cancel, progress: progress) }
            catch is CancellationError { throw ConversionError.cancelled }
        } onCancel: { cancel.cancel() }
    }

    private struct PageOutcome: Sendable { let index: Int; let url: URL; let sizeBytes: Int; let dpi: Int }

    private func performConversion(pdfURL: URL, settings: ConversionSettings, outputBaseName: String?, password: String?, cancel: CancelFlag, progress: @escaping @Sendable (ProgressInfo) -> Void) async throws -> ConversionResult {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: pdfURL.path) else { throw ConversionError.fileNotFound(pdfURL.path) }
        let pdfData: Data
        do { pdfData = try Data(contentsOf: pdfURL, options: .mappedIfSafe) } catch { throw ConversionError.invalidPDF }
        let pageCount = try Self.openDocument(from: pdfData, password: password).numberOfPages
        guard pageCount > 0 else { throw ConversionError.invalidPDF }

        let validated = settings.validated(), selected: [Int]
        do { selected = try PageRangeParser.resolve(validated.pageRange, pageCount: pageCount) }
        catch PageRangeParser.ParseError.invalidSyntax(let s) { throw ConversionError.invalidPageRange(s) }
        catch PageRangeParser.ParseError.outOfBounds(let s, let n) { throw ConversionError.invalidPageRange("\(s) (1-\(n))") }

        let start = CFAbsoluteTimeGetCurrent(), total = selected.count
        let outDir = validated.outputDirectory ?? pdfURL.deletingLastPathComponent()
        let baseName = outputBaseName ?? pdfURL.deletingPathExtension().lastPathComponent
        let actualDir = total > 1 ? outDir.appendingPathComponent(baseName, isDirectory: true) : outDir
        do { try FileManager.default.createDirectory(at: actualDir, withIntermediateDirectories: true) }
        catch { throw ConversionError.saveFailed(error.localizedDescription) }

        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount), concurrency = min(maxConcurrentPages, total), stripsPerPage = max(1, cores / concurrency)
        let pageURL: @Sendable (Int) -> URL = { actualDir.appendingPathComponent(total == 1 ? "\(baseName).png" : "page\($0 + 1).png") }
        var outcomes: [PageOutcome] = [], done = 0
        outcomes.reserveCapacity(total)
        try await withThrowingTaskGroup(of: PageOutcome.self) { group in
            var next = 0
            func enqueue() {
                guard next < total else { return }
                let idx = selected[next]; next += 1
                group.addTask { try Self.processPage(pdfData: pdfData, pageIndex: idx, outputURL: pageURL(idx), settings: validated, password: password, strips: stripsPerPage, cancel: cancel) }
            }
            for _ in 0..<concurrency { enqueue() }
            while let outcome = try await group.next() {
                try Task.checkCancellation()
                outcomes.append(outcome); done += 1
                progress(ProgressInfo(currentPage: done, totalPages: total, progress: Double(done) / Double(total)))
                enqueue()
            }
        }
        try Task.checkCancellation(); outcomes.sort { $0.index < $1.index }
        let dpis = outcomes.map(\.dpi)
        return ConversionResult(outputURLs: outcomes.map(\.url), minDPI: dpis.min() ?? validated.maxDPI, maxDPI: dpis.max() ?? validated.maxDPI, totalSizeBytes: outcomes.reduce(0) { $0 + $1.sizeBytes }, renderTimeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000)
    }

    private static func openDocument(from pdfData: Data, password: String? = nil) throws -> CGPDFDocument {
        guard let provider = CGDataProvider(data: pdfData as CFData), let doc = CGPDFDocument(provider) else { throw ConversionError.invalidPDF }
        if doc.isEncrypted && !doc.unlockWithPassword("") {
            guard let pw = password, !pw.isEmpty else { throw ConversionError.passwordRequired }
            guard doc.unlockWithPassword(pw) else { throw ConversionError.wrongPassword }
        }
        return doc
    }

    private static func processPage(pdfData: Data, pageIndex: Int, outputURL: URL, settings: ConversionSettings, password: String?, strips: Int, cancel: CancelFlag) throws -> PageOutcome {
        try Task.checkCancellation()
        guard let cgPage = try openDocument(from: pdfData, password: password).page(at: pageIndex + 1) else {
            throw ConversionError.renderFailed(L10n.format("error.cannotGetPage", pageIndex + 1))
        }
        let render: (Int) throws -> Data = { try renderPage(pdfData: pdfData, cgPage: cgPage, pageIndex: pageIndex, dpi: $0, transparentBackground: settings.transparentBackground, password: password, strips: strips, cancel: cancel) }
        let (data, dpi): (Data, Int) = settings.qualityFirst ? (try render(settings.maxDPI), settings.maxDPI) : try renderWithSizeLimit(settings: settings, render: render)
        try Task.checkCancellation()
        if !settings.qualityFirst && data.count > settings.maxSizeBytes {
            throw ConversionError.sizeLimitExceeded(currentSizeMB: Double(data.count) / settings.sizeCalculationMode.bytesPerMB, limitMB: settings.maxSizeMB, minDPI: dpi)
        }
        do { try data.write(to: outputURL, options: .atomic) } catch { throw ConversionError.saveFailed(error.localizedDescription) }
        return PageOutcome(index: pageIndex, url: outputURL, sizeBytes: data.count, dpi: dpi)
    }

    private static func renderWithSizeLimit(settings: ConversionSettings, render: (Int) throws -> Data) throws -> (Data, Int) {
        let limit = settings.maxSizeBytes, bytesPerMB = settings.sizeCalculationMode.bytesPerMB, minDPI = settings.effectiveMinDPI, maxDPI = settings.maxDPI
        try Task.checkCancellation()
        let minData = try render(minDPI)
        if minData.count > limit {
            let curMB = Double(minData.count) / bytesPerMB
            throw ConversionError.minDPIConflict(minDPI: minDPI, minDPISizeMB: curMB, limitMB: settings.maxSizeMB, suggestion: L10n.format("error.minDPIConflictSuggestion", max(1, Int(ceil(curMB)))))
        }
        if minDPI >= maxDPI { return (minData, minDPI) }
        var low = minDPI, high = maxDPI, lowSize = max(1, minData.count), highSize: Int? = nil, bestData = minData, bestDPI = minDPI, iter = 0
        while high - low > 1 || highSize == nil {
            try Task.checkCancellation()
            let probe: Int
            if highSize == nil {
                let est = Double(low) * pow(Double(limit) / Double(lowSize), 1.0 / 1.8)
                probe = (!est.isFinite || est >= Double(high)) ? high : max(low + 1, min(high - 1, Int(est.rounded())))
            } else if let hs = highSize, hs > lowSize, iter % 3 != 2 {
                let r = log(Double(limit) / Double(lowSize)) / log(Double(hs) / Double(lowSize))
                probe = max(low + 1, min(high - 1, Int((Double(low) * pow(Double(high) / Double(low), r.isFinite ? max(0.15, min(0.85, r)) : 0.5)).rounded())))
            } else { probe = low + (high - low) / 2 }
            iter += 1
            let data = try render(probe)
            if data.count <= limit { low = probe; lowSize = max(1, data.count); bestData = data; bestDPI = probe; if probe == high { return (bestData, bestDPI) } }
            else { high = probe; highSize = data.count }
        }
        return (bestData, bestDPI)
    }

    static func renderGeometry(for cgPage: CGPDFPage, dpi: Int) throws -> RenderGeometry {
        let media = cgPage.getBoxRect(.mediaBox), rawCrop = cgPage.getBoxRect(.cropBox)
        let clipped = (rawCrop.isEmpty || rawCrop.isNull || rawCrop.isInfinite) ? media : rawCrop.intersection(media)
        let box = (clipped.isEmpty || clipped.isNull || clipped.isInfinite) ? media : clipped
        guard box.width > 0, box.height > 0, box.width.isFinite, box.height.isFinite else { throw ConversionError.renderFailed(L10n.string("error.invalidPDF")) }
        let rot = ((Int(cgPage.rotationAngle) % 360) + 360) % 360, q = (rot == 90 || rot == 270)
        let dW = q ? box.height : box.width, dH = q ? box.width : box.height, sc = CGFloat(dpi) / pdfBaseDPI
        let pxW = max(1, Int((dW * sc).rounded())), pxH = max(1, Int((dH * sc).rounded()))
        return RenderGeometry(cropBox: box, rotationAngle: rot, pixelWidth: pxW, pixelHeight: pxH, scaleX: CGFloat(pxW) / dW, scaleY: CGFloat(pxH) / dH)
    }

    private static func drawPage(_ cgPage: CGPDFPage, into buf: UnsafeMutablePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, fullHeight: Int, stripY1: Int, geometry g: RenderGeometry, transparent: Bool) -> Bool {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return false }
        memset(buf, transparent ? 0x00 : 0xFF, height * bytesPerRow)
        let alpha = transparent ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue
        guard let ctx = CGContext(data: buf, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow, space: cs, bitmapInfo: alpha) else { return false }
        ctx.interpolationQuality = .high; ctx.setShouldAntialias(true); ctx.saveGState()
        if height != fullHeight { ctx.translateBy(x: 0, y: -CGFloat(fullHeight - stripY1)) }
        ctx.scaleBy(x: g.scaleX, y: g.scaleY)
        switch g.rotationAngle {
        case 90: ctx.translateBy(x: 0, y: g.cropBox.width); ctx.rotate(by: -.pi / 2)
        case 180: ctx.translateBy(x: g.cropBox.width, y: g.cropBox.height); ctx.rotate(by: .pi)
        case 270: ctx.translateBy(x: g.cropBox.height, y: 0); ctx.rotate(by: .pi / 2)
        default: break
        }
        ctx.translateBy(x: -g.cropBox.minX, y: -g.cropBox.minY); ctx.clip(to: g.cropBox); ctx.drawPDFPage(cgPage); ctx.restoreGState()
        return true
    }

    static func renderPage(pdfData: Data, cgPage: CGPDFPage? = nil, pageIndex: Int, dpi: Int, transparentBackground: Bool = false, password: String? = nil, strips: Int = max(1, ProcessInfo.processInfo.activeProcessorCount), cancel: CancelFlag? = nil, forceStriped: Bool = false) throws -> Data {
        let page: CGPDFPage
        if let cgPage { page = cgPage }
        else if let p = try openDocument(from: pdfData, password: password).page(at: pageIndex + 1) { page = p }
        else { throw ConversionError.renderFailed(L10n.format("error.cannotGetPage", pageIndex + 1)) }
        let g = try renderGeometry(for: page, dpi: dpi), (pixels, ov) = g.pixelWidth.multipliedReportingOverflow(by: g.pixelHeight)
        guard !ov, pixels > 0 else { throw ConversionError.renderFailed(L10n.string("error.cannotCreateContext")) }
        guard strips > 1 && (forceStriped || pixels >= fusedStripPixelThreshold) else {
            return try renderPage(cgPage: page, dpi: dpi, transparentBackground: transparentBackground, strips: strips)
        }
        let png = FastPNGEncoder.encodeStrips(width: g.pixelWidth, height: g.pixelHeight, dpi: dpi, includeAlpha: transparentBackground, stripCount: min(strips, g.pixelHeight), cancel: cancel) { y0, y1, buf, bpr in
            guard cancel?.isCancelled != true, let wp = try? openDocument(from: pdfData, password: password).page(at: pageIndex + 1) else { return false }
            return drawPage(wp, into: buf, width: g.pixelWidth, height: y1 - y0, bytesPerRow: bpr, fullHeight: g.pixelHeight, stripY1: y1, geometry: g, transparent: transparentBackground)
        }
        if cancel?.isCancelled == true { throw ConversionError.cancelled }
        guard let png else { throw ConversionError.renderFailed(L10n.string("error.cannotGeneratePNG")) }
        return png
    }

    static func renderPage(cgPage: CGPDFPage, dpi: Int, transparentBackground: Bool = false, strips: Int = max(1, ProcessInfo.processInfo.activeProcessorCount)) throws -> Data {
        let g = try renderGeometry(for: cgPage, dpi: dpi), (bpr, o1) = g.pixelWidth.multipliedReportingOverflow(by: 4), (bytes, o2) = bpr.multipliedReportingOverflow(by: g.pixelHeight)
        guard !o1, !o2, bytes > 0 else { throw ConversionError.renderFailed(L10n.string("error.cannotCreateContext")) }
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: bytes); defer { buf.deallocate() }
        guard drawPage(cgPage, into: buf, width: g.pixelWidth, height: g.pixelHeight, bytesPerRow: bpr, fullHeight: g.pixelHeight, stripY1: g.pixelHeight, geometry: g, transparent: transparentBackground) else { throw ConversionError.renderFailed(L10n.string("error.cannotCreateContext")) }
        guard let png = FastPNGEncoder.encodeRGBA(buf, width: g.pixelWidth, height: g.pixelHeight, bytesPerRow: bpr, dpi: dpi, includeAlpha: transparentBackground, maxStrips: strips) else { throw ConversionError.renderFailed(L10n.string("error.cannotGeneratePNG")) }
        return png
    }
}
