import SwiftUI

struct SunoMusicSheet: View {
    @ObservedObject var suno: SunoSession
    @ObservedObject var deck: Deck
    let pine: Color
    let firstSong: SunoSong?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @StateObject private var catalog = SunoCatalog()

    private var tracks: [SunoSong] {
        if catalog.offline {
            return suno.files.items.map { SunoSong(id: $0.id, title: $0.title, details: "MP3 · 本机") }
        }
        let ids = suno.unplayed?.ids ?? []
        let current = ids.enumerated().map { index, id in
            SunoSong(id: id, title: suno.unplayedTitle ?? "新歌", details: "本轮 · 第 \(index + 1) 首")
        }
        return current + catalog.songs.filter { !ids.contains($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            if let song = catalog.web {
                VStack(spacing: 0) {
                    SunoWebPlayer(id: song.id, title: song.title) {
                        catalog.web = nil
                        if firstSong != nil { dismiss() }
                    }.id(song.id)
                    Divider()
                    HStack(spacing: 14) {
                        Text("关闭后主播放器保持暂停")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        if !suno.files.items.contains(where: { $0.id == song.id }) {
                            Button("下载 MP3") {
                                catalog.web = nil
                                requestDownload(song)
                            }.buttonStyle(.plain).foregroundStyle(pine)
                        }
                        Button("返回曲库") { catalog.web = nil }
                            .buttonStyle(.plain).foregroundStyle(pine)
                    }.font(.system(size: 12)).padding(.horizontal, 18).frame(height: 40)
                }.frame(width: 464)
            } else {
                library
            }
        }
        .interactiveDismissDisabled(catalog.confirmingCharge)
        .onAppear {
            catalog.reset(suno)
            if let firstSong, suno.signedIn { openOfficial(firstSong) }
        }
        .onDisappear {
            if suno.authorizing { suno.cancelLogin() }
            catalog.cancel()
        }
        .onChange(of: suno.accountEpoch) { _, _ in catalog.reset(suno) }
        .onChange(of: deck.playing) { _, playing in if playing { catalog.web = nil } }
        .alert("为随听授权下载？", isPresented: $catalog.askToAuthorize) {
            Button("取消", role: .cancel) {}
            Button("去授权") { suno.login(requestDownload: true) }
        } message: {
            Text("将打开 Suno 追加下载权限。授权成功会结束当前生成批次，请在曲库里重新选择歌曲。此步骤不下载，也不消耗下载额度。")
        }
        .alert("使用 1 次下载额度？", isPresented: Binding(
            get: { catalog.consent != nil }, set: { _ in }), presenting: catalog.consent) { ticket in
            Button("取消", role: .cancel) { catalog.decline() }
            Button("确认下载 MP3") { catalog.approve(ticket, session: suno) }
        } message: { ticket in
            let balance = ticket.remaining.map { "当前还可下载 \($0) 首。" } ?? ""
            Text("将《\(ticket.song.title)》保存到这台 Mac，断开 Suno 后仍可播放。\(balance)下载额度与生成积分分开计算。")
        }
    }

    private var library: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                if suno.signedIn {
                    Picker("歌曲来源", selection: $catalog.offline) {
                        Text("我的歌曲").tag(false)
                        Text("已下载").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 182)
                        .disabled(locked)
                } else {
                    Text("已下载").font(.system(size: 15, weight: .semibold))
                }
                Spacer()
                if suno.signedIn && !catalog.offline {
                    Link("Suno ↗", destination: URL(string: "https://suno.com/me")!)
                        .font(.system(size: 12)).foregroundStyle(pine)
                    icon("arrow.clockwise", "刷新曲库") { catalog.load(suno) }
                        .disabled(locked || catalog.fetching)
                }
                icon("xmark", "关闭曲库") { dismiss() }
                    .keyboardShortcut(.cancelAction).disabled(catalog.confirmingCharge)
            }.frame(height: 56)
            Divider()
            if suno.authorizing {
                VStack(spacing: 14) {
                    ProgressView().controlSize(.small)
                    Text("请在浏览器授权下载").font(.system(size: 14, weight: .medium))
                    HStack(spacing: 16) {
                        Button("重新打开") { suno.reopenBrowser() }
                        Button("复制链接") { suno.copyLoginLink() }
                        Button("取消授权") { suno.cancelLogin() }
                    }.buttonStyle(.plain).foregroundStyle(pine)
                }.frame(maxHeight: .infinity)
            } else if tracks.isEmpty && catalog.cursor == nil {
                VStack(spacing: 10) {
                    if catalog.fetching { ProgressView().controlSize(.small) }
                    else {
                        Image(systemName: catalog.offline ? "arrow.down.circle" : "music.note.list")
                            .font(.system(size: 22, weight: .light)).foregroundStyle(pine)
                    }
                    Text(catalog.offline ? "下载的歌曲会保存在这里" :
                         catalog.fetching ? "正在读取 Suno 曲库…" : "暂无可播放的歌曲")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }.frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(Array(tracks.enumerated()), id: \.element.id) { index, song in
                            row(song, index: index)
                        }
                        if !catalog.offline && catalog.cursor != nil {
                            Button(catalog.fetching ? "读取中…" : "更多歌曲") { catalog.load(suno, more: true) }
                                .buttonStyle(.plain).foregroundStyle(pine).padding(10)
                                .disabled(catalog.fetching || locked)
                        }
                    }.padding(.vertical, 5)
                }.id(catalog.offline)
            }
            Divider()
            HStack(spacing: 8) {
                Text(footer).font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true).help(footer)
                Spacer(minLength: 0)
            }.frame(height: 46)
        }.padding(.horizontal, 18).frame(width: 444, height: 410)
    }

    private var locked: Bool { catalog.busyID != nil || catalog.consent != nil || suno.authorizing }
    private var footer: String {
        if catalog.confirmingCharge { return "正在下载已确认的 MP3，请稍候…" }
        if let notice = catalog.notice { return notice }
        if catalog.offline { return "已下载的 MP3 可离线播放。点文件夹在访达中查看。" }
        if let issue = suno.authorizationIssue { return issue }
        return "点歌名播放。若音频流受限，将打开内嵌播放器。下载前会检查额度。"
    }

    private func icon(_ name: String, _ hint: String, tap: @escaping () -> Void) -> some View {
        Button(action: tap) {
            Image(systemName: name).font(.system(size: 14))
                .frame(width: 27, height: 29).contentShape(Rectangle())
        }.buttonStyle(.plain).help(hint).accessibilityLabel(hint)
    }

    private func row(_ song: SunoSong, index: Int) -> some View {
        let saved = suno.files.items.first { $0.id == song.id }
        let current = deck.piece.sunoID == song.id && deck.hasOutput
        let isNew = suno.unplayed?.ids.contains(song.id) == true
        return HStack(spacing: 10) {
            Button { listen(song) } label: {
                HStack(spacing: 11) {
                    ZStack {
                        Circle().fill(pine.opacity(0.095))
                        if catalog.busyID == song.id { ProgressView().controlSize(.mini) }
                        else if current { Image(systemName: "waveform").foregroundStyle(pine) }
                        else { Text(String(format: "%02d",index + 1))
                                .font(.system(size: 11, weight: .medium, design: .rounded))
                                .foregroundStyle(pine) }
                    }.frame(width: 31, height: 31)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(song.title).font(.system(size: 13, weight: .medium))
                            .foregroundStyle(current || isNew ? pine : Color.primary)
                        Text(song.details.isEmpty ? "Suno" : song.details)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help(saved == nil ? "播放《" + song.title + "》" : "使用本机 MP3 播放")
            if !catalog.offline {
                icon("play.rectangle", "在随听中打开 Suno 官方播放器") { openOfficial(song) }
                    .foregroundStyle(pine)
            }
            if let saved {
                icon("folder", "在访达中查看 MP3") { NSWorkspace.shared.activateFileViewerSelecting([saved.url]) }
                    .foregroundStyle(.secondary)
            } else if !catalog.offline {
                icon("arrow.down.circle", suno.canDownload ? "下载 MP3 · 先检查额度" : "授权后可下载 MP3") {
                    requestDownload(song)
                }.foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 5).frame(height: 49).disabled(locked)
    }

    private func requestDownload(_ song: SunoSong) {
        if suno.canDownload || suno.canUpgrade { catalog.download(song, session: suno) }
        else { catalog.notice = "请先结束当前生成批次，再授权下载。" }
    }

    private func openOfficial(_ song: SunoSong) {
        deck.pauseForWebPlayer()
        catalog.web = song
    }

    private func listen(_ song: SunoSong) {
        func play(_ data: Data) {
            deck.playFromLibrary(id: song.id, title: song.title, data: data)
            openWindow(id: "player")
            dismiss()
        }
        if let data = suno.files.audio(for: song.id) { play(data); return }
        if catalog.offline { catalog.notice = "文件已移动或无法读取。"; return }
        if suno.unplayed?.ids.contains(song.id) == true { openOfficial(song); return }
        catalog.stream(song, session: suno, ready: play, fallback: { openOfficial(song) })
    }
}
