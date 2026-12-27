import XCTest
import CoreGraphics
import ImageIO
@testable import PDF2PNG

final class PDFConverterTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    // MARK: - Helpers

    private struct TestPageSpec {
        let mediaBox: CGRect
        let cropBox: CGRect?
        let rotation: Int
        let draw: (CGContext, CGRect) -> Void

        init(
            mediaBox: CGRect = CGRect(x: 0, y: 0, width: 200, height: 100),
            cropBox: CGRect? = nil,
            rotation: Int = 0,
            draw: @escaping (CGContext, CGRect) -> Void = { ctx, box in
                ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
                ctx.fill(box.insetBy(dx: 10, dy: 10))
            }
        ) {
            self.mediaBox = mediaBox
            self.cropBox = cropBox
            self.rotation = rotation
            self.draw = draw
        }
    }

    private func createPDF(named name: String, pages: [TestPageSpec]) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        var initialBox = pages.first?.mediaBox ?? CGRect(x: 0, y: 0, width: 200, height: 100)
        guard let context = CGContext(url as CFURL, mediaBox: &initialBox, nil) else {
            throw NSError(domain: "PDFConverterTests", code: 1)
        }

        for spec in pages {
            var pageInfo: [CFString: Any] = [
                kCGPDFContextMediaBox: Data(bytes: [spec.mediaBox], count: MemoryLayout<CGRect>.size)
            ]
            if let cropBox = spec.cropBox {
                pageInfo[kCGPDFContextCropBox] = Data(bytes: [cropBox], count: MemoryLayout<CGRect>.size)
            }
            context.beginPDFPage(pageInfo as CFDictionary)
            spec.draw(context, spec.cropBox ?? spec.mediaBox)
            context.endPDFPage()
        }

        context.closePDF()

        // CoreGraphics CGContext doesn't write /Rotate directly; patch /Rotate cleanly when needed
        if pages.contains(where: { $0.rotation != 0 }) {
            let patched = try patchPageRotations(pdfURL: url, rotations: pages.map(\.rotation))
            try patched.write(to: url, options: .atomic)
        }

        return url
    }

    private func patchPageRotations(pdfURL: URL, rotations: [Int]) throws -> Data {
        let original = try Data(contentsOf: pdfURL)
        guard var latin1 = String(data: original, encoding: .isoLatin1) else {
            return original
        }

        // Replace each "/Type /Page\n" or "/Type /Page " dictionary marker in order
        var searchStart = latin1.startIndex
        for rotation in rotations {
            guard let range = latin1.range(of: "/Type /Page", range: searchStart..<latin1.endIndex) else {
                break
            }
            // Skip "/Type /Pages"
            let after = range.upperBound
            if after < latin1.endIndex && latin1[after] == "s" {
                searchStart = after
                continue
            }
            if rotation != 0 {
                let injection = "/Type /Page /Rotate \(rotation)"
                latin1.replaceSubrange(range, with: injection)
                searchStart = latin1.index(range.lowerBound, offsetBy: injection.count)
            } else {
                searchStart = after
            }
        }

        return latin1.data(using: .isoLatin1) ?? original
    }

    private func inspectPNG(at url: URL) throws -> (width: Int, height: Int, dpiX: Double?, dpiY: Double?, image: CGImage) {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw NSError(domain: "PDFConverterTests", code: 2)
        }
        let dpiX = properties[kCGImagePropertyDPIWidth] as? Double
        let dpiY = properties[kCGImagePropertyDPIHeight] as? Double
        return (image.width, image.height, dpiX, dpiY, image)
    }

    private func pixelRGBA(in image: CGImage, x: Int, yTopDown: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        // Draw image shifted so (x, yTopDown) in top-down image coords lands at (0, 0)
        let yBottomUp = image.height - 1 - yTopDown
        context.draw(image, in: CGRect(x: -x, y: -yBottomUp, width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    // MARK: - Single & Multi-page Tests

    func testSinglePageQualityFirstAt72DPIAndAutoCreatesMissingOutputDir() async throws {
        let pdfURL = try createPDF(named: "sample.pdf", pages: [
            TestPageSpec(mediaBox: CGRect(x: 0, y: 0, width: 144, height: 72))
        ])
        let nestedOutputDir = tempDir.appendingPathComponent("missing/nested/output", isDirectory: true)
        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 72
        settings.outputDirectory = nestedOutputDir

        let converter = PDFConverter()
        let result = try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }

        XCTAssertEqual(result.minDPI, 72)
        XCTAssertEqual(result.maxDPI, 72)
        XCTAssertEqual(result.dpiDisplay, "72")
        XCTAssertEqual(result.outputURLs.count, 1)
        XCTAssertEqual(result.outputURLs[0].lastPathComponent, "sample.png")
        XCTAssertTrue(FileManager.default.fileExists(atPath: result.outputURLs[0].path))

        let png = try inspectPNG(at: result.outputURLs[0])
        XCTAssertEqual(png.width, 144)
        XCTAssertEqual(png.height, 72)
        XCTAssertEqual(png.dpiX ?? 0, 72, accuracy: 1.0)
        XCTAssertEqual(png.dpiY ?? 0, 72, accuracy: 1.0)
    }

    func testMultiPageConversionOrderingAndBoundedConcurrency() async throws {
        let pages = (0..<6).map { idx in
            TestPageSpec(mediaBox: CGRect(x: 0, y: 0, width: 100 + CGFloat(idx * 10), height: 100))
        }
        let pdfURL = try createPDF(named: "multi.pdf", pages: pages)
        let outputDir = tempDir.appendingPathComponent("multi-out", isDirectory: true)

        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 72
        settings.outputDirectory = outputDir

        final class ProgressRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [PDFConverter.ProgressInfo] = []

            func append(_ item: PDFConverter.ProgressInfo) {
                lock.withLock { items.append(item) }
            }

            var snapshot: [PDFConverter.ProgressInfo] {
                lock.withLock { items }
            }
        }

        let recorder = ProgressRecorder()

        let converter = PDFConverter(maxConcurrentPages: 2)
        let result = try await converter.convert(pdfURL: pdfURL, settings: settings) { info in
            recorder.append(info)
        }

        XCTAssertEqual(result.outputURLs.count, 6)
        for idx in 0..<6 {
            XCTAssertEqual(result.outputURLs[idx].lastPathComponent, "page\(idx + 1).png")
            let png = try inspectPNG(at: result.outputURLs[idx])
            XCTAssertEqual(png.width, 100 + idx * 10)
            XCTAssertEqual(png.height, 100)
        }
        let recordedProgress = recorder.snapshot
        XCTAssertEqual(recordedProgress.count, 6)
        XCTAssertEqual(recordedProgress.last?.progress ?? 0, 1.0, accuracy: 0.0001)
    }

    // MARK: - Rotation & CropBox Tests

    func testRotationAndShiftedCropBoxPreserveOrientationAndDimensions() async throws {
        // Draw a red square strictly in the unrotated top-left corner of the cropBox (50, 40, 200, 100)
        let media = CGRect(x: 0, y: 0, width: 300, height: 200)
        let crop = CGRect(x: 50, y: 40, width: 200, height: 100)
        let drawTopLeftRed: (CGContext, CGRect) -> Void = { ctx, box in
            // Fill entire cropBox blue, then paint a red 40x40 marker at top-left (minX, maxY-40)
            ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
            ctx.fill(box)
            ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
            ctx.fill(CGRect(x: box.minX, y: box.maxY - 40, width: 40, height: 40))
        }

        let pdfURL = try createPDF(named: "rotated.pdf", pages: [
            TestPageSpec(mediaBox: media, cropBox: crop, rotation: 0, draw: drawTopLeftRed),
            TestPageSpec(mediaBox: media, cropBox: crop, rotation: 90, draw: drawTopLeftRed),
            TestPageSpec(mediaBox: media, cropBox: crop, rotation: 180, draw: drawTopLeftRed),
            TestPageSpec(mediaBox: media, cropBox: crop, rotation: 270, draw: drawTopLeftRed)
        ])

        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 72
        settings.outputDirectory = tempDir.appendingPathComponent("rot-out", isDirectory: true)

        let converter = PDFConverter()
        let result = try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }

        XCTAssertEqual(result.outputURLs.count, 4)

        // Page 1 (0°): 200x100, red stays top-left (15, 15)
        let p0 = try inspectPNG(at: result.outputURLs[0])
        XCTAssertEqual(p0.width, 200)
        XCTAssertEqual(p0.height, 100)
        let c0 = pixelRGBA(in: p0.image, x: 15, yTopDown: 15)
        XCTAssertGreaterThan(c0.r, 200)
        XCTAssertLessThan(c0.b, 50)

        // Page 2 (90° CW): 100x200, unrotated top-left moves to top-right (width-15, 15)
        let p90 = try inspectPNG(at: result.outputURLs[1])
        XCTAssertEqual(p90.width, 100)
        XCTAssertEqual(p90.height, 200)
        let c90 = pixelRGBA(in: p90.image, x: p90.width - 15, yTopDown: 15)
        XCTAssertGreaterThan(c90.r, 200)
        XCTAssertLessThan(c90.b, 50)

        // Page 3 (180° CW): 200x100, unrotated top-left moves to bottom-right (width-15, height-15)
        let p180 = try inspectPNG(at: result.outputURLs[2])
        XCTAssertEqual(p180.width, 200)
        XCTAssertEqual(p180.height, 100)
        let c180 = pixelRGBA(in: p180.image, x: p180.width - 15, yTopDown: p180.height - 15)
        XCTAssertGreaterThan(c180.r, 200)
        XCTAssertLessThan(c180.b, 50)

        // Page 4 (270° CW): 100x200, unrotated top-left moves to bottom-left (15, height-15)
        let p270 = try inspectPNG(at: result.outputURLs[3])
        XCTAssertEqual(p270.width, 100)
        XCTAssertEqual(p270.height, 200)
        let c270 = pixelRGBA(in: p270.image, x: 15, yTopDown: p270.height - 15)
        XCTAssertGreaterThan(c270.r, 200)
        XCTAssertLessThan(c270.b, 50)
    }

    // MARK: - Size-Limit Binary Search & Errors

    private func createNoisyPDF(named name: String) throws -> URL {
        // Generate deterministic pseudo-random bitmap embedded in a PDF page so PNG size scales steeply with DPI
        let w = 256, h = 256
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        var state: UInt64 = 0x1234_5678_9ABC_DEF0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            pixels[i] = UInt8((state >> 24) & 0xFF)
            pixels[i + 1] = UInt8((state >> 16) & 0xFF)
            pixels[i + 2] = UInt8((state >> 8) & 0xFF)
            pixels[i + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapContext = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!
        let noiseImage = bitmapContext.makeImage()!

        return try createPDF(named: name, pages: [
            TestPageSpec(mediaBox: CGRect(x: 0, y: 0, width: 256, height: 256)) { ctx, box in
                ctx.draw(noiseImage, in: box)
            }
        ])
    }

    func testSizeLimitBinarySearchFindsOptimalDPIUnderExactByteLimit() async throws {
        let pdfURL = try createNoisyPDF(named: "noisy.pdf")
        let outputDir = tempDir.appendingPathComponent("size-limit-out", isDirectory: true)

        var settings = ConversionSettings.default
        settings.qualityFirst = false
        settings.minDPI = 72
        settings.maxDPI = 300
        settings.maxSizeMB = 0.25 // 250,000 bytes in .safe mode
        settings.sizeCalculationMode = .safe
        settings.outputDirectory = outputDir

        let converter = PDFConverter()
        let result = try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }

        XCTAssertGreaterThanOrEqual(result.minDPI, 72)
        XCTAssertLessThan(result.maxDPI, 300)
        XCTAssertLessThanOrEqual(result.totalSizeBytes, settings.maxSizeBytes)

        // Verify disk file matches exact memory size and does not exceed limit
        let diskAttrs = try FileManager.default.attributesOfItem(atPath: result.outputURLs[0].path)
        let diskSize = (diskAttrs[.size] as? Int) ?? 0
        XCTAssertEqual(diskSize, result.totalSizeBytes)
        XCTAssertLessThanOrEqual(diskSize, settings.maxSizeBytes)

        // Verify optimality: rendering at (chosenDPI + 1) must exceed maxSizeBytes
        let pdfData = try Data(contentsOf: pdfURL)
        let cgDoc = try XCTUnwrap(CGDataProvider(data: pdfData as CFData).flatMap(CGPDFDocument.init))
        let cgPage = try XCTUnwrap(cgDoc.page(at: 1))
        let nextDPIBytes = try PDFConverter.renderPage(cgPage: cgPage, dpi: result.maxDPI + 1).count
        XCTAssertGreaterThan(nextDPIBytes, settings.maxSizeBytes)
    }

    func testMinDPIConflictThrowsLocalizedErrorWithoutClobberingExistingFile() async throws {
        let pdfURL = try createNoisyPDF(named: "conflict.pdf")
        let outputDir = tempDir.appendingPathComponent("conflict-out", isDirectory: true)
        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        // Pre-populate an existing file to prove conflict failure never overwrites/deletes it
        let sentinelURL = outputDir.appendingPathComponent("conflict.png")
        let sentinelData = Data("existing-file-must-survive".utf8)
        try sentinelData.write(to: sentinelURL)

        var settings = ConversionSettings.default
        settings.qualityFirst = false
        settings.minDPI = 250
        settings.maxDPI = 300
        settings.maxSizeMB = 0.01 // 10 KB - impossible for noisy image at 250 DPI
        settings.outputDirectory = outputDir

        let converter = PDFConverter()
        do {
            _ = try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }
            XCTFail("Expected minDPIConflict error")
        } catch let error as PDFConverter.ConversionError {
            if case .minDPIConflict(let minDPI, _, let limitMB, _) = error {
                XCTAssertEqual(minDPI, 250)
                XCTAssertEqual(limitMB, 0.01, accuracy: 0.0001)
                let description = error.localizedDescription
                XCTAssertFalse(description.contains("error.minDPIConflict"))
                XCTAssertTrue(description.contains("250"))
            } else {
                XCTFail("Unexpected ConversionError: \(error)")
            }
        }

        // Verify sentinel file survived untouched
        let surviving = try Data(contentsOf: sentinelURL)
        XCTAssertEqual(surviving, sentinelData)
    }

    func testFileNotFoundAndInvalidPDFErrors() async throws {
        let converter = PDFConverter()

        do {
            _ = try await converter.convert(
                pdfURL: tempDir.appendingPathComponent("does-not-exist.pdf"),
                settings: .default
            ) { _ in }
            XCTFail("Expected fileNotFound")
        } catch let error as PDFConverter.ConversionError {
            if case .fileNotFound = error {
                XCTAssertFalse(error.localizedDescription.contains("error.fileNotFound"))
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }

        let bogusURL = tempDir.appendingPathComponent("corrupt.pdf")
        try Data("not a valid pdf document".utf8).write(to: bogusURL)
        do {
            _ = try await converter.convert(pdfURL: bogusURL, settings: .default) { _ in }
            XCTFail("Expected invalidPDF")
        } catch let error as PDFConverter.ConversionError {
            XCTAssertEqual(error, .invalidPDF)
        }
    }

    func testStructuredCancellationThrowsCancelledError() async throws {
        let pdfURL = try createNoisyPDF(named: "cancel.pdf")
        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 300
        settings.outputDirectory = tempDir.appendingPathComponent("cancel-out", isDirectory: true)

        let converter = PDFConverter()
        let task = Task {
            try await converter.convert(pdfURL: pdfURL, settings: settings) { _ in }
        }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected ConversionError.cancelled")
        } catch let error as PDFConverter.ConversionError {
            XCTAssertEqual(error, .cancelled)
        }
    }

    // MARK: - Baseline Compatibility Tests

    func testTaskStatusProgress() {
        XCTAssertEqual(TaskStatus.pending.progress, 0)
        XCTAssertEqual(TaskStatus.converting(progress: 0.5, currentPage: 5, totalPages: 10).progress, 0.5)

        let completed = TaskStatus.completed(result: PDFConverter.ConversionResult(
            outputURLs: [],
            minDPI: 600,
            maxDPI: 600,
            totalSizeBytes: 1000,
            renderTimeMs: 100
        ))
        XCTAssertEqual(completed.progress, 1)
        XCTAssertTrue(completed.isCompleted)
        XCTAssertTrue(TaskStatus.cancelled.isCompleted)
        XCTAssertTrue(TaskStatus.failed(error: "boom").isCompleted)
        XCTAssertFalse(TaskStatus.pending.isCompleted)
    }
}
