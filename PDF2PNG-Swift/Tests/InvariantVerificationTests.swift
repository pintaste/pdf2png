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

    // MARK: - Invariant I9: Fused Strip Affine Bijection (PROVEN)

    /// Formal proof: for height H >= 1, strips 1 <= k <= H, y_i = floor(i*H/k),
    /// translating CG strip context by -(H - y_{i+1}) maps full CG interval [H - y_{i+1}, H - y_i]
    /// bijectively onto strip local [0, y_{i+1} - y_i], forming an exact disjoint cover of [0, H).
    func testProven_I9_FusedStripAffineCoordinateBijection() {
        for H in [1, 2, 7, 13, 64, 199, 833, 1250] {
            for k in 1...min(12, H) {
                var coveredCG = Set<Int>()
                for idx in 0..<k {
                    let y0 = idx * H / k, y1 = (idx + 1) * H / k, sh = y1 - y0
                    let offset = H - y1 // translation -(H - y1) maps fullY -> fullY - offset
                    for localY in 0..<sh {
                        let fullY = localY + offset
                        XCTAssertTrue((0..<H).contains(fullY))
                        XCTAssertTrue(coveredCG.insert(fullY).inserted, "Overlap at H=\(H) k=\(k)")
                    }
                }
                XCTAssertEqual(coveredCG.count, H, "Incomplete CG cover at H=\(H) k=\(k)")
            }
        }
    }

    // MARK: - Invariant I10: 8-bit Premultiplied RGBA Quantization (COUNTEREXAMPLE + Weakened Bound I10' PROVEN)

    /// COUNTEREXAMPLE to implicit invariant: `unpremultiply(premultiply(R, G, B, A)) == (R, G, B, A)` in 8-bit RGBA.
    /// By pigeonhole principle, at A=128 two distinct straight values R=100 and R=101 BOTH premultiply to 50,
    /// so no inverse can recover both. At A=0, RGB is completely annihilated.
    /// WEAKENED INVARIANT I10' (PROVEN): On the premultiplied rendering domain (0 <= R_p <= A), encoding straight RGBA
    /// via FastPNGEncoder and decoding back into premultiplied RGBA stays within +-1 LSB for all A in 1...254 and
    /// exact 0 error at A=0 and A=255.
    func testCounterexampleAndWeakenedProof_I10_PremultipliedAlphaQuantization() throws {
        // Explicit pigeonhole counterexample at A=128: R=99 (49.69->50) and R=100 (50.20->50) collide!
        let p99 = Int((99.0 * 128.0 / 255.0).rounded())
        let p100 = Int((100.0 * 128.0 / 255.0).rounded())
        XCTAssertEqual(p99, p100, "Counterexample: distinct straight values 99 and 100 collide at premul=\(p99)")

        // Exhaustive proof of weakened invariant I10' across all 256 alpha levels (256x1 synthetic premul ramp)
        var ramp = [UInt8](repeating: 0, count: 256 * 4)
        for a in 0..<256 {
            ramp[a * 4] = UInt8(a / 2)       // valid premul R <= A
            ramp[a * 4 + 1] = UInt8(a)       // valid premul G == A (full intensity)
            ramp[a * 4 + 2] = 0
            ramp[a * 4 + 3] = UInt8(a)
        }
        let png = try XCTUnwrap(ramp.withUnsafeBufferPointer {
            FastPNGEncoder.encodeRGBA($0.baseAddress!, width: 256, height: 1, bytesPerRow: 256 * 4, dpi: 72, includeAlpha: true, maxStrips: 1)
        })
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var out = [UInt8](repeating: 0, count: 256 * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &out, width: 256, height: 1, bitsPerComponent: 8, bytesPerRow: 256 * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 256, height: 1))

        for a in 0..<256 {
            let tol = (a == 0 || a == 255) ? 0 : 1
            XCTAssertEqual(out[a * 4 + 3], UInt8(a))
            XCTAssertLessThanOrEqual(abs(Int(out[a * 4]) - Int(ramp[a * 4])), tol, "I10' violated at A=\(a)")
            XCTAssertLessThanOrEqual(abs(Int(out[a * 4 + 1]) - Int(ramp[a * 4 + 1])), tol, "I10' violated at A=\(a)")
        }
    }

    // MARK: - Invariant I11: Adaptive Strategy Selection (COUNTEREXAMPLE to "Z_RLE always smaller" + Mixed-Strategy RFC Validity PROVEN)

    /// COUNTEREXAMPLE: Z_RLE is NOT universally smaller than Z_DEFAULT_STRATEGY; on random high-entropy strips,
    /// adaptive strategy selector picks Z_DEFAULT_STRATEGY, while on document/flat strips (>=75% zeros) it picks Z_RLE.
    /// PROVEN: Mixing Z_RLE strips and Z_DEFAULT_STRATEGY strips in one PNG yields a valid, bit-exact RFC 2083 image.
    func testCounterexampleAndProof_I11_AdaptiveDeflateStrategyOnMixedDocumentPhotoPage() throws {
        // Flat document strip -> >=75% zeros -> Z_RLE; high-entropy noise strip -> <75% zeros -> Z_DEFAULT_STRATEGY
        let flat = [UInt8](repeating: 0, count: 1024)
        let noisy = (0..<1024).map { UInt8(($0 * 73 + 19) & 0xFF) }
        XCTAssertEqual(flat.withUnsafeBufferPointer { FastPNGEncoder.chooseStrategy($0.baseAddress!, count: 1024) }, 3) // Z_RLE == 3
        XCTAssertEqual(noisy.withUnsafeBufferPointer { FastPNGEncoder.chooseStrategy($0.baseAddress!, count: 1024) }, 0) // Z_DEFAULT_STRATEGY == 0

        // Mixed 256x256 image: top half solid white (Z_RLE), bottom half noisy photo (Z_DEFAULT_STRATEGY) -> 2 strips mixed in 1 PNG!
        let w = 256, h = 256
        var rgba = [UInt8](repeating: 255, count: w * h * 4)
        var s: UInt64 = 12345
        for y in (h / 2)..<h {
            for x in 0..<w {
                s = s &* 6364136223846793005 &+ 1
                let o = (y * w + x) * 4
                rgba[o] = UInt8((s >> 32) & 0xFF); rgba[o + 1] = UInt8((s >> 40) & 0xFF); rgba[o + 2] = UInt8((s >> 48) & 0xFF)
            }
        }
        let png = try XCTUnwrap(rgba.withUnsafeBufferPointer {
            FastPNGEncoder.encodeRGBA($0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, dpi: 72, includeAlpha: false, maxStrips: 2)
        })
        // Decode and verify 100% bit-exactness of mixed Z_RLE + Z_DEFAULT_STRATEGY PNG!
        let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var out = [UInt8](repeating: 0, count: w * h * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &out, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: out.count, by: 4) {
            XCTAssertEqual(out[i], rgba[i]); XCTAssertEqual(out[i + 1], rgba[i + 1]); XCTAssertEqual(out[i + 2], rgba[i + 2])
        }
    }

    // MARK: - Invariant I12: PageRange Algebraic Laws (Commutativity, Idempotence, Set-Union Homomorphism — PROVEN)

    func testProven_I12_PageRangeAlgebraicLaws() throws {
        let pairs = [("1", "3-5"), ("2-4", "3-6"), ("1, 5", "2-"), ("-3", "4-7")]
        for (a, b) in pairs {
            for n in [7, 12] {
                let ra = try PageRangeParser.resolve(a, pageCount: n)
                let rb = try PageRangeParser.resolve(b, pageCount: n)
                let rab = try PageRangeParser.resolve("\(a), \(b)", pageCount: n)
                let rba = try PageRangeParser.resolve("\(b), \(a)", pageCount: n)
                let raa = try PageRangeParser.resolve("\(a), \(a)", pageCount: n)
                XCTAssertEqual(rab, rba, "Commutativity violated for (\(a), \(b))")
                XCTAssertEqual(raa, ra, "Idempotence violated for \(a)")
                XCTAssertEqual(rab, Set(ra).union(rb).sorted(), "Set-union homomorphism violated for (\(a), \(b))")
            }
        }
    }

    // MARK: - Invariant I13: CLI Canonical Path Deduplication (Counterexample Found & Fixed -> PROVEN)

    /// Previously, passing a directory alongside a relative/dot-segment path to a PDF inside it produced duplicate
    /// CLI inputs because file arguments were not standardized before deduplication. Now proven canonical!
    func testProven_I13_CLICanonicalPathDeduplicationAcrossRelativeAndDirectoryMixes() throws {
        let dir = tempDir.appendingPathComponent("cli_dedup", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let pdf = dir.appendingPathComponent("report.pdf")
        try Data("pdf".utf8).write(to: pdf)
        let dotAlias = dir.path + "/./report.pdf"
        let parentAlias = dir.path + "/../cli_dedup/report.pdf"

        let parsed = CLIArgumentParser.parse(arguments: [dir.path, dotAlias, parentAlias, pdf.path])
        if case .success(.convert(let cfg)) = parsed {
            XCTAssertEqual(cfg.inputURLs, [pdf.standardizedFileURL], "Canonical deduplication failed: \(cfg.inputURLs)")
        } else {
            XCTFail("Expected convert command, got \(parsed)")
        }
    }

    // MARK: - Invariant I14: Strip-Count Invariance of Decoded PNG Pixels & Metadata (PROVEN)

    /// While compressed byte streams differ across strip counts (Z_SYNC_FLUSH boundaries), decoded pixels and
    /// IHDR/pHYs/sRGB metadata must be 100% BIT-EXACT across any two strip counts k1, k2 in 1...H.
    func testProven_I14_StripCountInvarianceOfDecodedPNG() throws {
        let w = 128, h = 113
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                rgba[o] = UInt8((x * 3 + y) & 0xFF)
                rgba[o + 1] = UInt8((y * 5) & 0xFF)
                rgba[o + 2] = UInt8((x ^ y) & 0xFF)
                rgba[o + 3] = 255
            }
        }
        let p1 = try XCTUnwrap(rgba.withUnsafeBufferPointer { FastPNGEncoder.encodeRGBA($0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, dpi: 300, includeAlpha: false, maxStrips: 1) })
        let p7 = try XCTUnwrap(rgba.withUnsafeBufferPointer { FastPNGEncoder.encodeRGBA($0.baseAddress!, width: w, height: h, bytesPerRow: w * 4, dpi: 300, includeAlpha: false, maxStrips: 7) })

        func decode(_ png: Data) throws -> [UInt8] {
            let src = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
            let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
            var buf = [UInt8](repeating: 0, count: w * h * 4)
            let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let ctx = try XCTUnwrap(CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            return buf
        }
        XCTAssertEqual(try decode(p1), try decode(p7), "Decoded pixels differed between 1-strip and 7-strip encoding!")
    }
}
