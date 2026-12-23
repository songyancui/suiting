import SwiftUI

func modelSize(_ bytes: Int64) -> String {
    let value = Double(bytes)
    if bytes > 0 && bytes < 10_000_000 { return String(format: "%.1f MB", value / 1e6) }
    return String(format: "%.2f GB", value / 1e9)
}

private final class SelectionState: ObservableObject {
    @Published var choice: ModelChoice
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
    private var note: String {
        if selection.isEmpty { return firstLaunch ? "请选择要使用的模型" : "勾选要下载的模型" }
        if let warning = engine.spaceProblem(selection) { return warning }
        if firstLaunch && engine.checking { return "正在检查这台 Mac 上的模型…" }
        if amount == 0 { return firstLaunch ? "无需下载模型" : "可复用已有文件" }
        return "需下载 " + modelSize(amount) + "  ·  可用 " + modelSize(engine.freeBytes)
    }

    private var preparationNote: String {
        if engine.spaceProblem(selection) != nil {
            if firstLaunch && LocalModel.allCases.allSatisfy({ engine.spaceProblem([$0]) != nil }) {
                return "当前空间不足。可先试听，腾出空间后再到设置下载。"
            }
            if firstLaunch && selection.contains(.flash) {
                return "已含 2.5 GB 预留空间。可取消勾选 Flash，改选其他模型或先试听。"
            }
            return "已计入 2.5 GB 预留空间，用于运行和保存歌曲。"
        }
        return "首次启动时会按需下载运行组件。"
    }

    private var actionTitle: String {
        if !firstLaunch { return selection.count > 1 ? "并行下载" : "开始下载" }
        if !engine.missing([choice.primary]).isEmpty { return "下载并使用" }
        return amount > 0 ? "使用并下载其余模型" : "开始使用"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(firstLaunch ? "选择本地模型" : "批量下载").font(.system(size: 19, weight: .semibold))
            Text(firstLaunch && engine.needsReplacement
                 ? "之前的模型暂不可用。请选择新模型，或先试听。"
                 : firstLaunch ? "可并行下载，只启动默认模型。" : "可以同时下载多个模型，完成后手动切换。")
                .foregroundStyle(muted).font(.system(size: 12)).padding(.top, 6)
            VStack(spacing: 3) {
                ForEach(LocalModel.allCases) { model in row(model) }
            }.padding(.vertical, 12).padding(.horizontal, -9)
            HStack(spacing: 6) {
                Image(systemName: "internaldrive").accessibilityHidden(true)
                Text(note).monospacedDigit()
            }.font(.system(size: 12))
                .foregroundStyle(engine.spaceProblem(selection) == nil ? muted : .orange)
            if !selection.isEmpty {
                Text(preparationNote)
                    .font(.system(size: 11)).foregroundStyle(muted).padding(.top, 5)
            }
            HStack {
                Button(firstLaunch ? "先试听" : "取消") {
                    if firstLaunch { engine.skipChoice() } else { dismiss() }
                }.buttonStyle(.plain).keyboardShortcut(.cancelAction)
                    .font(.system(size: 13)).foregroundStyle(muted)
                Spacer()
                Button(actionTitle) {
                    if firstLaunch { engine.choose(choice) }
                    else if engine.downloadModels(selection) { dismiss() }
                }.buttonStyle(GeneratorAction(pine: pine)).keyboardShortcut(.defaultAction)
                    .disabled(selection.isEmpty || engine.spaceProblem(selection) != nil ||
                              (firstLaunch && (engine.checking || engine.starting || engine.suno.active)))
            }.padding(.top, 16)
        }.padding(.horizontal, 25).padding(.vertical, 22)
            .frame(width: 392).fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(ink).background(paper.ignoresSafeArea())
            .interactiveDismissDisabled(firstLaunch)
            .task {
                while !Task.isCancelled && engine.gettingFiles {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    engine.refreshDisk()
                }
            }
    }

    private func row(_ model: LocalModel) -> some View {
        let busy = engine.isDownloading(model)
        let disabled = !firstLaunch && (busy || engine.missing([model]).isEmpty)
        let included = !disabled && choice.models.contains(model)
        let main = firstLaunch && included && model == choice.primary
        let detail = busy ? "下载中 \(Int(engine.progress(for: model) * 100))%" :
            engine.selected == model && engine.connected ? "运行中" :
            engine.externalReady(model) ? "本机服务" : engine.available(model) ? "已下载" :
            engine.missing([model]).isEmpty ? "预热中" : modelSize(engine.extraDownloadBytes([model]))
        return HStack(spacing: 4) {
            Button {
                state.choice.toggle(model)
            } label: {
                HStack(spacing: 11) {
                    Image(systemName: disabled ? (busy ? "arrow.down.circle" : "checkmark.circle") : included ? "checkmark.circle.fill" : "circle")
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
                .help(disabled ? detail : included ? "取消选择" : "选择此模型")
            VStack(alignment: .trailing, spacing: 3) {
                Button(detail) { state.choice.toggle(model) }.buttonStyle(PickerRowButton())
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
