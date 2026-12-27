import SwiftUI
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
    var hasFailedOrCancelledTasks: Bool { !isConverting && tasks.contains { isRetryable($0.status) } }
    var completedOutputURLs: [URL] { tasks.compactMap { if case .completed(let r) = $0.status { return r.outputURLs.first }; return nil } }
    var completedTaskCount: Int { tasks.filter { $0.status.isCompleted }.count }
    var canStartConversion: Bool { !isConverting && (!pendingFiles.isEmpty || hasRestartableTasks) }
    var outputDirectoryLabel: String { settings.outputDirectory?.lastPathComponent ?? L10n.string("output.sameAsSource") }
    var passwordPromptFileName: String { tasks.first { $0.id == passwordPromptTaskID }?.sourceURL.lastPathComponent ?? "" }

    private enum RunMode { case pending, retry(Set<UUID>), restart }
    private typealias Target = (replaceIndex: Int?, url: URL, size: String, base: String)
    private typealias Batch = (gen: UInt64, settings: ConversionSettings, items: [(id: UUID, url: URL, base: String)])

    private let maxConcurrent = 3, converter: PDFConverter, persistSettings: Bool
    private var pendingRun: (dir: URL?, mode: RunMode)?, conversionTask: Task<Void, Never>?, toastTask: Task<Void, Never>?
    private var conversionGeneration: UInt64 = 0, filePasswords: [URL: String] = [:]
    private(set) var lastBatchOutputURLs: [URL] = []
    private(set) var lastBatchHadFailures = false

    init(settings: ConversionSettings? = nil, converter: PDFConverter = PDFConverter(), persistSettings: Bool = true, attachToInbox: Bool = false) {
        self.persistSettings = persistSettings; self.converter = converter; self.settings = settings ?? ConversionSettings.load()
        if attachToInbox { OpenFileInbox.shared.attach { [weak self] in self?.addFiles($0) } }
    }

    func addFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if !PDFFileExpander.containsDirectory(urls) { applyExpansion(PDFFileExpander.expand(urls)); return }
        Task.detached(priority: .userInitiated) { [weak self] in
            let state = self, res = PDFFileExpander.expand(urls)
            await MainActor.run { state?.applyExpansion(res) }
        }
    }
    func addFilesAsync(_ urls: [URL]) async {
        guard !urls.isEmpty else { return }
        applyExpansion(await Task.detached(priority: .userInitiated) { PDFFileExpander.expand(urls) }.value)
    }
    private func applyExpansion(_ r: PDFFileExpander.Result) {
        var seen = Set(pendingFiles.map { $0.url.standardizedFileURL })
        for url in r.pdfURLs where seen.insert(url).inserted { pendingFiles.append(PendingFile(url: url)) }
        if r.truncated { showToast(L10n.format("toast.truncatedFolder", r.pdfURLs.count)) }
        else if r.skippedCount > 0 { showToast(L10n.format("toast.skippedNonPDF", r.skippedCount)) }
    }

    func removeFile(_ url: URL) {
        let std = url.standardizedFileURL
        pendingFiles.removeAll { $0.url.standardizedFileURL == std }; filePasswords.removeValue(forKey: std)
    }
    func clearFiles() {
        pendingFiles.removeAll()
        guard !isConverting else { return }
        tasks.removeAll(); filePasswords.removeAll(); passwordRequiredTaskIDs.removeAll(); cancelPasswordPrompt()
    }
    func chooseOutputDirectory() {
        let p = NSOpenPanel()
        p.canChooseFiles = false; p.canChooseDirectories = true; p.allowsMultipleSelection = false
        p.prompt = L10n.string("output.selectFolder"); p.message = L10n.string("output.message")
        p.directoryURL = settings.outputDirectory ?? pendingFiles.first?.url.deletingLastPathComponent() ?? tasks.first?.sourceURL.deletingLastPathComponent()
        if p.runModal() == .OK, let dir = p.url { settings.outputDirectory = dir }
    }

    func triggerPrimaryAction() {
        if !pendingFiles.isEmpty && !isConverting { startDirectConversion() }
        else if hasFailedOrCancelledTasks { retryFailedTasks() }
        else if hasRestartableTasks { restartConversion() }
    }
    func startDirectConversion() { if !pendingFiles.isEmpty && !isConverting { prepareAndStart(.pending) } }
    func restartConversion() { if !isConverting && !tasks.isEmpty { prepareAndStart(.restart) } }
    func retryFailedTasks() {
        let ids = failedTaskIDs
        if !isConverting && !ids.isEmpty { prepareAndStart(.retry(ids)) }
    }
    func retryTask(_ id: UUID) {
        guard !isConverting, let t = tasks.first(where: { $0.id == id }), isRetryable(t.status) else { return }
        if passwordRequiredTaskIDs.contains(id) && filePasswords[t.sourceURL.standardizedFileURL] == nil { promptPassword(for: id); return }
        prepareAndStart(.retry([id]))
    }
    func promptPassword(for id: UUID) {
        guard !isConverting, tasks.contains(where: { $0.id == id }) else { return }
        passwordPromptWrongAttempt = false; passwordPromptTaskID = id
    }
    func submitPassword(_ pw: String, for id: UUID) { if storePassword(pw, for: id) { prepareAndStart(.retry([id])) } }
    func submitPasswordAndRetry(_ pw: String, for id: UUID, outputDirectory: URL? = nil, openOutputInFinder: Bool = false) async {
        if storePassword(pw, for: id) { await runRetryTask(id, outputDirectory: outputDirectory, openOutputInFinder: openOutputInFinder) }
    }
    private func storePassword(_ pw: String, for id: UUID) -> Bool {
        guard let t = tasks.first(where: { $0.id == id }) else { cancelPasswordPrompt(); return false }
        filePasswords[t.sourceURL.standardizedFileURL] = pw; passwordRequiredTaskIDs.remove(id); cancelPasswordPrompt(); return true
    }
    func cancelPasswordPrompt() { passwordPromptTaskID = nil; passwordPromptWrongAttempt = false }
    func cancelOverwriteConfirm() { filesToOverwrite = []; pendingRun = nil }
    func confirmOverwriteAndConvert() {
        guard let run = pendingRun else { return }
        filesToOverwrite = []; pendingRun = nil; launchBatch(mode: run.mode, outputDirectory: run.dir)
    }

    func revealInFinder(_ urls: [URL]) {
        let valid = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !valid.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(valid) }
    }
    @discardableResult
    func copyImageToClipboard(_ url: URL) -> Bool {
        guard let png = try? Data(contentsOf: url), let img = NSImage(data: png) else { return false }
        let pb = NSPasteboard.general, item = NSPasteboardItem()
        pb.clearContents(); item.setData(png, forType: .png)
        if let tiff = img.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        guard pb.writeObjects([item]) else { return false }
        showToast(L10n.string("toast.copiedToClipboard")); return true
    }

    func launchConversion(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) { launchBatch(mode: .pending, outputDirectory: outputDirectory, openOutputInFinder: openOutputInFinder) }
    func runConversion(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async { await runBatch(mode: .pending, outputDirectory: outputDirectory, openOutputInFinder: openOutputInFinder) }
    func runRetryTask(_ id: UUID, outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async { await runBatch(mode: .retry([id]), outputDirectory: outputDirectory ?? settings.outputDirectory, openOutputInFinder: openOutputInFinder) }
    func runRetryFailed(outputDirectory: URL? = nil, openOutputInFinder: Bool = true) async {
        let ids = failedTaskIDs
        if !ids.isEmpty { await runBatch(mode: .retry(ids), outputDirectory: outputDirectory ?? settings.outputDirectory, openOutputInFinder: openOutputInFinder) }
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
            if !Task.isCancelled { withAnimation(.easeOut(duration: 0.16)) { self?.toastMessage = nil } }
        }
    }
    func updateTaskStatus(id: UUID, generation: UInt64, status: TaskStatus) {
        guard conversionGeneration == generation, let i = tasks.firstIndex(where: { $0.id == id }), !tasks[i].status.isCompleted else { return }
        if case .converting(let op, let oc, _) = tasks[i].status, case .converting(let np, let nc, _) = status, np < op || (np == op && nc < oc) { return }
        tasks[i].status = status
    }
    func checkExistingFiles(outputDir: URL?) -> [String] { checkExistingFiles(for: planRun(mode: .pending, outputDirectory: outputDir), outputDir: outputDir) }

    private var failedTaskIDs: Set<UUID> { Set(tasks.compactMap { isRetryable($0.status) ? $0.id : nil }) }
    private func isRetryable(_ s: TaskStatus) -> Bool { switch s { case .failed, .cancelled: true; default: false } }

    private func prepareAndStart(_ mode: RunMode) {
        let outDir = settings.outputDirectory
        guard PageRangeParser.isValidSyntax(settings.pageRange) else { showError(PDFConverter.ConversionError.invalidPageRange(settings.pageRange).localizedDescription); return }
        let targets = planRun(mode: mode, outputDirectory: outDir)
        guard !targets.isEmpty else { return }
        let existing = checkExistingFiles(for: targets, outputDir: outDir)
        if existing.isEmpty { launchBatch(mode: mode, outputDirectory: outDir) }
        else { pendingRun = (outDir, mode); filesToOverwrite = existing; showOverwriteConfirm = true }
    }

    private func checkExistingFiles(for targets: [Target], outputDir: URL?) -> [String] {
        let fm = FileManager.default, folder = L10n.string("file.folder")
        return targets.flatMap { t -> [String] in
            let dir = outputDir ?? t.url.deletingLastPathComponent()
            return [fm.fileExists(atPath: dir.appendingPathComponent("\(t.base).png").path) ? "\(t.base).png" : nil,
                    fm.fileExists(atPath: dir.appendingPathComponent(t.base).path) ? "\(t.base)/ (\(folder))" : nil].compactMap { $0 }
        }
    }

    private func reservedBaseNames(for retained: [ConversionTask], fallbackDir: URL?) -> [String: Set<String>] {
        var reserved: [String: Set<String>] = [:]
        for task in retained {
            let (dir, base): (URL, String)
            if case .completed(let r) = task.status, let first = r.outputURLs.first {
                let p = first.deletingLastPathComponent()
                (dir, base) = r.outputURLs.count > 1 ? (p.deletingLastPathComponent(), p.lastPathComponent) : (p, first.deletingPathExtension().lastPathComponent)
            } else {
                (dir, base) = (fallbackDir ?? task.sourceURL.deletingLastPathComponent(), task.outputBaseName ?? task.sourceURL.deletingPathExtension().lastPathComponent)
            }
            reserved[dir.standardizedFileURL.path.lowercased(), default: []].insert(base.lowercased())
        }
        return reserved
    }

    private func planRun(mode: RunMode, outputDirectory: URL?) -> [Target] {
        switch mode {
        case .pending:
            return zip(pendingFiles, PDFConverter.resolveOutputBaseNames(for: pendingFiles.map(\.url), sharedOutputDirectory: outputDirectory)).map { (nil, $0.url, $0.fileSizeFormatted, $1) }
        case .restart:
            return zip(tasks, PDFConverter.resolveOutputBaseNames(for: tasks.map(\.sourceURL), sharedOutputDirectory: outputDirectory)).map { (nil, $0.sourceURL, $0.fileSizeFormatted, $1) }
        case .retry(let ids):
            let entries = tasks.enumerated().filter { ids.contains($0.element.id) && isRetryable($0.element.status) }
            guard !entries.isEmpty else { return [] }
            let retryIDs = Set(entries.map(\.element.id))
            let reserved = reservedBaseNames(for: tasks.filter { !retryIDs.contains($0.id) }, fallbackDir: outputDirectory)
            let bases = PDFConverter.resolveOutputBaseNames(for: entries.map(\.element.sourceURL), sharedOutputDirectory: outputDirectory, reservedPerDir: reserved)
            return zip(entries, bases).map { ($0.offset, $0.element.sourceURL, $0.element.fileSizeFormatted, $1) }
        }
    }

    private func beginBatch(mode: RunMode, outputDirectory: URL?) -> Batch? {
        guard !isConverting else { return nil }
        var runSettings = settings; if let outputDirectory { runSettings.outputDirectory = outputDirectory }; runSettings.validate()
        let targets = planRun(mode: mode, outputDirectory: runSettings.outputDirectory)
        guard !targets.isEmpty else { return nil }
        conversionTask?.cancel(); conversionGeneration &+= 1
        isConverting = true; lastBatchOutputURLs = []; lastBatchHadFailures = false
        var items: [(id: UUID, url: URL, base: String)] = []
        if case .retry = mode {
            for t in targets {
                guard let idx = t.replaceIndex else { continue }
                passwordRequiredTaskIDs.remove(tasks[idx].id)
                let fresh = ConversionTask(sourceURL: t.url, status: .pending, fileSizeFormatted: t.size, outputBaseName: t.base)
                tasks[idx] = fresh; items.append((fresh.id, fresh.sourceURL, t.base))
            }
        } else {
            let created = targets.map { ConversionTask(sourceURL: $0.url, status: .pending, fileSizeFormatted: $0.size, outputBaseName: $0.base) }
            tasks = created; passwordRequiredTaskIDs.removeAll()
            if case .pending = mode { pendingFiles.removeAll() }
            items = zip(created, targets).map { ($0.id, $0.sourceURL, $1.base) }
        }
        return (conversionGeneration, runSettings, items)
    }

    private func launchBatch(mode: RunMode, outputDirectory: URL?, openOutputInFinder: Bool = true) {
        guard let batch = beginBatch(mode: mode, outputDirectory: outputDirectory) else { return }
        conversionTask = Task { [weak self] in await self?.execute(batch, openOutputInFinder: openOutputInFinder) }
    }
    private func runBatch(mode: RunMode, outputDirectory: URL?, openOutputInFinder: Bool) async {
        guard let batch = beginBatch(mode: mode, outputDirectory: outputDirectory) else { return }
        await execute(batch, openOutputInFinder: openOutputInFinder)
    }

    private func execute(_ batch: Batch, openOutputInFinder: Bool) async {
        let gen = batch.gen, converter = self.converter
        guard conversionGeneration == gen, !Task.isCancelled else { return }
        var firstPw: (id: UUID, wrong: Bool)? = nil

        await withTaskGroup(of: (UUID, Bool, Bool).self) { group in
            var running = 0, next = 0
            while next < batch.items.count, !Task.isCancelled, conversionGeneration == gen {
                while running >= maxConcurrent {
                    if let (tid, need, wrong) = await group.next(), need, firstPw == nil { firstPw = (tid, wrong) }
                    running -= 1
                }
                guard !Task.isCancelled, conversionGeneration == gen else { break }
                let item = batch.items[next], itemPw = filePasswords[item.url.standardizedFileURL]
                next += 1; running += 1
                updateTaskStatus(id: item.id, generation: gen, status: .converting(progress: 0, currentPage: 0, totalPages: 0))
                let onProgress: @Sendable (PDFConverter.ProgressInfo) -> Void = { [weak self] info in
                    let state = self; Task { @MainActor in state?.updateTaskStatus(id: item.id, generation: gen, status: .converting(progress: info.progress, currentPage: info.currentPage, totalPages: info.totalPages)) }
                }
                group.addTask { [weak self] in
                    let state = self, status: TaskStatus; var need = false, wrong = false
                    do { status = .completed(result: try await converter.convert(pdfURL: item.url, settings: batch.settings, outputBaseName: item.base, password: itemPw, progress: onProgress)) }
                    catch let e as PDFConverter.ConversionError { need = (e == .passwordRequired || e == .wrongPassword); wrong = (e == .wrongPassword); status = (e == .cancelled) ? .cancelled : .failed(error: e.localizedDescription) }
                    catch { status = .failed(error: error.localizedDescription) }
                    let n = need, w = wrong
                    await MainActor.run {
                        state?.updateTaskStatus(id: item.id, generation: gen, status: status)
                        if n { state?.passwordRequiredTaskIDs.insert(item.id); if w { state?.filePasswords.removeValue(forKey: item.url.standardizedFileURL) } }
                    }
                    return (item.id, n, w)
                }
            }
            for await (tid, need, wrong) in group where need && firstPw == nil { firstPw = (tid, wrong) }
        }

        guard conversionGeneration == gen else { return }
        isConverting = false; conversionTask = nil
        let batchIDs = Set(batch.items.map(\.id)), batchTasks = tasks.filter { batchIDs.contains($0.id) }
        let fails = batchTasks.contains { if case .failed = $0.status { return true }; return false }
        let outs = batchTasks.compactMap { if case .completed(let r) = $0.status { return r.outputURLs.first }; return nil }
        lastBatchHadFailures = fails; lastBatchOutputURLs = outs
        if let issue = firstPw, !Task.isCancelled { passwordPromptWrongAttempt = issue.wrong; passwordPromptTaskID = issue.id }
        guard !Task.isCancelled, openOutputInFinder else { return }
        if fails { NSSound(named: .init("Basso"))?.play() } else if !outs.isEmpty { NSSound(named: .init("Glass"))?.play() }
        if !outs.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(outs) }
    }
}
