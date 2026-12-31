import SwiftUI

/// File numbers stay stable so the same role can appear in the profile and the gallery.
enum ListenerRole: Int, CaseIterable, Identifiable {
    case listener, piano, jazz, folk, beats, singer
    case stargazer, sunrise, bass, cello, flute, conductor
    case vinyl, butterfly, bear, fox, deer, owl
    case jester, minstrel, sea, wizard, herald, composer

    static let families = ["风耳", "星芒", "花林", "月幕"]
    static let perFamily = 6
    var id: Int { rawValue }
    var family: Int { id / Self.perFamily }
    var number: String { String(format: "%02d", id + 1) }
    var name: String { description.0 }
    var nature: String { description.1 }
    var line: String { description.2 }

    private var description: (String, String, String) {
        switch self {
        case .listener:  return ("初遇听众", "好奇", "风捎来半句歌，另一半等你来听。")
        case .piano:     return ("琴键漫游者", "细腻", "月光把黑白键，铺成一条小路。")
        case .jazz:      return ("爵士夜行家", "洒脱", "趁路灯打盹，偷偷拐一个弯。")
        case .folk:      return ("民谣旅人", "念旧", "走过的山路，都绕在琴弦上。")
        case .beats:     return ("星际调音师", "爱冒险", "把土星的光环，拨快半拍。")
        case .singer:    return ("心声主唱", "坦率", "没说出口的那句话，唱给你听。")
        case .stargazer: return ("拾星人", "爱幻想", "每晚拧一圈发条，星河就流一小会儿。")
        case .sunrise:   return ("朝阳鼓手", "热烈", "天还没亮，先敲醒一朵云。")
        case .bass:      return ("蓝调彗星", "沉着", "站在最后一排，托住整片星空。")
        case .cello:     return ("弦月诗人", "多情", "一弓拉得很长，够月亮渡过河。")
        case .flute:     return ("竹间流萤", "轻盈", "竹林空了一节，刚好让风唱歌。")
        case .conductor: return ("星海指挥家", "笃定", "抬手时，满天星星一同吸气。")
        case .vinyl:     return ("黑胶藏家", "恋旧", "舍不得擦去唱片里那一声雨。")
        case .butterfly: return ("铃兰歌姬", "明媚", "铃兰一开口，春天就有了和声。")
        case .bear:      return ("橡果吹奏家", "腼腆", "把晚安藏在口琴最暖的那个音里。")
        case .fox:       return ("野火吉他手", "叛逆", "尾巴扫过琴弦，整座山都亮了。")
        case .deer:      return ("白露小鹿", "安静", "只弹三两声，留一半给露水。")
        case .owl:       return ("夜林提琴手", "机敏", "树梢动了一下，琴弓就追了上去。")
        case .jester:    return ("摇铃小丑", "顽皮", "平白多摇了一拍，逗你笑一下。")
        case .minstrel:  return ("青羽吟游者", "自在", "帽檐盛着雨，琴里住着远方。")
        case .sea:       return ("听潮使者", "内敛", "把海螺贴近耳朵，等下一次涨潮。")
        case .wizard:    return ("午夜采样师", "古灵精怪", "把猫的呼噜声，调成了午夜的低音。")
        case .herald:    return ("拂晓信使", "勇敢", "向晨雾吹响第一声，群山回信。")
        case .composer:  return ("雪夜作曲家", "温柔", "雪落在五线谱上，写下一串休止符。")
        }
    }

    static func match(_ preferences: [ListeningMemory.Insight]) -> ListenerRole {
        // The leading specific taste determines the family of sounds. A second
        // preference can refine it, but never contradict a stronger, established one.
        let ordered = (preferences.filter(\.established) + preferences.filter { !$0.established }).map(\.trait)
        let top = Set(ordered.prefix(4))
        for trait in ordered {
            switch trait {
            case .piano: return top.contains(.calm) ? .composer : .piano
            case .sparsePiano: return .deer
            case .jazz: return top.contains(.calm) ? .vinyl : .jazz
            case .folk: return .folk
            case .electronic: return top.contains(.calm) ? .wizard : .beats
            case .ambient: return .stargazer
            case .vocal: return .singer
            case .femaleVoice: return .butterfly
            case .maleVoice: return .bear
            case .guitar: return .minstrel
            case .strings: return top.contains(.brisk) ? .owl : .cello
            case .rock, .metal: return .fox
            case .classical: return .conductor
            case .flute: return .flute
            case .bass: return .bass
            case .drums: return .jester
            case .calm, .brisk, .instrumental, .noPiano, .melodic, .restrainedRhythm: continue
            }
        }
        if top.contains(.brisk) { return top.contains(.instrumental) ? .herald : .sunrise }
        if top.contains(.instrumental) { return .sea }
        if top.contains(.calm) { return .stargazer }
        return .listener
    }

    var asset: URL? {
        Bundle.main.url(forResource: number, withExtension: "png", subdirectory: "Listeners")
    }

    private static let artwork: [NSImage?] = allCases.map { role in
        role.asset.flatMap { NSImage(contentsOf: $0) }
    }

    func portrait(size: CGFloat) -> some View {
        ZStack {
            if let art = Self.artwork[id] {
                Image(nsImage: art).resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "headphones").font(.system(size: size * 0.44))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

private final class GalleryState: ObservableObject {
    @Published var family: Int
    @Published var detail: ListenerRole?
    init(_ role: ListenerRole) { family = role.family }
}

struct ListenerGallery: View {
    let current: ListenerRole
    let pine: Color
    @StateObject private var ui: GalleryState

    init(current: ListenerRole, pine: Color) {
        self.current = current
        self.pine = pine
        _ui = StateObject(wrappedValue: GalleryState(current))
    }

    var body: some View {
        VStack(spacing: 10) {
            if let role = ui.detail {
                detail(role)
            } else {
                Picker("角色系列", selection: $ui.family) {
                    ForEach(ListenerRole.families.indices, id: \.self) { index in
                        Text(ListenerRole.families[index]).tag(index)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().tint(pine)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(96), spacing: 6), count: 3), spacing: 6) {
                    ForEach(ListenerRole.allCases.filter { $0.family == ui.family }) { role in
                        Button { ui.detail = role } label: {
                            VStack(spacing: 6) {
                                role.portrait(size: 80)
                                Text(role.name).font(.system(size: 11, weight: role == current ? .semibold : .regular))
                            }
                            .foregroundStyle(role == current ? pine : Color.primary)
                            .padding(.vertical, 8).frame(width: 96)
                            .background(pine.opacity(role == current ? 0.10 : 0), in: RoundedRectangle(cornerRadius: 14))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(role.nature + " · 查看" + role.name)
                        .accessibilityAddTraits(role == current ? .isSelected : [])
                    }
                }
                Text("共 24 位 · 点开看大图，角色随听歌偏好变化")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }.padding(16).frame(width: 338, height: 344)
    }

    private func detail(_ role: ListenerRole) -> some View {
        VStack(spacing: 7) {
            HStack {
                Button { ui.detail = nil } label: {
                    Label("图鉴", systemImage: "chevron.left")
                }
                .buttonStyle(.plain).foregroundStyle(pine).help("返回角色图鉴")
                Spacer()
                Text(ListenerRole.families[role.family] + "  ·  " + role.number + " / 24")
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.system(size: 12))
            HStack(spacing: 10) {
                arrow(-1)
                role.portrait(size: 218)
                arrow(1)
            }
            HStack(spacing: 8) {
                Text(role.name).font(.system(size: 16, weight: .semibold))
                Text(role.nature).font(.system(size: 11)).foregroundStyle(.secondary)
            }.foregroundStyle(pine)
            Text(role.line).font(.system(size: 13, design: .serif)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func arrow(_ offset: Int) -> some View {
        let previous = offset < 0
        let hint = previous ? "上一位" : "下一位"
        return Button {
            guard let role = ui.detail else { return }
            let count = ListenerRole.allCases.count
            let next = ListenerRole.allCases[(role.id + offset + count) % count]
            ui.family = next.family
            ui.detail = next
        } label: {
            Image(systemName: previous ? "chevron.left" : "chevron.right")
                .frame(width: 30, height: 38).contentShape(Rectangle())
        }.buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel(hint).help(hint)
    }
}
