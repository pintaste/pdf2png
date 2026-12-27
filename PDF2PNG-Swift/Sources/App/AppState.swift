import SwiftUI
import Combine
import AppKit

@MainActor
final class AppState: ObservableObject {
    @Published var pendingFiles: [PendingFile] = []
    @Published var tasks: [ConversionTask] = []
    @Published var isConverting = false
    @Published var showFilePicker = false
    @Published var settings: ConversionSettings { didSet { if persistSettings { settings.save() } } }
    @Published var errorMessage: String?
    @Published var showError = false
    @Published var showOverwriteConfirm = false
    @Published var filesToOverwrite: [String] = []
    @Published var toastMessage: String?
    @Published var passwordPromptTaskID: UUID?
    @Published var passwordPromptWrongAttempt = false
    @Published var passwordRequiredTaskIDs: Set<UUID> = []

    var hasRestartableTasks: Bool { !isConverting && tasks.contains { $0.status.isCompleted } }
    var hasFailedOrCancelledTasks: Bool {
        !isConverting && tasks.contains {
            switch $0.status { case .failed, .cancelled: true; default: false }
        }
    }
    var completedOutputURLs: [URL] {
        tasks.compactMap { if case .completed(let r) = $0.status { return r.outputURLs.first }; return nil }
    }
    var completedTaskCount: Int { tasks.filter { $0.status.isCompleted }.count }
    var canStartConversion: Bool { !isConverting && (!pendingFiles.isEmpty || hasRestartableTasks) }
    var outputDirectoryLabel: String {
        settings.outputDirectory?.lastPathComponent ?? L10n.string("output.sameAsSource")
    }
    var passwordPromptFileName: String {
        guard let id = passwordPromptTaskID else { return "" }
        return tasks.first(where: { $0.id == id })?.sourceURL.lastPathComponent ?? ""
    }

    private let maxConcurrentConversions = 3, converter: PDFConverter, persistSettings: Bool
    private enum RunMode { case pending, retry(Set<UUID>), restart }
    private struct PendingRun { let outputDirectory: URL?; let mode: RunMode }
    private struct PlannedTarget { let replaceIndex: Int?; let url: URL; let fileSizeFormatted: String; let baseName: String }
    private var pendingRun: PendingRun?
    private var conversionTask: Task<Void, Never>?, toastTask: Task<Void, Never>?
    private var conversionGeneration: UInt64 = 0
    /// In-memory only: passwords are never persisted to UserDefaults, ConversionSettings, or logs.
    private var filePasswords: [URL: String] = [:]
    private(set) var lastBatchOutputURLs: [URL] = []
    private(set) var lastBatchHadFailures = false

    init(settings: ConversionSettings? = nil, converter: PDFConverter = PDFConverter(), persistSettings: Bool = true, attachToInbox: Bool = false) {
        self.persistSettings = persistSettings; self.converter = converter; self.settings = settings ?? ConversionSettings.load()
        if attachToInbox {
            OpenFileInbox.shared.attach { [weak self] urls in self?.addFiles(urls) }
        }
    }

    func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !PDFFileExpander.containsDirectory(urls) {
            applyExpansionResult(PDFFileExpander.expand(urls))
        } else {
            Task.detached(priority: .userInitiated) { [weak self] in
                let state = self
                let result = PDFFileExpander.expand(urls)
                await MainActor.run { state?.applyExpansionResult(result) }
            }
        }
    }

    func addFilesAsync(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        let result = await Task.detached(priority: .userInitiated) { PDFFileExpander.expand(urls) }.value
        applyExpansionResult(result)
    }

    private func applyExpansionResult(_ result: PDFFileExpander.Result) {
        var seen = Set(pendingFiles.map { $0.url.standardizedFileURL })
        for url in result.pdfURLs {
            if seen.insert(url).inserted { pendingFiles.append(PendingFile(url: url)) }
        }
        if result.truncated {
            showToast(L10n.format("toast.truncatedFolder", result.pdfURLs.count))
        } else if result.skippedCount > 0 {
            showToast(L10n.format("toast.skippedNonPDF", result.skippedCount))
        }
    }

    func removeFile(_ url: URL) {
        let target = url.standardizedFileURL
        pendingFiles.removeAll { $0.url.standardizedFileURL == target }
        filePasswords.removeValue(forKey: target)
    }

    func clearFiles() {
        pendingFiles.removeAll()
        if !isConverting {
            tasks.removeAll()
            filePasswords.removeAll()
            passwordRequiredTaskIDs.removeAll()
            passwordPromptTaskID = nil
            passwordPromptWrongAttempt = false
        }
    }

    /// Lets the user choose a persistent custom output directory via NSOpenPanel without blocking Convert.
    func chooseOutputDirectory() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.allowsMultipleSelection = false
        p.prompt = L10n.string("output.selectFolder"); p.message = L10n.string("output.message")
        p.directoryURL = settings.outputDirectory ?? pendingFiles.first?.url.deletingLastPathComponent() ?? tasks.first?.sourceURL.deletingLastPathComponent()
        if p.runModal() == .OK, let dir = p.url { settings.outputDirectory = dir }
    }

    /// 1-step direct conversion using current output directory (source folder if nil), prompting only on overwrite.
    func startDirectConversion() {
        guard !pendingFiles.isEmpty, !isConverting else { return }
        prepareAndStart(outputDirectory: settings.outputDirectory, mode: .pending)
    }

    /// Backward-compatible alias for keyboard shortcut / menu action.
    func selectOutputAndConvert() { startDirectConversion() }

    /// Retries only failed/cancelled tasks in place while preserving completed results and pendingFiles.
    func retryFailedTasks() {
        guard !isConverting else { return }
        let ids = Set(tasks.compactMap { isRetryable($0.status) ? $0.id : nil })
        guard !ids.isEmpty else { return }
        prepareAndStart(outputDirectory: settings.outputDirectory, mode: .retry(ids))
    }

    /// Retries a single failed or cancelled task in place without touching pendingFiles or other tasks.
    func retryTask(_ id: UUID) {
        guard !isConverting, let task = tasks.first(where: { $0.id == id }), isRetryable(task.status) else { return }
        if passwordRequiredTaskIDs.contains(id) && filePasswords[task.sourceURL.standardizedFileURL] == nil {
            passwordPromptWrongAttempt = false
            passwordPromptTaskID = id
            return
        }
        prepareAndStart(outputDirectory: settings.outputDirectory, mode: .retry([id]))
    }

    /// Prompts password sheet explicitly for an encrypted task.
    func promptPassword(for id: UUID) {
        guard !isConverting, tasks.contains(where: { $0.id == id }) else { return }
        passwordPromptWrongAttempt = false
        passwordPromptTaskID = id
    }

    /// Stores transient in-memory password for the locked PDF and retries that task in place.
    func submitPassword(_ password: String, for id: UUID) {
        guard let task = tasks.first(where: { $0.id == id }) else { cancelPasswordPrompt(); return }
        filePasswords[task.sourceURL.standardizedFileURL] = password
        passwordRequiredTaskIDs.remove(id)
        passwordPromptTaskID = nil
        passwordPromptWrongAttempt = false
        prepareAndStart(outputDirectory: settings.outputDirectory, mode: .retry([id]))
    }

    func submitPasswordAndRetry(_ password: String, for id: UUID, outputDirectory: URL? = nil, openOutputInFinder: Bool = false) async {
        guard let task = tasks.first(where: { $0.id == id }) else { cancelPasswordPrompt(); return }
        filePasswords[task.sourceURL.standardizedFileURL] = password
        passwordRequiredTaskIDs.remove(id)
        passwordPromptTaskID = nil
        passwordPromptWrongAttempt = false
        await runRetryTask(id, outputDirectory: outputDirectory, openOutputInFinder: openOutputInFinder)
    }

    func cancelPasswordPrompt() {
        passwordPromptTaskID = nil
        passwordPromptWrongAttempt = false
    }

    /// Restarts all tasks in the list without consuming pendingFiles.
    func restartConversion() {
        guard !isConverting, !tasks.isEmpty else { return }
        prepareAndStart(outputDirectory: settings.outputDirectory, mode: .restart)
    }

    func confirmOverwriteAndConvert() {
        guard let run = pendingRun else { return }
        filesToOverwrite = []; pendingRun = nil
        launchBatch(mode: run.mode, outputDirectory: run.outputDirectory)
    }

    func cancelOverwriteConfirm() { filesToOverwrite = []; pendingRun = nil }

    func revealInFinder(_ urls: [URL]) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !valid.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(valid)
    }

    @discardableResult
    func copyImageToClipboard(_ url: URL) -> Bool {
        guard let pngData = try? Data(contentsOf: url), let image = NSImage(data: pngData) else { return false }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if let tiff = image.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        guard pb.writeObjects([item]) else { return false }
        showToast(L10n.string("toast.copiedToClipboard"))
        return true
    }

    private func isRetryable(_ status: TaskStatus) -> Bool {
        switch status { case .failed, .cancelled: true; default: false }
    }

    private func prepareAndStart(outputDirectory: URL?, mode: RunMode) {
        if !PageRangeParser.isValidSyntax(settings.pageRange) {
            showError(PDFConverter.ConversionError.invalidPageRange(settings.pageRange).localizedDescription)
            return
        }
        let targets = planRun(mode: mode, outputDirectory: outputDirectory)
        guard !targets.isEmpty else { return }
        let existing = checkExistingFiles(for: targets, outputDir: outputDirectory)
        if existing.isEmpty {
            launchBatch(mode: mode, outputDirectory: outputDirectory)
        } else {
            pendingRun = PendingRun(outputDirectory: outputDirectory, mode: mode)
            filesToOverwrite = existing; showOverwriteConfirm = true
        }
    }

    private struct Batch { let generation: UInt64; let settings: ConversionSettings; let items: [(id: UUID, url: URL, base: String)] }

    private func reservedBaseNames(for retained: [ConversionTask], fallbackOutputDir: URL?) -> [String: Set<String>] {
        var reserved: [String: Set<String>] = [:]
        for task in retained {
            let dir: URL, base: String
            if case .completed(let r) = task.status, let first = r.outputURLs.first {
                if r.outputURLs.count > 1 {
                    let folder = first.deletingLastPathComponent()
                    dir = folder.deletingLastPathComponent(); base = folder.lastPathComponent
                } else {
                    dir = first.deletingLastPathComponent(); base = first.deletingPathExtension().lastPathComponent
                }
            } else {
                dir = fallbackOutputDir ?? task.sourceURL.deletingLastPathComponent()
                base = task.outputBaseName ?? task.sourceURL.deletingPathExtension().lastPathComponent
            }
            reserved[dir.standardizedFileURL.path.lowercased(), default: []].insert(base.lowercased())
        }
        return reserved
    }

    private func planRun(mode: RunMode, outputDirectory: URL?) -> [PlannedTarget] {
        switch mode {
        case .pending:
            guard !pendingFiles.isEmpty else { return [] }
            let bases = PDFConverter.resolveOutputBaseNames(for: pendingFiles.map(\.url), sharedOutputDirectory: outputDirectory)
            return zip(pendingFiles, bases).map { PlannedTarget(replaceIndex: nil, url: $0.url, fileSizeFormatted: $0.fileSizeFormatted, baseName: $1) }
        case .restart:
            guard !tasks.isEmpty else { return [] }
            let bases = PDFConverter.resolveOutputBaseNames(for: tasks.map(\.sourceURL), sharedOutputDirectory: outputDirectory)
            return zip(tasks, bases).map { PlannedTarget(replaceIndex: nil, url: $0.sourceURL, fileSizeFormatted: $0.fileSizeFormatted, baseName: $1) }
        case .retry(let ids):
            let entries = tasks.enumerated().filter { ids.contains($0.element.id) && isRetryable($0.element.status) }
            guard !entries.isEmpty else { return [] }
            let retryIDs = Set(entries.map(\.element.id))
            let retained = tasks.filter { !retryIDs.contains($0.id) }
            let reserved = reservedBaseNames(for: retained, fallbackOutputDir: outputDirectory)
            let bases = PDFConverter.resolveOutputBaseNames(
                for: entries.map(\.element.sourceURL),
                sharedOutputDirectory: outputDirectory,
                reservedPerDir: reserved
            )
            return zip(entries, bases).map { PlannedTarget(replaceIndex: $0.offset, url: $0.element.sourceURL, fileSizeFormatted: $0.element.fileSizeFormatted, baseName: $1) }
        }
    }

    private func beginBatch(mode: RunMode, outputDirectory: URL?) -> Batch? {
        guard !isConverting else { return nil }
        var runSettings = settings
        if let outputDirectory { runSettings.outputDirectory = outputDirectory }
        runSettings.validate()
        let targets = planRun(mode: mode, outputDirectory: runSettings.outputDirectory)
        guard !targets.isEmpty else { return nil }

        conversionTask?.cancel(); conversionGeneration &+= 1
        isConverting = true; lastBatchOutputURLs = []; lastBatchHadFailures = false

        var items: [(id: UUID, url: URL, base: String)] = []
        switch mode {
        case .pending:
            let newTasks = targets.map { ConversionTask(sourceURL: $0.url, status: .pending, fileSizeFormatted: $0.fileSizeFormatted, outputBaseName: $0.baseName) }
            tasks = newTasks; pendingFiles.removeAll(); passwordRequiredTaskIDs.removeAll()
            items = zip(newTasks, targets).map { ($0.id, $0.sourceURL, $1.baseName) }
        case .restart:
            let newTasks = targets.map { ConversionTask(sourceURL: $0.url, status: .pending, fileSizeFormatted: $0.fileSizeFormatted, outputBaseName: $0.baseName) }
            tasks = newTasks; passwordRequiredTaskIDs.removeAll()
            items = zip(newTasks, targets).map { ($0.id, $0.sourceURL, $1.baseName) }
        case .retry:
            for t in targets {
                guard let idx = t.replaceIndex else { continue }
                passwordRequiredTaskIDs.remove(tasks[idx].id)
                let fresh = ConversionTask(sourceURL: t.url, status: .pending, fileSizeFormatted: t.fileSizeFormatted, outputBaseName: t.baseName)
                tasks[idx] = fresh
                items.append((fresh.id, fresh.sourceURL, t.baseName))
            }
        }
        return Batch(generation: conversionGeneration, settings: runSettings, items: items)
    }

    private func launchBatch(mode: RunMode, outputDirectory: URL?, openOutputInFinder: Bool = true) {
        guard let batch = beginBatch(mode: mode, outputDirectory: outputDirectory) else { return }
        conversionTask = Task { [weak self] in await self?.execute(batch, openOutputInFinder: openOutputInFinder) }
    }

    func launchConversion(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) {
        launchBatch(mode: .pending, outputDirectory: outputDirectory, openOutputInFinder: openOutputInFinder)
    }

    func runConversion(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async {
        guard let batch = beginBatch(mode: .pending, outputDirectory: outputDirectory) else { return }
        await execute(batch, openOutputInFinder: openOutputInFinder)
    }

    func runRetryFailed(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async {
        let ids = Set(tasks.compactMap { isRetryable($0.status) ? $0.id : nil })
        guard !ids.isEmpty, let batch = beginBatch(mode: .retry(ids), outputDirectory: outputDirectory ?? settings.outputDirectory) else { return }
        await execute(batch, openOutputInFinder: openOutputInFinder)
    }

    func runRetryTask(_ id: UUID, outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async {
        guard let batch = beginBatch(mode: .retry([id]), outputDirectory: outputDirectory ?? settings.outputDirectory) else { return }
        await execute(batch, openOutputInFinder: openOutputInFinder)
    }

    private func execute(_ batch: Batch, openOutputInFinder: Bool) async {
        let gen = batch.generation, converter = self.converter
        guard conversionGeneration == gen, !Task.isCancelled else { return }

        var firstPasswordIssue: (id: UUID, wrongAttempt: Bool)? = nil
        await withTaskGroup(of: (UUID, Bool, Bool).self) { group in
            var running = 0, next = 0
            while next < batch.items.count, !Task.isCancelled, conversionGeneration == gen {
                while running >= maxConcurrentConversions {
                    if let (tid, needsPw, wrong) = await group.next(), needsPw, firstPasswordIssue == nil {
                        firstPasswordIssue = (tid, wrong)
                    }
                    running -= 1
                }
                guard !Task.isCancelled, conversionGeneration == gen else { break }
                let item = batch.items[next]; next += 1; running += 1
                let itemPassword = filePasswords[item.url.standardizedFileURL]
                updateTaskStatus(id: item.id, generation: gen, status: .converting(progress: 0, currentPage: 0, totalPages: 0))
                let onProgress: @Sendable (PDFConverter.ProgressInfo) -> Void = { [weak self] info in
                    let state = self
                    Task { @MainActor in state?.updateTaskStatus(id: item.id, generation: gen, status: .converting(progress: info.progress, currentPage: info.currentPage, totalPages: info.totalPages)) }
                }
                group.addTask { [weak self] in
                    let state = self, finalStatus: TaskStatus
                    var needsPw = false, wrongPw = false
                    do { finalStatus = .completed(result: try await converter.convert(pdfURL: item.url, settings: batch.settings, outputBaseName: item.base, password: itemPassword, progress: onProgress)) }
                    catch let err as PDFConverter.ConversionError {
                        if err == .passwordRequired || err == .wrongPassword { needsPw = true; wrongPw = (err == .wrongPassword) }
                        finalStatus = (err == .cancelled) ? .cancelled : .failed(error: err.localizedDescription)
                    }
                    catch { finalStatus = .failed(error: error.localizedDescription) }
                    let isNeedsPw = needsPw, isWrongPw = wrongPw
                    await MainActor.run {
                        state?.updateTaskStatus(id: item.id, generation: gen, status: finalStatus)
                        if isNeedsPw {
                            state?.passwordRequiredTaskIDs.insert(item.id)
                            if isWrongPw { state?.filePasswords.removeValue(forKey: item.url.standardizedFileURL) }
                        }
                    }
                    return (item.id, isNeedsPw, isWrongPw)
                }
            }
            for await (tid, needsPw, wrong) in group where needsPw && firstPasswordIssue == nil {
                firstPasswordIssue = (tid, wrong)
            }
        }

        guard conversionGeneration == gen else { return }
        isConverting = false; conversionTask = nil
        let batchIDs = Set(batch.items.map(\.id))
        let batchTasks = tasks.filter { batchIDs.contains($0.id) }
        let batchHasFailures = batchTasks.contains { if case .failed = $0.status { return true }; return false }
        let batchOutputs = batchTasks.compactMap { if case .completed(let r) = $0.status { return r.outputURLs.first }; return nil }
        lastBatchHadFailures = batchHasFailures; lastBatchOutputURLs = batchOutputs
        if let issue = firstPasswordIssue, !Task.isCancelled {
            passwordPromptWrongAttempt = issue.wrongAttempt
            passwordPromptTaskID = issue.id
        }

        guard !Task.isCancelled, openOutputInFinder else { return }
        if batchHasFailures { NSSound(named: .init("Basso"))?.play() } else if !batchOutputs.isEmpty { NSSound(named: .init("Glass"))?.play() }
        if !batchOutputs.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(batchOutputs) }
    }

    func cancelConversion() {
        conversionGeneration &+= 1; conversionTask?.cancel(); conversionTask = nil
        for i in tasks.indices where !tasks[i].status.isCompleted { tasks[i].status = .cancelled }
        isConverting = false
    }

    func showError(_ message: String) { errorMessage = message; showError = true }

    func showToast(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { toastMessage = message }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.16)) { self?.toastMessage = nil }
        }
    }

    /// Enforces monotonic task FSM transitions (terminal states are absorbing; progress never regresses).
    func updateTaskStatus(id: UUID, generation: UInt64, status: TaskStatus) {
        guard conversionGeneration == generation, let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        let cur = tasks[i].status
        if cur.isCompleted { return }
        if case .converting(let op, let oc, _) = cur, case .converting(let np, let nc, _) = status, np < op || (np == op && nc < oc) { return }
        tasks[i].status = status
    }

    func checkExistingFiles(outputDir: URL?) -> [String] {
        checkExistingFiles(for: planRun(mode: .pending, outputDirectory: outputDir), outputDir: outputDir)
    }

    private func checkExistingFiles(for targets: [PlannedTarget], outputDir: URL?) -> [String] {
        let fm = FileManager.default, folder = L10n.string("file.folder")
        var existing: [String] = []
        for t in targets {
            let dir = outputDir ?? t.url.deletingLastPathComponent()
            if fm.fileExists(atPath: dir.appendingPathComponent("\(t.baseName).png").path) { existing.append("\(t.baseName).png") }
            if fm.fileExists(atPath: dir.appendingPathComponent(t.baseName).path) { existing.append("\(t.baseName)/ (\(folder))") }
        }
        return existing
    }
}
