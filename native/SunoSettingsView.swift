import SwiftUI

private final class SunoControls: ObservableObject {
    @Published var limit = 1
    @Published var confirming = false
}

struct SunoSettingsView: View {
    @ObservedObject var suno: SunoSession
    let pine: Color
    let muted: Color
    let showMusic: (SunoSong?) -> Void
    @Environment(\.colorScheme) private var scheme
    @StateObject private var controls = SunoControls()

    // The final submission reserves its credit before the audio is available.
    private var canStart: Bool { suno.canBegin && (!suno.active || suno.remaining == 0) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            account.padding(.vertical, canStart ? 17 : 22).zIndex(1)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if suno.signedIn {
                    if suno.active { currentBatch }
                    if let problem = suno.unplayed { playbackActions(problem) }
                    else if canStart { requestLimit }
                } else if suno.authorizing {
                    loginHelp
                } else if suno.issue == nil {
                    Text("退出随听即断开连接。确认生成后才会使用积分。")
                        .font(.system(size: 12)).foregroundStyle(muted)
                }
                if let issue = suno.issue, !suno.retrying {
                    Text(issue).font(.system(size: 12))
                        .foregroundStyle(scheme == .dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            .padding(.top, 12).frame(minHeight: 43, alignment: .leading)
        }
        .onChange(of: suno.signedIn) { _, _ in
            controls.confirming = false
            controls.limit = 1
        }
        .alert("用 Suno 生成音乐？", isPresented: $controls.confirming) {
            Button("取消", role: .cancel) {}
            Button("确认生成") {
                guard canStart else { return }
                suno.begin(limit: controls.limit)
                controls.limit = 1
            }
        } message: {
            Text("本轮最多提交 \(controls.limit) 次请求，会消耗 Suno 账号积分。每次可能生成多首歌曲，达到上限后 Live 也会停止提交。\n\n随听会按需向 Suno 发送歌名、时长、当次音乐要求、根据听歌偏好整理的风格描述和歌词。歌曲会保存到你的 Suno 曲库。")
        }
    }

    private var stageText: String {
        switch suno.loginStage {
        case .connecting: return "正在连接 Suno…"
        case .registering: return "正在准备授权链接…"
        case .opening: return "正在打开浏览器…"
        case .waiting: return "等待浏览器授权"
        case .browserFailed: return "未能打开默认浏览器"
        case .exchanging: return "正在完成登录…"
        }
    }

    @ViewBuilder private var loginHelp: some View {
        switch suno.loginStage {
        case .waiting, .browserFailed:
            HStack(spacing: 12) {
                Text(suno.loginStage == .waiting ? "请在浏览器中授权" : "可复制链接在本机打开")
                    .foregroundStyle(muted)
                Spacer(minLength: 0)
                Button("重新打开") { suno.reopenBrowser() }
                    .help("在默认浏览器重新打开本次授权页")
                Button(suno.copiedLoginLink.map { $0 ? "已复制" : "复制失败" } ?? "复制链接") {
                    suno.copyLoginLink()
                }.help("仅用于这台 Mac 上的浏览器，请勿分享")
            }.buttonStyle(.plain).foregroundStyle(pine).font(.system(size: 12))
        case .exchanging:
            Text("已收到授权，正在确认登录结果。").font(.system(size: 12)).foregroundStyle(muted)
        default:
            Text("准备好后会自动打开浏览器，登录不消耗积分。")
                .font(.system(size: 12)).foregroundStyle(muted)
        }
    }

    private var account: some View {
        HStack(spacing: 12) {
            Image(systemName: "cloud.fill").font(.system(size: 20, weight: .medium))
                .foregroundStyle(.white).frame(width: 44, height: 44)
                .background(Color(red: 0.12, green: 0.37, blue: 0.32).gradient,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Suno").font(.system(size: 15, weight: .medium))
                HStack(spacing: 4) {
                    if suno.signedIn {
                        Text(suno.usage.isEmpty ? "正在查询积分…" : suno.usage)
                            .fixedSize(horizontal: false, vertical: true)
                        Button { suno.refreshUsage() } label: {
                            Image(systemName: "arrow.clockwise").font(.system(size: 11))
                                .frame(width: 21, height: 20).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityLabel("刷新积分")
                        .iconHint("刷新积分", at: .bottomTrailing)
                    } else if suno.authorizing {
                        if suno.loginStage != .browserFailed && suno.loginStage != .waiting {
                            ProgressView().controlSize(.mini)
                        }
                        Text(stageText)
                    } else {
                        Text("通过 Suno 官方授权")
                    }
                }.font(.system(size: 12)).foregroundStyle(muted)
            }
            Spacer(minLength: 0)
            if suno.authorizing {
                Button("取消") { suno.cancelLogin() }
                    .buttonStyle(GeneratorAction(pine: pine, secondary: true))
            } else if suno.signedIn {
                Button("断开") { suno.logout() }
                    .buttonStyle(GeneratorAction(pine: pine, secondary: true))
                    .help("断开本次连接并切回本地")
            } else {
                Button(suno.issue == nil ? "登录 Suno" : "重新登录") { suno.login() }
                    .buttonStyle(GeneratorAction(pine: pine))
            }
        }
    }

    private func playbackActions(_ problem: SunoPlaybackIssue) -> some View {
        HStack(spacing: 9) {
            Button(suno.retrying ? "获取中…" : "仅重试播放") { suno.retryPlayback() }
                .buttonStyle(GeneratorAction(pine: pine))
                .fixedSize()
                .disabled(suno.retrying)
                .help("只读取已生成的歌曲，不提交创作请求")
            Spacer(minLength: 2)
            Text("内嵌播放").foregroundStyle(muted)
            ForEach(problem.ids.indices, id: \.self) { index in
                Button("第\(index + 1)首") {
                    showMusic(SunoSong(id: problem.ids[index], title: suno.unplayedTitle ?? "Suno"))
                }.buttonStyle(.plain).foregroundStyle(pine).help("在随听窗口中播放 Suno 原曲")
            }
        }.font(.system(size: 12)).lineLimit(1)
    }

    private var currentBatch: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(batchStatus).font(.system(size: 12, weight: .medium)).foregroundStyle(pine)
                if !suno.progress.isEmpty {
                    Text(suno.progress).font(.system(size: 11)).foregroundStyle(muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button(suno.unplayed == nil ? "停止并切回本地" : "切回本地") { suno.stop() }
                .buttonStyle(GeneratorAction(pine: pine, secondary: true))
                .help("停止提交新请求，已提交的请求仍可能使用积分")
        }
    }

    private var batchStatus: String {
        if let songs = suno.unplayed { return "已生成 " + String(songs.ids.count) + " 首" }
        if suno.issue != nil { return "本轮已停止提交" }
        if suno.remaining > 0 { return "还可提交 \(suno.remaining) 次" }
        return suno.canBegin ? "已达本轮上限" : "本轮最后一次"
    }

    @ViewBuilder private var requestLimit: some View {
        HStack(spacing: 10) {
            Text(suno.active ? "追加上限" : "本次上限").font(.system(size: 12, weight: .medium))
            Picker("本次最多提交请求次数", selection: $controls.limit) {
                ForEach([1, 3, 5], id: \.self) { count in
                    Text("\(count) 次").tag(count)
                }
            }
            .labelsHidden().pickerStyle(.segmented).controlSize(.regular).tint(pine)
            Spacer(minLength: 0)
            Button(suno.active ? "继续生成" : "开始生成") { controls.confirming = true }
                .buttonStyle(GeneratorAction(pine: pine))
        }
        Text("每次请求可能生成多首歌，Live 达到上限后停止提交。")
            .font(.system(size: 11)).foregroundStyle(muted)
    }
}
