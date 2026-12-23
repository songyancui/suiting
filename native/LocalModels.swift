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
    init(packages: [LocalModel: ModelDownload]) {
        self.packages = packages
        refresh()
    }

    mutating func refresh() {
        installed = []
        partial = []
        for (model, package) in packages {
            if package.isInstalled() {
                installed.insert(model)
                remaining[model] = [:]
                continue
            }
            let stock = package.inventory()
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

    func started(_ model: LocalModel) -> Bool { partial.contains(model) }
}
