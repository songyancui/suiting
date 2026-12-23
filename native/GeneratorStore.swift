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
    struct DownloadState {
        let id = UUID()
        var bytes: Int64
        var detail = "准备下载"
        var pausing = false
    }
    @Published private(set) var downloads: [LocalModel: DownloadState] = [:]
    @Published private(set) var pending: [LocalModel] = []
    @Published private(set) var downloadIssues: [LocalModel: String] = [:]
    @Published private(set) var starting = false
    @Published private(set) var checking = false
    @Published private(set) var serviceIssue: String?
    @Published var generation = ""
    @Published var generationError: String?
    @Published var retryID = 0
    @Published private(set) var ownsService = false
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
    private let externalPort: Int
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
    func downloadIssue(for model: LocalModel) -> String? { downloadIssues[model] }
    var downloadError: String? { LocalModel.allCases.compactMap { downloadIssues[$0] }.first }
    var warming: Bool { autoUse && external?.model == selected && external?.state == "warming" && !ownsService }
    func progress(for model: LocalModel) -> Double {
        guard let package = inventory.packages[model], package.allBytes > 0 else { return 0 }
        let saved = downloads[model]?.bytes ?? (package.allBytes - inventory.bytes(for: [model]))
        return min(1, max(0, Double(saved) / Double(package.allBytes)))
    }
    var freeBytes: Int64 {
        let attrs = try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    init(root: URL? = nil, preferences: UserDefaults = .standard, memory: ListeningMemory? = nil,
         externalPort: Int = 23765, inventory: ModelInventory? = nil, runtimeBase: URL? = nil) {
        self.runtimeBase = runtimeBase ?? Self.base
        self.memory = memory ?? ListeningMemory()
        recent = RecentLibrary(root: self.memory.recentRoot)
        suno = SunoSession(downloadFolder: self.memory.recentRoot.deletingLastPathComponent().appending(path: "Suno Downloads"))
        let models = Self.base.appending(path: "Models", directoryHint: .isDirectory)
        self.inventory = inventory ?? ModelInventory(flashFolder: root ?? models.appending(path: "ACE-Music-V1-Flash"),
                                        stepFolder: (root ?? models).appending(path: "ACE-Step-1.5"))
        self.preferences = preferences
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

    func refreshDisk() { inventory.refresh() }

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
    func spaceProblem(_ models: [LocalModel]) -> String? {
        let additions = missing(models).filter { !isDownloading($0) }
        guard !additions.isEmpty else { return nil }
        let need = inventory.bytes(for: activeDownloads + additions)
        let free = freeBytes
        guard need > 0, free > 0, need + ModelDownload.reserve > free else { return nil }
        return String(format: "空间不足，还需腾出 %.2f GB", ceil(Double(need + ModelDownload.reserve - free) / 1e7) / 100)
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
        guard !choice.models.isEmpty else { return false }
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

    func download(_ model: LocalModel) { _ = downloadModels([model]) }

    @discardableResult
    func downloadModels(_ models: [LocalModel]) -> Bool {
        refreshDisk()
        return enqueue(models)
    }

    private func enqueue(_ models: [LocalModel]) -> Bool {
        let additions = missing(models).filter { !isDownloading($0) }
        guard !additions.isEmpty else { return true }
        if let problem = spaceProblem(additions) {
            for model in additions { downloadIssues[model] = problem }
            return false
        }
        for model in additions {
            guard let package = inventory.packages[model], !isDownloading(model) else { continue }
            if !pending.contains(model) { pending.append(model) }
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
                    self?.finishDownload(model, id: id, issue: Task.isCancelled ? nil : error.localizedDescription)
                }
            }
        }
        savePending()
        return true
    }

    private func finishDownload(_ model: LocalModel, id: UUID, issue: String?) {
        guard let state = downloads[model], state.id == id else { return }
        transfers[model] = nil
        downloads[model] = nil
        refreshDisk()
        let shouldStart = firstUse == model && !state.pausing
        if firstUse == model { firstUse = nil }
        guard inventory.installed.contains(model) else {
            downloadIssues[model] = issue
            return
        }
        pending.removeAll { $0 == model }
        savePending()
        downloadIssues[model] = nil
        if shouldStart && !connected && !autoUse && !starting && !suno.active { enable(model) }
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
        if needsChoice { choosing = true }
        else if autoUse && !connected && !starting {
            if available(selected) { enable(selected) }
            else if !warming { serviceIssue = "请启动 \(selected.shortName) 服务，或下载模型后点「使用」。" }
        }
        watcher = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self else { break }
                await self.refreshService()
            }
        }
    }

    private func bind(_ value: FlashClient?) {
        if value != nil { flashSelected = true; serviceIssue = nil }
        guard client != value else { return }
        generation = ""
        generationError = nil
        client = value
    }

    /// Only observe the public loopback port. Never reconfigure or stop an outside service.
    func refreshService() async {
        guard !checking, !starting else { return }
        let ticket = epoch
        checking = true
        defer { checking = false }
        let candidate = FlashClient(port: externalPort, model: selected)
        let probe = try? await candidate.probe()
        guard ticket == epoch, !Task.isCancelled else { return }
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
        } else if client != nil {
            lost += 1
            if lost >= 2 || (state != nil && state?.model != selected) {
                bind(nil)
                if ownsService { endChild() }
                serviceIssue = "与 \(selected.shortName) 的连接已断开。"
            }
        }
    }

    private func enable(_ model: LocalModel) {
        guard !suno.active, !starting || selected != model else { return }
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
        starting = true
        flashSelected = true
        launchTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if ticket == self.epoch {
                    self.starting = false
                    self.launchTask = nil
                    self.preparingRuntime = ""
                    if !self.connected { self.flashSelected = false }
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
            let local = FlashClient(port: self.externalPort, model: model)
            let known = try? await local.probe()
            guard !Task.isCancelled, ticket == self.epoch else { return }
            self.external = known
            if known?.ready == true { self.bind(local); return }
            if known?.model == model, known?.state == "warming" { return }
            guard let package = self.inventory.packages[model], package.isInstalled() else {
                self.serviceIssue = "未找到 \(model.shortName)，请检查服务或下载模型。"
                return
            }
            do {
                let executable = try await ACERuntime.prepare(in: Self.base)
                guard !Task.isCancelled, ticket == self.epoch else { return }
                try await self.launch(executable: executable, model: model, root: package.root, ticket: ticket)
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

    private func launch(executable: URL, model: LocalModel, root: URL, ticket: Int) async throws {
        guard service == nil else { throw StartFailure(message: "模型正在重新连接。") }
        let runtime = Self.base.appending(path: "Runtime", directoryHint: .isDirectory)
        let out = Self.base.appending(path: "Songs/" + model.rawValue, directoryHint: .isDirectory)
        let fm = FileManager.default
        for directory in [runtime, out] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let proc = Process()
        let port = Int.random(in: 31000...48000)
        let api = FlashClient(port: port, model: model)
        proc.executableURL = executable
        proc.currentDirectoryURL = runtime
        proc.arguments = ["serve"] + model.arguments + ["--backend", "mlx", "--lm-backend", "mlx",
            "--staged", "--port", String(port), "--models", root.path, "--out", out.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = fm.homeDirectoryForCurrentUser.path + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["ACEMUSIC_HOST"] = "http://127.0.0.1:\(port)"
        env["HF_ENDPOINT"] = "https://hf-mirror.com"
        env["XDG_CONFIG_HOME"] = runtime.path
        ACERuntime.configure(&env, for: executable, in: Self.base)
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
                self.bind(nil)
                self.flashSelected = false
                self.serviceIssue = "本机运行程序已退出，请检查运行日志。"
            }
        }
        try proc.run()
        service = proc
        ownsService = true
        for _ in 0..<300 {
            try await Task.sleep(for: .seconds(2))
            guard proc.isRunning else { throw StartFailure(message: "启动失败，请检查运行日志。") }
            if let state = try? await api.probe(), state.ready {
                guard ticket == epoch, !Task.isCancelled else { throw CancellationError() }
                guard let actual = state.root, actual.resolvingSymlinksInPath().path == root.resolvingSymlinksInPath().path else {
                    throw StartFailure(message: "模型目录不匹配，已取消连接。")
                }
                bind(api)
                return
            }
        }
        throw StartFailure(message: "模型启动超时，请检查运行日志。")
    }

    private func endChild() {
        #if SUITING_MAGENTA
        magenta?.stop()
        magenta = nil
        #endif
        if let service, service.isRunning { service.interrupt() }
        service = nil
        ownsService = false
    }
    func disable() {
        firstUse = nil
        epoch += 1
        autoUse = false
        flashSelected = false
        preferences.set(false, forKey: "useLocalFlash")
        launchTask?.cancel()
        launchTask = nil
        starting = false
        preparingRuntime = ""
        serviceIssue = nil
        bind(nil)
        endChild()
    }

    func shutdown() {
        suno.logout()
        epoch += 1
        firstUse = nil
        watcher?.cancel()
        for task in transfers.values { task.cancel() }
        transfers.removeAll()
        downloads.removeAll()
        launchTask?.cancel()
        endChild()
    }
}
