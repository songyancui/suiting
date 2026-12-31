// From native/, build with all production .swift files except Player.swift.
// --live additionally connects to an already-running Flash service via read-only probes.
// All model transfers below are mock requests in a temporary directory.
import CryptoKit
import Foundation

/// Hold each response after its first block. Two held requests prove overlap without
/// depending on network speed or arbitrary sleeps. Each leaf has a distinct payload.
private final class TransferHTTP: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private struct Attempt {
        let offset: Int
        let status: Int
    }
    nonisolated(unsafe) private static var requests = [String: [Attempt]]()
    nonisolated(unsafe) private static var held = [String: TransferHTTP]()
    private var tail = Data()
    private var name: String { request.url!.lastPathComponent }

    static func bytes(_ leaf: String) -> Data {
        Data(repeating: leaf.utf8.first!, count: leaf == "shared.bin" ? 512 : 256 * 1024)
    }

    static func offsets(_ leaf: String) -> [Int] { lock.withLock { requests[leaf]?.map(\.offset) ?? [] } }
    static func waiting(_ leaf: String) -> Bool { lock.withLock { held[leaf] != nil } }
    static func describe(_ leaf: String) -> String {
        lock.withLock {
            let attempts = (requests[leaf] ?? []).map { "\($0.offset) -> HTTP \($0.status)" }
            return "\(leaf) transfers=\(attempts) held=\(held[leaf] != nil)"
        }
    }
    static func finish(_ leaf: String) {
        let transfer = lock.withLock { held.removeValue(forKey: leaf) }!
        transfer.client?.urlProtocol(transfer, didLoad: transfer.tail)
        transfer.client?.urlProtocolDidFinishLoading(transfer)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {
        Self.lock.withLock {
            if Self.held[name] === self { Self.held.removeValue(forKey: name) }
        }
    }

    override func startLoading() {
        let url = request.url!
        precondition(url.host == "hf-mirror.com")
        let value = request.value(forHTTPHeaderField: "Range") ?? "bytes=0-"
        let offset = Int(value.dropFirst(6).dropLast())!
        let body = Self.bytes(name)
        precondition(value == "bytes=\(offset)-" && offset >= 0 && offset < body.count)
        let status = Self.lock.withLock {
            let firstFailure = name == "sft.bin" && Self.requests[name] == nil
            let status = firstFailure ? 422 : offset > 0 ? 206 : 200
            Self.requests[name, default: []].append(Attempt(offset: offset, status: status))
            return status
        }
        let firstFailure = status == 422
        var headers = ["Content-Length": String(firstFailure ? 0 : body.count - offset)]
        if status == 206 { headers["Content-Range"] = "bytes \(offset)-\(body.count-1)/\(body.count)" }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if firstFailure || name == "shared.bin" {
            if !firstFailure { client?.urlProtocol(self, didLoad: body.dropFirst(offset)) }
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let end = offset + (name == "flash.bin" ? 32_768 : 65_536)
        tail = body.dropFirst(end)
        Self.lock.withLock {
            precondition(Self.held[name] == nil)
            Self.held[name] = self
        }
        client?.urlProtocol(self, didLoad: body.subdata(in: offset..<end))
    }
}

@main @MainActor struct ParallelModelsCheck {
    private struct Failure: Error { let line: Int }
    static func check(_ passed: Bool, line: Int = #line) throws {
        if !passed { throw Failure(line: line) }
    }

    static func wait(line: Int = #line, _ predicate: () -> Bool) async throws {
        for _ in 0..<500 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        print("Timed out waiting for transfer or service state at line", line)
        throw Failure(line: line)
    }

    // The picker uses a simulated volume. ModelDownload independently checks
    // real free space on its open descriptors before issuing even a mock GET.
    // Sample without mutating the inventory, and never infer a transfer error
    // from a later disk reading alone.
    private static func diagnose(_ store: GeneratorStore, root: URL,
                                 pickerBytes: Int64, initialVolume: ModelVolume?) {
        let actual = ModelVolume.read(at: root)
        print("Capacity (bytes) picker=\(pickerBytes) reserve=\(ModelDownload.reserve)",
              "volumeAtStart=\(initialVolume.map { String($0.available) } ?? "unknown")",
              "volumeNow=\(actual.map { String($0.available) } ?? "unknown")")
        print("Selected", store.selected.rawValue, "pending", store.pending.map(\.rawValue),
              "connected", store.connected, "starting", store.starting)
        for model in [LocalModel.flash, .turbo, .sft] {
            guard let package = store.inventory.packages[model] else { continue }
            let saved = package.existingBytes()
            let remaining = max(0, package.allBytes - saved)
            let issue = store.downloadIssue(for: model) ?? "none"
            print(model.rawValue, "active=\(store.isDownloading(model)) available=\(store.available(model))",
                  "saved=\(saved)/\(package.allBytes) progress=\(store.progress(for: model)) issue=\(issue)")
            if store.pending.contains(model), let actual {
                let space = DownloadSpace(remaining: remaining, available: actual.available)
                print("  Current installer check required=\(space.required) insufficient=\(space.insufficient)")
            }
        }
        for leaf in ["shared.bin", "flash.bin", "turbo.bin", "sft.bin"] {
            print("Mock", TransferHTTP.describe(leaf))
        }
    }

    static func main() async {
        do { try await run() }
        catch { print("ParallelModelsCheck failed", error); exit(1) }
    }

    private static func run() async throws {
        let live = CommandLine.arguments.contains("--live")
        let fm = FileManager.default
        let suite = "local.suiting.parallel-" + UUID().uuidString
        let root = fm.temporaryDirectory.appending(path: suite)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let prefs = UserDefaults(suiteName: suite)!
        defer { prefs.removePersistentDomain(forName: suite); try? fm.removeItem(at: root) }

        func file(_ path: String) -> ModelDownload.File {
            let data = TransferHTTP.bytes(URL(fileURLWithPath: path).lastPathComponent)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return ModelDownload.File(path, Int64(data.count), digest)
        }
        func package(_ model: LocalModel) -> ModelDownload {
            let folder = root.appending(path: model == .flash ? "Flash" : "Step")
            let files = model == .flash ? [file("models/flash.bin")] :
                [file("step15/vae/shared.bin"), file("step15/acestep-v15-\(model.rawValue)/\(model.rawValue).bin")]
            return ModelDownload(root: folder, testFiles: files, transport: TransferHTTP.self, revision: model.rawValue)
        }
        let originalReserve = ModelDownload.reserve
        try check(originalReserve == 2_500_000_000)
        // Use a fixed reserve for these three tiny URLProtocol fixtures.
        // A moving host watermark minus 1 MB can make other builds look like
        // an out-of-space failure during a resume. The picker still has its
        // own injected volume, including exact insufficient/sufficient cases.
        #if SILENT_UI_TEST
        defer { ModelDownload.reserve = originalReserve }
        ModelDownload.reserve = 16_000_000
        #endif
        let flash = package(.flash), turbo = package(.turbo), sft = package(.sft)
        var available = ModelDownload.reserve
        func make() -> GeneratorStore {
            let inventory = ModelInventory(packages: [.flash: flash, .turbo: turbo, .sft: sft]) { _ in
                ModelVolume(device: 1, available: available)
            }
            return GeneratorStore(root: root, preferences: prefs, memory: ListeningMemory(root: root),
                                  externalPort: live ? 23765 : 0, inventory: inventory, runtimeBase: root)
        }
        let store = make()
        let initialVolume = ModelVolume.read(at: root)
        var current = store
        var passed = false
        defer {
            if !passed { diagnose(current, root: root, pickerBytes: available, initialVolume: initialVolume) }
            current.shutdown()
        }
        await store.bootstrap()
        try check(store.choosing && !store.gettingFiles)
        if live { try check(store.externalReady(.flash)) }
        var bundle = ModelChoice(.flash)
        bundle.select(.turbo, multiple: false)
        if !live { bundle.select(.flash, multiple: true) }
        try check(!store.choose(bundle) && store.choosing && !store.gettingFiles)
        available += store.downloadSize(bundle.ordered) - 1
        try check(!store.choose(bundle) && store.choosing && !store.gettingFiles)
        try check(TransferHTTP.offsets("turbo.bin").isEmpty && TransferHTTP.offsets("flash.bin").isEmpty)
        available += 1
        // No refresh in between. The click itself has to re-check capacity.
        try check(store.choose(bundle))
        try check(!store.choosing && store.selected == .turbo && store.isDownloading(.turbo))
        print("First-launch download accepted immediately after simulated picker capacity recovered.")
        try await wait {
            store.progress(for: .turbo) > 0.24 && TransferHTTP.waiting("turbo.bin") &&
                (live || (store.progress(for: .flash) > 0 && TransferHTTP.waiting("flash.bin")))
        }
        if !live {
            try check(store.isDownloading(.flash) && store.progress(for: .flash) < store.progress(for: .turbo))
            try check(Set(store.pending) == [.flash, .turbo])
            store.download(.flash)
        }
        available = ModelDownload.reserve
        let quota = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError,
                            userInfo: [NSUnderlyingErrorKey: POSIXError(.EDQUOT)])
        try check(GeneratorStore.writeLimit(quota) == .quota)
        try check(GeneratorStore.writeLimit(POSIXError(.ENOSPC)) == .space)
        try check(GeneratorStore.writeLimit(POSIXError(.EACCES)) == nil)
        store.download(.sft)
        try check(!store.isDownloading(.sft) && store.needsSpaceRefresh && TransferHTTP.offsets("sft.bin").isEmpty)
        try check(store.isDownloading(.turbo))
        available += 1_000_000
        store.download(.sft)
        try check(!store.needsSpaceRefresh)
        try await wait { !store.isDownloading(.sft) && store.downloadIssue(for: .sft) != nil }
        try check(TransferHTTP.offsets("sft.bin") == [0] && store.downloadIssue(for: .sft)?.contains("HTTP 422") == true)
        try check(store.downloadIssue(for: .flash) == nil && store.downloadIssue(for: .turbo) == nil)
        try check(store.isDownloading(.turbo) && (live || store.isDownloading(.flash)))
        store.resumeDownload(.sft)
        try await wait { TransferHTTP.waiting("sft.bin") && store.progress(for: .sft) > 0.24 }
        try check(store.downloadIssue(for: .sft) == nil)
        if live {
            store.useModel(.flash)
            try await wait { store.connected && store.client?.model == .flash && !store.starting }
            try check(!store.ownsService && Set(store.pending) == [.turbo, .sft])
            try check(TransferHTTP.offsets("flash.bin").isEmpty)
            print("Flash selected while Turbo and SFT both receive bytes.")
        } else {
            try check(Set(store.pending) == [.flash, .turbo, .sft])
            try check(TransferHTTP.offsets("flash.bin") == [0])
            print("Three concurrent transfers. An independent HTTP 422 failure and retry did not stop the other two.")
        }
        let selected = store.selected
        let active = store.client

        store.pauseDownload(.turbo)
        try await wait { !store.isDownloading(.turbo) && !TransferHTTP.waiting("turbo.bin") }
        try check(store.isDownloading(.sft))
        if !live {
            try check(store.isDownloading(.flash))
            TransferHTTP.finish("flash.bin")
            try await wait { store.available(.flash) && !store.isDownloading(.flash) }
        }
        try check(store.selected == selected && store.client == active && !store.starting)
        try check(store.isDownloading(.sft) && !store.isDownloading(.turbo))
        try check(store.pending.contains(.turbo) && !store.pending.contains(.flash))
        store.pauseDownload(.sft)
        try await wait { !store.gettingFiles && !TransferHTTP.waiting("sft.bin") }
        try check(turbo.existingBytes() == 65_536 + 512 && sft.existingBytes() == 65_536 + 512)
        try check(store.pending.count == 2 && store.selected == selected && store.client == active)
        store.shutdown()

        let reopened = make()
        current = reopened
        await reopened.bootstrap()
        try check(!reopened.gettingFiles && Set(reopened.pending) == [.turbo, .sft])
        try check(reopened.available(.flash))
        if live { try await wait { reopened.client == active && !reopened.starting } }
        reopened.resumeDownload(.turbo)
        try await wait { TransferHTTP.waiting("turbo.bin") && reopened.progress(for: .turbo) > 0.45 }
        try check(!reopened.isDownloading(.sft))
        reopened.resumeDownload(.sft)
        try await wait { TransferHTTP.waiting("sft.bin") && reopened.progress(for: .sft) > 0.45 }
        try check(TransferHTTP.offsets("turbo.bin") == [0, 65_536])
        try check(TransferHTTP.offsets("sft.bin") == [0, 0, 65_536])
        TransferHTTP.finish("sft.bin")
        try await wait { reopened.available(.sft) && !reopened.isDownloading(.sft) }
        try check(reopened.pending == [.turbo] && reopened.isDownloading(.turbo))
        TransferHTTP.finish("turbo.bin")
        try await wait { reopened.pending.isEmpty && !reopened.gettingFiles }
        try check(reopened.inventory.installed == (live ? [.turbo, .sft] : [.flash, .turbo, .sft]))
        try check(TransferHTTP.offsets("shared.bin") == [0])
        try check(reopened.selected == selected && reopened.client == active && !reopened.starting)
        try check(!fm.fileExists(atPath: root.appending(path: "Runtime").path))
        passed = true
        print("Individual pause, restart, exact HTTP ranges, shared file reuse and unchanged playback source passed.")
    }
}
