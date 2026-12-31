import SwiftUI

private enum SettingsPane {
    case local, online, profile
}

private extension LocalModel {
    var symbol: String {
        switch self {
        #if SUITING_MAGENTA
        case .magenta: "infinity"
        #endif
        case .flash: "waveform"
        case .turbo: "bolt"
        case .sft: "slider.horizontal.3"
        }
    }
}

private final class PaneChoice: ObservableObject {
    @Published var selection: SettingsPane = .local
    @Published var music = false
    @Published var picking = false
    @Published var flashOptions = false
    var firstSong: SunoSong?
}

struct GeneratorAction: ButtonStyle {
    let pine: Color
    var secondary = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let dark = scheme == .dark
        let ink = Color(white: dark ? 0.94 : 0.14)
        return configuration.label.font(.system(size: 12, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 14).frame(minWidth: 60, minHeight: 29)
            .foregroundStyle(secondary ? ink : Color(white: dark ? 0.13 : 1))
            .background(secondary ? ink.opacity(0.075) : pine, in: Capsule())
            .contentShape(Capsule()).opacity(!enabled ? 0.5 : configuration.isPressed ? 0.7 : 1)
    }
}

struct FlashModeOptions: View {
    @ObservedObject var engine: GeneratorStore
    let pine: Color

    private func detail(_ mode: GeneratorStore.FlashMode) -> String {
        switch mode {
        case .standard: return "分阶段生成，适合日常听歌。"
        case .lowMemory: return "省去辅助模型，减少编曲阶段的内存占用。生成可能更慢，听感也可能变化。"
        case .resident: return "模型同时常驻，需至少 36 GB 内存。"
        }
    }

    private var footer: String {
        if let current = engine.runningFlashMode {
            if let notice = engine.residentNotice {
                return current == engine.flashMode ? notice + "。" :
                    notice + "。下次启动尝试" + engine.flashMode.title + "模式。"
            }
            let lead = "当前使用" + current.title + "模式"
            if current != engine.flashMode {
                return lead + "。下次启动使用" + engine.flashMode.title + "模式。"
            }
            return lead + "。修改后下次启动生效。"
        }
        if engine.selected == .flash && engine.starting {
            return "正在启动，修改将在下次启动时生效。"
        }
        if engine.externalReady(.flash) || (engine.connected && engine.selected == .flash && !engine.ownsService) {
            return "外部服务不受影响。下次由随听启动 Flash 时生效。"
        }
        return "下次由随听启动 Flash 时生效。"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Flash 运行模式").font(.system(size: 13, weight: .semibold))
            ForEach(GeneratorStore.FlashMode.allCases, id: \.self) { mode in
                let selected = engine.flashMode == mode
                let available = mode != .resident || ProcessInfo.processInfo.physicalMemory >= GeneratorStore.residentMemoryFloor
                Button { engine.setFlashMode(mode) } label: {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 13)).foregroundStyle(selected ? pine : .secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(mode.title + (mode == .resident ? "（实验）" : ""))
                                .font(.system(size: 12, weight: .medium))
                            Text(detail(mode)).font(.system(size: 11)).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }.multilineTextAlignment(.leading)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(7).contentShape(Rectangle())
                    .background(pine.opacity(selected ? 0.08 : 0), in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain).disabled(!available)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Divider()
            Text(footer).font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(width: 270)
    }
}

struct GeneratorSettings: View {
    @ObservedObject var engine: GeneratorStore
    let deck: Deck
    @Environment(\.colorScheme) private var scheme
    @StateObject private var pane = PaneChoice()

    private var dark: Bool { scheme == .dark }
    private var ink: Color { Color(white: dark ? 0.94 : 0.14) }
    private var muted: Color { Color(white: dark ? 0.69 : 0.39) }
    private var paper: Color { dark ? Color(white: 0.13) : Color(red: 1, green: 0.996, blue: 0.984) }
    private var pine: Color { dark ? Color(red: 0.57, green: 0.85, blue: 0.73) : Color(red: 0.125, green: 0.42, blue: 0.35) }
    // All rows share the store's snapshot. The batch picker refreshes it
    // itself while presented, so only one visible panel needs a timer.
    private var watchesDownloads: Bool {
        pane.selection == .local && !pane.picking &&
            (engine.needsSpaceRefresh || engine.gettingFiles || !engine.missing(LocalModel.allCases).isEmpty)
    }
    private var logURL: URL {
        #if SUITING_MAGENTA
        GeneratorStore.base.appending(path: engine.selected == .magenta ? "Runtime/magenta.log" : "Runtime/service.log")
        #else
        GeneratorStore.base.appending(path: "Runtime/service.log")
        #endif
    }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("生成方式").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(muted).padding(.leading, 11).frame(height: 24)
                    .padding(.bottom, 8)
                section(.local, "本地", symbol: "laptopcomputer", hint: "在本机生成音乐")
                section(.online, "线上", symbol: "cloud", hint: "使用 Suno 生成音乐")
                Divider().padding(.horizontal, 8).padding(.vertical, 6)
                section(.profile, "听歌画像", symbol: "person.crop.circle", hint: "查看偏好与养料")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.top, 20)
            .frame(width: 118)
            .background(ink.opacity(dark ? 0.045 : 0.037).ignoresSafeArea())

            VStack(alignment: .leading, spacing: 0) {
                if pane.selection == .profile {
                    ListeningProfileView(memory: engine.memory, deck: deck, pine: pine, muted: muted)
                } else {
                    HStack(spacing: 0) {
                        Text("AI 音乐生成器").font(.system(size: 17, weight: .semibold))
                        Spacer()
                        if pane.selection == .local { options }
                        if pane.selection == .online {
                            if engine.suno.signedIn || !engine.suno.files.items.isEmpty {
                                Button(engine.suno.signedIn ? "我的歌曲" : "已下载") {
                                    pane.firstSong = nil
                                    pane.music = true
                                }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(pine)
                                    .help("查看曲库、收听原曲或管理本机下载")
                            } else {
                                Link("Suno 曲库 ↗", destination: URL(string: "https://suno.com/me")!)
                                    .font(.system(size: 12)).foregroundStyle(pine)
                            }
                        }
                    }.frame(height: 24)
                    if pane.selection == .online {
                        SunoSettingsView(suno: engine.suno, pine: pine, muted: muted) { selected in
                            pane.firstSong = selected
                            pane.music = true
                        }
                    } else {
                        localModels
                    }
                }
            }
            .padding(.horizontal, 23).padding(.top, 20).padding(.bottom, 17)
            .frame(width: 386, alignment: .topLeading)
        }
        .fixedSize().foregroundStyle(ink).background(paper.ignoresSafeArea())
        .sheet(isPresented: $pane.picking) {
            ModelPicker(engine: engine, firstLaunch: false)
        }
        .sheet(isPresented: $pane.music) {
            SunoMusicSheet(suno: engine.suno, deck: deck, pine: pine, firstSong: pane.firstSong)
        }
        .onAppear { if engine.suno.unplayed != nil && !engine.showDownloads { pane.selection = .online } }
        .onChange(of: engine.showDownloads, initial: true) { _, requested in
            if requested {
                pane.selection = .local
                engine.showDownloads = false
                engine.refreshDisk()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if pane.selection == .local { engine.refreshDisk() }
        }
        .task { await refresh() }
        .task(id: watchesDownloads) {
            while watchesDownloads {
                let busy = engine.needsSpaceRefresh || engine.gettingFiles
                do { try await Task.sleep(for: .seconds(busy ? 3 : 4)) } catch { return }
                engine.refreshDisk()
            }
        }
    }

    private func section(_ tab: SettingsPane, _ title: String, symbol: String, hint: String) -> some View {
        let selected = pane.selection == tab
        return Button { pane.selection = tab } label: {
            HStack(spacing: 8) {
                Image(systemName: symbol).font(.system(size: 14)).frame(width: 18)
                Text(title).font(.system(size: 13, weight: selected ? .medium : .regular)).lineLimit(1)
            }
            .padding(.leading, 10).frame(maxWidth: .infinity, alignment: .leading).frame(height: 33)
            .foregroundStyle(selected ? pine : ink)
            .background(pine.opacity(selected ? (dark ? 0.14 : 0.10) : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
            .iconHint(hint, at: .topLeading)
    }

    private var options: some View {
        Menu {
            Button("重新检查本机服务", systemImage: "arrow.clockwise") { Task { await refresh() } }
                .disabled(engine.checking || engine.starting)
            ForEach(LocalModel.allCases) { model in
                Menu(model.name) {
                    if model == .flash {
                        Button("运行模式…") { pane.flashOptions = true }
                        Divider()
                    }
                    if engine.canImport(model) {
                        Button("导入已有模型…", systemImage: "folder.badge.plus") {
                            selectExistingModel(model, engine: engine)
                        }
                    }
                    Link("模型说明与许可 ↗", destination: model.repository)
                    #if SUITING_MAGENTA
                    if model == .magenta,
                       let notice = Bundle.main.url(forResource: "NOTICE", withExtension: "txt", subdirectory: "Magenta") {
                        Button("署名与许可", systemImage: "doc.plaintext") { NSWorkspace.shared.open(notice) }
                    }
                    #endif
                    if let folder = engine.modelFolder(model) {
                        Button("在访达中显示", systemImage: "folder") {
                            NSWorkspace.shared.activateFileViewerSelecting([folder])
                        }
                    }
                }
            }
            if FileManager.default.fileExists(atPath: logURL.path) {
                Button("查看运行日志", systemImage: "doc.text") { NSWorkspace.shared.open(logURL) }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 15, weight: .medium))
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .foregroundStyle(muted).accessibilityLabel("模型选项")
        .iconHint("模型选项", at: .bottomTrailing)
    }

    private var flashModeButton: some View {
        let active = engine.runningFlashMode
        let mode = active ?? engine.flashMode
        let external = active == nil && (engine.externalReady(.flash) ||
            (engine.selected == .flash && engine.connected && !engine.ownsService))
        let label = external ? "模式" : (mode == .resident ? "常驻" : mode.title)
        let pending = active != nil && active != engine.flashMode
        return Button { pane.flashOptions = true } label: {
            HStack(spacing: 3) {
                Text(label)
                Image(systemName: pending ? "clock" : "chevron.down")
                    .font(.system(size: 9, weight: .medium))
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(pine)
            .padding(.horizontal, 6).frame(height: 20)
            .background(pine.opacity(0.09), in: Capsule()).contentShape(Capsule())
        }
        .buttonStyle(.plain).fixedSize()
        .accessibilityLabel("Flash 运行模式")
        .accessibilityValue(external ? "外部服务，已选" + mode.title :
            mode.title + (pending ? "，下次启动使用" + engine.flashMode.title : ""))
        .help(pending ? "下次由随听启动 Flash 时使用" + engine.flashMode.title : "选择 Flash 运行模式")
        .popover(isPresented: $pane.flashOptions) {
            FlashModeOptions(engine: engine, pine: pine)
        }
    }

    private func refresh() async {
        engine.refreshDisk()
        await engine.refreshService()
    }

    private var localModels: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(LocalModel.allCases) { model in
                modelRow(model)
                Divider()
            }
            ImportNotice(engine: engine)
            if engine.suno.active {
                HStack {
                    Text("正在使用 Suno").foregroundStyle(pine)
                    Spacer()
                    action("切回本地") { engine.suno.stop() }
                }.padding(.top, 10)
            }
            details.padding(.top, 11)
        }.padding(.top, 7).font(.system(size: 12)).foregroundStyle(muted)
    }

    private func modelRow(_ model: LocalModel) -> some View {
        let current = engine.selected == model
        let running = current && engine.connected
        let ready = engine.available(model)
        let resumable = engine.pending.contains(model) || engine.inventory.started(model)
        let issue = engine.downloadIssue(for: model)
        let space = engine.downloadSpace([model])
        let remaining = engine.extraDownloadBytes([model])
        let size = resumable && !engine.gettingFiles && remaining > 0 ? "待下载 " + modelSize(remaining) :
            modelRowSize(remaining, addingToQueue: engine.gettingFiles)
        let completeFiles = !ready && !engine.isDownloading(model) && engine.inventory.started(model) &&
            engine.inventory.bytes(for: [model]) == 0
        let available = running || ready || engine.missing([model]).isEmpty
        let status = running ? (engine.ownsService ? "运行中" : "本机服务") :
            current && engine.starting ? "启动中" :
            engine.externalReady(model) ? "本机服务" :
            ready ? "已下载" : available ? "预热中" :
            completeFiles ? "待校验" : size
        return HStack(spacing: 10) {
            Image(systemName: model.symbol)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(running && !dark ? .white : pine)
                .frame(width: 32, height: 32)
                .background(pine.opacity(running ? (dark ? 0.2 : 1) : 0.085), in: RoundedRectangle(cornerRadius: 9))
                .help(model.description)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(model.name).font(.system(size: 13.5, weight: .medium)).foregroundStyle(ink)
                        .minimumScaleFactor(0.93)
                    if current { Text("默认").font(.system(size: 10, weight: .medium)).foregroundStyle(pine) }
                    if model == .flash { flashModeButton }
                }.lineLimit(1)
                if let state = engine.downloads[model], let package = engine.inventory.packages[model] {
                    downloadProgress(model, state: state, total: package.allBytes)
                } else if engine.folderInUse(model) {
                    Text("正在校验本地文件…").font(.system(size: 11))
                } else if engine.blockedBySpace(model), !available, let space, space.insufficient {
                    Text(space.alreadyQueued > 0 ? size + " · 共需 " + modelSize(space.required) :
                         "待下载 " + modelSize(space.remaining) + " + 预留 " + modelSize(ModelDownload.reserve))
                        .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                    HStack(spacing: 2) {
                        Text("预计可用 " + modelSize(space.available) + " · 约差 " + space.deficit)
                            .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                            .foregroundStyle(dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
                        DiskSpaceInfo(engine: engine, models: [model])
                    }
                } else {
                    HStack(spacing: 2) {
                        if let issue, !available {
                            failure(issue).font(.system(size: 11)).lineLimit(2).minimumScaleFactor(0.9).help(issue)
                        } else if !available, remaining > 0, let space, space.insufficient {
                            Text((space.alreadyQueued > 0 ? size : "共需 " + modelSize(space.required)) +
                                 " · 约差 " + space.deficit)
                                .font(.system(size: 11)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                                .foregroundStyle(dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
                                .help(space.explanation)
                        } else {
                            Text(status + "  ·  " + model.description).font(.system(size: 11))
                                .lineLimit(1).minimumScaleFactor(0.88)
                        }
                        if !available && remaining > 0 && engine.fileProblem([model]) == nil {
                            DiskSpaceInfo(engine: engine, models: [model])
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            if let transfer = engine.downloads[model] {
                action(transfer.pausing ? "暂停中" : "暂停", secondary: true) { engine.pauseDownload(model) }
                    .disabled(transfer.pausing)
                    .help("仅暂停 \(model.shortName)，保留进度")
            } else if engine.folderInUse(model) {
                ProgressView().controlSize(.small)
            } else if current && engine.starting {
                action("取消", secondary: true) { engine.disable() }
            } else if running {
                action("停用", secondary: true) { engine.disable() }
                    .help("保留下载的模型和外部服务")
            } else if available {
                action(engine.connected ? "切换" : "使用") { engine.useModel(model) }
                    .disabled(engine.suno.active || engine.choosing)
                    .help("使用 \(model.shortName) 并设为默认，不影响其他下载")
            } else {
                VStack(spacing: 6) {
                    action(issue != nil ? "重试" : completeFiles ? "校验" : resumable ? "继续" : "下载", secondary: true) {
                        engine.download(model)
                    }.disabled(engine.choosing)
                        .help("后台下载 \(model.shortName)，完成后可手动切换")
                    if issue != nil && engine.canImport(model) {
                        Button("导入已有…") { selectExistingModel(model, engine: engine) }
                            .buttonStyle(.plain).foregroundStyle(pine).font(.system(size: 11))
                            .help("校验同一磁盘的已有文件，不自动下载")
                    }
                }
            }
        }.frame(minHeight: 53).padding(.vertical, issue == nil ? 0 : 6)
    }

    private func downloadProgress(_ model: LocalModel, state: GeneratorStore.DownloadState, total: Int64) -> some View {
        let fraction = engine.progress(for: model)
        let label = ModelTransferLabel(bytes: state.bytes, total: total, verifying: state.detail.hasPrefix("校验"))
        return HStack(spacing: 7) {
            Capsule().fill(ink.opacity(0.09)).frame(minWidth: 48, maxWidth: .infinity)
                .frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(pine).frame(width: proxy.size.width * fraction)
                    }
                }
            Text(label.phase).foregroundStyle(pine)
            Text(label.amount)
        }.font(.system(size: 10.5)).monospacedDigit().lineLimit(1).frame(height: 13)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(model.shortName) 下载进度")
            .accessibilityValue(label.phase + " · " + label.amount)
            .help(state.detail)
    }

    private func action(_ title: String, secondary: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(title, action: perform).buttonStyle(GeneratorAction(pine: pine, secondary: secondary))
    }

    private var details: some View {
        HStack(spacing: 8) {
            if engine.starting || engine.warming {
                ProgressView().controlSize(.small)
                Text(engine.preparingRuntime.isEmpty
                     ? "正在准备 \(engine.selected.shortName)…" : engine.preparingRuntime)
            } else if let error = engine.serviceIssue {
                failure(error)
            } else if let error = engine.generationError, engine.flashSelected && !engine.suno.active {
                failure(error)
                Button("重试") { engine.retryID += 1 }.buttonStyle(.plain).foregroundStyle(pine)
            } else if engine.gettingFiles {
                Text("\(engine.downloads.count) 项下载中 · 可继续使用其他模型")
            } else if !engine.pending.isEmpty {
                Text("未完成的下载已保留进度")
            } else if engine.connected && !engine.suno.active {
                Text(engine.generation.isEmpty ? "模型已就绪" : engine.generation)
            } else {
                Text("下载后点「使用」设为默认")
            }
            Spacer(minLength: 0)
            Button("批量下载…") { engine.refreshDisk(); pane.picking = true }
                .buttonStyle(.plain).foregroundStyle(pine).fixedSize().disabled(engine.choosing)
        }
    }

    private func failure(_ text: String) -> some View {
        Text(text).foregroundStyle(dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
    }
}
