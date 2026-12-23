// Build with native/*.swift except Player.swift. --live only probes and uses tiny config files.
// --magenta-live checks the 517 KB tokenizer independently of any running service.
import Foundation

@main @MainActor struct ModelsCheck {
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
        precondition(!fm.fileExists(atPath: step.path) && !fm.fileExists(atPath: flash.path))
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
        let first = make()
        await first.bootstrap()
        precondition(first.choosing && first.selected == .flash && !first.connected && !first.gettingFiles)
        precondition(!first.starting && first.pending.isEmpty && LocalModel.allCases.first == .flash)
        precondition(ModelChoice(first.selected).ordered == [.flash])
        precondition(first.downloadSize([first.selected]) == 10_867_225_957)
        precondition(prefs.object(forKey: "localModel") == nil)
        first.skipChoice()
        precondition(!first.choosing && !first.useFlashOnOpen)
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
