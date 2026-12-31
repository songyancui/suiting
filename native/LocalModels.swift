import Foundation

extension LocalModel {
    var repository: URL {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: MagentaAssets.repository
        #endif
        case .flash: URL(string: ModelDownload.repository)!
        case .turbo: URL(string: "https://hf-mirror.com/ACE-Music/Ace-Step1.5")!
        case .sft: URL(string: "https://hf-mirror.com/ACE-Music/acestep-v15-sft")!
        }
    }

    var description: String {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: "纯音乐，LIVE 可实时调整"
        #endif
        case .flash: "人声与器乐，按首生成"
        case .turbo: "8 步生成，速度优先"
        case .sft: "50 步生成，适合提前备曲"
        }
    }

    func package(at folder: URL) -> ModelDownload {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: ModelDownload(root: folder, files: MagentaAssets.files, revision: MagentaAssets.revision)
        #endif
        case .flash: ModelDownload(root: folder)
        case .turbo: ModelDownload(root: folder, files: StepAssets.files, revision: StepAssets.revision)
        case .sft: ModelDownload(root: folder, files: StepAssets.sftFiles, revision: StepAssets.sftRevision)
        }
    }
}

/// A nonempty choice has one preferred model. Other checked models are only installed.
struct ModelChoice: Equatable {
    private(set) var primary: LocalModel
    private(set) var models: Set<LocalModel>
    init(_ model: LocalModel) { primary = model; models = [model] }
    var ordered: [LocalModel] {
        models.isEmpty ? [] : [primary] + LocalModel.allCases.filter { $0 != primary && models.contains($0) }
    }

    mutating func prefer(_ model: LocalModel) {
        models.insert(model)
        primary = model
    }

    mutating func select(_ model: LocalModel, multiple: Bool) {
        if multiple { toggle(model) }
        else { self = ModelChoice(model) }
    }

    mutating func toggle(_ model: LocalModel) {
        if models.contains(model) {
            models.remove(model)
            if primary == model, let next = LocalModel.allCases.first(where: models.contains) { primary = next }
        } else {
            if models.isEmpty { primary = model }
            models.insert(model)
        }
    }
}

/// Index each file by its actual destination. Turbo and SFT use the same LM, text
/// encoder and VAE, but distinct DiT folders and distinct installation stamps.
struct ModelInventory {
    let packages: [LocalModel: ModelDownload]
    private let volumeAt: (URL) -> ModelVolume?
    private var volumes = [URL: ModelVolume]()
    private(set) var fileIssues = [LocalModel: String]()
    private(set) var installed = Set<LocalModel>()
    private var remaining: [LocalModel: [URL: Int64]] = [:]
    private var partial = Set<LocalModel>()

    init(flashFolder: URL, stepFolder: URL) {
        self.init(packages: Dictionary(uniqueKeysWithValues: LocalModel.allCases.map { model in
            let folder = switch model {
            #if SUITING_MAGENTA
            case .magenta: stepFolder.deletingLastPathComponent().appending(path: MagentaAssets.directoryName)
            #endif
            case .flash: flashFolder
            case .turbo, .sft: stepFolder
            }
            return (model, model.package(at: folder))
        }))
    }
    init(packages: [LocalModel: ModelDownload], volumeAt: @escaping (URL) -> ModelVolume? = ModelVolume.read) {
        self.packages = packages
        self.volumeAt = volumeAt
        refresh()
    }

    mutating func refresh() {
        installed = []
        partial = []
        volumes = [:]
        fileIssues = [:]
        for (model, package) in packages {
            if package.isInstalled() {
                installed.insert(model)
                remaining[model] = [:]
                continue
            }
            if volumes[package.root] == nil { volumes[package.root] = volumeAt(package.root) }
            var issue: String?
            let stock = package.inventory { if issue == nil { issue = $0 } }
            fileIssues[model] = issue
            var missing = [URL: Int64]()
            for file in package.files {
                let saved = stock[file.name] ?? 0
                missing[package.root.appendingPathComponent(file.name)] = file.size - saved
                // Common files alone do not indicate a paused second download.
                if saved > 0 && ((model != .turbo && model != .sft) || file.name.hasPrefix("step15/acestep-v15-\(model.rawValue)/")) {
                    partial.insert(model)
                }
            }
            remaining[model] = missing
        }
    }

    func bytes(for models: [LocalModel]) -> Int64 {
        var combined = [URL: Int64]()
        for model in models { combined.merge(remaining[model] ?? [:], uniquingKeysWith: max) }
        return combined.values.reduce(0, +)
    }

    private func volume(_ model: LocalModel) -> ModelVolume? {
        packages[model].flatMap { volumes[$0.root] }
    }

    // A missing reading identifies only a folder, not a shared volume.
    func destinationGroups(for additions: [LocalModel]) -> [[LocalModel]] {
        var groups = [[LocalModel]]()
        for model in additions where bytes(for: [model]) > 0 {
            let index = groups.firstIndex { group in
                if let target = volume(model) { return volume(group[0])?.device == target.device }
                return packages[model]?.root == packages[group[0]]?.root
            }
            if let index { groups[index].append(model) }
            else { groups.append([model]) }
        }
        return groups
    }

    /// Combine only tasks on the same volume. Shared destinations and the
    /// runtime reserve each count once. An unknown reading is not zero space;
    /// the installer checks again on its open file descriptors.
    func space(for additions: [LocalModel], active: [LocalModel]) -> DownloadSpace? {
        guard !additions.contains(where: { fileIssues[$0] != nil }) else { return nil }
        return additions.compactMap { model -> DownloadSpace? in
            guard let target = volume(model) else { return nil }
            let queued = active.filter { volume($0)?.device == target.device }
            let remaining = bytes(for: queued + additions.filter { volume($0)?.device == target.device })
            guard remaining > 0 else { return nil }
            return DownloadSpace(remaining: remaining, available: target.available, immediate: target.immediate,
                                 volumeName: target.name, alreadyQueued: bytes(for: queued))
        }.min { $0.available - $0.required < $1.available - $1.required }
    }

    func started(_ model: LocalModel) -> Bool { partial.contains(model) }
}
