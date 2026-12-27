import XCTest
import CoreGraphics
@testable import PDF2PNG

final class ConversionSettingsAndCLITests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGCLITests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - ConversionSettings Tests

    func testConversionSettingsDefaultsAndPresets() {
        let settings = ConversionSettings.default
        XCTAssertEqual(settings.maxDPI, 600)
        XCTAssertEqual(settings.minDPI, 150)
        XCTAssertEqual(settings.maxSizeMB, 5.0)
        XCTAssertFalse(settings.qualityFirst)
        XCTAssertEqual(settings.sizeCalculationMode, .safe)
        XCTAssertEqual(settings.maxSizeBytes, 5_000_000)

        XCTAssertEqual(ConversionSettings.highQuality.maxDPI, 1200)
        XCTAssertTrue(ConversionSettings.highQuality.qualityFirst)
        XCTAssertEqual(ConversionSettings.DPIPreset.standard.maxDPI, 600)
        XCTAssertEqual(ConversionSettings.DPIPreset.high.maxDPI, 1200)
        XCTAssertEqual(ConversionSettings.DPIPreset.ultra.maxDPI, 2400)
    }

    func testOrderIndependentDPISettingAndQualityFirstLowDPI() {
        var settings = ConversionSettings.default

        // Setting minDPI > default maxDPI before raising maxDPI must not silently clamp minDPI to 600
        settings.minDPI = 800
        settings.maxDPI = 1200
        XCTAssertEqual(settings.minDPI, 800)
        XCTAssertEqual(settings.maxDPI, 1200)
        XCTAssertTrue(settings.isValid)

        // Quality-first with maxDPI=72 must not be clamped up to minDPI (150)
        var qf = ConversionSettings.default
        qf.qualityFirst = true
        qf.maxDPI = 72
        XCTAssertEqual(qf.maxDPI, 72)
        XCTAssertTrue(qf.isValid)
        XCTAssertEqual(qf.validated().maxDPI, 72)
    }

    func testNonFiniteAndOutOfBoundsClamping() {
        var settings = ConversionSettings.default
        settings.maxSizeMB = .nan
        XCTAssertEqual(settings.maxSizeMB, 5.0)

        settings.maxSizeMB = .infinity
        XCTAssertEqual(settings.maxSizeMB, 5.0)

        settings.maxSizeMB = -10
        XCTAssertEqual(settings.maxSizeMB, ConversionSettings.minAllowedSizeMB)

        settings.maxSizeMB = 500
        XCTAssertEqual(settings.maxSizeMB, ConversionSettings.maxAllowedSizeMB)

        XCTAssertEqual(ConversionSettings.formatSizeMB(5.0), "5")
        XCTAssertEqual(ConversionSettings.formatSizeMB(2.5), "2.5")
        XCTAssertEqual(ConversionSettings.formatSizeMB(0.25), "0.25")
    }

    func testSettingsPersistenceRoundTrip() throws {
        let suiteName = "com.pdf2png.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var original = ConversionSettings.default
        original.maxDPI = 1200
        original.minDPI = 200
        original.maxSizeMB = 3.5
        original.sizeCalculationMode = .aggressive
        original.save(to: defaults)

        let loaded = ConversionSettings.load(from: defaults)
        XCTAssertEqual(loaded, original)
    }

    // MARK: - CLI Launch Routing Tests

    func testSystemLaunchArgumentsDoNotTriggerCLIMode() {
        XCTAssertFalse(CLIArgumentParser.shouldRunCLI(rawArguments: ["PDF2PNG"]))
        XCTAssertFalse(CLIArgumentParser.shouldRunCLI(rawArguments: ["PDF2PNG", "-psn_0_123456"]))
        XCTAssertFalse(CLIArgumentParser.shouldRunCLI(rawArguments: [
            "PDF2PNG", "-NSDocumentRevisionsDebugMode", "YES", "-AppleLanguages", "(en)"
        ]))

        XCTAssertTrue(CLIArgumentParser.shouldRunCLI(rawArguments: ["PDF2PNG", "--help"]))
        XCTAssertTrue(CLIArgumentParser.shouldRunCLI(rawArguments: ["PDF2PNG", "sample.pdf"]))
        XCTAssertTrue(CLIArgumentParser.shouldRunCLI(rawArguments: [
            "PDF2PNG", "-psn_0_123456", "sample.pdf"
        ]))
    }

    // MARK: - CLI Argument Parsing Tests

    func testCLIQualityFirstLowMaxDPIIsRespected() {
        let parsed = CLIArgumentParser.parse(arguments: [
            "input.pdf", "--quality-first", "--max-dpi", "72"
        ])
        guard case .success(.convert(let config)) = parsed else {
            return XCTFail("Expected valid CLI conversion command, got \(parsed)")
        }
        XCTAssertTrue(config.settings.qualityFirst)
        XCTAssertEqual(config.settings.maxDPI, 72)
        XCTAssertEqual(config.inputURLs.count, 1)
    }

    func testCLIMinMaxDPIOrderIndependenceAndAutoRelaxDefaultMin() {
        // Explicit --min-dpi before --max-dpi
        let parsed1 = CLIArgumentParser.parse(arguments: [
            "doc.PDF", "--min-dpi", "800", "--max-dpi", "1200"
        ])
        guard case .success(.convert(let config1)) = parsed1 else {
            return XCTFail("Expected valid parse, got \(parsed1)")
        }
        XCTAssertEqual(config1.settings.minDPI, 800)
        XCTAssertEqual(config1.settings.maxDPI, 1200)

        // Only --max-dpi lowered below default minDPI (150) auto-relaxes minDPI to 72
        let parsed2 = CLIArgumentParser.parse(arguments: [
            "doc.pdf", "--max-dpi", "100"
        ])
        guard case .success(.convert(let config2)) = parsed2 else {
            return XCTFail("Expected valid parse, got \(parsed2)")
        }
        XCTAssertEqual(config2.settings.minDPI, ConversionSettings.minAllowedDPI)
        XCTAssertEqual(config2.settings.maxDPI, 100)

        // Explicit conflicting range fails cleanly
        let conflict = CLIArgumentParser.parse(arguments: [
            "doc.pdf", "--min-dpi", "800", "--max-dpi", "400"
        ])
        XCTAssertEqual(conflict, .failure(.invalidDPIRange(min: 800, max: 400)))
    }

    func testCLIMultipleFilesShortFlagsAndValidationErrors() {
        let parsed = CLIArgumentParser.parse(arguments: [
            "a.pdf", "B.PDF", "-q", "-o", "~/Downloads", "--mode", "aggressive", "--max-size", "2.5"
        ])
        guard case .success(.convert(let config)) = parsed else {
            return XCTFail("Expected success, got \(parsed)")
        }
        XCTAssertEqual(config.inputURLs.count, 2)
        XCTAssertTrue(config.settings.qualityFirst)
        XCTAssertEqual(config.settings.sizeCalculationMode, .aggressive)
        XCTAssertEqual(config.settings.maxSizeMB, 2.5, accuracy: 0.0001)
        XCTAssertEqual(config.settings.outputDirectory?.path, ("~/Downloads" as NSString).expandingTildeInPath)

        XCTAssertEqual(CLIArgumentParser.parse(arguments: ["--help"]), .success(.help))
        XCTAssertEqual(CLIArgumentParser.parse(arguments: ["-v"]), .success(.version))
        XCTAssertEqual(CLIArgumentParser.parse(arguments: []), .failure(.missingInputFiles))
        XCTAssertEqual(CLIArgumentParser.parse(arguments: ["notes.txt"]), .failure(.invalidInputFile("notes.txt")))
        XCTAssertEqual(CLIArgumentParser.parse(arguments: ["a.pdf", "--bogus"]), .failure(.unknownOption("--bogus")))
        XCTAssertEqual(CLIArgumentParser.parse(arguments: ["a.pdf", "--output"]), .failure(.missingOptionValue("--output")))

        if case .failure(.invalidOptionValue(let opt, _, _)) = CLIArgumentParser.parse(arguments: ["a.pdf", "--max-dpi", "abc"]) {
            XCTAssertEqual(opt, "--max-dpi")
        } else {
            XCTFail("Expected invalidOptionValue for non-numeric --max-dpi")
        }
    }

    func testCLIHandlerEndToEndConversion() async throws {
        // Create a real minimal PDF and execute CLIHandler.run
        let pdfURL = tempDir.appendingPathComponent("cli_doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let ctx = try XCTUnwrap(CGContext(pdfURL as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.1, green: 0.6, blue: 0.3, alpha: 1))
        ctx.fill(CGRect(x: 10, y: 10, width: 80, height: 80))
        ctx.endPDFPage()
        ctx.closePDF()

        let outDir = tempDir.appendingPathComponent("cli_out", isDirectory: true)
        let exitCode = await CLIHandler.run(arguments: [
            pdfURL.path, "-q", "--max-dpi", "72", "-o", outDir.path
        ])
        XCTAssertEqual(exitCode, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("cli_doc.png").path))

        let badUsageExit = await CLIHandler.run(arguments: ["--unknown-flag"])
        XCTAssertEqual(badUsageExit, 2)

        let missingFileExit = await CLIHandler.run(arguments: [tempDir.appendingPathComponent("absent.pdf").path])
        XCTAssertEqual(missingFileExit, 1)
    }
}
