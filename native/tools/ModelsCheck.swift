// Build with native/*.swift except Player.swift. --live only probes and uses tiny config files.
// --magenta-live checks the 517 KB tokenizer independently of any running service.
import Foundation

@main @MainActor struct ModelsCheck {
    #if SILENT_UI_TEST
    // Exercise the actual local service protocol. No external service is
    // started or stopped. A POST, unexpected endpoint or extra probe fails.
    private actor StartupScript {
        enum Reply: Equatable, Sendable { case unavailable, cancelled, warming, failed, foreignFailed, wrongRoot, wrongReady, ready }
        var replies: [Reply]
        init(_ replies: [Reply]) { self.replies = replies }
        nonisolated var client: FlashClient {
            FlashClient(mockTransport: { try await self.respond($0) })
        }
        func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
            precondition(request.httpMethod == "GET")
            let url = request.url!
            guard let reply = replies.first else { fatalError("Unexpected startup probe") }
            let body: String
            switch url.path {
            case "/api/identity":
                if reply == .cancelled {
                    replies.removeFirst()
                    throw URLError(.cancelled)
                }
                if reply == .unavailable {
                    replies.removeFirst()
                    throw URLError(.cannotConnectToHost)
                }
                body = #"{"service":"acemusic"}"#
            case "/api/service/config":
                body = reply == .foreignFailed
                    ? #"{"model":"ace-step-1.5","step-lm":"0.6B","step-dit":"turbo"}"#
                    : #"{"model":"flash"}"#
            case "/api/startup":
                body = reply == .wrongRoot || reply == .wrongReady
                    ? #"{"models_root":"/other"}"# : #"{"models_root":"/test"}"#
            case "/api/info":
                replies.removeFirst()
                let state = (reply == .ready || reply == .wrongReady) ? "ready" :
                    (reply == .warming ? "warming" : "failed")
                body = #"{"readiness":"\#(state)","busy":false}"#
            default: fatalError("Unexpected request")
            }
            return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: 200,
                                                    httpVersion: nil, headerFields: nil)!)
        }
    }

    private static func checkStartup(_ base: URL, _ prefs: UserDefaults) async throws {
        let root = URL(fileURLWithPath: "/test")
        let cold = StartupScript([.unavailable, .warming, .wrongRoot, .foreignFailed, .ready])
        try await GeneratorStore.awaitStartup(cold.client, root: root, interval: .milliseconds(1),
                                              timeout: .seconds(2)) {}
        func expectFailure(_ reply: StartupScript.Reply, _ errorText: String) async {
            do {
                let api = StartupScript([reply]).client
                try await GeneratorStore.awaitStartup(api, root: root, interval: .milliseconds(1),
                                                      timeout: .seconds(2)) {}
                fatalError("Invalid startup status accepted")
            } catch { precondition(error.localizedDescription.contains(errorText)) }
        }
        await expectFailure(.failed, "预热失败")
        await expectFailure(.wrongReady, "目录不匹配")
        var checks = 0
        do {
            try await GeneratorStore.awaitStartup(StartupScript([.ready]).client, root: root,
                                                  interval: .milliseconds(1), timeout: .seconds(2)) {
                checks += 1
                if checks == 2 { throw CancellationError() } // selection changed during the probe
            }
            fatalError("Late result accepted")
        } catch is CancellationError { precondition(checks == 2) }
        do {
            try await GeneratorStore.awaitStartup(StartupScript([]).client, root: root,
                                                  timeout: .milliseconds(3)) {}
            fatalError("Expired launch accepted")
        } catch { precondition(error.localizedDescription.contains("超时")) }

        let store = GeneratorStore(root: base.appending(path: "Flash"), preferences: prefs,
                                   memory: ListeningMemory(root: base), externalPort: 0)
        store.externalFixture = StartupScript([.warming, .warming, .ready]).client
        await store.bootstrap()
        precondition(store.choosing && !store.warming && store.servicePollInterval == .seconds(12))
        try await Task.sleep(for: .milliseconds(30)) // begin on the idle timer
        let chosen = store.choose(ModelChoice(.flash))
        precondition(chosen && store.warming && store.servicePollInterval == .seconds(1))
        for _ in 0..<80 where !store.connected { try await Task.sleep(for: .milliseconds(40)) }
        precondition(store.connected && !store.ownsService && store.servicePollInterval == .seconds(12))
        store.externalFixture = StartupScript([.failed, .ready]).client
        await store.refreshService()
        precondition(!store.connected && store.serviceIssue?.contains("预热失败") == true)
        await store.refreshService()
        precondition(store.connected && store.serviceIssue == nil)
        store.shutdown()
        let returning = GeneratorStore(root: base.appending(path: "Flash"), preferences: prefs,
                                       memory: ListeningMemory(root: base), externalPort: 0)
        returning.externalFixture = StartupScript([.warming, .unavailable, .ready]).client
        await returning.bootstrap()
        precondition(returning.warming && returning.flashSelected && !returning.connected && !returning.ownsService)
        await returning.refreshService()
        precondition(returning.warming && !returning.connected && returning.serviceIssue == nil)
        precondition(returning.servicePollInterval == .seconds(1))
        for _ in 0..<80 where !returning.connected { try await Task.sleep(for: .milliseconds(40)) }
        precondition(returning.connected && returning.flashSelected && !returning.ownsService)
        precondition(returning.servicePollInterval == .seconds(12))

        // A transient read failure while already connected needs one prompt
        // confirmation, even if the idle watcher is asleep for 12 seconds.
        returning.externalFixture = StartupScript([.unavailable, .ready]).client
        await returning.refreshService()
        precondition(returning.connected && !returning.externalReady(.flash) && returning.servicePollInterval == .seconds(1))
        for _ in 0..<80 where !returning.externalReady(.flash) { try await Task.sleep(for: .milliseconds(40)) }
        precondition(returning.connected && returning.externalReady(.flash) && returning.servicePollInterval == .seconds(12))
        returning.externalFixture = StartupScript([.cancelled]).client
        await returning.refreshService()
        precondition(returning.connected && returning.externalReady(.flash) && returning.servicePollInterval == .seconds(12))

        for warm in [false, true] {
            returning.externalFixture = StartupScript([warm ? .warming : .ready, .unavailable, .unavailable, .unavailable]).client
            await returning.refreshService()
            await returning.refreshService()
            precondition(returning.warming == warm && returning.connected != warm && returning.servicePollInterval == .seconds(1))
            await returning.refreshService()
            precondition(!returning.connected && !returning.warming && returning.serviceIssue != nil)
            precondition(returning.servicePollInterval == .seconds(12))
            await returning.refreshService()
            precondition(!returning.connected && returning.servicePollInterval == .seconds(12))
        }
        for failure in [StartupScript.Reply.failed, .foreignFailed] {
            returning.externalFixture = StartupScript([.warming, .unavailable, failure]).client
            for _ in 0..<3 { await returning.refreshService() }
            precondition(!returning.connected && !returning.warming && returning.serviceIssue != nil)
            precondition(returning.servicePollInterval == .seconds(12))
        }
        returning.externalFixture = StartupScript([.warming, .unavailable, .ready]).client
        await returning.refreshService()
        await returning.refreshService()
        returning.disable()
        precondition(!returning.warming && returning.servicePollInterval == .seconds(12))
        await returning.refreshService()
        precondition(!returning.connected && returning.externalReady(.flash) && !returning.flashSelected)
        returning.shutdown()

        prefs.removeObject(forKey: "localModelChosen")
        let initial = GeneratorStore(root: base.appending(path: "Flash"), preferences: prefs,
                                     memory: ListeningMemory(root: base), externalPort: 0)
        initial.externalFixture = StartupScript([.warming, .unavailable, .ready]).client
        await initial.bootstrap()
        precondition(initial.choosing && !initial.connected && initial.servicePollInterval == .seconds(12))
        let selected = initial.choose(ModelChoice(.flash))
        precondition(selected)
        for _ in 0..<80 where !initial.connected { try await Task.sleep(for: .milliseconds(40)) }
        precondition(initial.connected && !initial.ownsService && !initial.gettingFiles && initial.serviceIssue == nil)
        initial.shutdown()
        print("PASS single transient probe confirmed quickly, repeated loss bounded, cancelled, failed, mismatched and disabled services.")
        print("PASS warm external reconnect, terminal failures, wrong root, stale process and clock timeout.")
    }
    #endif

    static func wait(_ predicate: () -> Bool) async throws {
        for _ in 0..<1500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        fatalError("Timed out")
    }

    static func main() async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        let suite = "local.suiting.modelcheck." + UUID().uuidString
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite); try? fm.removeItem(at: base) }
        let cache = "ACEMUSIC_MLX_CACHE_LIMIT_MB"
        var env = ["UNCHANGED": "yes"]
        GeneratorStore.configureCache(&env, for: .turbo)
        GeneratorStore.configureCache(&env, for: .sft)
        precondition(env == ["UNCHANGED": "yes"])
        GeneratorStore.configureCache(&env, for: .flash)
        precondition(env == ["UNCHANGED": "yes", cache: "128"])
        env[cache] = "512"
        GeneratorStore.configureCache(&env, for: .flash)
        precondition(env[cache] == "512")
        let minimum = GeneratorStore.residentMemoryFloor
        let standard = ["ACEMUSIC_MLX_CACHE_LIMIT_MB": "128", "OTHERS": "kept"]
        for model in [LocalModel.flash, .turbo, .sft] {
            for verified in [false,true] {
                for staged in [false,true] {
                    for memory in [minimum-1, minimum] {
                        for env in [standard,[cache:"512"],[cache:"128","ACEMUSIC_PYTHON":"custom"]] {
                            let allowed = GeneratorStore.shortVocalRendering(model: model, verified: verified,
                                staged: staged, memory: memory, environment: env)
                            precondition(allowed == (model == .flash && verified && staged &&
                                                      memory >= minimum && env == standard))
                        }
                    }
                }
            }
        }
        print("PASS automatic whole vocal launch limited to a verified staged Flash configuration.")
        for model in [LocalModel.flash, .turbo, .sft] {
            for enabled in [false,true] {
                for verified in [false,true] {
                    for pressureOK in [false,true] {
                        for memory in [minimum-1, minimum] {
                            var initial = standard
                            let choice = GeneratorStore.launchMode(&initial, model: model, requested: enabled,
                                verified: verified, memory: memory, normalPressure: pressureOK)
                            let resident = enabled && verified && model == .flash && memory >= minimum && pressureOK
                            precondition(choice.resident == resident && choice.flags == (resident ? [] : ["--staged"]))
                            precondition(initial == (resident ? standard.merging(["ACEMUSIC_AUTO_CONFIG":"0"]) { $1 } : standard))
                            precondition((choice.notice != nil) == (enabled && model == .flash && !resident))
                        }
                    }
                }
            }
        }
        for custom in [["ACEMUSIC_AUTO_CONFIG":"1"], ["ACEMUSIC_PYTHON":"custom"], [cache:"512"]] {
            let preserved = standard.merging(custom) { $1 }
            var actual = preserved
            let mode = GeneratorStore.launchMode(&actual, model: .flash, requested: true, verified: true,
                                                 memory: minimum, normalPressure: true)
            precondition(!mode.resident && actual == preserved)
        }
        do {
            let first = GeneratorStore(root: base, preferences: prefs, memory: ListeningMemory(root: base))
            precondition(!first.preferResidentFlash && !first.connected)
            first.setPreferResidentFlash(true)
            let next = GeneratorStore(root: base, preferences: prefs, memory: ListeningMemory(root: base))
            precondition(next.preferResidentFlash && !first.starting && !next.ownsService)
            next.setPreferResidentFlash(false)
            precondition(!next.preferResidentFlash)
        }
        print("PASS resident Flash opt-in, hardware and pressure limits, pinned CLI, preserved overrides and staged defaults.")
        for model in [LocalModel.flash, .turbo, .sft] {
            for verified in [false, true] {
                for normal in [false, true] {
                    for ram in [minimum - 1, minimum] {
                        var child = standard
                        let mode = GeneratorStore.launchMode(&child, model: model, preference: .lowMemory,
                                                             verified: verified, memory: ram, normalPressure: normal)
                        let low = model == .flash && verified
                        precondition(mode.mode == (low ? .lowMemory : .standard))
                        precondition(!mode.resident && (mode.notice != nil) == (model == .flash && !verified))
                        precondition(mode.flags == (low ? ["--staged", "--draft-text", "0", "--draft-music", "0"] : ["--staged"]))
                        let expected = low ? standard.merging(["ACEMUSIC_AUTO_CONFIG": "0"]) { $1 } : standard
                        precondition(child == expected)
                    }
                }
            }
        }
        for override in [["ACEMUSIC_AUTO_CONFIG": "1"], ["ACEMUSIC_AUTO_CONFIG": "0"],
                         ["ACEMUSIC_PYTHON": "custom"], [cache: "512"]] {
            let initial = standard.merging(override) { $1 }
            var env = initial
            let choice = GeneratorStore.launchMode(&env, model: .flash, preference: .lowMemory,
                                                   verified: true, memory: minimum, normalPressure: true)
            precondition(env == initial && choice.mode == .standard && choice.flags == ["--staged"])
            precondition(choice.notice != nil)
        }
        do {
            let id = "test.flash.launch." + UUID().uuidString
            let options = UserDefaults(suiteName: id)!
            defer { options.removePersistentDomain(forName: id) }
            func open() -> GeneratorStore {
                GeneratorStore(root: base, preferences: options, memory: ListeningMemory(root: base),
                               externalPort: 0, runtimeBase: base)
            }
            precondition(open().flashMode == .standard)
            options.set(true, forKey: "preferResidentFlash")
            let legacy = open()
            precondition(legacy.flashMode == .resident && options.object(forKey: "flashMode") == nil)
            legacy.setFlashMode(.lowMemory)
            legacy.setPreferResidentFlash(false)
            precondition(!legacy.preferResidentFlash && !legacy.connected && !legacy.starting)
            precondition(legacy.runningFlashMode == nil && open().flashMode == .lowMemory)
            precondition(options.bool(forKey: "preferResidentFlash"))
            legacy.setFlashMode(.standard)
            precondition(open().flashMode == .standard)
            options.set("unknown", forKey: "flashMode")
            precondition(open().flashMode == .standard && options.string(forKey: "flashMode") == "unknown")
        }
        print("PASS low-memory Flash paired draft flags, preference migration and isolated defaults.")
        #if SILENT_UI_TEST
        try await checkStartup(base, prefs)
        prefs.removePersistentDomain(forName: suite)
        #endif
        let flash = base.appending(path: "Flash"), step = base.appending(path: "Step")
        let stock = ModelInventory(flashFolder: flash, stepFolder: step)
        precondition(stock.installed.isEmpty)
        #if SUITING_MAGENTA
        let magenta = stock.packages[.magenta]!
        precondition(magenta.root.path == base.appending(path: MagentaAssets.directoryName).path)
        precondition(magenta.files.count == 6 && magenta.files.allSatisfy {
            $0.url.path == "/google/magenta-realtime-2/resolve/\(MagentaAssets.revision)/\($0.name)"
        })
        precondition(stock.bytes(for: [.magenta]) == 1_041_454_204)
        #else
        precondition(LocalModel.allCases == [.flash, .turbo, .sft])
        precondition(LocalModel(rawValue: "magenta") == nil)
        precondition(Set(stock.packages.keys) == [.flash, .turbo, .sft])
        #endif
        precondition(stock.bytes(for: [.flash]) == 10_867_225_957)
        precondition(stock.bytes(for: [.turbo]) == 7_709_266_720)
        precondition(stock.bytes(for: [.sft]) == 7_709_266_692)
        precondition(stock.bytes(for: [.sft, .turbo]) == 12_500_935_479)
        precondition(stock.bytes(for: [.flash, .turbo, .sft]) == 23_368_161_436)
        precondition(ModelVolume.read(at: flash) != nil)
        precondition(!fm.fileExists(atPath: step.path) && !fm.fileExists(atPath: flash.path))
        precondition(ModelVolume.capacity(immediate: 7, important: 19) == 19)
        precondition(ModelVolume.capacity(immediate: 7, important: 3) == 7)
        precondition(ModelVolume.capacity(immediate: 7, important: nil) == 7)
        precondition(!DownloadSpace(remaining: 0, available: 0).insufficient)
        let local = ModelInventory(packages: stock.packages) { _ in
            ModelVolume(device: 1, available: 4_210_000_000, immediate: 4_060_000_000, name: "Macintosh HD")
        }
        let example = local.space(for: [.flash], active: [])!
        precondition(example.remaining == 10_867_225_957 && example.required == 13_367_225_957)
        precondition(example.available == 4_210_000_000 && example.immediate == 4_060_000_000)
        precondition(example.volumeName == "Macintosh HD" && example.deficit == "9.16 GB")
        for item in ["4.06 GB", "4.21 GB", "10.87 GB", "2.50 GB", "13.37 GB", "9.16 GB"] {
            precondition(example.explanation.contains(item))
        }
        let queued = local.space(for: [.sft], active: [.turbo])!
        precondition(queued.alreadyQueued == 7_709_266_720 && queued.required == 15_000_935_479)
        precondition(queued.remaining - queued.alreadyQueued == 4_791_668_759)
        precondition(modelRowSize(queued.remaining - queued.alreadyQueued, addingToQueue: true) == "新增 4.79 GB")
        precondition(modelRowSize(stock.bytes(for: [.sft]), addingToQueue: false) == "7.71 GB")
        precondition(modelRowSize(0, addingToQueue: true) == "待校验")
        let tiny = DownloadSpace(remaining: 26_807, available: 2_500_026_807)
        precondition(!tiny.insufficient && tiny.explanation.contains("26.8 KB"))
        let edge = DownloadSpace(remaining: 26_807, available: 2_500_026_806)
        precondition(edge.insufficient && edge.deficit == "1 B" && edge.explanation.contains("1 B"))
        precondition(edge.summary.contains("少 1 B") && !edge.summary.contains("2.50 GB"))
        precondition(edge.explanation.contains("2500026806 B") && edge.explanation.contains("2500026807 B"))
        let total = example.remaining
        let finalFiles = ModelTransferLabel(bytes: total - 26_807, total: total, verifying: false)
        precondition(finalFiles.phase == "99%" && finalFiles.amount == "还剩 26.8 KB" &&
                     finalFiles.compact == finalFiles.amount)
        let last = ModelTransferLabel(bytes: total - 1, total: total, verifying: false)
        precondition(last.phase == "99%" && last.amount == "还剩 1 B")
        let verifying = ModelTransferLabel(bytes: total, total: total, verifying: true)
        precondition(verifying.phase == "校验中" && verifying.compact == verifying.phase)
        let finishing = ModelTransferLabel(bytes: total, total: total, verifying: false)
        precondition(finishing.phase == "收尾中" && finishing.compact == finishing.phase && finishing.amount == "10.87 GB")
        precondition(edge.errorDescription?.contains("磁盘空间不足") == true)
        print("PASS model bytes, separate free and estimated capacity, pending shared downloads and tiny remainders")
        let splitVolumes = ModelInventory(packages: stock.packages) { url in
            ModelVolume(device: url == flash ? 1 : 2, available: 14_000_000_000)
        }
        precondition(splitVolumes.space(for: [.flash], active: [.turbo])?.insufficient == false)
        precondition(splitVolumes.space(for: [.sft], active: [.turbo])?.required == 15_000_935_479)
        let unknown = ModelInventory(packages: stock.packages) { _ in nil }
        precondition(unknown.space(for: [.flash], active: []) == nil)
        let two: [LocalModel] = [.flash, .turbo]
        precondition(modelSize(stock.bytes(for: two)) == "18.58 GB")
        precondition(ModelSpaceBreakdown(inventory: local, additions: two, active: []) == nil)
        precondition(local.space(for: two, active: [])?.required == 21_076_492_677)
        let split = ModelSpaceBreakdown(inventory: splitVolumes, additions: two, active: [])!
        precondition(split.summary == "Flash  共需 13.37 GB · 预计可用 14.00 GB\nTurbo  共需 10.21 GB · 预计可用 14.00 GB")
        precondition(!split.status.contains("14.00 GB") && split.explanation.contains("7.71 GB"))
        let mixed = ModelInventory(packages: stock.packages) { url in
            url == flash ? ModelVolume(device: 1, available: 14_000_000_000) : nil
        }
        let partial = ModelSpaceBreakdown(inventory: mixed, additions: [.turbo, .flash, .sft], active: [])!
        precondition(partial.status.contains("未知") && partial.summary.contains("Turbo、SFT  新增 12.50 GB · 可用空间未知"))
        precondition(partial.summary.contains("Flash  共需 13.37 GB") && partial.explanation.contains("下载前会再次检查"))
        let noReadings = ModelSpaceBreakdown(inventory: unknown, additions: two, active: [])!
        precondition(!noReadings.summary.contains("0.00 GB") && noReadings.status == "可用空间未知")
        let queuedSplit = ModelSpaceBreakdown(inventory: splitVolumes, additions: [.flash, .sft], active: [.turbo])!
        precondition(queuedSplit.summary.contains("SFT  共需 15.00 GB") && queuedSplit.summary.contains("约差 1.01 GB"))
        precondition(queuedSplit.explanation.contains("本次还需下载  4.79 GB"))
        print("PASS per-volume picker totals, missing capacity, shared additions and progress labels")
        for model in LocalModel.allCases {
            let files = stock.packages[model]!.files
            precondition(files.allSatisfy { $0.valid && !$0.name.hasSuffix(".py") })
            precondition(Set(files.map(\.name)).count == files.count)
            let options = model.arguments
            var fields = [String: String]()
            for i in stride(from: 0, to: options.count, by: 2) {
                fields[String(options[i].dropFirst(2))] = options[i + 1]
            }
            let identified = try LocalModel.identify(JSONEncoder().encode(fields))
            #if SUITING_MAGENTA
            if model == .magenta { precondition(options.isEmpty && identified == nil); continue }
            #endif
            precondition(identified == model)
        }
        let incompatible = try LocalModel.identify(Data(#"{"model":"ace-step-1.5","step-dit":"xl-turbo","step-lm":"4B"}"#.utf8))
        precondition(incompatible == nil)
        let spoofed = try LocalModel.identify(Data(#"{"model":"magenta"}"#.utf8))
        precondition(spoofed == nil)
        print("Verified pinned manifests, unique file sizes, shared assets and service configuration.")
        var pick = ModelChoice(.flash)
        pick.select(.flash, multiple: false)
        precondition(pick.ordered == [.flash])
        pick.select(.turbo, multiple: false)
        precondition(pick.ordered == [.turbo])
        pick.select(.flash, multiple: true)
        precondition(pick.ordered == [.turbo, .flash])
        pick.select(.flash, multiple: false)
        pick.toggle(.flash)
        precondition(pick.ordered.isEmpty)
        pick.toggle(.sft)
        pick.toggle(.turbo)
        precondition(pick.ordered == [.sft,.turbo])
        pick.prefer(.turbo)
        precondition(pick.ordered == [.turbo,.sft])
        pick.toggle(.turbo)
        precondition(pick.primary == .sft && pick.ordered == [.sft])
        pick.prefer(.flash)
        precondition(pick.ordered == [.flash, .sft])
        pick.toggle(.flash)
        precondition(pick.primary == .sft && pick.ordered == [.sft])

        func make(_ port: Int = 0, inventory: ModelInventory? = nil) -> GeneratorStore {
            GeneratorStore(root: flash, preferences: prefs, memory: ListeningMemory(root: base),
                           externalPort: port, inventory: inventory)
        }
        // Under low capacity a conflicting file is still a file problem. Neither
        // the first picker nor a settings retry should start or overwrite it.
        do {
            let folder = base.appending(path: "conflicts")
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let item = ModelDownload.File("weights", 1_024, String(repeating: "a", count: 64))
            let pack = ModelDownload(root: folder, files: [item])
            let data = Data([1,2,3])
            let path = folder.appendingPathComponent(item.name)
            let part = folder.appendingPathComponent(item.partial)
            try data.write(to: path)
            let inventory = ModelInventory(packages: [.flash: pack]) { _ in ModelVolume(device: 1, available: 0) }
            let store = make(inventory: inventory)
            precondition(!store.choose(ModelChoice(.flash)))
            store.download(.flash)
            precondition(store.downloadIssue(for: .flash)?.contains("保留原文件") == true)
            precondition(store.spaceProblem([.flash]) == nil && !store.blockedBySpace(.flash))
            precondition(!store.gettingFiles && store.pending.isEmpty)
            let finalData = try Data(contentsOf: path)
            precondition(finalData == data)
            try fm.moveItem(at: path, to: part)
            store.refreshDisk()
            precondition(pack.existingBytes() == 0 && store.downloadSize([.flash]) == 1_024)
            precondition(store.fileProblem([.flash])?.contains("临时文件异常") == true)
            precondition(!store.downloadModels([.flash]) && store.downloadSpace([.flash]) == nil)
            let partData = try Data(contentsOf: part)
            precondition(partData == data)
            try fm.moveItem(at: part, to: folder.appendingPathComponent("foreign"))
            store.refreshDisk()
            precondition(store.fileProblem([.flash]) == nil && store.spaceProblem([.flash]) != nil)
            print("PASS conflicts and unmarked partials precede shortage, originals preserved, 26.8 KB progress and verification distinct")
        }
        var capacity: Int64 = 7_020_000_000
        let controlled = ModelInventory(packages: stock.packages) { _ in
            ModelVolume(device: 1, available: capacity)
        }
        let first = make(inventory: controlled)
        await first.bootstrap()
        precondition(first.choosing && first.selected == .flash && !first.connected && !first.gettingFiles)
        precondition(!first.starting && first.pending.isEmpty && LocalModel.allCases.first == .flash)
        precondition(ModelChoice(first.selected).ordered == [.flash])
        precondition(first.downloadSize([first.selected]) == 10_867_225_957)
        precondition(prefs.object(forKey: "localModel") == nil)
        precondition(first.spaceProblem([.flash])?.contains("6.35 GB") == true)
        precondition(!first.choose(ModelChoice(.flash)) && first.choosing && first.pending.isEmpty)
        capacity = 19_580_000_000
        first.refreshDisk()
        var pair = ModelChoice(.flash)
        pair.select(.turbo, multiple: true)
        precondition(first.spaceProblem([.flash]) == nil && first.spaceProblem([.turbo]) == nil)
        precondition(first.spaceProblem(pair.ordered) != nil && !first.choose(pair))
        precondition(first.choosing && first.downloadError == nil && !first.gettingFiles)
        first.skipChoice()
        precondition(!first.choosing && !first.useFlashOnOpen)
        capacity = 0
        first.download(.flash)
        precondition(!first.gettingFiles && first.downloadIssue(for: .flash)?.contains("0.00 GB") == true)
        capacity = 7_020_000_000
        first.refreshDisk()
        precondition(first.downloadIssue(for: .flash)?.contains("6.35 GB") == true)
        capacity = 19_580_000_000
        first.refreshDisk()
        precondition(!first.needsSpaceRefresh && first.downloadError == nil && !first.gettingFiles)
        print("First-run single selection, explicit multi-select, zero/unknown capacity, separate volumes and stale errors passed.")
        first.shutdown()
        let again = make()
        await again.bootstrap()
        precondition(!again.choosing && !again.connected && !again.starting && !again.gettingFiles)
        precondition(!fm.fileExists(atPath: flash.path))
        again.shutdown()
        // An upgrade must respect the saved choice, including a disabled model and LIVE mode.
        for model in LocalModel.allCases {
            prefs.set(model.rawValue, forKey: "localModel")
            prefs.set(model == .sft, forKey: "livePlayback")
            let saved = make()
            await saved.bootstrap()
            precondition(saved.selected == model && !saved.choosing && !saved.connected)
            precondition(!saved.starting && !saved.gettingFiles && !saved.useFlashOnOpen)
            precondition(prefs.bool(forKey: "livePlayback") == (model == .sft))
            saved.shutdown()
        }
        prefs.set("missing-model", forKey: "localModel")
        let fallback = make()
        precondition(fallback.selected == .flash && !fallback.gettingFiles && !fallback.starting)
        fallback.shutdown()
        prefs.removeObject(forKey: "localModel")
        prefs.set(true, forKey: "useLocalFlash")
        let legacy = make()
        precondition(legacy.selected == .flash && legacy.useFlashOnOpen)
        legacy.shutdown()
        prefs.set(false, forKey: "useLocalFlash")
        print("Flash first-run selection, explicit overrides, opt-out and legacy preferences passed.")
        prefs.set("turbo", forKey: "localModel")
        prefs.set(["sft","flash","sft"], forKey: "pendingLocalModels")
        let resumed = make()
        await resumed.bootstrap()
        precondition(resumed.selected == .turbo && resumed.pending == [.sft,.flash] && !resumed.gettingFiles)
        resumed.shutdown()
        print("First-launch, opt-out, multiple selection, primary and paused queue persistence passed.")

        #if !SUITING_MAGENTA
        let oldFolder = base.appending(path: "Magenta-RT-2-Small")
        try fm.createDirectory(at: oldFolder, withIntermediateDirectories: true)
        let sentinel = oldFolder.appending(path: "keep.part")
        let bytes = Data([1, 2, 3])
        try bytes.write(to: sentinel)
        prefs.set("magenta", forKey: "localModel")
        prefs.set(true, forKey: "livePlayback")
        prefs.set(true, forKey: "useLocalFlash")
        prefs.set(["magenta", "turbo", "magenta", "sft", "turbo"], forKey: "pendingLocalModels")
        let upgrade = make()
        await upgrade.bootstrap()
        precondition(upgrade.selected == .flash && upgrade.choosing && upgrade.needsReplacement)
        precondition(!upgrade.connected && !upgrade.starting && !upgrade.gettingFiles && upgrade.pending == [.turbo,.sft])
        precondition(prefs.string(forKey: "localModel") == "magenta" && prefs.bool(forKey: "livePlayback"))
        upgrade.skipChoice()
        upgrade.shutdown()
        let optedOut = make()
        await optedOut.bootstrap()
        precondition(!optedOut.choosing && !optedOut.needsReplacement && !optedOut.gettingFiles && !optedOut.connected)
        precondition(optedOut.pending == [.turbo,.sft] && !prefs.bool(forKey: "useLocalFlash"))
        let saved = try Data(contentsOf: sentinel)
        precondition(saved == bytes)
        optedOut.shutdown()
        print("Retired selection requests consent once, keeps files, LIVE preference and paused ACE queue.")
        #else
        if CommandLine.arguments.contains("--magenta-live") {
            let tokenizer = magenta.files.first { $0.name == "resources/musiccoca/spm.model" }!
            precondition(tokenizer.size == 517_448)
            let tiny = ModelDownload(root: magenta.root, files: [tokenizer], revision: "tokenizer-test")
            try await tiny.install { _,_ in }
            precondition(tiny.isInstalled() && !magenta.isInstalled())
            var updated = stock
            updated.refresh()
            precondition(updated.started(.magenta) && !updated.started(.turbo) && !updated.started(.flash))
            precondition(updated.bytes(for: [.magenta]) == magenta.allBytes - tokenizer.size)
            // Simulate interruption inside the temporary test folder, preserving the downloader's tag.
            let complete = tiny.root.appending(path: tokenizer.name)
            let partial = complete.deletingLastPathComponent().appending(path: tokenizer.partial)
            try fm.moveItem(at: complete, to: partial)
            let handle = try FileHandle(forUpdating: partial)
            try handle.truncate(atOffset: 120_001)
            try handle.close()
            updated.refresh()
            precondition(!tiny.isInstalled() && updated.bytes(for: [.magenta]) == magenta.allBytes - 120_001)
            try await tiny.install { _,_ in }
            precondition(tiny.isInstalled() && !magenta.isInstalled())
            print("Magenta tokenizer transfer, resume, SHA-256 and independent stamp verified.")
        }

        #endif

        if CommandLine.arguments.contains("--live") {
            // Pick metadata only. Neither package is capable of starting an inference process.
            prefs.removePersistentDomain(forName: suite)
            var packages = stock.packages
            for (model, list, revision) in [(LocalModel.turbo, StepAssets.files, StepAssets.revision),
                                            (.sft, StepAssets.sftFiles, StepAssets.sftRevision)] {
                let files = list.filter { $0.name.hasSuffix("/config.json") }
                precondition(files.count == 4 && files.allSatisfy { $0.size < 5_000 })
                packages[model] = ModelDownload(root: step, files: files, revision: revision)
            }
            let tiny = ModelInventory(packages: packages)
            let local = make(23765, inventory: tiny)
            defer { local.shutdown() }
            await local.bootstrap()
            guard local.externalReady(.flash) else { fatalError("This check expects an existing idle or busy Flash service.") }
            precondition(local.choosing && !local.connected && local.downloadSize([.flash]) == 0)
            var all = ModelChoice(.flash)
            all.toggle(.sft)
            all.toggle(.turbo)
            precondition(local.downloadSize(all.ordered) == 7078)
            local.choose(all)
            local.pauseDownload()
            try await wait { !local.gettingFiles && local.connected }
            precondition(local.pending == [.turbo, .sft] && !local.ownsService)
            local.resumeDownload()
            try await wait { !local.gettingFiles }
            if let error = local.downloadError { fatalError(error) }
            precondition(local.inventory.installed == [.sft,.turbo] && local.downloadSize(all.ordered) == 0)
            precondition(local.connected && local.selected == .flash && local.pending.isEmpty && !local.ownsService)
            precondition(!fm.fileExists(atPath: flash.path))
            local.shutdown()
            let visit = make(23765)
            defer { visit.shutdown() }
            await visit.bootstrap()
            precondition(!visit.choosing && visit.connected && visit.client?.model == .flash)
            visit.disable()
            precondition(!visit.connected)
            let state = try await FlashClient(port:23765).probe()
            precondition(state.isFlash && state.ready)
            let wrong = try await FlashClient(port:23765, model:.turbo).probe()
            precondition(!wrong.ready && wrong.model == .flash)
            print("Flash reused across restart and left intact. Paused and resumed two queued installs using five pinned JSONs, both stamps verified. No weights or inference.")
        }
    }
}
