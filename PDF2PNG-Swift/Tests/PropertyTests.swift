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
}
