import SwiftUI

private final class HoveredSong: ObservableObject {
    @Published var id: Int?
}

struct RecentSongsView: View {
    @ObservedObject var deck: Deck
    @Binding var favorites: Bool
    let pine: Color
    let dismiss: () -> Void
    @StateObject private var hovered = HoveredSong()
    @Environment(\.colorScheme) private var scheme

    private var songs: [Piece] { favorites ? deck.favorites : deck.history }
    private var heart: Color {
        scheme == .dark ? Color(red: 1, green: 0.53, blue: 0.44) : Color(red: 0.84, green: 0.34, blue: 0.23)
    }

    var body: some View {
        VStack(spacing: 8) {
            Picker("听歌记录", selection: $favorites) {
                Text("最近听过").tag(false)
                Text("喜欢").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented).tint(pine)

            if songs.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: favorites ? "heart" : "clock.arrow.circlepath")
                        .font(.system(size: 21, weight: .light)).foregroundStyle(pine)
                        .accessibilityHidden(true)
                    Text(favorites ? "点爱心，留下喜欢的歌" : "还没有听歌记录")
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

            HStack {
                Text(favorites ? "喜欢 \(songs.count) 首" : (deck.remembersHistory ? "最近 7 天 · 最多 30 首" : "仅本次 · 记忆已暂停"))
                Spacer()
                if !songs.isEmpty {
                    Label("沿着这首听", systemImage: "sparkles")
                        .help("让后面的音乐延续这首的风格，当前曲继续播放")
                }
            }.font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 5)
        }
        .padding(12).frame(width: 294, height: 264)
    }

    private func row(_ item: Piece, hint: Alignment) -> some View {
        let current = deck.isCurrent(item)
        let liked = deck.isFavorite(item)
        let canFollow = deck.canFollow(item)
        let details = deck.subtitle(for: item)
        let likeAction = liked ? "取消喜欢" : "喜欢这首歌"
        return HStack(spacing: 1) {
            Button { deck.replay(item); dismiss() } label: {
                HStack(spacing: 9) {
                    Artwork(index: deck.artwork(for: item), thumbnail: true)
                        .frame(width: 32, height: 32).clipShape(Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(item.title).font(.system(size: 13, weight: current ? .semibold : .medium))
                            if current { Image(systemName: "waveform").font(.system(size: 11, weight: .semibold)) }
                        }.foregroundStyle(current ? pine : Color.primary)
                        Text(details).font(.system(size: 11)).foregroundStyle(.secondary)
                    }.lineLimit(1)
                    Spacer(minLength: 0)
                }
                .frame(height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("播放《\(item.title)》")
            .accessibilityLabel("播放《\(item.title)》")
            .accessibilityValue((current ? "当前曲目，" : "") + details)

            Button { deck.like(item) } label: {
                Image(systemName: liked ? "heart.fill" : "heart")
                    .foregroundStyle(liked ? heart : Color.secondary)
                    .frame(width: 29, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityLabel(likeAction + "《\(item.title)》")
            .iconHint(likeAction, at: hint)

            Button { deck.follow(item); dismiss() } label: {
                Image(systemName: "sparkles")
                    .foregroundStyle(canFollow ? pine : Color.secondary.opacity(0.45))
                    .frame(width: 29, height: 34).contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(!canFollow)
            .accessibilityLabel("沿着《\(item.title)》听")
            .accessibilityHint("延续这首的风格，当前曲继续播放")
            .iconHint(canFollow ? "沿着这首听" : "暂时无法延续这首的风格", at: hint)
        }
        .font(.system(size: 14)).padding(.horizontal, 6)
        .background((current ? pine : Color.primary).opacity(current ? 0.085 : hovered.id == item.id ? 0.045 : 0),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
