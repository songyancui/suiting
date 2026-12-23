import SwiftUI
import Combine

@main
struct SuitingPreview: App {
    @StateObject private var engine = GeneratorStore()
    @StateObject private var deck = Deck()
    var body: some Scene {
        Window("随听", id: "player") { PlayerView(engine: engine, deck: deck) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .defaultPosition(.center)
            .commands {
                CommandMenu("随听") {
                    Button("下一首") { deck.advance() }
                        .keyboardShortcut(.rightArrow, modifiers: .command).disabled(!deck.hasOutput)
                    Button(deck.isFavorite ? "取消喜欢" : "喜欢这首歌") { deck.like() }
                        .keyboardShortcut("d", modifiers: .command).disabled(!deck.hasOutput)
                    Button("沿着这首听") { deck.follow(deck.piece) }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                        .disabled(!deck.hasOutput || !deck.canFollow(deck.piece))
                    Divider()
                    Button("用文字调整后续音乐…") {
                        NotificationCenter.default.post(name: .writeDirection, object: nil)
                    }.keyboardShortcut("l", modifiers: .command)
                }
            }
        MenuBarExtra("随听", systemImage: "waveform") {
            QuickControls(deck: deck)
        }
        Settings { GeneratorSettings(engine: engine, deck: deck) }
            .windowResizability(.contentSize)
    }
}

private extension Deck {
    var bufferProgress: Double {
        min(1, Double(bufferedSeconds) / Double(Deck.resumeSeconds))
    }

    var bufferStatus: String {
        if !playbackRequested {
            return bufferedSeconds >= Deck.resumeSeconds ? "已暂停 · 下一首已就绪" : "已暂停 · 等待下一首"
        }
        let prefix = bufferedSeconds > 0 ? "已备 \(bufferedSeconds) 秒" : (generating ? "正在生成" : "等待下一首")
        return prefix + " · 备满 \(Deck.resumeSeconds) 秒自动续播"
    }
}

private struct QuickControls: View {
    @ObservedObject var deck: Deck
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if deck.buffering {
            Text(deck.bufferStatus)
            Button(deck.playbackRequested ? "取消自动续播" : "播放") { deck.toggle() }
            Divider()
        } else if deck.hasOutput {
            Text(deck.piece.title)
            Button(deck.playing ? "暂停" : "播放") { deck.toggle() }
            Button("下一首") { deck.advance() }
            Button(deck.isFavorite ? "取消喜欢" : "喜欢这首歌") { deck.like() }
            Button("沿着这首听") { deck.follow(deck.piece) }.disabled(!deck.canFollow(deck.piece))
            if deck.preparingAhead || deck.canPrepareAhead { PrepareControl(deck: deck) }
            Divider()
        }
        Button("打开随听") {
            NSApp.unhide(nil)
            if let window = NSApp.windows.first(where: { $0.title == "随听" && ($0.isVisible || $0.isMiniaturized) }) {
                window.deminiaturize(nil)
                window.makeKeyAndOrderFront(nil)
            } else { openWindow(id: "player") }
            NSApp.activate()
        }
        Button("退出随听") { deck.close(); NSApp.terminate(nil) }
    }
}

private struct PrepareControl: View {
    @ObservedObject var deck: Deck
    var body: some View {
        Button(deck.preparingAhead ? "停止额外备曲" : "本机备到约 20 分钟") { deck.togglePreparation() }
            .disabled(!deck.preparingAhead && !deck.canPrepareAhead)
    }
}

private extension Notification.Name {
    static let writeDirection = Notification.Name("Suiting.WriteDirection")
}

private final class PlayerUI: ObservableObject {
    @Published var composing = false
    @Published var draft = ""
    @Published var library = false
    @Published var favorites = false
}

struct PlayerView: View {
    @ObservedObject var engine: GeneratorStore
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var deck: Deck
    @StateObject private var voice = VoiceInput()
    @StateObject private var ui = PlayerUI()
    @AppStorage("livePlayback") private var liveMode = false
    @FocusState private var focus: Bool
    private let beat = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    private var paper: Color { scheme == .dark ? Color(red: 0.12, green: 0.125, blue: 0.12) : Color(red: 1, green: 0.996, blue: 0.984) }
    private var ink: Color { scheme == .dark ? Color(white: 0.95) : Color(white: 0.14) }
    private var pine: Color { scheme == .dark ? Color(red: 0.57, green: 0.85, blue: 0.73) : Color(red: 0.125, green: 0.42, blue: 0.35) }
    #if SUITING_MAGENTA
    private var usingMagenta: Bool { engine.magenta != nil && !engine.suno.active }
    private var vocalRequest: Bool {
        usingMagenta && Direction().adjustFlash(ui.draft).asksForVocals
    }
    #else
    private var usingMagenta: Bool { false }
    private var vocalRequest: Bool { false }
    #endif
    private var revision: Direction? {
        let text = ui.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !vocalRequest else { return nil }
        guard engine.flashSelected || engine.suno.active else { return deck.direction.applying(text) }
        return deck.direction.adjustFlash(text)
    }
    private var status: String {
        if voice.busy { return "正在准备麦克风…" }
        if voice.listening { return "正在听…  停顿后自动结束" }
        if ui.draft.isEmpty { return voice.errorMessage ?? "说出或输入想要的变化" }
        #if SUITING_MAGENTA
        if vocalRequest { return "Magenta 生成纯音乐，想听人声请切换到 Flash" }
        #endif
        guard let revision else { return "可以调整钢琴多少和节奏快慢" }
        return (deck.streaming ? "接下来 · " : "下一首 · ") + (revision.label.isEmpty ? "恢复默认" : revision.label)
    }

    var body: some View {
        VStack(spacing: 0) {
            Artwork(index: deck.artwork(for: deck.piece))
                .frame(width: 154, height: 154).clipShape(Circle())
                .accessibilityHidden(true)
                .id(deck.piece.id).transition(.opacity)
                .animation(.easeInOut(duration: 0.35), value: deck.piece.id)
            Text(deck.piece.title).font(.system(size: 18, weight: .medium)).tracking(1)
                .padding(.top, 15).lineLimit(1)
            if ui.composing {
                editor.frame(width: 276, height: 104)
            } else {
                transport.frame(width: 250, height: 104)
            }
        }
        .padding(.top, 4).frame(width: 306, height: 320)
        .foregroundStyle(ink)
        .background(paper.ignoresSafeArea())
        .overlay(alignment: .topLeading) { liveButton.padding(.leading, 13) }
        .overlay(alignment: .topTrailing) {
            SettingsLink {
                Image(systemName: "gearshape").font(.system(size: 14))
                    .foregroundStyle(.secondary).frame(width: 32, height: 30)
                    .contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("生成器与听歌画像")
                .iconHint("生成器与听歌画像  ⌘,", at: .bottomTrailing)
                .padding(.trailing, 8)
        }
        .task {
            #if SILENT_UI_TEST
            deck.toggle()
            #endif
            await deck.open(engine, live: liveMode)
            deck.setLive(liveMode)
        }
        .onDisappear { voice.cancel() }
        .sheet(isPresented: Binding(get: { engine.choosing }, set: { if !$0 { engine.skipChoice() } })) {
            ModelPicker(engine: engine)
        }
        .sheet(item: $deck.webSong) { song in
            SunoWebPlayer(id: song.id, title: song.title) { deck.webSong = nil }
        }
        .alert("收藏", isPresented: Binding(get: { deck.favoriteIssue != nil },
                                         set: { if !$0 { deck.favoriteIssue = nil } })) {
            Button("知道了") { deck.favoriteIssue = nil }
        } message: { Text(deck.favoriteIssue ?? "") }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            deck.close()
        }
        .onReceive(beat) { _ in deck.tick() }
        .onChange(of: liveMode) { _, enabled in deck.setLive(enabled) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.title == "随听" {
                voice.cancel()
                deck.close()
            }
        }
        .onChange(of: voice.listening) { _, recording in
            deck.setRecording(recording)
            if !recording && ui.composing { focus = true }
        }
        .onChange(of: voice.errorMessage) { _, msg in if msg != nil { focus = true } }
        .onExitCommand { if ui.composing { closeEditor() } }
        .onReceive(NotificationCenter.default.publisher(for: .writeDirection)) { _ in
            if !ui.composing { openEditor(false) }
            else { voice.stop(); focus = true }
        }
    }

    private var liveButton: some View {
        Button {
            liveMode.toggle()
            deck.setLive(liveMode)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "waveform").font(.system(size: 10, weight: .semibold))
                Text("LIVE").tracking(0.7).font(.system(size: 10, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(liveMode ? pine : ink.opacity(0.60))
            .padding(.horizontal, 8).frame(height: 22)
            .background(liveMode ? pine.opacity(0.12) : ink.opacity(0.045), in: Capsule())
            .frame(height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Live 连续生成")
        .accessibilityValue(liveMode ? "开启" : "关闭")
        .accessibilityHint("边播放边生成")
        .contextMenu {
            Button(liveMode ? "关闭 Live" : "开启 Live") {
                liveMode.toggle()
                deck.setLive(liveMode)
            }
            if liveMode && engine.flashSelected && !engine.suno.active && !usingMagenta {
                PrepareControl(deck: deck)
                if deck.playbackRequested { Text("暂停后可额外备曲") }
                else if deck.direction != Direction() { Text("清除临时调整后可用") }
            }
        }
        .iconHint(deck.canPrepareAhead || deck.preparingAhead ? "边播放边生成 · 右键备曲" : "边播放边生成", at: .bottomLeading)
    }

    private var liveStatus: String {
        #if SUITING_MAGENTA
        if usingMagenta {
            if !deck.playing { return "Magenta · 已暂停" }
            if deck.waiting { return "Magenta · 正在缓冲" }
            if deck.streaming { return "Magenta · 边听边生成" }
            return deck.generating ? "Magenta · 正在准备" : "回听中 · 稍后继续 LIVE"
        }
        #endif
        let seconds = deck.bufferedSeconds
        let duration = seconds < 60 ? "\(seconds) 秒" : "\(seconds / 60) 分 \(seconds % 60) 秒"
        let supply = seconds > 0 ? " · 已备 " + duration : ""
        if deck.preparingAhead { return "提前备曲 · 已备 " + String(deck.unheardSeconds / 60) + " / 20 分钟" }
        if deck.waiting { return "等下一首" + (deck.generating ? " · 生成中" : "") }
        if deck.repeating { return deck.generating ? "正在重听 · 新曲生成中" : "正在重听" + supply }
        if engine.starting || engine.warming { return engine.selected.shortName + " 预热中" + supply }
        if !engine.flashSelected {
            if deck.piece.viaFlash { return engine.checking ? "AI 开场" : "AI 开场 · 内置试听接播" }
            return "内置试听" + supply
        }
        return (deck.generating ? "正在生成" : "连续播放") + supply
    }

    private var directionStatus: String {
        if deck.pendingChange {
            if deck.streaming { return deck.playing ? "调整中" : "继续播放后调整" }
            if engine.suno.active && !deck.playing && !deck.generating && !deck.ready { return "播放后生成" }
            return deck.ready ? "下一首" : "准备中"
        }
        if deck.repeating { return "正在重听" }
        return deck.isFollowing ? "沿着这首听" : "本次"
    }

    private func icon(_ name: String, _ title: String, _ size: CGFloat = 18, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: name).font(.system(size: size, weight: .regular))
                .frame(width: 38, height: 38).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }

    private var transport: some View {
        VStack(spacing: 0) {
            Group {
                if let error = deck.error {
                    Text(error).foregroundStyle(.secondary)
                } else if engine.suno.active && engine.suno.issue != nil {
                    SettingsLink { Text(engine.suno.unplayed == nil ? "Suno 已暂停 · 查看设置" : "Suno 已生成 · 查看原曲") }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.suno.active && engine.serviceIssue != nil {
                    SettingsLink { Text("模型未就绪 · 查看设置") }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if let issue = engine.generationError, engine.flashSelected && !engine.suno.active {
                    SettingsLink {
                        Text(issue.contains("磁盘") ? "空间不足 · 查看设置" :
                             deck.buffering ? "等待恢复生成 · 查看设置" :
                             liveMode && deck.hasOutput ? "本机曲目接播 · 查看设置" : "生成暂停 · 查看设置")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if deck.buffering {
                    Text(deck.bufferStatus).foregroundStyle(.secondary)
                } else if deck.direction != Direction() {
                    HStack(spacing: 4) {
                        if engine.suno.active && engine.suno.remaining == 0 && !deck.generating && !deck.ready {
                            SettingsLink { Text("本轮已用完 · 线上设置") }
                        } else {
                            Button(directionStatus + " · " + deck.direction.label) { openEditor(false) }
                                .lineLimit(1).truncationMode(.tail).help(deck.direction.label)
                        }
                        Button { deck.update(Direction()) } label: {
                            Image(systemName: "xmark").font(.system(size: 10)).frame(width: 22, height: 22)
                        }.accessibilityLabel("清除本次调整").iconHint("清除本次调整", at: .topTrailing)
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if engine.suno.active {
                    let state = deck.generating ? "生成中" : deck.ready ? "已备 \(deck.buffered) 首" :
                        engine.suno.remaining == 0 ? (deck.repeating ? "本轮已完成 · 重听中" : "本轮已完成") :
                        !deck.playing ? "播放后生成" : "准备中"
                    SettingsLink { Text("Suno · " + state) }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.connected && !engine.starting, let first = engine.activeDownloads.first {
                    SettingsLink {
                        Text(engine.downloads.count > 1 ? "\(engine.downloads.count) 个模型下载中" :
                            "下载 \(first.shortName) · \(Int(engine.progress(for: first) * 100))%")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.connected && !engine.starting && (engine.downloadError != nil || !engine.pending.isEmpty) {
                    SettingsLink { Text(engine.downloadError != nil ? "下载受阻 · 查看设置" : "下载已暂停 · 查看设置") }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                } else if liveMode {
                    Text(liveStatus).foregroundStyle(.secondary)
                } else if deck.repeating {
                    Text("正在重听").foregroundStyle(.secondary)
                } else if engine.starting {
                    Text("正在启动 " + engine.selected.shortName).foregroundStyle(.secondary)
                } else if deck.waiting || (engine.connected && !deck.hasOutput) {
                    Text("正在准备下一首").foregroundStyle(.secondary)
                } else if deck.piece.viaFlash && !engine.flashSelected && !engine.checking {
                    Text("AI 开场 · 内置试听接播").foregroundStyle(.secondary)
                } else if !deck.piece.viaFlash && !engine.checking {
                    Text(engine.connected ? "下一首 · " + engine.selected.shortName : "内置试听").foregroundStyle(.secondary)
                } else { Color.clear }
            }.font(.system(size: 11)).frame(height: 23)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(ink.opacity(0.13))
                    Capsule().fill(ink.opacity(0.86)).frame(width: geo.size.width * (deck.buffering ? deck.bufferProgress : deck.progress))
                }.frame(height: 2).frame(height: 20).contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { deck.seek($0.location.x / geo.size.width) })
                    .allowsHitTesting(!deck.streaming && !deck.buffering)
                    .accessibilityElement().accessibilityLabel(deck.buffering ? "LIVE 缓冲" : deck.streaming ? "当前 LIVE 片段进度" : "进度")
                    .accessibilityValue(deck.buffering ? deck.bufferStatus : "\(Int(deck.progress * 100))%")
                    .accessibilityAdjustableAction { d in deck.seek(deck.progress + (d == .increment ? 0.05 : -0.05)) }
            }.frame(width: 216, height: 20)
            HStack(spacing: 0) {
                icon("clock.arrow.circlepath", "最近听过和喜欢", 15) { ui.library = true }
                    .foregroundStyle(.secondary)
                    .iconHint("最近听过和喜欢", at: .topLeading)
                    .popover(isPresented: $ui.library, arrowEdge: .bottom) { recent }
                Spacer()
                icon(deck.isFavorite ? "heart.fill" : "heart", deck.isFavorite ? "取消喜欢" : "喜欢", 16) { deck.like() }
                    .foregroundStyle(deck.isFavorite ? Color(red: 0.84, green: 0.34, blue: 0.23) : ink)
                    .contextMenu {
                        Button("沿着这首听") { deck.follow(deck.piece) }.disabled(!deck.canFollow(deck.piece))
                    }
                    .iconHint(deck.isFavorite ? "取消喜欢" : deck.streaming ? "喜欢并保存当前片段" : "喜欢这首歌")
                Spacer()
                Button { deck.toggle() } label: {
                    Image(systemName: deck.playbackRequested ? "pause.fill" : "play.fill")
                        .font(.system(size: 16)).foregroundStyle(paper)
                        .frame(width: 44, height: 44).background(ink, in: Circle())
                }.buttonStyle(.plain).keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(playLabel)
                    .iconHint(playLabel)
                Spacer()
                icon("forward.end.fill", "下一首", 16) { deck.advance() }
                    .iconHint("下一首  ⌘→")
                    .disabled(deck.buffering)
                Spacer()
                icon("mic", "用语音调整后面的音乐 · ⌘L 打字", 18) { openEditor(true) }
                    .contextMenu { Button("用文字调整…") { openEditor(false) } }
                    .accessibilityHint("给音乐加上你的养料")
                    .iconHint("给音乐加上你的养料", at: .topTrailing)
            }.frame(height: 54).padding(.top, 4)
        }
    }

    private var playLabel: String {
        if deck.error != nil { return "重试播放" }
        if deck.buffering && deck.playbackRequested { return "取消自动续播" }
        return deck.playing ? "暂停" : "播放"
    }

    private var recent: some View {
        RecentSongsView(deck: deck, favorites: $ui.favorites, pine: pine) { ui.library = false }
    }

    private var editor: some View {
        VStack(spacing: 3) {
            Text(status).font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.85)
                .foregroundStyle(voice.listening ? Color.orange : .secondary)
            HStack(spacing: 0) {
                icon(voice.listening ? "stop.fill" : "mic", voice.listening ? "停止收音" : "重新说", 16) {
                    if voice.listening { voice.stop() } else { listen() }
                }.foregroundStyle(voice.listening ? Color.orange : ink).disabled(voice.busy)
                    .iconHint(voice.busy ? "正在准备麦克风" : voice.listening ? "停止收音" : "给音乐加上你的养料",
                              at: .topLeading)
                TextField("多加一些钢琴，舒缓一点", text: Binding(
                    get: { ui.draft },
                    set: { value in
                        voice.stop()
                        ui.draft = String(value.prefix(100))
                    }))
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($focus)
                    .onSubmit { apply() }.accessibilityLabel("调整后续音乐")
                icon("arrow.up.circle.fill", deck.streaming ? "调整接下来的音乐" : "从下一首应用", 26) { apply() }.disabled(revision == nil)
                    .iconHint(revision == nil ? "先说出或输入想要的变化" : deck.streaming ? "调整接下来的音乐" : "从下一首开始调整", at: .topTrailing)
            }.padding(.horizontal, 3).frame(height: 42).background(ink.opacity(0.055), in: Capsule())
            Button("取消") { closeEditor() }.buttonStyle(.plain).font(.system(size: 12))
                .foregroundStyle(.secondary).padding(.top, 3)
        }
    }

    private func openEditor(_ record: Bool) {
        ui.draft = ""
        ui.composing = true
        if record { listen() } else { focus = true }
    }
    private func listen() {
        ui.draft = ""
        voice.start { words in ui.draft = String(words.prefix(100)) }
    }
    private func apply() {
        guard let revision else { return }
        deck.update(revision, note: ui.draft)
        closeEditor()
    }
    private func closeEditor() {
        voice.cancel()
        deck.setRecording(false)
        ui.draft = ""
        ui.composing = false
    }
}
