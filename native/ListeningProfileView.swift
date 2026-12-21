import SwiftUI

private final class ProfileUI: ObservableObject {
    @Published var confirmClear = false
    @Published var gallery = false
}

struct ListeningProfileView: View {
    @ObservedObject var memory: ListeningMemory
    let pine: Color
    let muted: Color
    @StateObject private var ui = ProfileUI()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("听歌画像").font(.system(size: 17, weight: .semibold))
                Spacer()
                Toggle("记忆", isOn: Binding(get: { memory.enabled }, set: { memory.setEnabled($0) }))
                    .toggleStyle(.switch).controlSize(.small).tint(pine)
                    .font(.system(size: 12)).foregroundStyle(muted)
                    .iconHint(memory.enabled ? "暂停记录和使用偏好" : "恢复记录和使用偏好", at: .bottomTrailing)
            }.frame(height: 24).zIndex(1)

            if let issue = memory.saveError {
                Text(issue).font(.system(size: 12))
                    .foregroundStyle(scheme == .dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }

            portrait
            if memory.hasMemory {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        preferences
                        Divider().padding(.vertical, 12)
                        notes
                    }
                    .padding(.top, 13).padding(.bottom, 10)
                }
                .frame(height: 208)
            }
            Divider()
            HStack(spacing: 5) {
                Image(systemName: "lock").accessibilityHidden(true)
                Text(memory.enabled ? "听歌记忆仅保存在本机" : "已暂停记录和使用偏好")
                Spacer()
                Button("清空记忆…") { ui.confirmClear = true }
                    .buttonStyle(.plain).foregroundStyle(muted)
            }
            .font(.system(size: 11)).foregroundStyle(muted).padding(.top, 12)
        }
        .alert("清空听歌记忆？", isPresented: $ui.confirmClear) {
            Button("取消", role: .cancel) {}
            Button("清空记忆", role: .destructive) { memory.clear() }
        } message: {
            Text("将清除本机的偏好、养料、学习记录和最近听过的副本。收藏和生成器曲库会保留。")
        }
    }

    private var preferences: some View {
        let insights = memory.insights
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("听歌偏好").font(.system(size: 13, weight: .semibold))
                Spacer()
                if memory.likedCount > 0 {
                    Text("喜欢 \(memory.likedCount) 首").font(.system(size: 11)).foregroundStyle(muted)
                }
            }
            if insights.isEmpty {
                Text(memory.enabled ? "听歌记录还不多，偏好会在这里慢慢显现。" : "还没有形成偏好。")
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            ForEach(insights.prefix(4)) { insight in
                HStack(spacing: 7) {
                    Text(insight.title).font(.system(size: 13, weight: .medium))
                        .foregroundStyle(pine).fixedSize()
                    Text(insight.established ? "长期" : "初步")
                        .font(.system(size: 10)).foregroundStyle(muted)
                    Spacer(minLength: 2)
                    Text(insight.evidence).font(.system(size: 11)).foregroundStyle(muted)
                        .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private var notes: some View {
        let entries = memory.notes
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("最近的养料").font(.system(size: 13, weight: .semibold))
                Spacer()
                if !entries.isEmpty {
                    Text("\(entries.count) 条").font(.system(size: 11)).foregroundStyle(muted)
                }
            }.padding(.bottom, 2)
            if entries.isEmpty {
                Text(memory.enabled ? "点麦克风或按 ⌘L，确认过的养料会记在这里。"
                                    : "暂停期间，新增的养料只用于本次播放。")
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            ForEach(entries) { note in
                HStack(spacing: 6) {
                    Text(note.text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 3)
                    Text(note.date, format: .dateTime.month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "zh_CN")))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(muted).fixedSize()
                    Button { memory.forget(note.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 10, weight: .medium))
                            .frame(width: 22, height: 22).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).foregroundStyle(muted)
                    .accessibilityLabel("忘记养料，\(note.text)")
                    .iconHint("忘记这条养料", at: .topTrailing)
                }
            }
        }
    }

    private var portrait: some View {
        let role = ListenerRole.match(memory.insights)
        return Button { ui.gallery = true } label: {
            HStack(spacing: 16) {
                role.portrait(size: 106)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Text(role.name).font(.system(size: 18, weight: .semibold))
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                    }.foregroundStyle(pine)
                    Text(memory.enabled ? role.line.replacingOccurrences(of: "，", with: "，\n") : "记忆已暂停，随时可以重新开启。")
                        .font(.system(size: 13, design: .serif)).foregroundStyle(muted).lineSpacing(3)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }.padding(.vertical, 10).contentShape(Rectangle())
        }.buttonStyle(.plain).help("查看 24 位音乐角色")
            .popover(isPresented: $ui.gallery) { ListenerGallery(current: role, pine: pine) }
    }
}
