import SwiftUI
import Combine

private final class SongListState: ObservableObject {
    @Published var id: Int?
    @Published var offlineIDs = Set<Int>()
}

struct RecentSongsView: View {
    @ObservedObject var deck: Deck
    @Binding var favorites: Bool
    let pine: Color
    let dismiss: () -> Void
    @StateObject private var hovered = SongListState()
    @Environment(\.colorScheme) private var scheme

    private var songs: [Piece] { favorites ? deck.favorites : deck.history }
    private var heart: Color {
        scheme == .dark ? Color(red: 1, green: 0.53, blue: 0.44) : Color(red: 0.84, green: 0.34, blue: 0.23)
    }

    var body: some View {
        VStack(spacing: 8) {
            Picker("听歌记录", selection: $favorites) {
                Text("最近听过").tag(false)
                Text("我的收藏").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).tint(pine)

            if favorites {
                if let pending = deck.nextFavoriteRetry {
                    HStack(spacing: 6) {
                        Image(systemName: "heart.text.square").accessibilityHidden(true)
                        Text((pending.count > 1 ? "\(pending.count) 首待保存" : "待保存") + " · " + pending.title)
                            .lineLimit(1).truncationMode(.tail)
                            .help(pending.automatic ? "空间恢复后会自动保存。退出前请确认结果。" : "请手动重试，退出后将不再保留。")
                        Spacer(minLength: 0)
                        Button("重试保存") { deck.retryFavoriteSave(pending.key, id: pending.id) }
                            .buttonStyle(.plain).fontWeight(.medium).fixedSize()
                            .accessibilityLabel("重试保存" + pending.title)
                        Menu {
                            Button("放弃保存《\(pending.title)》", role: .destructive) {
                                deck.discardFavoriteSave(pending.key, id: pending.id)
                            }
                        } label: { Image(systemName: "ellipsis.circle").frame(width: 20, height: 22) }
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .accessibilityLabel("待保存歌曲选项")
                    }
                    .font(.system(size: 12)).foregroundStyle(pine)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(pine.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                } else if deck.unsavedFavoriteCount > 0 {
                    Label("正在收取完整录音，完成后自动收藏", systemImage: "clock")
                        .font(.system(size: 12)).foregroundStyle(pine)
                }
                offlineControls
            }

            if songs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: favorites ? "heart" : "clock.arrow.circlepath")
                        .font(.system(size: 21, weight: .light)).foregroundStyle(pine)
                        .accessibilityHidden(true)
                    Text(favorites ? emptyFavoriteText : "还没有听歌记录")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(songs) { item in
                            GeometryReader { bounds in
                                // Put the hint inside the visible list even after a scroll.
                                let top = bounds.frame(in: .named("recent-list")).minY
                                row(item, hint: top < 27 ? .bottomTrailing : .topTrailing)
                            }
                            .frame(height: 44)
                            .zIndex(hovered.id == item.id ? 1 : 0)
                            .onHover { inside in
                                if inside { hovered.id = item.id }
                                else if hovered.id == item.id { hovered.id = nil }
                            }
                        }
                    }
                }.coordinateSpace(name: "recent-list").id(favorites)
            }

            HStack(spacing: 4) {
                if let notice = deck.favoriteNotice {
                    Text(notice).foregroundStyle(pine).help(notice)
                } else if !favorites, let title = deck.historyRetryTitle {
                    Button { deck.retryHistory() } label: {
                        Label(title, systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.plain).foregroundStyle(pine)
                    .disabled(deck.retryingHistory)
                    .help(deck.historyRetryHint)
                    .accessibilityHint(deck.historyRetryHint)
                } else if favorites {
                    if songs.contains(where: { $0.sunoID != nil }) {
                        Text("Suno 从官方曲库下载后可离线听")
                            .help("「仅在线」只保存链接。在 Suno 曲库使用官方下载功能保存到本机后，才可离线播放。")
                    } else {
                        Text("共 \(songs.count) 首")
                    }
                } else {
                    Text(deck.remembersHistory ? "最近 7 天 · 最多 30 首" : "仅本次 · 记忆已暂停")
                }
                Spacer(minLength: 0)
                if deck.playingFavorites {
                    Button("返回随听") { deck.leaveFavorites(); dismiss() }
                        .buttonStyle(.plain).foregroundStyle(pine).fixedSize()
                        .help("退出收藏播放")
                } else if !songs.isEmpty && deck.favoriteNotice == nil && !favorites {
                    Label("沿着这首听", systemImage: "sparkles")
                        .help("让后面的音乐延续这首的风格，当前曲继续播放")
                }
            }.font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).padding(.horizontal, 5)
        }
        .padding(12).frame(width: 294, height: 264)
        .onAppear(perform: refreshAvailability)
        .onChange(of: favorites) { _, _ in refreshAvailability() }
        .onChange(of: deck.favorites.map(\.id)) { _, _ in refreshAvailability() }
        .onChange(of: deck.playingFavorites) { _, _ in refreshAvailability() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshAvailability()
        }
    }

    private var emptyFavoriteText: String {
        if let pending = deck.nextFavoriteRetry {
            return pending.automatic ? "空间恢复后自动保存" : "尚未保存，请在上方重试"
        }
        return deck.unsavedFavoriteCount > 0 ? "录音完成后就能离线播放" : "轻点爱心，收藏喜欢的歌"
    }

    // Avoid rechecking the files on every progress tick. Deck revalidates
    // the originals before starting a selection or the offline queue.
    private func refreshAvailability() {
        guard favorites else { return }
        hovered.offlineIDs = Set(deck.offlineFavorites.map(\.id))
    }

    private var offlineControls: some View {
        let count = hovered.offlineIDs.count
        return HStack {
            Text("\(count) 首可离线播放").foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            Button {
                deck.playFavorites()
                dismiss()
            } label: {
                Label("离线播放全部", systemImage: "play.fill")
                    .fontWeight(.medium).foregroundStyle(count > 0 ? pine : Color.secondary)
                    .padding(.horizontal, 10).frame(height: 25)
                    .background(pine.opacity(count > 0 ? 0.11 : 0.04), in: Capsule())
            }
            .buttonStyle(.plain).disabled(count == 0)
            .help(count == 0 ? "还没有已保存的录音" : "仅播放已保存到本机的 \(count) 首收藏")
            .accessibilityHint("仅播放已保存到本机的收藏")
        }
        .font(.system(size: 12)).padding(.horizontal, 5)
    }

    private func row(_ item: Piece, hint: Alignment) -> some View {
        let current = deck.isCurrent(item)
        let liked = deck.isFavorite(item)
        let canFollow = !deck.playingFavorites && deck.canFollow(item)
        let mayRelay = canFollow && !favorites && deck.canRelayRecent(item)
        let offline = favorites && hovered.offlineIDs.contains(item.id)
        let unavailable = favorites && !offline && item.sunoID == nil
        let availability = offline ? "可离线" : unavailable ? "文件不可用" : "仅在线"
        let action = !favorites ? "播放" : offline ? "离线播放" : unavailable ? "文件不可用" : "在线回听"
        let playLabel = action + "《\(item.title)》"
        let details = deck.subtitle(for: item, inFavorites: favorites, compact: true)
        let pending = deck.waitingForFavoriteSpace(item)
        let likeAction = pending ? "重试保存收藏" : liked ? "取消喜欢" : "喜欢并收藏"
        return HStack(spacing: 1) {
            Button {
                if favorites && (offline || deck.isOfflineFavorite(item)) { deck.playFavorites(startingAt: item) }
                else { deck.replay(item) }
                dismiss()
            } label: {
                HStack(spacing: 9) {
                    Artwork(index: deck.artwork(for: item), thumbnail: true)
                        .frame(width: 32, height: 32).clipShape(Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.title).font(.system(size: 13, weight: current ? .semibold : .medium))
                            if current { Image(systemName: "waveform").font(.system(size: 11, weight: .semibold)) }
                        }.foregroundStyle(current ? pine : Color.primary)
                        HStack(spacing: 5) {
                            if favorites {
                                Text(availability).fixedSize()
                                    .foregroundStyle(offline ? pine : Color.secondary)
                            }
                            Text(details).foregroundStyle(.secondary)
                        }.font(.system(size: 11))
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(unavailable).help(playLabel)
            .contextMenu {
                if offline {
                    Button("在访达中显示原件") {
                        if let url = deck.favoriteFileURL(item) {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                        } else { refreshAvailability() }
                    }
                }
            }
            .accessibilityLabel(playLabel)
            .accessibilityValue((current ? "当前曲目，" : "") + deck.subtitle(for: item, inFavorites: favorites))

            Button { deck.like(item) } label: {
                Image(systemName: pending ? "clock" : liked ? "heart.fill" : "heart")
                    .foregroundStyle(liked || pending ? heart : Color.secondary)
                    .frame(width: 29, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(likeAction + "《\(item.title)》")
            .iconHint(likeAction, at: hint)

            if !deck.playingFavorites {
                Button { deck.follow(item, replayIfNeeded: !favorites); dismiss() } label: {
                    Image(systemName: "sparkles")
                        .foregroundStyle(canFollow ? pine : Color.secondary.opacity(0.45))
                        .frame(width: 29, height: 34).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!canFollow)
                .accessibilityLabel("沿着《\(item.title)》听")
                .accessibilityHint(mayRelay ? "当前曲继续播放。新曲未就绪时，可能重听选中的歌一次" : "延续这首的风格，当前曲继续播放")
                .iconHint(mayRelay ? "沿着这首听 · 等待时可重听一次" :
                            canFollow ? "沿着这首听" : "暂时无法延续这首的风格", at: hint)
            }
        }
        .font(.system(size: 14)).padding(.horizontal, 6)
        .background((current ? pine : Color.primary).opacity(current ? 0.085 : hovered.id == item.id ? 0.045 : 0),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
