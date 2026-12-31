import AppKit
import Combine
import Foundation

/// Model selection, file installation and the active inference process have separate lifetimes.
@MainActor final class GeneratorStore: ObservableObject {
    static let base = URL.applicationSupportDirectory.appending(path: "Suiting", directoryHint: .isDirectory)
    let memory: ListeningMemory
    let recent: RecentLibrary
    let suno: SunoSession
    private var privacyObserver: AnyCancellable?
    private var sunoObserver: AnyCancellable?
    private let preferences: UserDefaults
    @Published private(set) var client: FlashClient?
    #if SUITING_MAGENTA
    @Published private(set) var magenta: MagentaSession?
    #endif
    @Published private(set) var preparingRuntime = ""
    @Published private(set) var external: FlashStatus?
    @Published private(set) var inventory: ModelInventory
    @Published private(set) var selected: LocalModel
    @Published private(set) var choosing = false
    @Published var showDownloads = false
    struct DownloadState {
        let id = UUID()
        var bytes: Int64
        var detail = "准备下载"
        var pausing = false
    }
    @Published private(set) var downloads: [LocalModel: DownloadState] = [:]
    @Published private(set) var pending: [LocalModel] = []
    @Published private var downloadIssues: [LocalModel: String] = [:]
    @Published private var spaceBlocked = Set<LocalModel>()
    @Published private(set) var importing: LocalModel?
    @Published private(set) var importNotice: String?
    private var importTask: Task<Void, Never>?
    private var importTicket: UUID?
    @Published private(set) var starting = false
    @Published private(set) var checking = false
    @Published private(set) var serviceIssue: String?
    @Published var generation = ""
    @Published var generationError: String?
    @Published var retryID = 0
    @Published private(set) var ownsService = false
    enum FlashMode: String, CaseIterable, Sendable {
        case standard, lowMemory, resident

        var title: String {
            switch self {
            case .standard: return "标准"
            case .lowMemory: return "省内存"
            case .resident: return "常驻加速"
            }
        }
    }
    @Published private(set) var flashMode: FlashMode
    @Published private(set) var runningFlashMode: FlashMode?
    var preferResidentFlash: Bool { flashMode == .resident }
    var runningResidentFlash: Bool { runningFlashMode == .resident }
    @Published private(set) var residentNotice: String?
    // The existing queue uses this flag for all local AI recordings, including legacy Flash songs.
    @Published private(set) var flashSelected = false

    private var service: Process?
    private var transfers: [LocalModel: Task<Void, Never>] = [:]
    // Only an explicit first-launch “下载并使用” may start a newly installed model.
    // An intervening selection, pause, stop or relaunch revokes that request.
    private var firstUse: LocalModel?
    private var launchTask: Task<Void, Never>?
    private var watcher: Task<Void, Never>?
    private var quitObserver: AnyCancellable?
    private var epoch = 0
    private var autoUse: Bool
    private var booted = false
    private var lost = 0
    private var confirmingExternalLoss = false
    private let externalPort: Int
    #if SILENT_UI_TEST
    var externalFixture: FlashClient?
    #endif
    private let runtimeBase: URL
    var useFlashOnOpen: Bool { autoUse || needsChoice || !pending.isEmpty }
    private(set) var needsReplacement = false
    var needsChoice: Bool { needsReplacement || !preferences.bool(forKey: "localModelChosen") }
    #if SUITING_MAGENTA
    var connected: Bool { client != nil || magenta != nil }
    #else
    var connected: Bool { client != nil }
    #endif
    var gettingFiles: Bool { !downloads.isEmpty }
    var activeDownloads: [LocalModel] { LocalModel.allCases.filter(isDownloading) }
    func isDownloading(_ model: LocalModel) -> Bool { downloads[model] != nil }
    func fileProblem(_ models: [LocalModel]) -> String? {
        missing(models).filter { !isDownloading($0) }.compactMap { inventory.fileIssues[$0] }.first
    }
    func downloadIssue(for model: LocalModel) -> String? {
        if let issue = fileProblem([model]) { return issue }
        if spaceBlocked.contains(model) { return spaceProblem([model]) }
        return downloadIssues[model]
    }
    var downloadError: String? { LocalModel.allCases.compactMap(downloadIssue).first }
    var needsSpaceRefresh: Bool { !spaceBlocked.isEmpty || !inventory.fileIssues.isEmpty }
    func blockedBySpace(_ model: LocalModel) -> Bool { spaceBlocked.contains(model) }
    var warming: Bool { autoUse && external?.model == selected && external?.state == "warming" && !ownsService }
    func progress(for model: LocalModel) -> Double {
        guard let package = inventory.packages[model], package.allBytes > 0 else { return 0 }
        let saved = downloads[model]?.bytes ?? (package.allBytes - inventory.bytes(for: [model]))
        return min(1, max(0, Double(saved) / Double(package.allBytes)))
    }
    // Automatic generation needs writable space now, on the output volume.
    // Only explicit downloads should rely on the reclaimable estimate.
    var generationFreeBytes: Int64? {
        ModelVolume.immediate(at: runtimeBase.appending(path: "Songs/" + selected.rawValue))
    }
    var freeBytes: Int64 { generationFreeBytes ?? 0 }

    init(root: URL? = nil, preferences: UserDefaults = .standard, memory: ListeningMemory? = nil,
         externalPort: Int = 23765, inventory: ModelInventory? = nil, runtimeBase: URL? = nil) {
        self.runtimeBase = runtimeBase ?? Self.base
        self.memory = memory ?? ListeningMemory()
        recent = RecentLibrary(root: self.memory.recentRoot, favorites: self.memory.library)
        suno = SunoSession(downloadFolder: self.memory.recentRoot.deletingLastPathComponent().appending(path: "Suno Downloads"))
        let models = Self.base.appending(path: "Models", directoryHint: .isDirectory)
        self.inventory = inventory ?? ModelInventory(flashFolder: root ?? models.appending(path: "ACE-Music-V1-Flash"),
                                        stepFolder: (root ?? models).appending(path: "ACE-Step-1.5"))
        self.preferences = preferences
        // Keep existing installs on their chosen policy. Reading the legacy
        // switch should not itself write any preferences or start a model.
        if let saved = preferences.object(forKey: "flashMode") {
            flashMode = (saved as? String).flatMap(FlashMode.init(rawValue:)) ?? .standard
        } else {
            flashMode = preferences.bool(forKey: "preferResidentFlash") ? .resident : .standard
        }
        self.externalPort = externalPort
        // Preselect Flash on first launch. Only a confirmed choice may start a model.
        let savedID = preferences.string(forKey: "localModel")
        let saved = savedID.flatMap(LocalModel.init)
        let resume = preferences.bool(forKey: "localModelChosen") && preferences.bool(forKey: "useLocalFlash")
        // A missing ID is a legacy Flash install. An unavailable ID needs fresh consent.
        selected = saved ?? .flash
        needsReplacement = resume && savedID != nil && saved == nil
        autoUse = resume && !needsReplacement
        for key in preferences.stringArray(forKey: "pendingLocalModels") ?? [] {
            if let model = LocalModel(rawValue: key), !pending.contains(model), !self.inventory.installed.contains(model) {
                pending.append(model)
            }
        }
        privacyObserver = self.memory.changes.sink { [weak self] change in
            if case .clear = change { self?.recent.clear() }
        }
        sunoObserver = suno.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        quitObserver = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in self?.shutdown() }
    }

    func refreshDisk() {
        inventory.refresh()
        if needsSpaceRefresh {
            spaceBlocked = spaceBlocked.filter { spaceProblem([$0]) != nil }
        }
    }

    func externalReady(_ model: LocalModel) -> Bool {
        external?.model == model && external?.state == "ready"
    }
    func available(_ model: LocalModel) -> Bool {
        externalReady(model) || inventory.installed.contains(model)
    }
    func modelFolder(_ model: LocalModel) -> URL? {
        if externalReady(model), let root = external?.root { return root }
        let folder = inventory.packages[model]?.root
        if let folder, FileManager.default.fileExists(atPath: folder.path) { return folder }
        return nil
    }
    func missing(_ models: [LocalModel]) -> [LocalModel] {
        models.filter { !available($0) && !(external?.model == $0 && external?.state == "warming") }
    }
    func downloadSize(_ models: [LocalModel]) -> Int64 { inventory.bytes(for: missing(models)) }
    // Count shared destinations just once, including bytes still needed by active tasks.
    func extraDownloadBytes(_ models: [LocalModel]) -> Int64 {
        let active = activeDownloads
        return inventory.bytes(for: active + missing(models)) - inventory.bytes(for: active)
    }
    func downloadSpace(_ models: [LocalModel]) -> DownloadSpace? {
        let additions = missing(models).filter { !isDownloading($0) }
        return inventory.space(for: additions, active: activeDownloads)
    }
    func spaceProblem(_ models: [LocalModel]) -> String? {
        guard let space = downloadSpace(models), space.insufficient else { return nil }
        return space.errorDescription
    }

    func folderInUse(_ model: LocalModel) -> Bool {
        guard let importing else { return false }
        return inventory.packages[model]?.root == inventory.packages[importing]?.root
    }

    func canImport(_ model: LocalModel) -> Bool {
        guard importing == nil, !missing([model]).isEmpty, let folder = inventory.packages[model]?.root else { return false }
        return !activeDownloads.contains { inventory.packages[$0]?.root == folder }
    }

    // Local reuse and permission to download are separate. A partial match
    // must never silently turn into a multi-gigabyte network transfer.
    func importModel(_ model: LocalModel, from source: URL) {
        refreshDisk()
        guard canImport(model), let package = inventory.packages[model] else { return }
        let ticket = UUID()
        importTicket = ticket
        importing = model
        importNotice = "正在校验已有的 \(model.shortName) 文件…"
        downloadIssues[model] = nil
        spaceBlocked.remove(model)
        importTask = Task { [weak self] in
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let result: Result<Int64, Error>
            do {
                result = .success(try await package.reuseExistingFiles(from: source) { [weak self] bytes, _ in
                    guard bytes > 0 else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.importTicket == ticket else { return }
                        self.importNotice = "正在导入 \(model.shortName)，已校验 \(DownloadSpace.size(bytes))"
                    }
                })
            } catch { result = .failure(error) }
            guard let self, self.importTicket == ticket else { return }
            self.importTicket = nil
            self.importing = nil
            self.importTask = nil
            self.refreshDisk()
            switch result {
            case .success:
                let need = self.inventory.bytes(for: [model])
                let action = need == 0 ? "可继续校验" : "还需下载 \(DownloadSpace.size(need))"
                self.importNotice = "\(model.shortName) 已导入，" + action
            case .failure(let error):
                self.importNotice = error is CancellationError ? "已取消导入，已校验的文件会保留。" : error.localizedDescription
            }
        }
    }

    func cancelImport() { importTask?.cancel() }

    func dismissImportNotice() {
        if importing == nil { importNotice = nil }
    }

    func skipChoice() {
        guard choosing else { return }
        needsReplacement = false
        preferences.set(true, forKey: "localModelChosen")
        choosing = false
        disable()
    }

    private func savePending() {
        preferences.set(pending.map(\.rawValue), forKey: "pendingLocalModels")
        // A v0.11 queued default must not take over another model after updating.
        preferences.removeObject(forKey: "pendingLocalPrimary")
    }

    @discardableResult
    func choose(_ choice: ModelChoice) -> Bool {
        guard !choice.models.isEmpty, !choice.ordered.contains(where: folderInUse) else { return false }
        let initial = choosing && needsChoice
        let primary = choice.primary
        refreshDisk()
        let startNow = missing([primary]).isEmpty
        if startNow && suno.active { return false }
        guard enqueue(choice.ordered) else { return false }
        if needsReplacement {
            // A relaunch during download must not inherit the old auto-start permission.
            preferences.set(false, forKey: "useLocalFlash")
            needsReplacement = false
        }
        preferences.set(true, forKey: "localModelChosen")
        choosing = false
        if startNow {
            enable(primary)
        } else if initial && !autoUse && !connected && !starting && !suno.active {
            selected = primary
            preferences.set(primary.rawValue, forKey: "localModel")
            firstUse = primary
        }
        return true
    }

    /// A ready model is usable regardless of the download queue or remaining disk budget.
    func useModel(_ model: LocalModel) {
        guard !suno.active, !choosing else { return }
        refreshDisk()
        guard missing([model]).isEmpty else {
            downloadIssues[model] = "模型文件已变化，请重新下载。"
            return
        }
        downloadIssues[model] = nil
        enable(model)
    }

    func download(_ model: LocalModel) {
        guard !folderInUse(model) else { return }
        if !downloadModels([model]) {
            downloadIssues[model] = nil
            if spaceProblem([model]) != nil { spaceBlocked.insert(model) }
        }
    }

    @discardableResult
    func downloadModels(_ models: [LocalModel]) -> Bool {
        refreshDisk()
        return enqueue(models)
    }

    private func enqueue(_ models: [LocalModel]) -> Bool {
        let additions = missing(models).filter { !isDownloading($0) }
        guard !additions.isEmpty else { return true }
        guard !additions.contains(where: folderInUse) else { return false }
        dismissImportNotice()
        // A rejected group is a picker validation error. Individual models
        // may fit on their own; don't label every row as a failed transfer.
        guard fileProblem(additions) == nil, spaceProblem(additions) == nil else { return false }
        for model in additions {
            guard let package = inventory.packages[model], !isDownloading(model) else { continue }
            if !pending.contains(model) { pending.append(model) }
            // A repair of the selected model supersedes its previous startup error.
            if model == selected && !connected && !starting { serviceIssue = nil }
            spaceBlocked.remove(model)
            downloadIssues[model] = nil
            let state = DownloadState(bytes: package.existingBytes())
            downloads[model] = state
            let id = state.id
            transfers[model] = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    try await package.install { [weak self] bytes, file in
                        Task { @MainActor [weak self] in
                            guard let self, var current = self.downloads[model],
                                  current.id == id, !current.pausing else { return }
                            current.bytes = bytes
                            current.detail = file
                            self.downloads[model] = current
                        }
                    }
                    self?.finishDownload(model, id: id, issue: nil)
                } catch {
                    self?.finishDownload(model, id: id, issue: Task.isCancelled ? nil : error)
                }
            }
        }
        savePending()
        return true
    }

    private func finishDownload(_ model: LocalModel, id: UUID, issue: Error?) {
        guard let state = downloads[model], state.id == id else { return }
        transfers[model] = nil
        downloads[model] = nil
        refreshDisk()
        let shouldStart = firstUse == model && !state.pausing
        if firstUse == model { firstUse = nil }
        guard inventory.installed.contains(model) else {
            switch issue.flatMap(Self.writeLimit) {
            case .space:
                // A rejected write describes the past. Only a new reading
                // from the destination can justify a current deficit.
                if spaceProblem([model]) != nil {
                    spaceBlocked.insert(model)
                } else {
                    downloadIssues[model] = "上次写入时空间不足，请重试"
                }
            case .quota:
                downloadIssues[model] = "上次写入超出磁盘配额，请检查配额后重试"
            case nil:
                downloadIssues[model] = issue?.localizedDescription
            }
            return
        }
        pending.removeAll { $0 == model }
        savePending()
        downloadIssues[model] = nil
        if shouldStart && !connected && !autoUse && !starting && !suno.active { enable(model) }
    }

    enum WriteLimit { case quota, space }
    static func writeLimit(_ error: Error) -> WriteLimit? {
        if error is DownloadSpace { return .space }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            if ns.code == Int(EDQUOT) { return .quota }
            if ns.code == Int(ENOSPC) { return .space }
        }
        if let cause = ns.userInfo[NSUnderlyingErrorKey] as? Error, let limit = writeLimit(cause) { return limit }
        if ns.domain == NSCocoaErrorDomain && ns.code == NSFileWriteOutOfSpaceError { return .space }
        return nil
    }

    func pauseDownload(_ model: LocalModel) {
        guard isDownloading(model) else { return }
        if firstUse == model { firstUse = nil }
        downloads[model]?.pausing = true
        transfers[model]?.cancel()
    }

    func resumeDownload(_ model: LocalModel) { download(model) }
    func pauseDownload() { for model in activeDownloads { pauseDownload(model) } }
    func resumeDownload() { _ = downloadModels(pending) }

    func bootstrap() async {
        guard !booted else { return }
        booted = true
        await refreshService()
        guard booted else { return } // shutdown during the initial probe
        if needsChoice { choosing = true }
        else if autoUse && !connected && !starting && !warming {
            if available(selected) { enable(selected) }
            else if serviceIssue == nil { serviceIssue = "请启动 \(selected.shortName) 服务，或下载模型后点「使用」。" }
        }
        watchService()
    }

    var servicePollInterval: Duration { warming || confirmingExternalLoss ? .seconds(1) : .seconds(12) }

    private func watchService() {
        watcher?.cancel()
        watcher = Task { [weak self] in
            while !Task.isCancelled, let delay = self?.servicePollInterval {
                do { try await Task.sleep(for: delay) } catch { return }
                guard !Task.isCancelled, let self else { break }
                if self.needsSpaceRefresh { self.refreshDisk() }
                await self.refreshService(fromWatcher: true)
            }
        }
    }

    private func externalClient(for model: LocalModel) -> FlashClient {
        #if SILENT_UI_TEST
        if let externalFixture, externalFixture.model == model { return externalFixture }
        #endif
        return FlashClient(port: externalPort, model: model)
    }

    private func bind(_ value: FlashClient?) {
        if value != nil { flashSelected = true; serviceIssue = nil }
        guard client != value else { return }
        generation = ""
        generationError = nil
        client = value
    }

    // Confirm one missed GET on a previously matched external service.
    // Keep a warm-up pending, but never advertise a stale ready endpoint.
    private func beginExternalRecheck(_ error: Error) -> Bool {
        guard autoUse, !ownsService, warming || client != nil, !confirmingExternalLoss,
              lost == 0, (error as? FlashError)?.transientReadFailure == true else { return false }
        confirmingExternalLoss = true
        if !warming { external = nil }
        return true
    }

    /// Only observe the public loopback port. Never reconfigure or stop an outside service.
    func refreshService() async {
        await refreshService(fromWatcher: false)
    }

    private func refreshService(fromWatcher: Bool) async {
        guard !checking, !starting else { return }
        let ticket = epoch
        let wasWarming = warming
        let previousInterval = servicePollInterval
        checking = true
        defer {
            checking = false
            // The watcher's loop already reads the new interval. Only a
            // separate refresh can leave it sleeping on an outdated timer.
            if !fromWatcher, ticket == epoch, watcher != nil, previousInterval != servicePollInterval {
                watchService()
            }
        }
        let candidate = externalClient(for: selected)
        let probe: FlashStatus?
        do {
            probe = try await candidate.probe()
        } catch is CancellationError {
            return
        } catch {
            guard ticket == epoch, !Task.isCancelled else { return }
            if beginExternalRecheck(error) { return }
            probe = nil
        }
        guard ticket == epoch, !Task.isCancelled else { return }
        let confirmingLoss = confirmingExternalLoss
        confirmingExternalLoss = false
        external = probe
        #if SUITING_MAGENTA
        guard autoUse, selected != .magenta else { return }
        #else
        guard autoUse else { return }
        #endif
        let active = ownsService ? client : candidate
        guard let active else { return }
        let state: FlashStatus?
        if ownsService { state = try? await active.probe() } else { state = probe }
        guard ticket == epoch, !Task.isCancelled else { return }
        if state?.ready == true {
            lost = 0
            bind(active)
        } else if warming {
            // An existing session can already be warming when the player
            // reopens. Keep ACE edits and the local queue during that interval.
            lost = 0
            if !flashSelected { flashSelected = true }
            if client != nil { bind(nil) }
            serviceIssue = nil
        } else if !ownsService, state?.model == selected, state?.state == "failed" {
            bind(nil)
            serviceIssue = "\(selected.shortName) 服务预热失败，请检查本机服务。"
        } else if client != nil || wasWarming {
            lost += 1
            if wasWarming || confirmingLoss || lost >= 2 || (state != nil && state?.model != selected) {
                bind(nil)
                if ownsService { endChild() }
                serviceIssue = "与 \(selected.shortName) 的连接已断开。"
            }
        }
    }

    private func enable(_ model: LocalModel) {
        guard !suno.active, !starting || selected != model else { return }
        // Refresh, model verification and runtime preparation are async.
        // This launch keeps the preference in effect at the original click.
        let requestedMode = flashMode
        firstUse = nil
        #if SUITING_MAGENTA
        if model == .magenta, magenta?.isRunning == true { return }
        #endif
        if client?.model == model && connected && (ownsService || externalReady(model)) { return }
        epoch += 1
        let ticket = epoch
        // A manual switch can supersede an in-flight runtime launch. Downloads
        // have independent lifetimes, including those for the same model.
        launchTask?.cancel()
        preparingRuntime = ""
        if ownsService { endChild() }
        bind(nil)
        if selected != model { selected = model }
        autoUse = true
        preferences.set(model.rawValue, forKey: "localModel")
        preferences.set(true, forKey: "useLocalFlash")
        serviceIssue = nil
        generationError = nil
        lost = 0
        confirmingExternalLoss = false
        starting = true
        flashSelected = true
        launchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if ticket == self.epoch {
                    self.starting = false
                    self.launchTask = nil
                    self.preparingRuntime = ""
                    if !self.connected && !self.warming { self.flashSelected = false }
                }
            }
            #if SUITING_MAGENTA
            if model == .magenta {
                do {
                    try await self.startMagenta(ticket: ticket)
                } catch {
                    guard !Task.isCancelled, ticket == self.epoch else { return }
                    self.endChild()
                    self.serviceIssue = error.localizedDescription
                }
                return
            }
            #endif
            let local = self.externalClient(for: model)
            let known: FlashStatus?
            do {
                known = try await local.probe()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, ticket == self.epoch else { return }
                // The picker may have just discovered this warming model.
                // A missed confirmation must not launch a duplicate service.
                if self.watcher != nil, self.beginExternalRecheck(error) {
                    self.watchService()
                    return
                }
                known = nil
            }
            guard !Task.isCancelled, ticket == self.epoch else { return }
            self.external = known
            if known?.ready == true { self.bind(local); return }
            if known?.model == model, known?.state == "warming" {
                if self.watcher != nil { self.watchService() }
                return
            }
            guard let package = self.inventory.packages[model], package.isInstalled() else {
                self.serviceIssue = "未找到 \(model.shortName)，请检查服务或下载模型。"
                return
            }
            do {
                self.preparingRuntime = "正在校验 \(model.shortName) 模型文件…"
                try await package.verifyInstallation()
                guard !Task.isCancelled, ticket == self.epoch else { return }
                self.preparingRuntime = ""
                let executable = try await ACERuntime.prepare(in: self.runtimeBase)
                guard !Task.isCancelled, ticket == self.epoch else { return }
                try await self.launch(executable: executable, model: model, root: package.root, ticket: ticket,
                                      requestedMode: requestedMode)
            } catch {
                guard !Task.isCancelled, ticket == self.epoch else { return }
                self.endChild()
                self.serviceIssue = error.localizedDescription
            }
        }
    }

    private struct StartFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // Flash's MLX workers otherwise retain up to 2 GiB of reusable buffers
    // each. This changes only the child process, not its weights or sampler.
    static func configureCache(_ env: inout [String: String], for model: LocalModel) {
        guard model == .flash, env["ACEMUSIC_MLX_CACHE_LIMIT_MB"] == nil else { return }
        env["ACEMUSIC_MLX_CACHE_LIMIT_MB"] = "128"
    }

    // This is an opt-in launch preference. Changing it must not restart a
    // worker, cancel a song or alter an external service.
    func setFlashMode(_ choice: FlashMode) {
        guard choice != flashMode else { return }
        flashMode = choice
        preferences.set(choice.rawValue, forKey: "flashMode")
    }

    func setPreferResidentFlash(_ enabled: Bool) {
        guard enabled != preferResidentFlash else { return }
        setFlashMode(enabled ? .resident : .standard)
    }

    // First tested on a 36 GiB Apple silicon Mac. Stay conservative on
    // smaller configurations and when the current pressure is unknown.
    static let residentMemoryFloor: UInt64 = 36 * 1024 * 1024 * 1024
    static var normalMemoryPressure: Bool { FlashClient.normalMemoryPressure }

    static func shortVocalRendering(model: LocalModel, verified: Bool, staged: Bool,
                                    memory: UInt64, environment: [String: String]) -> Bool {
        model == .flash && verified && staged && memory >= residentMemoryFloor &&
            environment["ACEMUSIC_PYTHON"] == nil && environment["ACEMUSIC_MLX_CACHE_LIMIT_MB"] == "128"
    }

    struct LaunchMode {
        let mode: FlashMode
        let notice: String?
        var resident: Bool { mode == .resident }
        var flags: [String] {
            switch mode {
            case .standard: return ["--staged"]
            case .lowMemory: return ["--staged", "--draft-text", "0", "--draft-music", "0"]
            case .resident: return []
            }
        }
    }

    static func launchMode(_ env: inout [String: String], model: LocalModel, requested: Bool,
                           verified: Bool, memory: UInt64, normalPressure: Bool) -> LaunchMode {
        launchMode(&env, model: model, preference: requested ? .resident : .standard,
                   verified: verified, memory: memory, normalPressure: normalPressure)
    }

    static func launchMode(_ env: inout [String: String], model: LocalModel, preference: FlashMode,
                           verified: Bool, memory: UInt64, normalPressure: Bool) -> LaunchMode {
        guard preference != .standard, model == .flash else { return LaunchMode(mode: .standard, notice: nil) }
        guard verified, env["ACEMUSIC_AUTO_CONFIG"] == nil, env["ACEMUSIC_PYTHON"] == nil,
              env["ACEMUSIC_MLX_CACHE_LIMIT_MB"] == "128" else {
            return LaunchMode(mode: .standard, notice: "运行环境不同，本次使用标准模式")
        }
        if preference == .resident && (memory < residentMemoryFloor || !normalPressure) {
            return LaunchMode(mode: .standard, notice: "内存条件不足，本次使用标准模式")
        }
        // The pinned CLI selects workers based on hardware. Keep this in
        // the child only. Disabling both draft streams omits the auxiliary
        // language model. The audio model still needs its normal space.
        env["ACEMUSIC_AUTO_CONFIG"] = "0"
        return LaunchMode(mode: preference, notice: nil)
    }

    // A live process can report a terminal warm-up failure without exiting.
    // Accept a result only while it still belongs to the requested launch.
    static func awaitStartup(_ api: FlashClient, root: URL,
                             interval: Duration = .seconds(1), timeout: Duration = .seconds(600),
                             validate: () throws -> Void) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        let expected = root.resolvingSymlinksInPath().path
        while clock.now < deadline {
            try await clock.sleep(until: min(deadline, clock.now.advanced(by: interval)))
            try validate()
            if clock.now >= deadline { break }
            let result = try? await api.probe()
            try Task.checkCancellation()
            try validate()
            if clock.now >= deadline { break }
            guard let result, result.model == api.model else { continue }
            let matched = result.root?.resolvingSymlinksInPath().path == expected
            if matched, result.state == "failed" {
                throw StartFailure(message: "\(api.model.shortName) 模型预热失败，请检查运行日志。")
            }
            guard result.ready else { continue }
            guard matched else { throw StartFailure(message: "模型目录不匹配，已取消连接。") }
            return
        }
        throw StartFailure(message: "模型启动超时，请检查运行日志。")
    }
    #if SUITING_MAGENTA
    private func startMagenta(ticket: Int) async throws {
        guard let package = inventory.packages[.magenta], package.isInstalled() else {
            throw StartFailure(message: "请先下载 Magenta 模型。")
        }
        guard let worker = Bundle.main.url(forResource: "worker", withExtension: "py", subdirectory: "Magenta")
        else { throw MagentaFailure.missing }
        preparingRuntime = "准备 Magenta 推理环境"
        let python = try await MagentaRuntime.prepare(in: runtimeBase) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.epoch == ticket, self.starting else { return }
                self.preparingRuntime = message
            }
        }
        guard !Task.isCancelled, ticket == epoch else { throw CancellationError() }
        preparingRuntime = "正在校验并加载 Magenta"
        let session = try MagentaSession(python: python, root: package.root, base: runtimeBase, worker: worker) { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.epoch == ticket, self.magenta != nil else { return }
                self.magenta = nil
                self.ownsService = false
                self.flashSelected = false
                self.serviceIssue = "Magenta 已退出，请重新启用或查看运行日志。"
            }
        }
        try await session.waitUntilReady()
        guard !Task.isCancelled, ticket == epoch, session.isRunning else {
            session.stop()
            throw MagentaFailure.stopped
        }
        if preferences.object(forKey: "livePlayback") == nil {
            preferences.set(true, forKey: "livePlayback")
        }
        generationError = nil
        generation = ""
        ownsService = true
        magenta = session
    }
    #endif

    private func launch(executable: URL, model: LocalModel, root: URL, ticket: Int,
                        requestedMode: FlashMode? = nil, retryStaged: Bool = false) async throws {
        let preference = requestedMode ?? flashMode
        guard service == nil else { throw StartFailure(message: "模型正在重新连接。") }
        let runtime = runtimeBase.appending(path: "Runtime", directoryHint: .isDirectory)
        let out = runtimeBase.appending(path: "Songs/" + model.rawValue, directoryHint: .isDirectory)
        let fm = FileManager.default
        for directory in [runtime, out] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let proc = Process()
        let port = Int.random(in: 31000...48000)
        proc.executableURL = executable
        proc.currentDirectoryURL = runtime
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = fm.homeDirectoryForCurrentUser.path + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["ACEMUSIC_HOST"] = "http://127.0.0.1:\(port)"
        env["HF_ENDPOINT"] = "https://hf-mirror.com"
        env["XDG_CONFIG_HOME"] = runtime.path
        ACERuntime.configure(&env, for: executable, in: runtimeBase)
        Self.configureCache(&env, for: model)
        var liveSampler = false
        if model == .flash && env["ACEMUSIC_PYTHON"] == nil {
            liveSampler = await Task.detached(priority: .utility) {
                ACERuntime.supportsLiveSampler(executable)
            }.value
            try Task.checkCancellation()
            guard ticket == epoch, service == nil else { throw CancellationError() }
        }
        let mode = Self.launchMode(&env, model: model, preference: retryStaged ? .standard : preference,
                                   verified: liveSampler, memory: ProcessInfo.processInfo.physicalMemory,
                                   normalPressure: Self.normalMemoryPressure)
        residentNotice = retryStaged ? "常驻启动未成功，本次已改用标准模式" : mode.notice
        proc.arguments = ["serve"] + model.arguments + ["--backend", "mlx", "--lm-backend", "mlx"] +
            mode.flags + ["--port", String(port), "--models", root.path, "--out", out.path]
        let shortVocals = Self.shortVocalRendering(model: model, verified: liveSampler, staged: mode.mode == .standard,
                                                    memory: ProcessInfo.processInfo.physicalMemory, environment: env)
        let api = FlashClient(port: port, model: model, supportsLiveSampler: liveSampler,
                              shortVocalRendering: shortVocals)
        proc.environment = env
        let logURL = runtime.appendingPathComponent("service.log")
        try Data().write(to: logURL, options: .atomic)
        let log = try FileHandle(forWritingTo: logURL)
        defer { try? log.close() }
        proc.standardError = log
        proc.standardOutput = log
        proc.standardInput = FileHandle.nullDevice
        proc.terminationHandler = { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.service === finished else { return }
                self.service = nil
                self.ownsService = false
                self.runningFlashMode = nil
                self.residentNotice = nil
                self.bind(nil)
                // A previously running ACE exiting isn't a user choice to
                // replace the remaining songs or discard the active edit.
                self.serviceIssue = "本机运行程序已退出，请检查运行日志。"
            }
        }
        try proc.run()
        service = proc
        ownsService = true
        func validateLaunch() throws {
            try Task.checkCancellation()
            guard ticket == self.epoch else { throw CancellationError() }
            guard self.service === proc, proc.isRunning else {
                throw StartFailure(message: "启动失败，请检查运行日志。")
            }
        }
        do {
            try await Self.awaitStartup(api, root: root, validate: {
                try validateLaunch()
                if mode.resident && !Self.normalMemoryPressure {
                    throw StartFailure(message: "内存压力升高，停止常驻预热")
                }
            })
            try validateLaunch()
        } catch {
            guard mode.resident, !(error is CancellationError), !Task.isCancelled, ticket == epoch else { throw error }
            // A fallback is confined to pre-bind startup. No submitted
            // music job is retried. Never overlap two local services.
            if service === proc { endChild() }
            for _ in 0..<50 where proc.isRunning { try await Task.sleep(for: .milliseconds(100)) }
            try Task.checkCancellation()
            guard ticket == epoch, service == nil, !proc.isRunning else { throw error }
            serviceIssue = nil
            return try await launch(executable: executable, model: model, root: root, ticket: ticket,
                                    requestedMode: preference, retryStaged: true)
        }
        runningFlashMode = model == .flash ? mode.mode : nil
        bind(api)
    }

    private func endChild() {
        #if SUITING_MAGENTA
        magenta?.stop()
        magenta = nil
        #endif
        if let service, service.isRunning { service.interrupt() }
        service = nil
        ownsService = false
        runningFlashMode = nil
        residentNotice = nil
    }
    func disable() {
        let stopFastPolling = warming || confirmingExternalLoss
        firstUse = nil
        epoch += 1
        autoUse = false
        confirmingExternalLoss = false
        flashSelected = false
        preferences.set(false, forKey: "useLocalFlash")
        launchTask?.cancel()
        launchTask = nil
        starting = false
        preparingRuntime = ""
        serviceIssue = nil
        bind(nil)
        endChild()
        if stopFastPolling, watcher != nil { watchService() }
    }

    func shutdown() {
        importTicket = nil
        importTask?.cancel()
        importTask = nil
        importing = nil
        importNotice = nil
        suno.logout()
        epoch += 1
        booted = false
        confirmingExternalLoss = false
        firstUse = nil
        watcher?.cancel()
        watcher = nil
        for task in transfers.values { task.cancel() }
        transfers.removeAll()
        downloads.removeAll()
        launchTask?.cancel()
        endChild()
    }
}
