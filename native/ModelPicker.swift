import SwiftUI

func modelSize(_ bytes: Int64) -> String {
    DownloadSpace.size(bytes)
}

func modelRowSize(_ bytes: Int64, addingToQueue: Bool) -> String {
    guard bytes > 0 else { return "待校验" }
    return (addingToQueue ? "新增 " : "") + modelSize(bytes)
}

// The install gate checks the tightest volume. Its available/required
// figures must never be presented as totals for a multi-volume selection.
struct ModelSpaceBreakdown {
    let status: String
    let summary: String
    let explanation: String

    init?(inventory: ModelInventory, additions: [LocalModel], active: [LocalModel]) {
        guard additions.count > 1 else { return nil }
        let groups = inventory.destinationGroups(for: additions)
        guard groups.count > 1 else { return nil }
        var rows = [String](), details = [String]()
        var unknown = 0
        for group in groups {
            let name = group.map(\.shortName).joined(separator: "、")
            if let space = inventory.space(for: group, active: active) {
                let gap = space.insufficient && !space.roundedTie ? " · 约差 " + space.deficit : ""
                rows.append(name + "  " + space.summary + gap)
                details.append(name + "\n" + space.explanation)
            } else {
                unknown += 1
                let added = inventory.bytes(for: group + active) - inventory.bytes(for: active)
                let line = name + "  新增 " + modelSize(added) + " · 可用空间未知"
                rows.append(line)
                details.append(line + "\n下载前会再次检查。")
            }
        }
        status = unknown == 0 ? "分磁盘核算，含预留" :
            unknown == groups.count ? "可用空间未知" : "部分可用空间未知"
        summary = rows.joined(separator: "\n")
        explanation = details.joined(separator: "\n\n")
    }
}

extension GeneratorStore {
    func spaceBreakdown(_ models: [LocalModel]) -> ModelSpaceBreakdown? {
        ModelSpaceBreakdown(inventory: inventory, additions: missing(models).filter { !isDownloading($0) },
                            active: activeDownloads)
    }

    func transferLabel(_ model: LocalModel) -> ModelTransferLabel? {
        guard let transfer = downloads[model], let package = inventory.packages[model] else { return nil }
        return ModelTransferLabel(bytes: transfer.bytes, total: package.allBytes,
                                  verifying: transfer.detail.hasPrefix("校验"))
    }
}

struct ModelTransferLabel {
    let phase: String
    let amount: String
    let compact: String

    init(bytes: Int64, total: Int64, verifying: Bool) {
        let left = max(0, total - max(0, bytes))
        let percent = total > 0 ? Int(Double(max(0, bytes)) / Double(total) * 100) : 0
        phase = verifying ? "校验中" : left == 0 ? "收尾中" : "\(min(99, percent))%"
        // The remaining manifests can be much smaller than the displayed
        // precision of the multi-GB package. Do not show equal totals at 99%.
        amount = left == 0 ? modelSize(total) : "还剩 " + modelSize(left)
        compact = verifying || left == 0 ? phase : left < 10_000_000 ? amount : "下载中 " + phase
    }
}

@MainActor
func selectExistingModel(_ model: LocalModel, engine: GeneratorStore) {
    let panel = NSOpenPanel()
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = false
    panel.prompt = "校验并导入"
    panel.message = "选择 \(model.name) 的模型根目录。仅复用同一磁盘上校验通过的文件，保留原件，不自动下载。"
    let finish: (NSApplication.ModalResponse) -> Void = { response in
        if response == .OK, let url = panel.url { engine.importModel(model, from: url) }
    }
    if let window = NSApp.keyWindow {
        panel.beginSheetModal(for: window, completionHandler: finish)
    } else { panel.begin(completionHandler: finish) }
}

private final class DiskPopover: ObservableObject {
    @Published var showing = false
}

struct DiskSpaceInfo: View {
    @ObservedObject var engine: GeneratorStore
    let models: [LocalModel]
    @StateObject private var popover = DiskPopover()

    var body: some View {
        Button {
            engine.refreshDisk()
            popover.showing = true
        } label: {
            Image(systemName: "info.circle").frame(width: 20, height: 18).contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityLabel("查看磁盘空间明细").help("查看磁盘空间明细")
        .popover(isPresented: $popover.showing) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("下载空间").font(.headline)
                    Spacer()
                    Button("刷新") { engine.refreshDisk() }.controlSize(.small)
                }
                if let breakdown = engine.spaceBreakdown(models) {
                    Text(breakdown.explanation).monospacedDigit().lineSpacing(3)
                } else if let space = engine.downloadSpace(models) {
                    Text(space.explanation).monospacedDigit().lineSpacing(3)
                } else {
                    Text(engine.extraDownloadBytes(models) == 0 ? "没有新增下载。" : "暂时无法读取磁盘空间，下载前会再次检查。")
                }
            }.font(.system(size: 12)).foregroundStyle(.primary).textSelection(.enabled)
                .frame(width: 265, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(16)
        }
    }
}

struct ImportNotice: View {
    @ObservedObject var engine: GeneratorStore
    var body: some View {
        if let notice = engine.importNotice {
            HStack(spacing: 7) {
                if engine.importing != nil { ProgressView().controlSize(.small) }
                Text(notice).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(minLength: 0)
                if engine.importing != nil {
                    Button("取消导入") { engine.cancelImport() }.fixedSize()
                } else {
                    Button { engine.dismissImportNotice() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭导入提示")
                }
            }.buttonStyle(.plain).font(.system(size: 11.5)).padding(.top, 8)
        }
    }
}

private final class SelectionState: ObservableObject {
    @Published var choice: ModelChoice
    @Published var multiSelect = false
    @Published var showProblem = false
    init(_ value: LocalModel, preselected: Bool) {
        choice = ModelChoice(value)
        if !preselected { choice.toggle(value) }
    }
}

// A busy row is read-only, but its model name and progress must stay legible.
private struct PickerRowButton: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.7 : 1)
    }
}

struct ModelPicker: View {
    @ObservedObject var engine: GeneratorStore
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var state: SelectionState
    private var multiple: Bool { !firstLaunch || state.multiSelect }
    private var choice: ModelChoice { state.choice }
    let firstLaunch: Bool

    init(engine: GeneratorStore, firstLaunch: Bool = true, initial: LocalModel? = nil) {
        self.engine = engine
        self.firstLaunch = firstLaunch
        _state = StateObject(wrappedValue: SelectionState(initial ?? engine.selected, preselected: firstLaunch || initial != nil))
    }

    private var dark: Bool { scheme == .dark }
    private var pine: Color { dark ? Color(red: 0.57, green: 0.85, blue: 0.73) : Color(red: 0.125, green: 0.42, blue: 0.35) }
    private var paper: Color { dark ? Color(white: 0.13) : Color(red: 1, green: 0.996, blue: 0.984) }
    private var muted: Color { Color(white: dark ? 0.7 : 0.39) }
    private var ink: Color { Color(white: dark ? 0.94 : 0.14) }
    private var selection: [LocalModel] {
        if firstLaunch { return choice.ordered }
        return engine.missing(choice.ordered).filter { !engine.isDownloading($0) }
    }
    private var amount: Int64 { engine.extraDownloadBytes(selection) }
    private var space: DownloadSpace? { engine.downloadSpace(selection) }
    private var fileProblem: String? { engine.fileProblem(selection) }
    private var note: String {
        if selection.isEmpty { return firstLaunch ? "请选择要使用的模型" : "勾选要下载的模型" }
        if fileProblem != nil { return "请先检查已有模型文件" }
        if amount == 0 { return firstLaunch ? "无需下载模型" : "可复用已有文件" }
        let size = (engine.gettingFiles ? "新增下载 " : "需下载 ") + modelSize(amount)
        if let breakdown = engine.spaceBreakdown(selection) { return size + "  ·  " + breakdown.status }
        guard let space else { return size }
        return size + "  ·  预计可用 " + modelSize(space.available)
    }

    private var preparationNote: String {
        if let fileProblem { return fileProblem }
        guard amount > 0 else { return "首次启动时会按需下载运行组件。" }
        if let breakdown = engine.spaceBreakdown(selection) { return breakdown.summary }
        guard let space else { return "暂时无法读取可用空间，下载前会再次检查。" }
        if space.roundedTie { return space.summary + "，点击 ⓘ 查看明细。" }
        let total = space.alreadyQueued > 0 ? "含进行中的下载与预留，共需 " : "含 \(modelSize(ModelDownload.reserve)) 预留，共需 "
        return total + modelSize(space.required) + (space.insufficient ? "，约差 " + space.deficit : "。")
    }

    private var subtitle: String {
        if !firstLaunch { return "可以同时下载多个模型，完成后手动切换。" }
        if engine.needsReplacement { return "之前的模型暂不可用。请选择新模型，或先试听。" }
        return multiple ? "可同时下载多款，只自动启用默认模型。" : "选择一款模型，下载完成后自动启用。"
    }

    private func select(_ model: LocalModel) {
        state.choice.select(model, multiple: multiple)
    }

    private func submit() {
        // Both paths rescan partial files and free space before enqueueing.
        let accepted = firstLaunch ? engine.choose(choice) : engine.downloadModels(selection)
        if accepted {
            if !firstLaunch { dismiss() }
        } else if fileProblem != nil || space?.insufficient == true {
            state.showProblem = true
        }
    }

    private var actionTitle: String {
        if amount == 0, !engine.missing(selection).isEmpty, !selection.contains(where: engine.isDownloading) {
            return firstLaunch ? "校验并使用" : "校验模型"
        }
        if !firstLaunch { return selection.count > 1 ? "并行下载" : "开始下载" }
        if !engine.missing([choice.primary]).isEmpty { return "下载并使用" }
        return amount > 0 ? "使用并下载其余模型" : "开始使用"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(firstLaunch ? "选择本地模型" : "批量下载").font(.system(size: 19, weight: .semibold))
                Spacer()
                if firstLaunch {
                    Button(multiple ? "返回单选" : "多选") {
                        if multiple { state.choice = ModelChoice(choice.primary) }
                        state.multiSelect.toggle()
                    }.buttonStyle(.plain).foregroundStyle(pine).font(.system(size: 12, weight: .medium))
                        .help(multiple ? "只保留默认模型" : "同时下载多个模型")
                }
            }
            Text(subtitle)
                .foregroundStyle(muted).font(.system(size: 12)).padding(.top, 6)
            VStack(spacing: 3) {
                ForEach(LocalModel.allCases) { model in row(model) }
            }.padding(.vertical, 12).padding(.horizontal, -9)
            HStack(spacing: 6) {
                Image(systemName: "internaldrive").accessibilityHidden(true)
                Text(note).monospacedDigit()
                if amount > 0 && fileProblem == nil { DiskSpaceInfo(engine: engine, models: selection) }
            }.font(.system(size: 12)).foregroundStyle(muted)
            Text(selection.isEmpty ? " " : preparationNote)
                .font(.system(size: 11))
                .foregroundStyle(fileProblem != nil || space?.insufficient == true ? (dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14)) : muted)
                .padding(.top, 5)
            ImportNotice(engine: engine)
            HStack {
                Button(firstLaunch ? "先试听" : "取消") {
                    if firstLaunch { engine.skipChoice() } else { dismiss() }
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .font(.system(size: 13)).foregroundStyle(muted)
                if selection.count == 1, let model = selection.first, engine.canImport(model) {
                    Button("导入已有模型…") { selectExistingModel(model, engine: engine) }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(pine).padding(.leading, 6)
                }
                Spacer()
                Button(actionTitle, action: submit)
                    .buttonStyle(GeneratorAction(pine: pine)).keyboardShortcut(.defaultAction)
                    .disabled(selection.isEmpty || selection.contains(where: engine.folderInUse) ||
                              (firstLaunch && (engine.starting || engine.suno.active)))
            }.padding(.top, 16)
        }.padding(.horizontal, 25).padding(.vertical, 22)
            .frame(width: 392).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(ink).background(paper.ignoresSafeArea())
            .interactiveDismissDisabled(firstLaunch)
            .alert(fileProblem == nil ? "可用空间不足" : "请检查模型文件", isPresented: $state.showProblem) {
                Button("知道了", role: .cancel) {}
            } message: {
                if let fileProblem {
                    Text(fileProblem)
                } else if let space, space.insufficient {
                    Text(engine.spaceBreakdown(selection)?.summary ?? space.explanation)
                } else {
                    Text("空间已更新，请重新点击下载。")
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                engine.refreshDisk()
            }
            .task {
                while !Task.isCancelled {
                    engine.refreshDisk()
                    do { try await Task.sleep(for: .seconds(engine.gettingFiles ? 1 : 4)) } catch { return }
                }
            }
    }

    private func row(_ model: LocalModel) -> some View {
        let busy = engine.isDownloading(model)
        let disabled = !firstLaunch && (busy || engine.missing([model]).isEmpty)
        let included = !disabled && choice.models.contains(model)
        let main = firstLaunch && included && model == choice.primary
        let symbol = multiple ? (included ? "checkmark.square.fill" : "square") :
            (included ? "circle.inset.filled" : "circle")
        let detail: String
        if let transfer = engine.transferLabel(model) {
            detail = transfer.compact
        } else {
            detail = engine.fileProblem([model]) != nil ? "文件异常" :
            engine.selected == model && engine.connected ? "运行中" :
            engine.externalReady(model) ? "本机服务" : engine.available(model) ? "已下载" :
            engine.missing([model]).isEmpty ? "预热中" :
            modelRowSize(engine.extraDownloadBytes([model]), addingToQueue: engine.gettingFiles)
        }
        return HStack(spacing: 4) {
            Button {
                select(model)
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: disabled ? (busy ? "arrow.down.circle" : "checkmark.circle") : symbol)
                        .font(.system(size: 17, weight: .regular))
                        .foregroundStyle(included ? pine : muted.opacity(0.54)).frame(width: 20)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Text(model.name).font(.system(size: 14, weight: .medium))
                            if main {
                                Text("默认").font(.system(size: 10, weight: .medium))
                                    .padding(.horizontal, 6).frame(height: 17)
                                    .foregroundStyle(pine).background(pine.opacity(0.1), in: Capsule())
                            }
                        }
                        Text(model.description).font(.system(size: 11.5)).foregroundStyle(muted)
                    }
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(PickerRowButton()).accessibilityAddTraits(included ? .isSelected : [])
                .accessibilityValue(detail)
                .help(disabled ? detail : included ? (multiple ? "取消选择" : "已选为默认模型") : "选择此模型")
            VStack(alignment: .trailing, spacing: 3) {
                Button(detail) { select(model) }.buttonStyle(PickerRowButton())
                    .font(.system(size: 12)).foregroundStyle(muted).monospacedDigit().accessibilityHidden(true)
                if firstLaunch && included && !main {
                    Button("设为默认") { state.choice.prefer(model) }
                        .buttonStyle(.plain).foregroundStyle(pine).font(.system(size: 11, weight: .medium))
                }
            }
        }.padding(.horizontal, 10).frame(height: 51)
            .background(pine.opacity(included ? (dark ? 0.13 : 0.075) : 0), in: RoundedRectangle(cornerRadius: 10))
            .disabled(disabled)
            .contextMenu { Link("模型说明与许可 ↗", destination: model.repository) }
    }

}
