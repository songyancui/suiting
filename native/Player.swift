import SwiftUI
import Combine

@main
struct SuitingPreview: App {
    @NSApplicationDelegateAdaptor(PlayerLifetime.self) private var lifetime
    @StateObject private var engine = GeneratorStore()
    @StateObject private var deck = Deck()
    @StateObject private var ui = PlayerUI()
    @Environment(\.openWindow) private var openWindow
    var body: some Scene {
        Window("随听", id: "player") { PlayerView(engine: engine, deck: deck, ui: ui, lifetime: lifetime) }
            .windowStyle(.hiddenTitleBar)
            .windowResizability(.contentSize)
            .defaultPosition(.center)
            .commands {
                CommandMenu("随听") {
                    Button("下一首") { deck.advance() }
                        .keyboardShortcut(.rightArrow, modifiers: .command).disabled(!deck.hasOutput)
                    Button(deck.favoriteAction) { deck.like() }
                        .keyboardShortcut("d", modifiers: .command).disabled(!deck.hasOutput || deck.partialPlayback)
                    Button("我的收藏") { ui.showFavorites(openWindow) }
                        .keyboardShortcut("f", modifiers: [.command, .shift]).disabled(ui.composing)
                    if deck.playingFavorites {
                        Button("返回随听") { deck.leaveFavorites() }
                    }
                    Button("沿着这首听") { deck.follow(deck.piece) }
                        .keyboardShortcut("s", modifiers: [.command, .shift])
                        .disabled(deck.playingFavorites || !deck.hasOutput || !deck.canFollow(deck.piece))
                    Divider()
                    Button("用文字调整后续音乐…") {
                        NotificationCenter.default.post(name: .writeDirection, object: nil)
                    }.keyboardShortcut("l", modifiers: .command).disabled(deck.playingFavorites || ui.library)
                }
            }
        MenuBarExtra("随听", systemImage: "waveform") {
            QuickControls(deck: deck, ui: ui)
        }
        Settings { GeneratorSettings(engine: engine, deck: deck) }
            .windowResizability(.contentSize)
    }
}

// SwiftUI owns the window delegate. Keep the same player alive through a
// close decision and route all ordinary Quit commands through AppKit.
@MainActor private final class PlayerLifetime: NSObject, NSApplicationDelegate {
    private weak var player: Deck?
    private var deciding = false
    private var quitting = false

    func attach(_ deck: Deck) -> Bool {
        guard !quitting, player !== deck else { return false }
        player = deck
        return true
    }

    private func closePlayer() {
        player?.close()
        player = nil
    }

    private func mayDiscard(_ deck: Deck, action: String) -> Bool {
        let count = deck.unsavedFavoriteCount
        guard count > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "要放弃待保存的收藏并\(action)吗？"
        alert.informativeText = "刚才有 \(count) 首待保存。已保存的收藏会保留，只会放弃确认时仍未保存的录音。"
        alert.addButton(withTitle: "保留随听")
        alert.addButton(withTitle: "放弃未保存并\(action)").hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !deciding else { return .terminateCancel }
        if !quitting, let player {
            deciding = true
            defer { deciding = false }
            guard mayDiscard(player, action: "退出") else { return .terminateCancel }
        }
        quitting = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        quitting = true
        closePlayer()
    }

    func windowClosing(reopen: @escaping @MainActor () -> Void) {
        guard let player, !quitting, !deciding else { return }
        guard player.unsavedFavoriteCount > 0 else { closePlayer(); return }
        deciding = true
        // willClose cannot veto a close. Wait for SwiftUI to finish removing
        // the scene, then recheck the count in case the master just arrived.
        DispatchQueue.main.async { [self] in
            defer { deciding = false }
            guard !quitting, self.player === player else { return }
            if mayDiscard(player, action: "关闭窗口") { closePlayer() }
            else { reopen() }
        }
    }
}

private extension Deck {
    var favoriteAction: String {
        if favoritePending { return "取消待保存的收藏" }
        if waitingForFavoriteSpace(piece) { return "重试保存收藏" }
        return isFavorite ? "取消喜欢" : "喜欢并收藏"
    }

    var favoriteHint: String {
        if partialPlayback { return "未生成完整，无法收藏" }
        if !hasOutput { return "播放后可收藏" }
        if favoritePending { return "待保存 · 点按取消" }
        if waitingForFavoriteSpace(piece) { return "尚未落盘 · 点按重试，右键查看收藏" }
        if isFavorite { return "取消喜欢 · 右键看收藏" }
        if previewing { return "喜欢 · 生成完成后保存整首" }
        if streaming { return "喜欢并保存当前片段" }
        return piece.sunoID != nil ? "喜欢并收藏 Suno 链接" : "喜欢并保存 · 右键看收藏"
    }

    var favoritePlaybackStatus: String {
        playbackRequested ? "我的收藏 · 离线播放" : "我的收藏 · 已暂停"
    }

    var storageStatus: String? {
        if storageHold == .unavailable { return "暂时无法读取磁盘空间" }
        guard let missing = storageDeficitMB else { return nil }
        if !playbackRequested { return "已暂停 · 备曲还差 \(missing) MB" }
        if playingEditBuffer && hasOutput && !waiting {
            let playback = repeating ? "正在重听" : "备曲接播中"
            return "\(playback) · 还差 \(missing) MB"
        }
        if hasOutput { return "腾出 \(missing) MB 后自动备曲" }
        return live ? "还差 \(missing) MB · 备满 \(Deck.resumeSeconds) 秒续播" : "还差 \(missing) MB · 备好后续播"
    }

    var bufferProgress: Double {
        min(1, Double(resumeBuffer) / Double(Deck.resumeSeconds))
    }

    var bufferStatus: String {
        if let storageStatus { return storageStatus }
        if !playbackRequested {
            return resumeBuffer >= Deck.resumeSeconds ? "已暂停 · 可继续播放" : "已暂停 · 正在备曲"
        }
        let prefix = resumeBuffer > 0 ? "已备 \(resumeBuffer) 秒" : (generating ? "正在生成" : "等待下一首")
        return prefix + " · 备满 \(Deck.resumeSeconds) 秒自动续播"
    }
}

private struct QuickControls: View {
    @ObservedObject var deck: Deck
    @ObservedObject var ui: PlayerUI
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        if deck.playingFavorites { Text(deck.favoritePlaybackStatus) }
        if !deck.playingFavorites && (deck.buffering || (deck.waiting && !deck.hasOutput && deck.storageStatus != nil)) {
            Text(deck.bufferStatus)
            Button(deck.playbackRequested ? "取消自动续播" : "播放") { deck.toggle() }
            if deck.hasOutput { Button("下一首") { deck.advance() } }
            Divider()
        } else if deck.hasOutput {
            Text(deck.piece.title)
            Button(deck.playing ? "暂停" : "播放") { deck.toggle() }
            Button("下一首") { deck.advance() }
            Button(deck.favoriteAction) { deck.like() }
                .disabled(deck.partialPlayback)
            if !deck.playingFavorites {
                Button("沿着这首听") { deck.follow(deck.piece) }.disabled(!deck.canFollow(deck.piece))
                if deck.preparingAhead || deck.canPrepareAhead { PrepareControl(deck: deck) }
            }
            Divider()
        }
        Button("我的收藏") { ui.showFavorites(openWindow) }.disabled(ui.composing)
        if deck.playingFavorites { Button("返回随听") { deck.leaveFavorites() } }
        Button("打开随听") { ui.showPlayer(openWindow) }
        Button("退出随听") { NSApp.terminate(nil) }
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
    @Published var temporary = false
    @Published var confirmClear = false
    @Published var library = false
    @Published var favorites = false

    @MainActor func showPlayer(_ openWindow: OpenWindowAction) {
        NSApp.unhide(nil)
        if let window = NSApp.windows.first(where: { $0.title == "随听" && ($0.isVisible || $0.isMiniaturized) }) {
            window.deminiaturize(nil)
            window.makeKeyAndOrderFront(nil)
        } else { openWindow(id: "player") }
        NSApp.activate()
    }

    @MainActor func showFavorites(_ openWindow: OpenWindowAction? = nil) {
        guard !composing else { return }
        if let openWindow { showPlayer(openWindow) }
        favorites = true
        library = true
    }
}

private struct PlayerView: View {
    @ObservedObject var engine: GeneratorStore
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var deck: Deck
    @StateObject private var voice = VoiceInput()
    @ObservedObject var ui: PlayerUI
    let lifetime: PlayerLifetime
    @AppStorage("livePlayback") private var liveMode = false
    @FocusState private var focus: Bool
    private let beat = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()
    private var paper: Color { scheme == .dark ? Color(red: 0.12, green: 0.125, blue: 0.12) : Color(red: 1, green: 0.996, blue: 0.984) }
    private var ink: Color { scheme == .dark ? Color(white: 0.95) : Color(white: 0.14) }
    private var pine: Color { scheme == .dark ? Color(red: 0.57, green: 0.85, blue: 0.73) : Color(red: 0.125, green: 0.42, blue: 0.35) }
    #if SUITING_MAGENTA
    private var usingMagenta: Bool { engine.magenta != nil && !engine.suno.active }
    private var vocalRequest: Bool {
        usingMagenta && Direction().adjustFlash(voice.draft.submission ?? "").asksForVocals
    }
    #else
    private var usingMagenta: Bool { false }
    private var vocalRequest: Bool { false }
    #endif
    private var instruction: MusicInstruction { MusicInstruction(voice.draft.submission ?? "") }
    private var scope: MusicInstruction.Scope {
        let stated = instruction.scope
        if !deck.remembersHistory || stated == .session || instruction.styleChange?.action == .avoidPlaying { return .session }
        if stated == .preference { return .preference }
        if deck.piece.direction.sessionOnly, Direction.currentEdit(instruction.text) != nil { return .session }
        return deck.direction.sessionOnly ? .session : .automatic
    }
    private var memoryCommand: String? {
        voice.draft.submission.flatMap(MusicInstruction.memoryCommandStatus)
    }
    private var recordingFeedback: Deck.RecordingFeedback? {
        voice.draft.submission.flatMap { deck.recordingFeedback($0, temporary: ui.temporary) }
    }
    private var cancellingSingle: Bool {
        guard deck.onlyNextTrack, let text = voice.draft.submission else { return false }
        return MusicInstruction.cancelsSingleTrack(text) ||
            (deck.direction.lyricSheet != nil && MusicInstruction.cancelsReprise(text))
    }
    private var singleTrack: Bool {
        guard let text = recordingFeedback?.edit?.text ?? voice.draft.submission,
              !MusicInstruction.cancelsSingleTrack(text) else { return false }
        return deck.targetsSingleTrack(text)
    }
    private var afterSingle: String {
        guard let text = recordingFeedback?.edit?.text ?? voice.draft.submission else { return "之后照旧" }
        let next = MusicInstruction.singleTrack(text) == nil ? deck.plannedAfterSingle : MusicInstruction(text).afterSingle
        return next.map { "之后" + $0 } ?? "之后照旧"
    }
    private var changedReference: Bool {
        voice.draft.referenceID != deck.piece.id &&
            (recordingFeedback != nil || instruction.styleChange?.action == .avoidPlaying ||
                instruction.currentAdjustment != nil || instruction.lyricEdit != nil ||
                deck.referencesAutomaticSinger(instruction))
    }
    private var revision: Direction? {
        guard let text = voice.draft.submission, !vocalRequest, !changedReference else { return nil }
        return deck.editorRevision(text, useGenerator: engine.flashSelected || engine.suno.active,
                                   temporary: ui.temporary, sessionOnly: scope == .session)
    }
    private var sendHint: String {
        if let memoryCommand { return memoryCommand }
        if cancellingSingle { return "取消单次调整，恢复之前的安排" }
        if revision?.isHumming == true {
            return "本机试用 · 用 Mmm 音节请求无词哼唱，模型仍可能唱出字音"
        }
        if let delivery = revision?.lyricDelivery {
            let form = delivery == .continuous ? "把原词四句合成一段" : "保留原词和分段"
            return form + "，仅重唱下一首，不改动原录音"
        }
        if let feedback = recordingFeedback {
            guard let edit = feedback.edit else { return feedback.hint }
            let change = edit.value.label.isEmpty ? "恢复默认" : edit.value.label
            if singleTrack { return feedback.hint + "，仅下一首调整为" + change + "，" + afterSingle }
            return feedback.hint + "，下一首" + (edit.temporary ? "仅本次调整为" : "并记住偏好") + change
        }
        if let comment = instruction.mixFeedback, let keep = comment.keep, revision != nil {
            let save = deck.remembersHistory && instruction.mixed != nil && !ui.temporary
            let scope = singleTrack ? "仅下一首" : "从下一首开始"
            return save ? "只记住对\(keep)的偏好，其他调整仅本次" : "\(scope)沿用这首的\(keep)，当前歌曲继续播放"
        }
        if singleTrack { return "只改下一首，" + afterSingle }
        if engine.flashSelected && !engine.suno.active && !deck.streaming {
            return "新曲生成后接着播，来不及时先听已有备曲"
        }
        return deck.streaming ? "调整接下来的音乐" : "从下一首开始调整"
    }
    private var status: String {
        if voice.busy { return "正在准备麦克风…" }
        if voice.listening { return "正在听…  停顿后核对文字再发送" }
        if voice.draft.awaitingFinal { return "正在核对最后几个字…" }
        if voice.draft.tooLong { return "已输入 \(voice.draft.text.count) 字，请精简至 \(MusicDraft.limit) 字" }
        if voice.draft.needsReview { return "识别未完成，请修改或点勾确认文字" }
        if changedReference, voice.draft.submission != nil { return "已切歌，请清空后重输或再说一次" }
        if let error = voice.errorMessage { return error }
        if voice.draft.submission == nil { return "说出或输入想要的变化" }
        if let memoryCommand { return memoryCommand }
        if cancellingSingle { return "取消单次调整，恢复之前的安排" }
        if let feedback = recordingFeedback {
            guard let edit = feedback.edit else { return feedback.hint }
            let action = feedback.rule == .allow ? "恢复这首" : feedback.rule == .remember ? "以后避开这首" : "本次避开这首"
            if let delivery = edit.value.lyricDelivery {
                return "本次避开这版 · 下一首" + delivery.rawValue
            }
            let change = edit.value.label.isEmpty ? "恢复默认" : edit.value.label
            if singleTrack { return action + " · 仅下一首 " + change }
            return action + (edit.temporary ? " · 下一首 " : " · 记住 ") + change
        }
        #if SUITING_MAGENTA
        if vocalRequest { return "Magenta 生成纯音乐，想听人声请切换到 Flash" }
        #endif
        guard let revision else {
            if instruction.mixFeedback?.issue != nil, let text = voice.draft.submission {
                if text.contains("上一首") || text.contains("刚才那首") { return "请先回听那首，再说想怎么调整" }
                if text.contains("记住") { return "请单独说想长期记住的配器" }
                if text.contains("鼓") { return "请单独说想怎么调，如「鼓点轻一点」" }
                return "请单独说想调整的声部和变化"
            }
            if let text = voice.draft.submission, let issue = deck.revisionIssue(text) { return issue }
            if Direction.onlyRoleEdits(instruction.text) { return "配器没有变化，可以指定主奏或伴奏乐器" }
            return "可以调整钢琴多少和节奏快慢"
        }
        if revision.isHumming {
            return (singleTrack ? "仅下一首" : "本次收听") + " · 无词哼唱（试用）"
        }
        if let comment = instruction.mixFeedback {
            let keep = comment.keep.map { "保留" + $0 } ?? "沿用这首"
            let change = comment.edits.isEmpty ? keep : keep + "，" + comment.edits
            return (singleTrack ? "仅下一首 · " : "接下来 · ") + change
        }
        if let drum = Direction.DrumPart.parse(instruction.text), instruction.mixed == nil {
            return (singleTrack ? "仅下一首 · " : "接下来 · ") + drum.cue
        }
        if singleTrack { return "仅下一首 · " + revision.label }
        if engine.flashSelected, !engine.suno.active, let change = instruction.styleChange {
            if change.action == .cancel, revision == deck.direction { return "保留当前曲风和备曲" }
            let styles = MusicTrait.learnable(from: revision.request).filter { $0.group == "style" }
            if styles.count == 1, let style = styles.first {
                let prefix = change.action == .previous ? "下一首 · 换回" : "下一首 · "
                return prefix + style.title + (revision.targetBPM.map { " · \($0) BPM" } ?? "")
            }
        }
        let localEdit = engine.flashSelected && !engine.suno.active
        return (deck.streaming || localEdit ? "接下来 · " : "下一首 · ") + (revision.label.isEmpty ? "恢复默认" : revision.label)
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
        .overlay(alignment: .topLeading) {
            Group {
                if deck.playingFavorites { returnButton } else { liveButton }
            }.padding(.leading, 13)
        }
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
            guard lifetime.attach(deck) else { return }
            #if SILENT_UI_TEST
            deck.toggle()
            #endif
            await deck.open(engine, live: liveMode)
            deck.setLive(liveMode)
        }
        .onDisappear {
            ui.library = false
            ui.composing = false
            voice.cancel()
        }
        .sheet(isPresented: Binding(get: { engine.choosing }, set: { if !$0 { engine.skipChoice() } })) {
            ModelPicker(engine: engine)
        }
        .sheet(item: $deck.webSong) { song in
            SunoWebPlayer(id: song.id, title: song.title) { deck.webSong = nil }
        }
        .alert("收藏", isPresented: Binding(get: { deck.favoriteIssue != nil },
                                         set: { if !$0 { deck.favoriteIssue = nil } })) {
            if deck.nextFavoriteRetry != nil && !ui.composing {
                Button("查看待保存") { ui.showFavorites() }
            }
            Button("知道了") { deck.favoriteIssue = nil }
        } message: { Text(deck.favoriteIssue ?? "") }
        .alert("清空听歌记忆？", isPresented: $ui.confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空记忆", role: .destructive) {
                guard let text = voice.draft.submission, MusicInstruction.clearsMemory(text) else { return }
                deck.update(deck.direction, note: text)
                closeEditor()
            }
        } message: {
            Text(deck.memoryClearNotice)
        }
        .onReceive(beat) { _ in deck.tick() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            deck.recheckStorage()
        }
        .onChange(of: liveMode) { _, enabled in deck.setLive(enabled) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willCloseNotification)) { note in
            if (note.object as? NSWindow)?.title == "随听" {
                if voice.listening { deck.setRecording(false) }
                voice.cancel()
                lifetime.windowClosing { [ui, openWindow] in ui.showPlayer(openWindow) }
            }
        }
        .onChange(of: voice.listening) { _, recording in
            deck.setRecording(recording)
            if !recording && ui.composing { focus = true }
        }
        .onChange(of: voice.errorMessage) { _, msg in if msg != nil { focus = true } }
        .onExitCommand { if ui.composing { closeEditor() } }
        .onReceive(NotificationCenter.default.publisher(for: .writeDirection)) { _ in
            guard !deck.playingFavorites, !ui.library else { return }
            if !ui.composing { openEditor(false) }
            else { voice.stop(); focus = true }
        }
    }

    private var returnButton: some View {
        Button { deck.leaveFavorites() } label: {
            Label("返回随听", systemImage: "chevron.left")
                .font(.system(size: 11, weight: .medium)).foregroundStyle(pine)
                .padding(.horizontal, 8).frame(height: 22)
                .background(pine.opacity(0.10), in: Capsule())
                .frame(height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("退出收藏播放，返回随听")
        .iconHint("退出收藏播放", at: .bottomLeading)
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
                Divider()
                Text("已备 \(deck.bufferedSeconds) 秒 · 备满 \(Deck.resumeSeconds) 秒续播")
                if let speed = deck.timing.secondsPerMinute {
                    Text("最近每分钟约生成 \(speed) 秒音乐")
                }
                if deck.timing.waitCount > 0 {
                    let wait = deck.liveWaits
                    Text("等曲共 \(Int(wait.total.rounded())) 秒 · 最长 \(Int(wait.longest.rounded())) 秒")
                }
                Divider()
                PrepareControl(deck: deck)
                if !deck.preparingAhead {
                    if deck.direction != Direction() { Text("清除临时调整后可用") }
                    else if let free = engine.generationFreeBytes {
                        if free < Deck.preparationReserve {
                            Text("额外备曲需 2 GB · 还差 \((Deck.preparationReserve - max(0, free) + 999_999) / 1_000_000) MB")
                        } else if deck.playbackRequested { Text("暂停后可额外备曲") }
                    } else { Text("暂时无法读取歌曲所在磁盘的可用空间") }
                }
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
        if deck.previewing { return "边听边生成 · 完成后可拖动" }
        if deck.partialPlayback { return "这首未生成完整 · 播放剩余片段" }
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
        if deck.onlyNextTrack { return "仅下一首" }
        if deck.pendingChange {
            if deck.streaming { return deck.playing ? "调整中" : "继续播放后调整" }
            if engine.suno.active && !deck.playing && !deck.generating && !deck.ready { return "播放后生成" }
            if deck.playingEditBuffer && deck.hasOutput && !deck.waiting && !deck.ready {
                return deck.repeating ? "重听中，新曲准备中" : "备曲接播中"
            }
            return deck.ready ? "下一首" : "准备中"
        }
        if deck.repeating { return "正在重听" }
        if deck.direction.sessionOnly { return "仅本次" }
        return deck.isFollowing ? "沿着这首听" : "本次"
    }

    private func icon(_ name: String, _ title: String, _ size: CGFloat = 18, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: name).font(.system(size: size, weight: .regular))
                .frame(width: 38, height: 38).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityLabel(title)
    }

    private func openDownloads() {
        engine.showDownloads = true
        openSettings()
    }

    private var resetDirectionButton: some View {
        let clear = deck.onlyNextTrack ? "取消单次调整，之后照旧" : "清除本次调整"
        return Button {
            if deck.onlyNextTrack { deck.cancelSingleTrack() }
            else { deck.update(Direction()) }
        } label: {
            Image(systemName: "xmark").font(.system(size: 10)).frame(width: 22, height: 22)
        }.accessibilityLabel(clear).iconHint(clear, at: .topTrailing)
    }

    private var favoriteButton: some View {
        let pending = deck.favoritePending || deck.waitingForFavoriteSpace(deck.piece)
        let saved = deck.isFavorite && !pending
        let heart = Color(red: 0.84, green: 0.34, blue: 0.23)
        return icon(saved ? "heart.fill" : "heart", deck.favoriteAction, 16) { deck.like() }
            .foregroundStyle(saved || pending ? heart : ink)
            .overlay(alignment: .bottomTrailing) {
                if pending {
                    Image(systemName: "clock.fill")
                        .font(.system(size: 10)).foregroundStyle(heart)
                        .padding(1).background(paper, in: Circle()).padding(6)
                        .accessibilityHidden(true).allowsHitTesting(false)
                }
            }
            .disabled(!deck.hasOutput || deck.partialPlayback)
            .accessibilityHint(deck.favoriteHint)
            .contextMenu {
                Button("我的收藏") { ui.showFavorites() }
                if !deck.playingFavorites {
                    Button("沿着这首听") { deck.follow(deck.piece) }.disabled(!deck.canFollow(deck.piece))
                }
            }
            .iconHint(deck.favoriteHint)
    }

    private var transport: some View {
        VStack(spacing: 0) {
            Group {
                if let error = deck.error {
                    Text(error).foregroundStyle(.secondary)
                } else if let notice = deck.favoriteNotice {
                    Text(notice).foregroundStyle(pine).lineLimit(1).minimumScaleFactor(0.9).help(notice)
                } else if deck.playingFavorites {
                    Text(deck.favoritePlaybackStatus).foregroundStyle(pine)
                } else if deck.favoritePending {
                    Text("待保存 · 生成完自动收藏整首").foregroundStyle(pine)
                } else if engine.suno.active && engine.suno.issue != nil {
                    SettingsLink { Text(engine.suno.unplayed == nil ? "Suno 已暂停 · 查看设置" : "Suno 已生成 · 查看原曲") }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.suno.active && engine.serviceIssue != nil {
                    Button("模型未就绪 · 查看设置", action: openDownloads).buttonStyle(.plain).foregroundStyle(.secondary)
                } else if let issue = engine.generationError, engine.flashSelected && !engine.suno.active {
                    HStack(spacing: 2) {
                        let status = deck.storageStatus ?? (issue.contains("磁盘") ? "空间不足" :
                            deck.buffering ? "等待恢复生成" : liveMode && deck.hasOutput ? "本机曲目接播" : "生成暂停")
                        Button(status + " · 查看设置", action: openDownloads)
                            .lineLimit(1).minimumScaleFactor(0.9).help(issue)
                        if deck.storageHold != nil && deck.direction != Direction() { resetDirectionButton }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if deck.buffering {
                    HStack(spacing: 2) {
                        Text(deck.bufferStatus).lineLimit(1).minimumScaleFactor(0.9)
                        if deck.direction != Direction() { resetDirectionButton }
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if deck.direction != Direction() {
                    HStack(spacing: 4) {
                        if engine.suno.active && engine.suno.remaining == 0 && !deck.generating && !deck.ready {
                            SettingsLink { Text("本轮已用完 · 线上设置") }
                        } else {
                            Button(directionStatus + " · " + deck.direction.label) { openEditor(false) }
                                .lineLimit(1).truncationMode(.tail).help(deck.direction.label)
                        }
                        resetDirectionButton
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if engine.suno.active {
                    let state = deck.generating ? "生成中" : deck.ready ? "已备 \(deck.buffered) 首" :
                        engine.suno.remaining == 0 ? (deck.repeating ? "本轮已完成 · 重听中" : "本轮已完成") :
                        !deck.playing ? "播放后生成" : "准备中"
                    SettingsLink { Text("Suno · " + state) }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.connected && !engine.starting, let first = engine.activeDownloads.first,
                          let transfer = engine.transferLabel(first) {
                    Button(action: openDownloads) {
                        Text(engine.downloads.count > 1 ? "\(engine.downloads.count) 个模型下载中" :
                            "\(first.shortName) · \(transfer.compact)")
                    }.buttonStyle(.plain).foregroundStyle(.secondary)
                } else if !engine.connected && !engine.starting && (engine.downloadError != nil || !engine.pending.isEmpty) {
                    Button(action: openDownloads) { Text(engine.downloadError != nil ? "下载受阻 · 查看设置" : "下载已暂停 · 查看设置") }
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
                    .allowsHitTesting(!deck.streaming && !deck.buffering && !deck.previewing && !deck.partialPlayback)
                    .accessibilityElement().accessibilityLabel(deck.buffering ? (deck.live ? "LIVE 缓冲" : "播放缓冲") : deck.streaming ? "当前 LIVE 片段进度" : "进度")
                    .accessibilityValue(deck.buffering ? deck.bufferStatus : deck.progressDescription)
                    .accessibilityAdjustableAction { d in deck.seek(deck.progress + (d == .increment ? 0.05 : -0.05)) }
            }.frame(width: 216, height: 20)
                .help(deck.buffering ? deck.bufferStatus : deck.progressDescription)
            HStack(spacing: 0) {
                icon("clock.arrow.circlepath", "最近听过和我的收藏", 15) {
                    ui.favorites = false
                    ui.library = true
                }
                .foregroundStyle(.secondary)
                .iconHint("最近听过 · 我的收藏 ⇧⌘F", at: .topLeading)
                .popover(isPresented: $ui.library, arrowEdge: .bottom) { recent }
                Spacer()
                favoriteButton
                Spacer()
                Button { deck.toggle() } label: {
                    Image(systemName: deck.playbackRequested ? "pause.fill" : "play.fill")
                        .font(.system(size: 16)).foregroundStyle(paper)
                        .frame(width: 44, height: 44).background(ink, in: Circle())
                }.buttonStyle(.plain).keyboardShortcut(.space, modifiers: [])
                    .accessibilityLabel(playLabel)
                    .iconHint(playLabel)
                Spacer()
                let current = deck.piece
                let localAudio = !deck.playingFavorites && current.viaFlash && current.sunoID == nil && !engine.suno.active
                icon("forward.end.fill", "下一首", 16) { deck.advance() }
                    .contextMenu {
                        if localAudio && deck.hasOutput && !deck.waiting {
                            if !deck.partialPlayback {
                                Button("录音有问题，跳过这版") {
                                    deck.reportAudioIssue(for: current.id, previous: false)
                                }
                            }
                            if deck.canCorrectPrevious {
                                Button("上一首有问题，不算偏好") {
                                    deck.reportAudioIssue(for: current.id, previous: true)
                                }
                            }
                        }
                    }
                    .iconHint(localAudio ? "下一首  ⌘→ · 右键反馈录音问题" : "下一首  ⌘→")
                    .disabled(deck.waiting && !deck.hasOutput)
                Spacer()
                if deck.playingFavorites {
                    icon("music.note.list", "我的收藏", 17) { ui.showFavorites() }
                        .foregroundStyle(pine)
                        .iconHint("我的收藏 ⇧⌘F", at: .topTrailing)
                } else {
                    microphoneButton
                }
            }.frame(height: 54).padding(.top, 4)
        }
    }

    private var microphoneButton: some View {
        icon("mic", "用语音调整后面的音乐 · ⌘L 打字", 18) { openEditor(true) }
            .contextMenu {
                Button("用文字调整…") { openEditor(false) }
                if engine.flashSelected && !engine.suno.active {
                    Menu("试试这些指令") {
                        example("80 BPM，4/4 拍，降 B 大调")
                        example("钢琴主奏，大提琴伴奏，纯音乐")
                        example("今晚只在副歌把钢琴换成吉他")
                        if engine.client?.supportsLiveSampler == true {
                            example("钢琴主奏，鼓点清楚但别抢拍，纯音乐")
                            example("歌词只唱一遍，唱完留给乐器")
                            Divider()
                            example("变化丰富一点，少重复")
                            example("记住我喜欢旋律稳定一点")
                            example("先写谱，种子 42，音乐温度 0.9")
                            example("重置生成参数")
                        }
                    }
                }
            }
            .accessibilityHint("给音乐加上你的养料")
            .iconHint("给音乐加上你的养料", at: .topTrailing)
    }

    private var playLabel: String {
        if deck.error != nil { return "重试播放" }
        if (deck.buffering || (deck.waiting && !deck.hasOutput)) && deck.playbackRequested { return "取消自动续播" }
        return deck.playing ? "暂停" : "播放"
    }

    private var recent: some View {
        RecentSongsView(deck: deck, favorites: $ui.favorites, pine: pine) { ui.library = false }
    }

    private var editor: some View {
        VStack(spacing: 3) {
            Text(status).font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.85).help(status)
                .foregroundStyle(voice.listening || voice.draft.tooLong ? Color.orange : .secondary)
            HStack(spacing: 0) {
                icon(voice.listening ? "stop.fill" : "mic", voice.listening ? "停止收音" : "重新说", 16) {
                    if voice.listening { voice.stop() } else { voice.start(referenceID: deck.piece.id) }
                }.foregroundStyle(voice.listening ? Color.orange : ink).disabled(voice.busy || voice.draft.awaitingFinal)
                    .iconHint(voice.busy || voice.draft.awaitingFinal ? status : voice.listening ? "停止收音" : "给音乐加上你的养料",
                              at: .topLeading)
                TextField("多加一些钢琴，舒缓一点", text: Binding(
                    get: { voice.draft.text },
                    set: { voice.edit($0, referenceID: deck.piece.id) }))
                    .textFieldStyle(.plain).font(.system(size: 14)).focused($focus)
                    .onSubmit { apply() }.accessibilityLabel("调整后续音乐")
                if voice.draft.session == nil, voice.draft.needsReview, !voice.draft.tooLong {
                    icon("checkmark.circle", "确认识别文字，暂不发送", 26) {
                        voice.edit(voice.draft.text, referenceID: deck.piece.id)
                        focus = true
                    }.iconHint("确认文字，暂不发送", at: .topTrailing)
                } else {
                    icon("arrow.up.circle.fill", sendHint, 26) { apply() }.disabled(revision == nil)
                        .iconHint(revision == nil ? status : sendHint, at: .topTrailing)
                }
            }.padding(.horizontal, 3).frame(height: 42).background(ink.opacity(0.055), in: Capsule())
            HStack(spacing: 16) {
                if memoryCommand != nil {
                    Text("听歌记忆").foregroundStyle(pine)
                } else if let feedback = recordingFeedback {
                    if feedback.canLimitToSession {
                        Button { ui.temporary.toggle() } label: {
                            Label(feedback.edit == nil ? "仅本次" : "全部仅本次",
                                  systemImage: ui.temporary ? "checkmark.circle.fill" : "circle")
                        }
                        .foregroundStyle(ui.temporary ? pine : Color.secondary)
                        .help("勾选后只在本次收听中生效，不写入画像。")
                    } else if feedback.edit != nil {
                        Text(feedback.scopeLabel).foregroundStyle(pine).help(sendHint)
                    } else {
                        Text(feedback.rule == .previousQuality ? "只纠正上一首" :
                            (feedback.rule == .avoid || feedback.rule == .quality ? "仅本次 · 只限这首" : "只限这首"))
                            .foregroundStyle(pine).help("不会改变曲风偏好，也不会移除收藏。")
                    }
                } else if cancellingSingle {
                    Text("恢复之前的安排").foregroundStyle(pine)
                } else if singleTrack {
                    Text("仅下一首 · " + afterSingle).foregroundStyle(pine)
                        .help("本次调整不写入画像。只改下一首，" + afterSingle + "。")
                } else if deck.remembersHistory, let split = instruction.mixed {
                    Button { ui.temporary.toggle() } label: {
                        Label(ui.temporary ? "全部仅本次" : "只记长期偏好",
                              systemImage: ui.temporary ? "checkmark.circle.fill" : "circle")
                    }
                    .foregroundStyle(pine)
                    .accessibilityValue(ui.temporary ? "不记忆" : split.preference)
                    .help(ui.temporary ? "本次内容均不记入画像。点击恢复分开记录。" :
                          "只记住「\(split.preference)」。点击可将整条设为仅本次。")
                } else if scope == .session {
                    Text(deck.remembersHistory ? "仅本次" : "记忆已暂停").foregroundStyle(pine)
                        .help("仅本次可回听。本次调整和后续微调不会写入听歌画像。清除调整即可结束。")
                } else {
                    Button { ui.temporary.toggle() } label: {
                        Label("仅本次", systemImage: ui.temporary ? "checkmark.circle.fill" : "circle")
                    }
                    .foregroundStyle(ui.temporary ? pine : Color.secondary)
                    .accessibilityValue(ui.temporary ? "已选" : "未选")
                    .help("仅本次可回听，不写入画像或保存听歌记录。仍可主动收藏。")
                }
                Button("取消") { closeEditor() }.foregroundStyle(.secondary)
            }.buttonStyle(.plain).font(.system(size: 12)).padding(.top, 3)
        }
    }

    private func example(_ phrase: String) -> some View {
        Button(phrase) {
            openEditor(false)
            let previous = voice.draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
            voice.edit(previous.isEmpty ? phrase : previous + "，" + phrase, referenceID: deck.piece.id)
        }
    }

    private func openEditor(_ record: Bool) {
        ui.temporary = false
        ui.composing = true
        if record { voice.start(referenceID: deck.piece.id) } else { focus = true }
    }
    private func apply() {
        guard let revision, let text = voice.draft.submission else { return }
        if MusicInstruction.clearsMemory(text) {
            ui.confirmClear = true
            return
        }
        if deck.unsavedFavoriteCount > 0 {
            if (MusicInstruction.pausesMemory(text) && engine.memory.enabled && !deck.confirmFavoriteLoss(for: "暂停记忆")) ||
                (MusicInstruction.resumesMemory(text) && !engine.memory.enabled && !deck.confirmFavoriteLoss(for: "恢复记忆")) {
                return
            }
            if MusicInstruction.forgetsLatest(text), let latest = engine.memory.notes.first {
                guard deck.confirmFavoriteLoss(for: "忘记这条养料"), latest.id == engine.memory.notes.first?.id else { return }
            }
        }
        deck.update(revision, note: text, temporary: ui.temporary)
        closeEditor()
    }
    private func closeEditor() {
        voice.cancel()
        deck.setRecording(false)
        ui.composing = false
    }
}
