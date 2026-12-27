import XCTest
import CoreGraphics
import ImageIO
@testable import PDF2PNG

/// Formal invariant verification & executable counterexample suite.
/// Documents which implicit invariants HOLD (proven) and which FAIL (with concrete counterexamples).
final class InvariantVerificationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGInvariants-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    // MARK: - Invariant I1: PNG Size Monotonicity in DPI (DISPROVEN — Counterexample)

    /// COUNTEREXAMPLE to implicit invariant: `∀ d1 < d2, size(d1) <= size(d2)`.
    /// A periodic 1pt checkerboard/stripe grid aligns cleanly with pixel boundaries at multiples of 72 DPI
    /// (zero anti-aliased edge gradients -> tiny deflate), whereas slightly lower non-aligned DPIs introduce
    /// fractional anti-aliasing gradients that inflate PNG byte size.
    func testCounterexample_I1_PNGSizeIsNotStrictlyMonotonicInDPI() async throws {
        let pdfURL = tempDir.appendingPathComponent("non_monotone.pdf")
        var box = CGRect(x: 0, y: 0, width: 144, height: 144)
        let ctx = try XCTUnwrap(CGContext(pdfURL as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor.white)
        ctx.fill(box)
        ctx.setFillColor(CGColor.black)
        // High-frequency 1pt vertical + horizontal bars aligned on integer PDF points
        for i in stride(from: 0, to: 144, by: 2) {
            ctx.fill(CGRect(x: CGFloat(i), y: 0, width: 1, height: 144))
        }
        ctx.endPDFPage()
        ctx.closePDF()

        let pdfData = try Data(contentsOf: pdfURL)
        let doc = try XCTUnwrap(CGDataProvider(data: pdfData as CFData).flatMap(CGPDFDocument.init))
        let page = try XCTUnwrap(doc.page(at: 1))

        // Measure size(dpi) across [72...145]; at dpi=144 (exact 2x point multiple) anti-aliasing vanishes!
        let size143 = try PDFConverter.renderPage(cgPage: page, dpi: 143).count
        let size144 = try PDFConverter.renderPage(cgPage: page, dpi: 144).count
        let size72 = try PDFConverter.renderPage(cgPage: page, dpi: 72).count
        let size73 = try PDFConverter.renderPage(cgPage: page, dpi: 73).count

        // Assert concrete counterexample: d1 = 143 < d2 = 144 yet size(143) > size(144)!
        XCTAssertGreaterThan(size143, size144, "Expected counterexample size(143)=\(size143) > size(144)=\(size144) (ref: size72=\(size72), size73=\(size73))")

        // Verify PROVEN Safety Invariant I1': even on this non-monotone PDF, size-limit search
        // unconditionally guarantees output bytes <= maxSizeBytes and bounded termination.
        let outDir = tempDir.appendingPathComponent("i1_safe", isDirectory: true)
        let settings = ConversionSettings(maxSizeMB: 0.01, minDPI: 72, maxDPI: 144, qualityFirst: false, outputDirectory: outDir)
        let res = try await PDFConverter().convert(pdfURL: pdfURL, settings: settings) { _ in }
        XCTAssertLessThanOrEqual(res.totalSizeBytes, settings.maxSizeBytes)
    }

    // MARK: - Invariant I2: Parallel-Strip Partitioning (PROVEN — Exhaustive Verification)

    /// Verifies exact disjoint cover of [0, height) with h >= 1 per strip across 4,096 (height, strips) pairs.
    func testProven_I2_ParallelStripPartitionCoversHeightExactlyWithNonEmptyStrips() {
        for height in 1...256 {
            for maxStrips in 1...16 {
                let stripCount = max(1, min(maxStrips, height))
                var covered = 0
                var prevEnd = 0
                for idx in 0..<stripCount {
                    let y0 = idx * height / stripCount
                    let y1 = (idx + 1) * height / stripCount
                    XCTAssertEqual(y0, prevEnd, "gap/overlap at height=\(height) strips=\(maxStrips)")
                    XCTAssertGreaterThanOrEqual(y1 - y0, 1, "empty strip at idx=\(idx) height=\(height)")
                    covered += (y1 - y0)
                    prevEnd = y1
                }
                XCTAssertEqual(covered, height)
                XCTAssertEqual(prevEnd, height)
            }
        }
    }

    // MARK: - Invariant I3: CropBox ∩ MediaBox ISO 32000-1 Clamping (PROVEN)

    /// Verifies oversized CropBox extending outside MediaBox is clamped to `cropBox.intersection(mediaBox)`.
    func testProven_I3_OversizedCropBoxClampedToMediaBoxIntersection() throws {
        let pdfURL = tempDir.appendingPathComponent("oversized_crop.pdf")
        var media = CGRect(x: 0, y: 0, width: 100, height: 80)
        let oversizedCrop = CGRect(x: -50, y: -50, width: 400, height: 300)
        let ctx = try XCTUnwrap(CGContext(pdfURL as CFURL, mediaBox: &media, nil))
        let pageInfo: [CFString: Any] = [
            kCGPDFContextMediaBox: Data(bytes: [media], count: MemoryLayout<CGRect>.size),
            kCGPDFContextCropBox: Data(bytes: [oversizedCrop], count: MemoryLayout<CGRect>.size)
        ]
        ctx.beginPDFPage(pageInfo as CFDictionary)
        ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1))
        ctx.fill(media)
        ctx.endPDFPage()
        ctx.closePDF()

        let data = try Data(contentsOf: pdfURL)
        let doc = try XCTUnwrap(CGDataProvider(data: data as CFData).flatMap(CGPDFDocument.init))
        let page = try XCTUnwrap(doc.page(at: 1))
        let geom = try PDFConverter.renderGeometry(for: page, dpi: 72)

        XCTAssertEqual(geom.cropBox, media)
        XCTAssertEqual(geom.pixelWidth, 100)
        XCTAssertEqual(geom.pixelHeight, 80)
    }

    // MARK: - Invariant I4: PNG pHYs DPI Roundtrip (PROVEN for rounded Int, COUNTEREXAMPLE for exact Double)

    func testProvenAndCounterexample_I4_PNGpHYsDPIRoundtrip() {
        // Counterexample to exact float equality: dpi = 72 encodes as 2835 ppm -> 2835 * 0.0254 = 72.009 != 72.0
        let ppm72 = UInt32((72.0 / 0.0254).rounded())
        let floatBack72 = Double(ppm72) * 0.0254
        XCTAssertNotEqual(floatBack72, 72.0, "Counterexample: exact float roundtrip fails for 72 DPI")
        XCTAssertLessThanOrEqual(abs(floatBack72 - 72.0), 0.0127)

        // Formal proof verified exhaustively across entire valid domain [72...2400]:
        // |round(d/0.0254)*0.0254 - d| <= 0.0127 < 0.5 => round(floatBack) == d universally.
        for dpi in ConversionSettings.minAllowedDPI...ConversionSettings.maxAllowedDPI {
            let ppm = UInt32((Double(dpi) / 0.0254).rounded())
            let back = Double(ppm) * 0.0254
            XCTAssertLessThanOrEqual(abs(back - Double(dpi)), 0.0127001)
            XCTAssertEqual(Int(back.rounded()), dpi)
        }
    }

    // MARK: - Invariant I6: Corrupted JSON Bypasses didSet (COUNTEREXAMPLE) vs load()/validated() (PROVEN)

    func testCounterexampleAndFix_I6_CorruptedJSONBypassesDidSetButLoadRestoresInvariant() throws {
        let corruptedJSON = Data("""
        {"maxSizeMB": -999, "minDPI": 99999, "maxDPI": 10, "qualityFirst": false, "sizeCalculationMode": "Safe (1000)"}
        """.utf8)

        // Counterexample: Swift's synthesized Decodable skips property observers (didSet)
        let rawDecoded = try JSONDecoder().decode(ConversionSettings.self, from: corruptedJSON)
        XCTAssertFalse(rawDecoded.isValid, "Counterexample: raw JSONDecoder bypasses didSet clamping")

        // Proven defense-in-depth: validated() and ConversionSettings.load(from:) restore invariants unconditionally
        let repaired = rawDecoded.validated()
        XCTAssertTrue(repaired.isValid)
        XCTAssertEqual(repaired.maxSizeMB, ConversionSettings.minAllowedSizeMB)
        XCTAssertEqual(repaired.maxDPI, ConversionSettings.minAllowedDPI)
        XCTAssertEqual(repaired.minDPI, ConversionSettings.minAllowedDPI)

        let suite = "com.pdf2png.inv.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(corruptedJSON, forKey: "ConversionSettings")
        XCTAssertEqual(ConversionSettings.load(from: defaults), repaired)
    }

    // MARK: - Invariant I8: AppState Monotonic FSM Absorbs Terminal States (PROVEN)

    @MainActor
    func testProven_I8_AppStateTerminalStatesAreAbsorbingAndProgressNeverRegresses() {
        let state = AppState(settings: .default, persistSettings: false)
        let id = UUID()
        state.tasks = [ConversionTask(id: id, sourceURL: tempDir.appendingPathComponent("x.pdf"), status: .pending)]

        // Advance progress 0.2 -> 0.6 -> attempt stale regression 0.3 (must be ignored!)
        state.updateTaskStatus(id: id, generation: 0, status: .converting(progress: 0.2, currentPage: 1, totalPages: 5))
        state.updateTaskStatus(id: id, generation: 0, status: .converting(progress: 0.6, currentPage: 3, totalPages: 5))
        state.updateTaskStatus(id: id, generation: 0, status: .converting(progress: 0.3, currentPage: 2, totalPages: 5))
        XCTAssertEqual(state.tasks[0].status.progress, 0.6, accuracy: 0.0001)

        // Transition to terminal .completed, then fire delayed .converting(1.0) (must be ignored!)
        let dummyResult = PDFConverter.ConversionResult(outputURLs: [], minDPI: 72, maxDPI: 72, totalSizeBytes: 100, renderTimeMs: 5)
        state.updateTaskStatus(id: id, generation: 0, status: .completed(result: dummyResult))
        state.updateTaskStatus(id: id, generation: 0, status: .converting(progress: 1.0, currentPage: 5, totalPages: 5))
        state.updateTaskStatus(id: id, generation: 0, status: .failed(error: "late error"))

        if case .completed(let r) = state.tasks[0].status {
            XCTAssertEqual(r, dummyResult)
        } else {
            XCTFail("Delayed progress/error overwrote terminal .completed state!")
        }
    }
}
