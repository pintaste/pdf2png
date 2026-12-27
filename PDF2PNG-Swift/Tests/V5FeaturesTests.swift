import XCTest
import CoreGraphics
import ImageIO
import AppKit
@testable import PDF2PNG

final class V5FeaturesTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGV5Tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        try super.tearDownWithError()
    }

    private func makePDF(
        named name: String,
        in dir: URL? = nil,
        pages: [(r: CGFloat, g: CGFloat, b: CGFloat, inset: CGFloat)] = [(0.9, 0.2, 0.1, 20)],
        userPassword: String? = nil,
        ownerPassword: String? = nil
    ) throws -> URL {
        let targetDir = dir ?? tempDir!
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let url = targetDir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        var aux: [CFString: Any] = [:]
        if let userPassword { aux[kCGPDFContextUserPassword] = userPassword }
        if let ownerPassword { aux[kCGPDFContextOwnerPassword] = ownerPassword }
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, aux.isEmpty ? nil : aux as CFDictionary))
        for p in pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(CGColor(red: p.r, green: p.g, blue: p.b, alpha: 1))
            ctx.fill(box.insetBy(dx: p.inset, dy: p.inset))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url
    }

    private func decodePixelRGBA(pngData: Data, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let w = img.width, h = img.height
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        let cs = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try XCTUnwrap(CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let off = (y * w + x) * 4
        return (buf[off], buf[off + 1], buf[off + 2], buf[off + 3])
    }

    // MARK: - Transparent Background RGBA PNG

    func testTransparentBackgroundProducesRGBA32WithTrueAlphaPixels() async throws {
        let pdf = try makePDF(named: "shape.pdf", pages: [(0.9, 0.1, 0.1, 25)])
        let outOpaque = tempDir.appendingPathComponent("opaque", isDirectory: true)
        let outAlpha = tempDir.appendingPathComponent("alpha", isDirectory: true)
        let converter = PDFConverter()

        let rOpaque = try await converter.convert(
            pdfURL: pdf,
            settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outOpaque, transparentBackground: false)
        ) { _ in }
        let opaqueData = try Data(contentsOf: rOpaque.outputURLs[0])
        XCTAssertEqual(opaqueData[25], 2, "Opaque PNG IHDR color type must be 2 (RGB)")
        let opaqueCorner = try decodePixelRGBA(pngData: opaqueData, x: 2, y: 2)
        XCTAssertEqual(opaqueCorner.r, 255)
        XCTAssertEqual(opaqueCorner.g, 255)
        XCTAssertEqual(opaqueCorner.b, 255)
        XCTAssertEqual(opaqueCorner.a, 255)

        let rAlpha = try await converter.convert(
            pdfURL: pdf,
            settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outAlpha, transparentBackground: true)
        ) { _ in }
        let alphaData = try Data(contentsOf: rAlpha.outputURLs[0])
        XCTAssertEqual(alphaData[25], 6, "Transparent PNG IHDR color type must be 6 (RGBA)")
        let alphaCorner = try decodePixelRGBA(pngData: alphaData, x: 2, y: 2)
        XCTAssertEqual(alphaCorner.a, 0, "Unpainted background corner must be fully transparent")
        let opaqueCenter = try decodePixelRGBA(pngData: opaqueData, x: 50, y: 50)
        let alphaCenter = try decodePixelRGBA(pngData: alphaData, x: 50, y: 50)
        XCTAssertEqual(alphaCenter.r, opaqueCenter.r)
        XCTAssertEqual(alphaCenter.g, opaqueCenter.g)
        XCTAssertEqual(alphaCenter.b, opaqueCenter.b)
        XCTAssertEqual(alphaCenter.a, 255)
    }

    func testFastPNGEncoderUnpremultipliesSemiTransparentRGBA() throws {
        // Premultiplied pixel (R=64, G=0, B=0, A=128) represents straight RGBA (~128, 0, 0, 128).
        let premul: [UInt8] = [64, 0, 0, 128, 0, 0, 0, 0]
        let png = try XCTUnwrap(premul.withUnsafeBufferPointer {
            FastPNGEncoder.encodeRGBA($0.baseAddress!, width: 2, height: 1, bytesPerRow: 8, dpi: 72, includeAlpha: true, maxStrips: 1)
        })
        XCTAssertEqual(png[25], 6)
        // Re-decode back into premultiplied context: if unpremultiply worked properly, R stays ~64 (not doubled/halved to 32)
        let p0 = try decodePixelRGBA(pngData: png, x: 0, y: 0)
        let p1 = try decodePixelRGBA(pngData: png, x: 1, y: 0)
        XCTAssertEqual(p0.a, 128)
        XCTAssertTrue((62...66).contains(p0.r), "Expected premul roundtrip R≈64, got \(p0.r)")
        XCTAssertEqual(p1.a, 0)
    }

    // MARK: - Page Range Parser & Conversion

    func testPageRangeParserSyntaxAndResolution() throws {
        XCTAssertEqual(try PageRangeParser.resolve("", pageCount: 4), [0, 1, 2, 3])
        XCTAssertEqual(try PageRangeParser.resolve("1", pageCount: 4), [0])
        XCTAssertEqual(try PageRangeParser.resolve("3, 1, 2-4", pageCount: 4), [0, 1, 2, 3])
        XCTAssertEqual(try PageRangeParser.resolve("1，3–5", pageCount: 5), [0, 2, 3, 4])
        XCTAssertEqual(try PageRangeParser.resolve("3-", pageCount: 5), [2, 3, 4])
        XCTAssertEqual(try PageRangeParser.resolve("-2", pageCount: 5), [0, 1])
        XCTAssertEqual(try PageRangeParser.resolve("2-10", pageCount: 4), [1, 2, 3])

        for bad in ["0", "0-2", "5-3", "-", "1,,2", ",1", "1,", "1-2-3", "abc", "-0"] {
            XCTAssertFalse(PageRangeParser.isValidSyntax(bad), "Should reject invalid syntax: \(bad)")
            XCTAssertThrowsError(try PageRangeParser.resolve(bad, pageCount: 5))
        }
        XCTAssertThrowsError(try PageRangeParser.resolve("5", pageCount: 3))
        XCTAssertThrowsError(try PageRangeParser.resolve("4-6", pageCount: 3))
    }

    func testPageRangeConversionOutputsCorrectFilesAndPageNumbers() async throws {
        let pdf = try makePDF(named: "multi.pdf", pages: [
            (0.95, 0.05, 0.05, 0), // page 1: red
            (0.05, 0.90, 0.05, 0), // page 2: green
            (0.05, 0.05, 0.95, 0), // page 3: blue
            (0.95, 0.90, 0.05, 0), // page 4: yellow
        ])
        let converter = PDFConverter()

        // Single selected page outputs single flat PNG directly in output dir
        let outSingle = tempDir.appendingPathComponent("single-page", isDirectory: true)
        let r1 = try await converter.convert(
            pdfURL: pdf,
            settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outSingle, pageRange: "2")
        ) { _ in }
        XCTAssertEqual(r1.outputURLs.map(\.lastPathComponent), ["multi.png"])
        let greenPx = try decodePixelRGBA(pngData: Data(contentsOf: r1.outputURLs[0]), x: 50, y: 50)
        XCTAssertGreaterThan(greenPx.g, 200)
        XCTAssertLessThan(greenPx.r, 40)

        // Multiple selected pages output into folder using original 1-based page numbers
        let outSubset = tempDir.appendingPathComponent("subset-pages", isDirectory: true)
        let r2 = try await converter.convert(
            pdfURL: pdf,
            settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outSubset, pageRange: "2, 4")
        ) { _ in }
        XCTAssertEqual(r2.outputURLs.map(\.lastPathComponent), ["page2.png", "page4.png"])
        let yellowPx = try decodePixelRGBA(pngData: Data(contentsOf: r2.outputURLs[1]), x: 50, y: 50)
        XCTAssertGreaterThan(yellowPx.r, 200)
        XCTAssertGreaterThan(yellowPx.g, 200)
        XCTAssertLessThan(yellowPx.b, 40)
    }

    // MARK: - Encrypted PDF Unlock (Core + AppState)

    @MainActor
    func testEncryptedPDFUnlockAndPermissionOnlyPassThrough() async throws {
        let locked = try makePDF(named: "secret.pdf", userPassword: "open-sesame", ownerPassword: "admin")
        let ownerOnly = try makePDF(named: "perm-only.pdf", ownerPassword: "admin-only")
        let outDir = tempDir.appendingPathComponent("enc-out", isDirectory: true)
        let converter = PDFConverter()
        let settings = ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir)

        // Owner-password-only PDF unlocks cleanly with empty user password
        let permRes = try await converter.convert(pdfURL: ownerOnly, settings: settings) { _ in }
        XCTAssertEqual(permRes.outputURLs.count, 1)

        // Missing password -> passwordRequired
        do {
            _ = try await converter.convert(pdfURL: locked, settings: settings, password: nil) { _ in }
            XCTFail("Expected passwordRequired error")
        } catch let err as PDFConverter.ConversionError {
            XCTAssertEqual(err, .passwordRequired)
        }

        // Wrong password -> wrongPassword
        do {
            _ = try await converter.convert(pdfURL: locked, settings: settings, password: "wrong") { _ in }
            XCTFail("Expected wrongPassword error")
        } catch let err as PDFConverter.ConversionError {
            XCTAssertEqual(err, .wrongPassword)
        }

        // AppState end-to-end unlock flow
        let state = AppState(settings: settings, persistSettings: false)
        state.addFiles([locked])
        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
        let lockedID = try XCTUnwrap(state.tasks.first?.id)
        XCTAssertEqual(state.passwordPromptTaskID, lockedID)
        XCTAssertFalse(state.passwordPromptWrongAttempt)
        XCTAssertTrue(state.passwordRequiredTaskIDs.contains(lockedID))

        // Submit wrong password -> re-prompts with wrongAttempt == true
        await state.submitPasswordAndRetry("bad-pw", for: lockedID, outputDirectory: outDir, openOutputInFinder: false)
        let secondID = try XCTUnwrap(state.tasks.first?.id)
        XCTAssertEqual(state.passwordPromptTaskID, secondID)
        XCTAssertTrue(state.passwordPromptWrongAttempt)

        // Submit right password -> succeeds cleanly
        await state.submitPasswordAndRetry("open-sesame", for: secondID, outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertNil(state.passwordPromptTaskID)
        XCTAssertTrue(state.passwordRequiredTaskIDs.isEmpty)
        if case .completed = state.tasks[0].status { /* expected */ } else { XCTFail("Expected unlocked conversion to succeed") }
    }

    // MARK: - Cold-Launch OpenFileInbox, Folder Expansion, Clipboard, Backward-Compat Settings, CLI

    @MainActor
    func testColdLaunchOpenFileInboxBuffersUntilAppStateAttaches() throws {
        let pdf1 = try makePDF(named: "cold.pdf")
        let pdf2 = try makePDF(named: "warm.pdf")
        OpenFileInbox.shared.reset()
        defer { OpenFileInbox.shared.reset() }

        // Simulate macOS calling application(_:open:) BEFORE AppState is initialized
        OpenFileInbox.shared.enqueue([pdf1])
        let state = AppState(settings: .default, persistSettings: false, attachToInbox: true)
        XCTAssertEqual(state.pendingFiles.map(\.url), [pdf1.standardizedFileURL])

        // Warm open after attach forwards immediately
        OpenFileInbox.shared.enqueue([pdf2])
        XCTAssertEqual(state.pendingFiles.map(\.url), [pdf1.standardizedFileURL, pdf2.standardizedFileURL])
    }

    @MainActor
    func testFolderExpansionSkipsHiddenPackagesSymlinkCyclesAndRespectsLimit() async throws {
        let root = tempDir.appendingPathComponent("drop-root", isDirectory: true)
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        let hidden = root.appendingPathComponent(".hidden", isDirectory: true)
        let bundle = root.appendingPathComponent("Fake.app", isDirectory: true)
        let empty = tempDir.appendingPathComponent("empty-dir", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)

        let pdfA = try makePDF(named: "a.pdf", in: sub)
        let pdfB = try makePDF(named: "b.pdf", in: sub)
        _ = try makePDF(named: "secret.pdf", in: hidden)
        _ = try makePDF(named: "inside.pdf", in: bundle)
        try Data("note".utf8).write(to: sub.appendingPathComponent("readme.txt"))
        try FileManager.default.createSymbolicLink(at: sub.appendingPathComponent("loop"), withDestinationURL: root)

        let res = PDFFileExpander.expand([root, empty])
        XCTAssertEqual(res.pdfURLs, [pdfA.standardizedFileURL, pdfB.standardizedFileURL])
        XCTAssertEqual(res.skippedCount, 1, "Empty directory counts as skipped")
        XCTAssertFalse(res.truncated)

        // Cap enforcement
        let capped = PDFFileExpander.expand([root], maxFiles: 1)
        XCTAssertEqual(capped.pdfURLs.count, 1)
        XCTAssertTrue(capped.truncated)

        // Async AppState folder drop
        let state = AppState(settings: .default, persistSettings: false)
        await state.addFilesAsync([root])
        XCTAssertEqual(state.pendingFiles.map(\.url), [pdfA.standardizedFileURL, pdfB.standardizedFileURL])
    }

    @MainActor
    func testClipboardCopyAndLegacySettingsBackwardCompatibility() async throws {
        // Legacy v4 JSON without transparentBackground / pageRange must decode cleanly
        let legacyJSON = Data("""
        {"maxSizeMB":7.5,"minDPI":150,"maxDPI":600,"qualityFirst":true,"sizeCalculationMode":"Safe (1000)"}
        """.utf8)
        let decoded = try JSONDecoder().decode(ConversionSettings.self, from: legacyJSON)
        XCTAssertEqual(decoded.maxSizeMB, 7.5)
        XCTAssertTrue(decoded.qualityFirst)
        XCTAssertFalse(decoded.transparentBackground)
        XCTAssertEqual(decoded.pageRange, "")

        // Clipboard copy writes exact lossless PNG data
        let pdf = try makePDF(named: "clip.pdf")
        let outDir = tempDir.appendingPathComponent("clip-out", isDirectory: true)
        let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir), persistSettings: false)
        state.addFiles([pdf])
        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
        let pngURL = try XCTUnwrap(state.completedOutputURLs.first)
        XCTAssertTrue(state.copyImageToClipboard(pngURL))
        XCTAssertEqual(NSPasteboard.general.data(forType: .png), try Data(contentsOf: pngURL))
        XCTAssertNotNil(state.toastMessage)
    }

    func testCLIV5FlagsAndEndToEndEncryptedTransparentPageRangeRun() async throws {
        let locked = try makePDF(
            named: "cli-enc.pdf",
            pages: [(0.9, 0.1, 0.1, 20), (0.1, 0.8, 0.2, 20)],
            userPassword: "cli-pw",
            ownerPassword: "owner"
        )
        let outDir = tempDir.appendingPathComponent("cli-v5-out", isDirectory: true)

        // Invalid page range rejected by parser
        if case .failure(.invalidOptionValue(let opt, _, _)) = CLIArgumentParser.parse(arguments: [locked.path, "--pages", "5-2"]) {
            XCTAssertEqual(opt, "--pages")
        } else {
            XCTFail("Expected invalidOptionValue for reversed --pages")
        }

        // End-to-end CLI with --pages 2 --transparent --password cli-pw
        let code = await CLIHandler.run(arguments: [
            locked.path, "-q", "--max-dpi", "72", "--pages", "2", "--transparent", "--password", "cli-pw", "-o", outDir.path
        ])
        XCTAssertEqual(code, 0)
        let pngData = try Data(contentsOf: outDir.appendingPathComponent("cli-enc.png"))
        XCTAssertEqual(pngData[25], 6, "CLI --transparent must output RGBA PNG")
        XCTAssertEqual(try decodePixelRGBA(pngData: pngData, x: 2, y: 2).a, 0)
        let center = try decodePixelRGBA(pngData: pngData, x: 50, y: 50)
        XCTAssertGreaterThan(center.g, 180)
    }
}
