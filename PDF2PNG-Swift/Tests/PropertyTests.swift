import XCTest
import CoreGraphics
import ImageIO
@testable import PDF2PNG

/// Deterministic SplitMix64 PRNG for reproducible property-based testing.
struct SeededRNG: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func int(in range: ClosedRange<Int>) -> Int { Int.random(in: range, using: &self) }
    mutating func double(in range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &self) }
    mutating func bool() -> Bool { Bool.random(using: &self) }
    mutating func pick<T>(_ items: [T]) -> T { items[int(in: 0...(items.count - 1))] }
}

/// Property-based test suite turning EVERY historical pdf2png bug into a seeded randomized property.
final class PropertyTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGPropTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private func makeNoisyPDF(at url: URL, seed: UInt64, pages: Int = 1, size: CGSize = CGSize(width: 180, height: 180)) throws {
        var box = CGRect(origin: .zero, size: size)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        var rng = SeededRNG(seed: seed)
        let w = 128, h = 128
        for p in 0..<pages {
            var px = [UInt8](repeating: 255, count: w * h * 4)
            for i in stride(from: 0, to: px.count, by: 4) {
                let v = rng.next()
                px[i] = UInt8((v >> 16) & 0xFF)
                px[i + 1] = UInt8((v >> 8) & 0xFF)
                px[i + 2] = UInt8(v & 0xFF)
            }
            let cs = CGColorSpaceCreateDeviceRGB()
            let bctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            let img = bctx.makeImage()!
            ctx.beginPDFPage(nil)
            ctx.draw(img, in: box)
            // Unique stripe per page so pages differ deterministically
            ctx.setFillColor(CGColor(red: Double((p * 37) % 255) / 255, green: 0.2, blue: 0.8, alpha: 1))
            ctx.fill(CGRect(x: 4, y: 4, width: 20, height: 20))
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    private func decodeRGB24(pngData: Data) throws -> (width: Int, height: Int, dpi: Double, rgb: [UInt8]) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = img.width, h = img.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        var rgb = [UInt8](repeating: 0, count: w * h * 3)
        for i in 0..<(w * h) {
            rgb[i * 3] = rgba[i * 4]
            rgb[i * 3 + 1] = rgba[i * 4 + 1]
            rgb[i * 3 + 2] = rgba[i * 4 + 2]
        }
        return (w, h, props[kCGImagePropertyDPIWidth] as? Double ?? 0, rgb)
    }

    // MARK: - Bug #1: Size-limit safety & non-clobbering on conflict

    func testProperty_Bug1_SizeLimitAlwaysRespectedAndConflictNeverClobbers() async throws {
        var rng = SeededRNG(seed: 0xB06_0001)
        let pdfURL = tempDir.appendingPathComponent("prop_size.pdf")
        try makeNoisyPDF(at: pdfURL, seed: 42, pages: 1, size: CGSize(width: 200, height: 200))
        let converter = PDFConverter()

        for trial in 0..<20 {
            let minDPI = rng.int(in: 72...220)
            let maxDPI = rng.int(in: minDPI...320)
            let maxSizeMB = rng.pick([0.01, 0.03, 0.08, 0.15, 0.30, 1.0])
            let mode: ConversionSettings.SizeCalculationMode = rng.bool() ? .safe : .aggressive

            let outDir = tempDir.appendingPathComponent("t1_\(trial)", isDirectory: true)
            try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
            let targetPNG = outDir.appendingPathComponent("prop_size.png")
            let sentinel = Data("sentinel-\(trial)".utf8)
            try sentinel.write(to: targetPNG)

            let settings = ConversionSettings(maxSizeMB: maxSizeMB, minDPI: minDPI, maxDPI: maxDPI, qualityFirst: false, sizeCalculationMode: mode, outputDirectory: outDir)
            do {
                let res = try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }
                let diskBytes = try Data(contentsOf: targetPNG)
                XCTAssertEqual(diskBytes.count, res.totalSizeBytes, "trial \(trial)")
                XCTAssertLessThanOrEqual(diskBytes.count, settings.maxSizeBytes, "trial \(trial) exceeded limit")
                XCTAssertGreaterThanOrEqual(res.minDPI, settings.effectiveMinDPI, "trial \(trial)")
                XCTAssertLessThanOrEqual(res.maxDPI, settings.maxDPI, "trial \(trial)")
                _ = try decodeRGB24(pngData: diskBytes)
            } catch PDFConverter.ConversionError.minDPIConflict {
                // Conflict must NEVER clobber or delete pre-existing file
                let survived = try Data(contentsOf: targetPNG)
                XCTAssertEqual(survived, sentinel, "trial \(trial) clobbered existing file on conflict")
            }
        }
    }

    // MARK: - Bug #2: Order-independent DPI & Quality-First low DPI

    func testProperty_Bug2_OrderIndependentDPISettingsAndQualityFirstLowDPI() {
        var rng = SeededRNG(seed: 0xB06_0002)
        for trial in 0..<300 {
            let rawMin = rng.int(in: -200...4000)
            let rawMax = rng.int(in: -200...4000)
            let qf = rng.bool()

            var a = ConversionSettings.default
            a.qualityFirst = qf; a.minDPI = rawMin; a.maxDPI = rawMax

            var b = ConversionSettings.default
            b.qualityFirst = qf; b.maxDPI = rawMax; b.minDPI = rawMin

            XCTAssertEqual(a, b, "trial \(trial): setting min/max order must commute")
            XCTAssertEqual(a.maxDPI, ConversionSettings.clampDPI(rawMax))
            XCTAssertEqual(a.validated().maxDPI, ConversionSettings.clampDPI(rawMax), "trial \(trial): validate must never raise maxDPI")

            if qf {
                let cliMax = rng.int(in: 72...2400)
                let p1 = CLIArgumentParser.parse(arguments: ["a.pdf", "-q", "--max-dpi", "\(cliMax)"])
                let p2 = CLIArgumentParser.parse(arguments: ["--max-dpi", "\(cliMax)", "a.pdf", "--quality-first"])
                guard case .success(.convert(let c1)) = p1, case .success(.convert(let c2)) = p2 else {
                    return XCTFail("trial \(trial): expected CLI success")
                }
                XCTAssertEqual(c1.settings.maxDPI, cliMax)
                XCTAssertEqual(c1.settings, c2.settings)
            } else {
                let d1 = rng.int(in: 72...2400), d2 = rng.int(in: 72...2400)
                let r1 = CLIArgumentParser.parse(arguments: ["a.pdf", "--min-dpi", "\(d1)", "--max-dpi", "\(d2)"])
                let r2 = CLIArgumentParser.parse(arguments: ["a.pdf", "--max-dpi", "\(d2)", "--min-dpi", "\(d1)"])
                XCTAssertEqual(r1, r2, "trial \(trial): CLI min/max order must commute")
                if d1 <= d2 {
                    guard case .success(.convert(let c)) = r1 else { return XCTFail("trial \(trial)") }
                    XCTAssertEqual(c.settings.minDPI, d1)
                    XCTAssertEqual(c.settings.maxDPI, d2)
                } else {
                    XCTAssertEqual(r1, .failure(.invalidDPIRange(min: d1, max: d2)))
                }
            }
        }
    }

    // MARK: - Bug #3: Concurrent multi-page rendering determinism

    func testProperty_Bug3_ConcurrentMultiPageRenderingMatchesSerialBitForBit() async throws {
        var rng = SeededRNG(seed: 0xB06_0003)
        let pdfURL = tempDir.appendingPathComponent("concurrent.pdf")
        try makeNoisyPDF(at: pdfURL, seed: 99, pages: 6, size: CGSize(width: 96, height: 96))

        let refDir = tempDir.appendingPathComponent("ref_serial", isDirectory: true)
        let baseSettings = ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: refDir)
        let refResult = try await PDFConverter(maxConcurrentPages: 1).convert(pdfURL: pdfURL, settings: baseSettings) { _ in }
        let refDecoded = try refResult.outputURLs.map { try decodeRGB24(pngData: Data(contentsOf: $0)).rgb }

        for trial in 0..<6 {
            let workers = rng.int(in: 2...8)
            let outDir = tempDir.appendingPathComponent("par_\(trial)", isDirectory: true)
            let settings = ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir)
            let res = try await PDFConverter(maxConcurrentPages: workers).convert(pdfURL: pdfURL, settings: settings) { _ in }
            XCTAssertEqual(res.outputURLs.map(\.lastPathComponent), refResult.outputURLs.map(\.lastPathComponent))
            for idx in 0..<res.outputURLs.count {
                let decoded = try decodeRGB24(pngData: Data(contentsOf: res.outputURLs[idx]))
                XCTAssertEqual(decoded.rgb, refDecoded[idx], "trial \(trial) page \(idx) pixel mismatch under concurrency=\(workers)")
            }
        }
    }

    // MARK: - Bug #4: AppState cancel / double-launch / FSM monotonicity

    @MainActor
    func testProperty_Bug4_AppStateRandomCancelAndReentrySequencesNeverDeadlock() async throws {
        var rng = SeededRNG(seed: 0xB06_0004)
        let pdfURL = tempDir.appendingPathComponent("fsm.pdf")
        try makeNoisyPDF(at: pdfURL, seed: 7, pages: 3, size: CGSize(width: 120, height: 120))
        let outDir = tempDir.appendingPathComponent("fsm_out", isDirectory: true)

        let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true), persistSettings: false)
        for trial in 0..<15 {
            state.addFiles([pdfURL])
            state.launchConversion(outputDirectory: outDir, openOutputInFinder: false)
            if rng.bool() { state.launchConversion(outputDirectory: outDir, openOutputInFinder: false) } // double launch
            let delayNs = UInt64(rng.int(in: 0...3)) * 1_000_000
            if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
            state.cancelConversion()
            XCTAssertFalse(state.isConverting, "trial \(trial): cancel must immediately clear isConverting")
            XCTAssertTrue(state.tasks.allSatisfy(\.status.isCompleted), "trial \(trial): no pending/converting task may remain")
        }

        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(state.isConverting)
        state.clearFiles()
        state.addFiles([pdfURL])
        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertFalse(state.isConverting)
        if case .completed = state.tasks.first?.status {} else { XCTFail("Expected clean completion after cancel stress") }
    }

    // MARK: - Bug #5: Localization completeness, format-specifier parity, concurrency

    func testProperty_Bug5_AllErrorsLocalizedWithoutRawKeysOrFormatMismatch() async throws {
        let enBundle = LocalizationStore.resolveBundle(for: "en")
        let zhBundle = LocalizationStore.resolveBundle(for: "zh-Hans")
        let enDict = try XCTUnwrap(NSDictionary(contentsOf: XCTUnwrap(enBundle.url(forResource: "Localizable", withExtension: "strings"))) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: XCTUnwrap(zhBundle.url(forResource: "Localizable", withExtension: "strings"))) as? [String: String])

        XCTAssertEqual(Set(enDict.keys), Set(zhDict.keys))
        let regex = try NSRegularExpression(pattern: "%(?:\\d+\\$)?[-+#0 ]*(?:\\d+)?(?:\\.\\d+)?[@dDuUxXoOfeEgGcCsSp]")
        for (key, enVal) in enDict {
            let zhVal = try XCTUnwrap(zhDict[key])
            let enSpecs = regex.matches(in: enVal, range: NSRange(enVal.startIndex..., in: enVal)).map { String(enVal[Range($0.range, in: enVal)!]) }
            let zhSpecs = regex.matches(in: zhVal, range: NSRange(zhVal.startIndex..., in: zhVal)).map { String(zhVal[Range($0.range, in: zhVal)!]) }
            XCTAssertEqual(enSpecs, zhSpecs, "Format specifier mismatch for key \(key): en=\(enSpecs) zh=\(zhSpecs)")
        }

        let previous = LocalizationStore.shared.languageCode
        defer { LocalizationStore.shared.setLanguage(previous) }

        var rng = SeededRNG(seed: 0xB06_0005)
        for lang in ["en", "zh-Hans"] {
            LocalizationStore.shared.setLanguage(lang)
            for _ in 0..<40 {
                let dpi = rng.int(in: 72...2400)
                let cur = rng.double(in: 0.01...99.0), lim = rng.double(in: 0.01...99.0)
                let errors: [PDFConverter.ConversionError] = [
                    .fileNotFound("/tmp/doc_\(dpi).pdf"),
                    .invalidPDF,
                    .renderFailed("err-\(dpi)"),
                    .saveFailed("disk-\(dpi)"),
                    .cancelled,
                    .sizeLimitExceeded(currentSizeMB: cur, limitMB: lim, minDPI: dpi),
                    .minDPIConflict(minDPI: dpi, minDPISizeMB: cur, limitMB: lim, suggestion: L10n.format("error.minDPIConflictSuggestion", max(1, Int(ceil(cur)))))
                ]
                for err in errors {
                    let msg = err.localizedDescription
                    XCTAssertFalse(msg.contains("error."), "Raw key leaked in \(lang): \(msg)")
                    XCTAssertFalse(msg.contains("%@") || msg.contains("%d") || msg.contains("%.2f"), "Unformatted token in \(lang): \(msg)")
                    if lang == "en" {
                        let hasCJK = msg.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                        XCTAssertFalse(hasCJK, "Chinese text leaked into English error: \(msg)")
                    }
                }
            }
        }

        // Concurrent read/write stress on LocalizationStore (data-race check)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    for j in 0..<50 {
                        if i % 2 == 0 { LocalizationStore.shared.setLanguage(j % 2 == 0 ? "en" : "zh-Hans") }
                        else { _ = L10n.format("error.fileNotFound", "x.pdf") }
                    }
                }
            }
        }
    }

    // MARK: - Bug #6: System launch flags never trigger CLI

    func testProperty_Bug6_SystemLaunchFlagsNeverTriggerCLIMode() {
        var rng = SeededRNG(seed: 0xB06_0006)
        let nsKeys = ["-NSDocumentRevisionsDebugMode", "-NSAppSleepDisabled", "-AppleLanguages", "-AppleLocale", "-ApplePersistenceIgnoreState"]
        let vals = ["YES", "NO", "(en)", "en_US", "1"]

        for trial in 0..<250 {
            var raw = ["PDF2PNG"]
            for _ in 0..<rng.int(in: 0...5) {
                if rng.bool() {
                    raw.append("-psn_0_\(rng.int(in: 1000...999_999))")
                } else {
                    raw.append(rng.pick(nsKeys))
                    if rng.bool() { raw.append(rng.pick(vals)) }
                }
            }
            XCTAssertFalse(CLIArgumentParser.shouldRunCLI(rawArguments: raw), "trial \(trial): \(raw)")

            let userArgs = rng.bool() ? ["-q", "file\(trial).pdf"] : ["--", "-NSLiteral\(trial).pdf"]
            let mixed = raw + userArgs
            XCTAssertTrue(CLIArgumentParser.shouldRunCLI(rawArguments: mixed))
            XCTAssertEqual(CLIArgumentParser.filterSystemArguments(mixed), userArgs)
        }
    }

    // MARK: - Bug #7: CLI case-insensitive PDFs + nested missing output directories

    func testProperty_Bug7_CLICaseInsensitivePDFsAndNestedMissingOutputDirs() async throws {
        var rng = SeededRNG(seed: 0xB06_0007)
        let exts = ["pdf", "PDF", "Pdf", "pDf"]
        for trial in 0..<10 {
            let fileCount = rng.int(in: 1...3)
            var paths: [String] = []
            for f in 0..<fileCount {
                let url = tempDir.appendingPathComponent("doc_\(trial)_\(f).\(rng.pick(exts))")
                try makeNoisyPDF(at: url, seed: UInt64(trial * 10 + f), pages: 1, size: CGSize(width: 40, height: 40))
                paths.append(url.path)
            }
            let outDir = tempDir.appendingPathComponent("nested_\(trial)/a/b/c", isDirectory: true)
            let code = await CLIHandler.run(arguments: paths + ["-q", "--max-dpi", "72", "-o", outDir.path])
            XCTAssertEqual(code, 0, "trial \(trial)")
            for f in 0..<fileCount {
                XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("doc_\(trial)_\(f).png").path))
            }
        }
    }

    // MARK: - Bug #8: FastPNGEncoder pixel-exact losslessness across random & edge geometries

    func testProperty_Bug8_FastPNGEncoderLosslessAcrossEdgeAndRandomDimensions() throws {
        var rng = SeededRNG(seed: 0xB06_0008)
        let edgeCases: [(Int, Int, Int, Int)] = [
            (1, 1, 0, 8), (1, 17, 0, 8), (17, 1, 0, 8), (2, 3, 4, 4),
            (13, 19, 12, 8), (257, 131, 16, 8), (64, 65, 8, 12), (333, 211, 20, 8)
        ]
        var cases = edgeCases
        for _ in 0..<24 {
            cases.append((rng.int(in: 1...300), rng.int(in: 1...300), rng.int(in: 0...4) * 4, rng.int(in: 1...12)))
        }

        for (idx, (w, h, extraStride, strips)) in cases.enumerated() {
            let bpr = w * 4 + extraStride
            var rgba = [UInt8](repeating: 0, count: bpr * h)
            var expectedRGB = [UInt8](repeating: 0, count: w * h * 3)
            for y in 0..<h {
                for x in 0..<w {
                    let v = rng.next()
                    let r = UInt8(v & 0xFF), g = UInt8((v >> 8) & 0xFF), b = UInt8((v >> 16) & 0xFF)
                    let si = y * bpr + x * 4
                    rgba[si] = r; rgba[si + 1] = g; rgba[si + 2] = b; rgba[si + 3] = 255
                    let di = (y * w + x) * 3
                    expectedRGB[di] = r; expectedRGB[di + 1] = g; expectedRGB[di + 2] = b
                }
            }
            let dpi = rng.int(in: 72...2400)
            let png = try XCTUnwrap(rgba.withUnsafeBufferPointer {
                FastPNGEncoder.encodeRGBA($0.baseAddress!, width: w, height: h, bytesPerRow: bpr, dpi: dpi, maxStrips: strips)
            }, "case \(idx) (\(w)x\(h), stride+\(extraStride), strips=\(strips)) failed to encode")

            let decoded = try decodeRGB24(pngData: png)
            XCTAssertEqual(decoded.width, w)
            XCTAssertEqual(decoded.height, h)
            XCTAssertEqual(Int(decoded.dpi.rounded()), dpi, "case \(idx): DPI roundtrip mismatch")
            XCTAssertEqual(decoded.rgb, expectedRGB, "case \(idx): pixel mismatch for \(w)x\(h) strips=\(strips)")
        }
    }

    // MARK: - Bug #9: Non-finite & extreme settings boundedness + idempotence

    func testProperty_Bug9_SettingsBoundednessAndCodableIdempotence() throws {
        var rng = SeededRNG(seed: 0xB06_0009)
        let specialDoubles: [Double] = [.nan, .infinity, -.infinity, -0.0, 0.0, .leastNonzeroMagnitude, -1e100, 1e100, 0.009, 0.01, 2.5, 99.99, 100.0, 100.01]
        let specialInts: [Int] = [Int.min, -1000, 0, 71, 72, 150, 600, 2400, 2401, Int.max]

        for trial in 0..<500 {
            let sz = trial < specialDoubles.count ? specialDoubles[trial] : rng.double(in: -50...200)
            let lo = trial < specialInts.count ? specialInts[trial] : rng.int(in: -500...4000)
            let hi = rng.int(in: -500...4000)
            let qf = rng.bool()
            let mode: ConversionSettings.SizeCalculationMode = rng.bool() ? .safe : .aggressive

            let s = ConversionSettings(maxSizeMB: sz, minDPI: lo, maxDPI: hi, qualityFirst: qf, sizeCalculationMode: mode)
            let v1 = s.validated()
            let v2 = v1.validated()

            XCTAssertTrue(v1.isValid, "trial \(trial)")
            XCTAssertEqual(v1, v2, "trial \(trial): validate must be idempotent")
            XCTAssertGreaterThanOrEqual(v1.maxSizeBytes, 1)
            XCTAssertLessThanOrEqual(Double(v1.maxSizeBytes), v1.maxSizeMB * mode.bytesPerMB)

            let encoded = try JSONEncoder().encode(v1)
            let decoded = try JSONDecoder().decode(ConversionSettings.self, from: encoded)
            XCTAssertEqual(decoded, v1)
        }
    }

    // MARK: - Bug #10: Drop deduplication & case-insensitive batch output uniqueness (I7)

    @MainActor
    func testProperty_Bug10_DropDeduplicationAndBatchOutputCollisionFreedom() async throws {
        var rng = SeededRNG(seed: 0xB06_0010)
        for trial in 0..<100 {
            var urls: [URL] = []
            let count = rng.int(in: 2...8)
            for i in 0..<count {
                let dir = tempDir.appendingPathComponent("d\(rng.int(in: 0...3))")
                let base = rng.pick(["Report", "report", "REPORT", "Report (2)", "invoice"])
                urls.append(dir.appendingPathComponent("\(base).pdf"))
                if rng.bool() { urls.append(dir.appendingPathComponent("sub/../\(base).pdf")) } // alias
                if rng.bool() { urls.append(dir.appendingPathComponent("ignore_\(i).txt")) }
            }

            let state = AppState(settings: .default, persistSettings: false)
            state.addFiles(urls)
            let added = state.pendingFiles.map(\.url)
            XCTAssertTrue(added.allSatisfy { $0.pathExtension.lowercased() == "pdf" })
            XCTAssertEqual(added.count, Set(added).count, "trial \(trial): duplicate URLs survived addFiles")

            let sharedOut = tempDir.appendingPathComponent("shared_\(trial)", isDirectory: true)
            let names = PDFConverter.resolveOutputBaseNames(for: added, sharedOutputDirectory: sharedOut)
            XCTAssertEqual(names.count, Set(names.map { $0.lowercased() }).count, "trial \(trial): case-insensitive output collision: \(names)")
        }

        // End-to-end collision test: two different PDFs named Report.pdf & report.pdf -> 2 distinct PNGs
        let d1 = tempDir.appendingPathComponent("col_a", isDirectory: true)
        let d2 = tempDir.appendingPathComponent("col_b", isDirectory: true)
        let out = tempDir.appendingPathComponent("col_out", isDirectory: true)
        try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
        let f1 = d1.appendingPathComponent("Report.pdf")
        let f2 = d2.appendingPathComponent("report.pdf")
        try makeNoisyPDF(at: f1, seed: 111, pages: 1, size: CGSize(width: 40, height: 40))
        try makeNoisyPDF(at: f2, seed: 222, pages: 1, size: CGSize(width: 40, height: 40))

        let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true), persistSettings: false)
        state.addFiles([f1, f2])
        await state.runConversion(outputDirectory: out, openOutputInFinder: false)
        XCTAssertEqual(state.tasks.count, 2)
        let png1 = out.appendingPathComponent("Report.png")
        let png2 = out.appendingPathComponent("report (2).png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: png1.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: png2.path))
        XCTAssertNotEqual(try Data(contentsOf: png1), try Data(contentsOf: png2))
    }

    // MARK: - Bug #11: Partial retry isolates pendingFiles, guards completed tasks, deduplicates retained outputs, and scopes batch reveal

    @MainActor
    func testProperty_Bug11_PartialRetryIsolationBasenameProtectionAndBatchScopedReveal() async throws {
        var rng = SeededRNG(seed: 0xB06_0011)
        let goodSeed = tempDir.appendingPathComponent("retry_seed.pdf")
        try makeNoisyPDF(at: goodSeed, seed: 77, pages: 1, size: CGSize(width: 48, height: 48))

        for trial in 0..<8 {
            let outDir = tempDir.appendingPathComponent("b11_out_\(trial)", isDirectory: true)
            let count = rng.int(in: 2...4)
            var pdfs: [URL] = []
            var brokenFlags: [Bool] = []
            for i in 0..<count {
                let sub = tempDir.appendingPathComponent("b11_t\(trial)_d\(i)", isDirectory: true)
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                let pdf = sub.appendingPathComponent("SameName.pdf")
                let broken = (i == count - 1) ? true : rng.bool()
                if broken { try Data("corrupt-\(i)".utf8).write(to: pdf) }
                else { try FileManager.default.copyItem(at: goodSeed, to: pdf) }
                pdfs.append(pdf); brokenFlags.append(broken)
            }
            let extraPending = tempDir.appendingPathComponent("b11_extra_\(trial).pdf")
            try FileManager.default.copyItem(at: goodSeed, to: extraPending)

            let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir), persistSettings: false)
            state.addFiles(pdfs)
            await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
            state.addFiles([extraPending]) // unrelated pending item must never be touched by retry

            // Property 1: retrying any already-completed task is a strict no-op
            if let doneTask = state.tasks.first(where: { if case .completed = $0.status { return true }; return false }) {
                await state.runRetryTask(doneTask.id, outputDirectory: outDir, openOutputInFinder: false)
                XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])
            }

            // Property 2: retrying while still broken produces EMPTY lastBatchOutputURLs (never leaks earlier completed outputs!)
            await state.runRetryFailed(outputDirectory: outDir, openOutputInFinder: false)
            XCTAssertTrue(state.lastBatchOutputURLs.isEmpty, "trial \(trial): failed retry leaked previous batch outputs")
            XCTAssertTrue(state.lastBatchHadFailures)
            XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])

            // Property 3: after repairing broken PDFs, retry succeeds AND all output filenames across retained+retried are distinct
            for (pdf, broken) in zip(pdfs, brokenFlags) where broken { try Data(contentsOf: goodSeed).write(to: pdf) }
            await state.runRetryFailed(outputDirectory: outDir, openOutputInFinder: false)
            XCTAssertFalse(state.hasFailedOrCancelledTasks)
            XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])
            let allOutNames = state.completedOutputURLs.map { $0.lastPathComponent.lowercased() }
            XCTAssertEqual(allOutNames.count, count, "trial \(trial)")
            XCTAssertEqual(Set(allOutNames).count, count, "trial \(trial): retry overwrote retained output: \(allOutNames)")
        }
    }

    // MARK: - Bug #12: DropCollector batches arbitrary multi-file drops into 1 exact-order callback

    @MainActor
    func testProperty_Bug12_DropCollectorBatchesArbitraryProviderCountsInExactOrder() throws {
        var rng = SeededRNG(seed: 0xB06_0012)
        for trial in 0..<20 {
            let n = rng.int(in: 1...12)
            var urls: [URL] = []
            var expectedSkipped = 0
            for i in 0..<n {
                let isPDF = rng.bool()
                let u = tempDir.appendingPathComponent("drop_\(trial)_\(i).\(isPDF ? "pdf" : "txt")")
                try Data("x".utf8).write(to: u)
                urls.append(u)
                if !isPDF { expectedSkipped += 1 }
            }
            let providers = urls.map { NSItemProvider(object: $0 as NSURL) }
            let exp = expectation(description: "drop_\(trial)")
            var calls = 0, received: [URL] = []
            XCTAssertTrue(PDFDropHelper.handleDrop(providers: providers) { got in
                calls += 1; received = got; exp.fulfill()
            })
            wait(for: [exp], timeout: 3.0)
            XCTAssertEqual(calls, 1, "trial \(trial): expected exactly 1 aggregated callback")
            XCTAssertEqual(received, urls.map(\.standardizedFileURL), "trial \(trial): drop order corrupted")

            let state = AppState(settings: .default, persistSettings: false)
            state.addFiles(received)
            XCTAssertEqual(state.pendingFiles.count, n - expectedSkipped)
            if expectedSkipped > 0 {
                XCTAssertTrue(state.toastMessage?.contains("\(expectedSkipped)") ?? false, "trial \(trial): toast missing count \(expectedSkipped)")
            } else {
                XCTAssertNil(state.toastMessage)
            }
        }
    }

    // MARK: - Bug #13: Cold-launch OpenFileInbox buffers without loss or reordering

    @MainActor
    func testProperty_Bug13_OpenFileInboxColdAndWarmLaunchNeverDropsOrReordersURLs() {
        var rng = SeededRNG(seed: 0xB06_0013)
        defer { OpenFileInbox.shared.reset() }
        for trial in 0..<40 {
            OpenFileInbox.shared.reset()
            var expected: [URL] = []
            let preBatches = rng.int(in: 0...4), postBatches = rng.int(in: 0...4)
            var seq = 0
            for _ in 0..<preBatches {
                let batch = (0..<rng.int(in: 1...3)).map { _ -> URL in
                    defer { seq += 1 }
                    return tempDir.appendingPathComponent("inbox_\(trial)_\(seq).pdf").standardizedFileURL
                }
                expected.append(contentsOf: batch)
                OpenFileInbox.shared.enqueue(batch)
            }
            var received: [URL] = []
            OpenFileInbox.shared.attach { received.append(contentsOf: $0) }
            for _ in 0..<postBatches {
                let batch = (0..<rng.int(in: 1...3)).map { _ -> URL in
                    defer { seq += 1 }
                    return tempDir.appendingPathComponent("inbox_\(trial)_\(seq).pdf").standardizedFileURL
                }
                expected.append(contentsOf: batch)
                OpenFileInbox.shared.enqueue(batch)
            }
            XCTAssertEqual(received, expected, "trial \(trial): inbox dropped or reordered URLs")
        }
    }

    // MARK: - Bug #14: PageRangeParser grammar soundness & bounds safety

    func testProperty_Bug14_PageRangeParserGrammarSoundnessAndBoundsSafety() throws {
        var rng = SeededRNG(seed: 0xB06_0014)
        for trial in 0..<150 {
            let pageCount = rng.int(in: 1...40)
            let tokenCount = rng.int(in: 1...6)
            var parts: [String] = [], reference = Set<Int>()
            for _ in 0..<tokenCount {
                let kind = rng.int(in: 0...3)
                switch kind {
                case 0: // single page
                    let p = rng.int(in: 1...pageCount)
                    parts.append("\(p)"); reference.insert(p - 1)
                case 1: // closed range (may extend past pageCount -> clamped)
                    let lo = rng.int(in: 1...pageCount), hi = rng.int(in: lo...(pageCount + 5))
                    let dash = rng.pick(["-", "–", " - "])
                    parts.append("\(lo)\(dash)\(hi)")
                    for p in lo...min(hi, pageCount) { reference.insert(p - 1) }
                case 2: // open-ended N-
                    let lo = rng.int(in: 1...pageCount)
                    parts.append("\(lo)-")
                    for p in lo...pageCount { reference.insert(p - 1) }
                default: // open-start -N
                    let hi = rng.int(in: 1...(pageCount + 3))
                    parts.append("-\(hi)")
                    for p in 1...min(hi, pageCount) { reference.insert(p - 1) }
                }
            }
            let sep = rng.pick([",", ", ", "，"])
            let spec = parts.joined(separator: sep)
            XCTAssertTrue(PageRangeParser.isValidSyntax(spec), "trial \(trial): valid spec rejected: \(spec)")
            let resolved = try PageRangeParser.resolve(spec, pageCount: pageCount)
            XCTAssertEqual(resolved, reference.sorted(), "trial \(trial): mismatch for '\(spec)' on \(pageCount)p")
            XCTAssertTrue(resolved.allSatisfy { (0..<pageCount).contains($0) })
        }

        // Malformed expressions must always fail both syntax check and resolve
        let badSpecs = ["0", "0-5", "-0", "5-2", "10-1", "-", "1,,2", ",1", "1,", "1-2-3", "a", "1,a", "2--4"]
        for bad in badSpecs {
            XCTAssertFalse(PageRangeParser.isValidSyntax(bad), "malformed accepted: \(bad)")
            XCTAssertThrowsError(try PageRangeParser.resolve(bad, pageCount: 20))
        }
    }

    // MARK: - Bug #15: Transparent RGBA32 unpremultiply roundtrip + fused strip bit-exactness across /Rotate & CropBox

    func testProperty_Bug15_TransparentRGBAAndFusedStripBitExactness() throws {
        var rng = SeededRNG(seed: 0xB06_0015)
        // 1. Random premultiplied RGBA buffers across random dimensions and strip counts
        for trial in 0..<30 {
            let w = rng.int(in: 1...97), h = rng.int(in: 1...97), strips = rng.int(in: 1...10)
            var rgba = [UInt8](repeating: 0, count: w * h * 4)
            for i in stride(from: 0, to: rgba.count, by: 4) {
                let a = UInt8(rng.pick([0, 255, rng.int(in: 1...254)]))
                rgba[i + 3] = a
                if a > 0 {
                    rgba[i] = UInt8(rng.int(in: 0...Int(a)))
                    rgba[i + 1] = UInt8(rng.int(in: 0...Int(a)))
                    rgba[i + 2] = UInt8(rng.int(in: 0...Int(a)))
                }
            }
            let png = try XCTUnwrap(rgba.withUnsafeBufferPointer {
                FastPNGEncoder.encodeRGBA($0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, dpi: 150, includeAlpha: true, maxStrips: strips)
            }, "trial \(trial)")
            XCTAssertEqual(png[25], 6, "trial \(trial): expected RGBA colorType=6")
            let decoded = try decodePremulRGBA(png)
            XCTAssertEqual(decoded.w, w); XCTAssertEqual(decoded.h, h)
            for i in stride(from: 0, to: rgba.count, by: 4) {
                let a = rgba[i + 3]
                XCTAssertEqual(decoded.px[i + 3], a, "trial \(trial): alpha mismatch")
                let tol = (a == 0 || a == 255) ? 0 : 1
                XCTAssertLessThanOrEqual(abs(Int(decoded.px[i]) - Int(rgba[i])), tol)
                XCTAssertLessThanOrEqual(abs(Int(decoded.px[i + 1]) - Int(rgba[i + 1])), tol)
                XCTAssertLessThanOrEqual(abs(Int(decoded.px[i + 2]) - Int(rgba[i + 2])), tol)
            }
        }

        // 2. Fused multi-strip PDF render matches single-strip render BIT-FOR-BIT across all /Rotate angles, CropBox, and alpha!
        for angle in [0, 90, 180, 270] {
            for alpha in [false, true] {
                let url = tempDir.appendingPathComponent("fused_\(angle)_\(alpha).pdf")
                var media = CGRect(x: 0, y: 0, width: 120, height: 90)
                var crop = CGRect(x: 10, y: 8, width: 96, height: 70)
                let dict: [CFString: Any] = [
                    kCGPDFContextMediaBox: Data(bytes: &media, count: MemoryLayout<CGRect>.size),
                    kCGPDFContextCropBox: Data(bytes: &crop, count: MemoryLayout<CGRect>.size)
                ]
                let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &media, nil))
                ctx.beginPDFPage(dict as CFDictionary)
                ctx.setFillColor(CGColor(red: 0.9, green: 0.25, blue: 0.1, alpha: 0.6))
                ctx.fill(CGRect(x: 15, y: 12, width: 50, height: 40))
                ctx.setFillColor(CGColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1))
                ctx.fillEllipse(in: CGRect(x: 40, y: 20, width: 48, height: 48))
                ctx.endPDFPage(); ctx.closePDF()
                // Patch /Rotate using PDFKit if non-zero
                if angle != 0 {
                    let data = try Data(contentsOf: url)
                    var str = String(decoding: data, as: UTF8.self)
                    if let r = str.range(of: "/Type /Page") { str.replaceSubrange(r, with: "/Type /Page /Rotate \(angle)") }
                    try Data(str.utf8).write(to: url)
                }
                let pdfData = try Data(contentsOf: url)
                let single = try PDFConverter.renderPage(pdfData: pdfData, pageIndex: 0, dpi: 150, transparentBackground: alpha, strips: 1)
                let fused = try PDFConverter.renderPage(pdfData: pdfData, pageIndex: 0, dpi: 150, transparentBackground: alpha, strips: 7, forceStriped: true)
                let d1 = try decodePremulRGBA(single), d2 = try decodePremulRGBA(fused)
                XCTAssertEqual(d1.w, d2.w); XCTAssertEqual(d1.h, d2.h)
                XCTAssertEqual(d1.px, d2.px, "Pixel mismatch between single-buffer and 7-strip fused render (angle=\(angle), alpha=\(alpha))")
            }
        }
    }

    // MARK: - Bug #16: Recursive folder expander symlink-cycle termination, package skip, & cap safety

    func testProperty_Bug16_RecursiveFolderExpanderTerminationAndSafety() throws {
        var rng = SeededRNG(seed: 0xB06_0016)
        for trial in 0..<15 {
            let root = tempDir.appendingPathComponent("exp_\(trial)", isDirectory: true)
            let subA = root.appendingPathComponent("a", isDirectory: true)
            let subB = root.appendingPathComponent("b", isDirectory: true)
            let hidden = root.appendingPathComponent(".secret", isDirectory: true)
            let appPkg = root.appendingPathComponent("Tool.app", isDirectory: true)
            for d in [subA, subB, hidden, appPkg] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }

            let nValid = rng.int(in: 2...8)
            var validPaths = Set<URL>()
            for i in 0..<nValid {
                let targetDir = rng.bool() ? subA : subB
                let u = targetDir.appendingPathComponent("doc_\(i).pdf").standardizedFileURL
                try Data("pdf".utf8).write(to: u); validPaths.insert(u)
            }
            try Data("no".utf8).write(to: hidden.appendingPathComponent("h.pdf"))
            try Data("no".utf8).write(to: appPkg.appendingPathComponent("p.pdf"))
            // Mutual + parent symlink cycles
            try FileManager.default.createSymbolicLink(at: subA.appendingPathComponent("to_root"), withDestinationURL: root)
            try FileManager.default.createSymbolicLink(at: subA.appendingPathComponent("to_b"), withDestinationURL: subB)
            try FileManager.default.createSymbolicLink(at: subB.appendingPathComponent("to_a"), withDestinationURL: subA)

            let cap = rng.int(in: 1...nValid)
            let res = PDFFileExpander.expand([root], maxFiles: cap)
            XCTAssertLessThanOrEqual(res.pdfURLs.count, cap)
            XCTAssertEqual(res.truncated, nValid > cap)
            XCTAssertTrue(Set(res.pdfURLs).isSubset(of: validPaths), "trial \(trial): leaked hidden/package/symlink file")
            XCTAssertEqual(res.pdfURLs.count, Set(res.pdfURLs).count)
        }
    }

    // MARK: - Bug #17: Encrypted PDF password isolation & memory wipe

    @MainActor
    func testProperty_Bug17_EncryptedPDFPasswordNeverPersistsAndUnlocksCleanly() async throws {
        var rng = SeededRNG(seed: 0xB06_0017)
        let passwords = ["abc123", "P@ss!#99", "long-secret-key-2026", "space pass"]
        for (i, pw) in passwords.enumerated() {
            let url = tempDir.appendingPathComponent("enc_prop_\(i).pdf")
            var box = CGRect(x: 0, y: 0, width: 60, height: 60)
            let aux: [CFString: Any] = [kCGPDFContextUserPassword: pw, kCGPDFContextOwnerPassword: "owner_\(i)"]
            let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, aux as CFDictionary))
            ctx.beginPDFPage(nil); ctx.fill(box); ctx.endPDFPage(); ctx.closePDF()

            let outDir = tempDir.appendingPathComponent("enc_prop_out_\(i)", isDirectory: true)
            let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir), persistSettings: false)
            state.addFiles([url])
            await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
            let tid = try XCTUnwrap(state.tasks.first?.id)
            XCTAssertEqual(state.passwordPromptTaskID, tid)

            // Random wrong password fails and never persists in encoded settings
            let wrong = "wrong_\(rng.int(in: 1000...9999))"
            await state.submitPasswordAndRetry(wrong, for: tid, outputDirectory: outDir, openOutputInFinder: false)
            XCTAssertTrue(state.passwordPromptWrongAttempt)
            let tid2 = try XCTUnwrap(state.tasks.first?.id)
            await state.submitPasswordAndRetry(pw, for: tid2, outputDirectory: outDir, openOutputInFinder: false)
            XCTAssertNil(state.passwordPromptTaskID)
            if case .completed = state.tasks[0].status { /* ok */ } else { XCTFail("Expected unlock with '\(pw)'") }

            let encoded = String(decoding: try JSONEncoder().encode(state.settings), as: UTF8.self)
            XCTAssertFalse(encoded.contains(pw), "Password leaked into ConversionSettings JSON!")
            state.clearFiles()
        }
    }

    // MARK: - Bug #18: Legacy v4 UserDefaults backward compatibility & AppInfo.displayVersion xctest guard

    func testProperty_Bug18_LegacyV4SettingsDecodeAndDisplayVersionGuard() throws {
        var rng = SeededRNG(seed: 0xB06_0018)
        XCTAssertEqual(AppInfo.displayVersion, "v\(AppInfo.fallbackVersion)")
        XCTAssertNotEqual(AppInfo.displayVersion, "v16.0")

        for trial in 0..<50 {
            let sz = rng.bool() ? Double(rng.int(in: -10...200)) : rng.double(in: 0.01...100)
            let lo = rng.int(in: -50...3000), hi = rng.int(in: -50...3000)
            let qf = rng.bool(), mode = rng.bool() ? "Safe (1000)" : "Aggressive (1024)"
            let legacy = Data("""
            {"maxSizeMB":\(sz),"minDPI":\(lo),"maxDPI":\(hi),"qualityFirst":\(qf),"sizeCalculationMode":"\(mode)"}
            """.utf8)
            let suite = "com.pdf2png.b18.\(trial).\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(legacy, forKey: "ConversionSettings")

            let loaded = ConversionSettings.load(from: defaults)
            XCTAssertTrue(loaded.isValid, "trial \(trial)")
            XCTAssertFalse(loaded.transparentBackground)
            XCTAssertEqual(loaded.pageRange, "")
        }
    }

    private func decodePremulRGBA(_ png: Data) throws -> (w: Int, h: Int, px: [UInt8]) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &buf, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return (img.width, img.height, buf)
    }
}
