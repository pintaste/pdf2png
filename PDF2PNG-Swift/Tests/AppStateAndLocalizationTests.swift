import XCTest
import CoreGraphics
@testable import PDF2PNG

final class AppStateAndLocalizationTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDF2PNGStateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        try super.tearDownWithError()
    }

    private func makePDF(named name: String) throws -> URL {
        let url = tempDir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 100, height: 100)
        let ctx = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.9, green: 0.3, blue: 0.1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        ctx.endPDFPage()
        ctx.closePDF()
        return url
    }

    // MARK: - AppState Tests

    @MainActor
    func testAppStateFileFilteringDeduplicationAndClear() throws {
        let pdfLower = try makePDF(named: "a.pdf")
        let pdfUpper = try makePDF(named: "B.PDF")
        let nonPDF = tempDir.appendingPathComponent("readme.txt")
        try Data("hello".utf8).write(to: nonPDF)

        let state = AppState(settings: .default, persistSettings: false)
        state.addFiles([pdfLower, pdfUpper, nonPDF, pdfLower])

        XCTAssertEqual(state.pendingFiles.map(\.url), [pdfLower.standardizedFileURL, pdfUpper.standardizedFileURL])
        XCTAssertFalse(state.pendingFiles[0].fileSizeFormatted.isEmpty)

        state.removeFile(pdfLower)
        XCTAssertEqual(state.pendingFiles.count, 1)
        XCTAssertEqual(state.pendingFiles[0].url, pdfUpper.standardizedFileURL)

        state.clearFiles()
        XCTAssertTrue(state.pendingFiles.isEmpty)
    }

    @MainActor
    func testAppStateConversionAndCancelRestartLifecycle() async throws {
        let pdfURL = try makePDF(named: "workflow.pdf")
        let outDir = tempDir.appendingPathComponent("state-out", isDirectory: true)

        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 72
        let state = AppState(settings: settings, persistSettings: false)
        state.addFiles([pdfURL])

        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)

        XCTAssertFalse(state.isConverting)
        XCTAssertTrue(state.pendingFiles.isEmpty)
        XCTAssertEqual(state.tasks.count, 1)
        if case .completed(let result) = state.tasks[0].status {
            XCTAssertEqual(result.minDPI, 72)
        } else {
            XCTFail("Expected completed task, got \(state.tasks[0].status)")
        }
        XCTAssertTrue(state.hasRestartableTasks)
        XCTAssertTrue(state.canStartConversion)

        // Simulate cancelled task state and verify restartability remains enabled
        state.tasks[0].status = .converting(progress: 0.3, currentPage: 1, totalPages: 3)
        state.isConverting = true
        state.cancelConversion()

        XCTAssertFalse(state.isConverting)
        if case .cancelled = state.tasks[0].status {
            // Expected
        } else {
            XCTFail("Expected cancelled status")
        }
        XCTAssertTrue(state.hasRestartableTasks)
        XCTAssertTrue(state.canStartConversion)
    }

    @MainActor
    func testImmediateCancelAfterLaunchAndDoubleLaunchDoNotDeadlock() async throws {
        let pdfURL = try makePDF(named: "race.pdf")
        let outDir = tempDir.appendingPathComponent("race-out", isDirectory: true)

        var settings = ConversionSettings.default
        settings.qualityFirst = true
        settings.maxDPI = 72
        let state = AppState(settings: settings, persistSettings: false)
        state.addFiles([pdfURL])

        // Double launch synchronously: first call acquires isConverting = true synchronously, second is a no-op
        state.launchConversion(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertTrue(state.isConverting)
        XCTAssertTrue(state.pendingFiles.isEmpty)
        let firstTaskID = state.tasks.first?.id
        state.launchConversion(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertEqual(state.tasks.count, 1)
        XCTAssertEqual(state.tasks.first?.id, firstTaskID)

        // Immediately cancel before background task finishes launching
        state.cancelConversion()
        XCTAssertFalse(state.isConverting)

        // Allow cancelled task to drain and verify it does NOT re-set isConverting = true
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(state.isConverting)
        XCTAssertTrue(state.hasRestartableTasks)
        if case .cancelled = state.tasks[0].status {
            // Expected
        } else {
            XCTFail("Expected cancelled status after immediate cancel, got \(state.tasks[0].status)")
        }

        // Re-adding and running a new batch must succeed cleanly
        state.addFiles([pdfURL])
        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertFalse(state.isConverting)
        if case .completed = state.tasks[0].status {
            // Expected
        } else {
            XCTFail("Expected subsequent conversion to complete cleanly")
        }
    }

    // MARK: - Localization Parity & Runtime Switching Tests

    func testLocalizationFilesHaveExactKeyParityAndNoEmptyValues() throws {
        let enBundle = LocalizationStore.resolveBundle(for: "en")
        let zhBundle = LocalizationStore.resolveBundle(for: "zh-Hans")

        let enStringsURL = try XCTUnwrap(enBundle.url(forResource: "Localizable", withExtension: "strings"))
        let zhStringsURL = try XCTUnwrap(zhBundle.url(forResource: "Localizable", withExtension: "strings"))

        let enDict = try XCTUnwrap(NSDictionary(contentsOf: enStringsURL) as? [String: String])
        let zhDict = try XCTUnwrap(NSDictionary(contentsOf: zhStringsURL) as? [String: String])

        XCTAssertGreaterThan(enDict.count, 40)
        XCTAssertEqual(Set(enDict.keys), Set(zhDict.keys), "en.lproj and zh-Hans.lproj keys must match exactly")

        for (key, value) in enDict {
            XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty en value for \(key)")
        }
        for (key, value) in zhDict {
            XCTAssertFalse(value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "Empty zh-Hans value for \(key)")
        }
    }

    @MainActor
    func testRuntimeLanguageSwitchingResolvesLocalizedErrorsAndLabels() {
        let manager = LanguageManager.shared
        let previous = manager.currentLanguage
        defer { manager.setLanguage(previous, persist: false) }

        manager.setLanguage("en", persist: false)
        XCTAssertEqual(L10n.string("button.startConvert"), "Convert")
        let enConflict = PDFConverter.ConversionError.minDPIConflict(
            minDPI: 150,
            minDPISizeMB: 2.5,
            limitMB: 1.0,
            suggestion: L10n.format("error.minDPIConflictSuggestion", 3)
        ).localizedDescription
        XCTAssertTrue(enConflict.contains("Min DPI (150)"))
        XCTAssertFalse(enConflict.contains("error.minDPIConflict"))

        manager.setLanguage("zh-Hans", persist: false)
        XCTAssertEqual(L10n.string("button.startConvert"), "开始转换")
        let zhConflict = PDFConverter.ConversionError.minDPIConflict(
            minDPI: 150,
            minDPISizeMB: 2.5,
            limitMB: 1.0,
            suggestion: L10n.format("error.minDPIConflictSuggestion", 3)
        ).localizedDescription
        XCTAssertTrue(zhConflict.contains("最小 DPI (150)"))
        XCTAssertFalse(zhConflict.contains("error.minDPIConflict"))
    }

    @MainActor
    func testThemeManagerSafeInHeadlessEnvironment() {
        let manager = ThemeManager()
        let initial = manager.isDarkMode
        manager.toggleTheme()
        XCTAssertEqual(manager.isDarkMode, !initial)
        XCTAssertTrue(manager.isManualOverride)
    }

    func testAppIconResourceLoadsValidNSImage() throws {
        let url = try XCTUnwrap(LocalizationStore.resourceURL(forResource: "AppIcon", withExtension: "icns"))
        let image = try XCTUnwrap(NSImage(contentsOf: url))
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)
    }

    @MainActor
    func testNonPDFDropShowsToastAndPartialRetryIsolatesPendingAndDeduplicatesBasenames() async throws {
        // Two same-basename PDFs in different folders sharing one output directory
        let dirA = tempDir.appendingPathComponent("dirA", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("dirB", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        let goodSeed = try makePDF(named: "seed.pdf")
        let pdfA = dirA.appendingPathComponent("report.pdf")
        try FileManager.default.copyItem(at: goodSeed, to: pdfA)
        let pdfB = dirB.appendingPathComponent("report.pdf")
        try Data("not-a-pdf".utf8).write(to: pdfB) // fails on first run
        let extraPending = try makePDF(named: "later.pdf")
        let txt = tempDir.appendingPathComponent("note.txt")
        try Data("ignore".utf8).write(to: txt)

        let outDir = tempDir.appendingPathComponent("polish-out", isDirectory: true)
        let state = AppState(settings: ConversionSettings(maxDPI: 72, qualityFirst: true, outputDirectory: outDir), persistSettings: false)

        // Adding a mix with non-PDF sets toast feedback
        state.addFiles([pdfA, pdfB, txt])
        XCTAssertEqual(state.pendingFiles.count, 2)
        XCTAssertNotNil(state.toastMessage)
        XCTAssertFalse(state.toastMessage?.contains("toast.skippedNonPDF") ?? true)

        // Run batch: dirA/report.pdf -> report.png completes; dirB/report.pdf fails
        await state.runConversion(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertTrue(state.hasFailedOrCancelledTasks)
        XCTAssertEqual(state.tasks.count, 2)
        let completedTaskID = state.tasks[0].id
        let failedTaskID = state.tasks[1].id

        // 1. Add an unrelated pending file; partial retry must NOT touch pendingFiles or completed tasks
        state.addFiles([extraPending])
        XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])

        // 2. Retrying an already-completed task must be a complete no-op
        await state.runRetryTask(completedTaskID, outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertEqual(state.tasks[0].id, completedTaskID)
        XCTAssertEqual(state.pendingFiles.count, 1)

        // 3. Partial retry while pdfB is still broken: batch fails -> lastBatchOutputURLs MUST be empty (do not reveal old outputs)
        await state.runRetryTask(failedTaskID, outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertTrue(state.lastBatchHadFailures)
        XCTAssertTrue(state.lastBatchOutputURLs.isEmpty)
        XCTAssertEqual(state.pendingFiles.count, 1)

        // 4. Repair pdfB and retry failed tasks -> must deduplicate against retained report.png and produce report (2).png
        try Data(contentsOf: goodSeed).write(to: pdfB)
        await state.runRetryFailed(outputDirectory: outDir, openOutputInFinder: false)
        XCTAssertFalse(state.hasFailedOrCancelledTasks)
        XCTAssertFalse(state.lastBatchHadFailures)
        XCTAssertEqual(state.lastBatchOutputURLs.map(\.lastPathComponent), ["report (2).png"])
        XCTAssertEqual(state.tasks.count, 2)
        XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("report.png").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: outDir.appendingPathComponent("report (2).png").path))

        // 5. Overwrite cancel on retry must leave tasks & pendingFiles completely intact
        state.tasks[1].status = .failed(error: "transient")
        state.retryFailedTasks()
        XCTAssertTrue(state.showOverwriteConfirm)
        XCTAssertEqual(state.filesToOverwrite, ["report (2).png"])
        state.cancelOverwriteConfirm()
        XCTAssertEqual(state.tasks.count, 2)
        XCTAssertEqual(state.pendingFiles.map(\.url), [extraPending.standardizedFileURL])
        if case .failed = state.tasks[1].status { /* intact */ } else { XCTFail("Expected failed task preserved after overwrite cancel") }

        // 6. Verify checkExistingFiles(outputDir: nil) checks source folder when outputDirectory is nil
        state.settings.outputDirectory = nil
        try Data("existing".utf8).write(to: tempDir.appendingPathComponent("later.png"))
        XCTAssertEqual(state.checkExistingFiles(outputDir: nil), ["later.png"])
    }

    @MainActor
    func testDropHelperBatchesMultipleProvidersIntoSingleCallbackWithExactOrder() throws {
        let pdf = try makePDF(named: "drop.pdf")
        let txt1 = tempDir.appendingPathComponent("a.txt")
        let txt2 = tempDir.appendingPathComponent("b.png")
        try Data("1".utf8).write(to: txt1)
        try Data("2".utf8).write(to: txt2)

        let providers = [pdf, txt1, txt2].map { NSItemProvider(object: $0 as NSURL) }
        let exp = expectation(description: "Single aggregated drop callback")
        var callCount = 0
        var received: [URL] = []

        let accepted = PDFDropHelper.handleDrop(providers: providers) { urls in
            callCount += 1
            received = urls
            exp.fulfill()
        }
        XCTAssertTrue(accepted)
        wait(for: [exp], timeout: 3.0)

        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(received, [pdf, txt1, txt2].map(\.standardizedFileURL))

        let state = AppState(settings: .default, persistSettings: false)
        state.addFiles(received)
        XCTAssertEqual(state.pendingFiles.map(\.url), [pdf.standardizedFileURL])
        XCTAssertTrue(state.toastMessage?.contains("2") ?? false, "Expected toast to report 2 skipped files, got \(state.toastMessage ?? "nil")")
    }
}
