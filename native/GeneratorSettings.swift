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
                    ListeningProfileView(memory: engine.memory, pine: pine, muted: muted)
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
        .onAppear { if engine.suno.unplayed != nil { pane.selection = .online } }
        .task { await refresh() }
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
        let available = ready || engine.missing([model]).isEmpty
        let status = running ? (engine.ownsService ? "运行中" : "本机服务") :
            current && engine.starting ? "启动中" :
            engine.externalReady(model) ? "本机服务" :
            ready ? "已下载" : available ? "预热中" :
            resumable ? "已暂停 · \(Int(engine.progress(for: model) * 100))%" : modelSize(engine.extraDownloadBytes([model]))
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
                    if current { Text("默认").font(.system(size: 10, weight: .medium)).foregroundStyle(pine) }
                }.lineLimit(1)
                if let state = engine.downloads[model], let package = engine.inventory.packages[model] {
                    downloadProgress(model, state: state, total: package.allBytes)
                } else if let issue, !available {
                    failure(issue).font(.system(size: 11)).lineLimit(1).help(issue)
                } else {
                    Text(status + "  ·  " + model.description).font(.system(size: 11))
                        .lineLimit(1).minimumScaleFactor(0.88)
                }
            }
            Spacer(minLength: 0)
            if let transfer = engine.downloads[model] {
                action(transfer.pausing ? "暂停中" : "暂停", secondary: true) { engine.pauseDownload(model) }
                    .disabled(transfer.pausing)
                    .help("仅暂停 \(model.shortName)，保留进度")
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
                action(issue != nil ? "重试" : resumable ? "继续" : "下载", secondary: true) {
                    engine.download(model)
                }.disabled(engine.choosing)
                    .help("后台下载 \(model.shortName)，完成后可手动切换")
            }
        }.frame(height: 53)
    }

    private func downloadProgress(_ model: LocalModel, state: GeneratorStore.DownloadState, total: Int64) -> some View {
        let fraction = engine.progress(for: model)
        let percent = Int(fraction * 100)
        let unit = total < 10_000_000 ? 1e6 : 1e9
        let amount = String(format: "%.2f / %.2f ", Double(state.bytes) / unit, Double(total) / unit)
            + (unit == 1e6 ? "MB" : "GB")
        return HStack(spacing: 7) {
            Capsule().fill(ink.opacity(0.09)).frame(minWidth: 48, maxWidth: .infinity)
                .frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { proxy in
                        Capsule().fill(pine).frame(width: proxy.size.width * fraction)
                    }
                }
            Text(state.detail.hasPrefix("校验") ? "校验" : "\(percent)%").foregroundStyle(pine)
            Text(amount)
        }.font(.system(size: 10.5)).monospacedDigit().lineLimit(1).frame(height: 13)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(model.shortName) 下载进度")
            .accessibilityValue("\(percent)% · " + amount)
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
