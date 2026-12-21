import Foundation

// The preview only executes changes the local instrument can actually render.
struct Direction: Equatable, Sendable {
    enum Piano: String, Sendable { case more = "钢琴多些", less = "钢琴少些", off = "去掉钢琴" }
    enum Feel: String, Sendable { case calm = "舒缓些", brisk = "轻快些" }
    var piano: Piano?
    var feel: Feel?
    var request = ""
    var label: String { [piano?.rawValue, feel?.rawValue, request.isEmpty ? nil : request].compactMap { $0 }.joined(separator: " · ") }
    var amount: Double {
        switch piano { case .more: return 0.98; case .less: return 0.14; case .off: return 0; case nil: return 0.42 }
    }
    var bpm: Int { feel == .calm ? 60 : feel == .brisk ? 108 : 82 }
    var energy: Double { feel == .calm ? 0.17 : feel == .brisk ? 0.85 : 0.48 }

    private static func resets(_ line: String) -> Bool {
        ["恢复默认", "恢复原样", "取消调整", "按原来的", "清除调整"].contains { line.contains($0) }
    }

    func applying(_ text: String) -> Self? {
        let line = text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        func has(_ terms: String...) -> Bool { terms.contains { line.contains($0) } }
        if Self.resets(line) { return Self() }
        var next = self
        var recognized = false
        if has("钢琴", "鋼琴", "piano", "钢秦") {
            recognized = true
            if has("不要钢琴", "不要加钢琴", "不要再加钢琴", "不要有钢琴", "去掉钢琴", "没有钢琴", "别加钢琴", "不用钢琴", "不含钢琴", "不加钢琴", "无钢琴", "nopiano", "withoutpiano") { next.piano = .off }
            else if has("少点钢琴", "少一点钢琴", "少些钢琴", "少一些钢琴", "钢琴少", "钢琴再少", "少加", "减弱钢琴", "减少钢琴", "钢琴轻一点", "钢琴弱", "钢琴淡", "lesspiano", "钢琴小声", "不要太多钢琴", "钢琴太多", "钢琴再轻一点") { next.piano = .less }
            else if has("钢琴恢复", "恢复钢琴") { next.piano = nil }
            else { next.piano = .more }
        }
        if has("舒缓", "舒緩", "柔和", "安静", "慢", "放松", "轻柔", "平静", "缓和", "放缓", "舒展", "温柔", "静谧", "不要太快", "别太快", "slow", "calm", "softer") {
            recognized = true
            next.feel = has("不要太慢", "不要慢", "别太慢") ? .brisk : .calm
        } else if line.range(of: "快(?!乐)", options: .regularExpression) != nil || has("活泼", "有活力", "动感", "提速", "振奋", "欢快", "upbeat", "faster") {
            recognized = true
            next.feel = .brisk
        } else if has("恢复速度", "原来的速度", "正常速度") {
            recognized = true
            next.feel = nil
        }
        return recognized ? next : nil
    }
}

struct Piece: Identifiable, Equatable, Sendable {
    static let names = [
        "日落之前", "雨季以后", "夜航", "靠窗的位置", "岛屿来信", "月光停留",
        "晨间列车", "山外的云", "深海来电", "星期天的海", "绿荫", "风吹过站台",
        "石阶上的猫", "青梅时节", "风筝线", "蓝色邮筒", "空椅子", "小满",
        "橘子汽水", "上弦月", "檐下的燕子", "旧书摊", "海平面以北", "半杯晚霞",
        "留声机", "三月小径", "末班渡轮", "电车转弯", "野草莓", "一封慢信",
        "夜市散场", "雨滴练习曲", "松针与雪", "未完的拼图", "空白明信片", "六点零五",
        "第一盏路灯", "白帆远去", "风铃借宿", "雾里的桥", "青苔巷口", "桂花落在肩上",
        "漫长的午休", "潮汐表", "初霜", "旧车票", "落叶圆舞曲", "昨天的天气",
        "玻璃温室", "透明的伞", "候鸟南飞", "木窗框", "晚风散步", "雪地脚印",
        "再过一条街", "浮标", "遥远的汽笛", "起风的屋顶", "午后收音机", "雾散一刻",
        "橱窗倒影", "月台尽头", "小小天文馆", "无人公路", "路过你的花园", "栀子初开",
        "岸边来客", "铅笔画", "黄昏照相馆", "借一点星光", "河湾过夜", "春天的回声"
    ]
    let id: Int
    let direction: Direction
    var viaFlash = false
    // The player's temporary adjustment and the actual generation recipe are separate.
    var personalization: Direction?
    var savedTitle: String?
    var sunoID: String?
    var effectiveDirection: Direction { personalization ?? direction }
    var title: String { savedTitle ?? (Self.names[id % Self.names.count] + (id < Self.names.count ? "" : " · \(1 + id / Self.names.count)")) }
    var duration: Double { 16 * 4 * 60 / Double(effectiveDirection.bpm) }
    func audio() -> Data {
        let recipe = effectiveDirection
        return MusicPreview.render(seed: id + 11, bpm: recipe.bpm, piano: recipe.amount,
                                   energy: recipe.energy, duration: duration)
    }
}

extension Direction {
    /// Recreate a musical direction without copying a previous prompt, title, or lyrics.
    static func fromTraits(_ traits: Set<MusicTrait>) -> Direction? {
        var next = Direction()
        if traits.contains(.noPiano) { next.piano = .off }
        else if traits.contains(.sparsePiano) { next.piano = .less }
        else if traits.contains(.piano) { next.piano = .more }
        if traits.contains(.calm) != traits.contains(.brisk) {
            next.feel = traits.contains(.calm) ? .calm : .brisk
        }
        var cues = [String]()
        if let voice = voice(in: traits) { cues.append(voice.cue) }
        // Iterating the declaration order keeps the label and queue identity stable.
        for trait in MusicTrait.allCases where traits.contains(trait) {
            if trait.group == "style" || trait.group == "instrument" { cues.append(trait.cue) }
        }
        next.request = cues.joined(separator: "，")
        return next == Direction() ? nil : next
    }

    static func voice(in traits: Set<MusicTrait>) -> MusicTrait? {
        if traits.contains(.instrumental) { return .instrumental }
        if traits.contains(.femaleVoice) && traits.contains(.maleVoice) { return .vocal }
        if traits.contains(.femaleVoice) { return .femaleVoice }
        if traits.contains(.maleVoice) { return .maleVoice }
        return traits.contains(.vocal) ? .vocal : nil
    }

    private struct Clause {
        let text: String
        let traits: Set<MusicTrait>
        let keys: Set<String>

        init(_ text: String) {
            self.text = text
            traits = MusicTrait.fromNote(text)
            // A negative cue must also supersede a previous positive instruction.
            // Keep its original wording rather than treating the removed instrument as a preference.
            let subject = text.replacingOccurrences(
                of: #"不想|不要|不用|不含|不带|不喜欢|不需要|不加|不放|不听|去掉|去除|取消|拿掉|避免|别|没有|无|恢复|减少|少|(?i:\b(?:no|without|not|avoid|remove|drop|less)\b)"#,
                with: " ", options: .regularExpression)
            let mentions = subject == text ? traits : traits.union(MusicTrait.fromNote(subject))
            var aspects = Set(mentions.map(Self.key))
            // "不要摇滚" cancels rock only. "换成爵士" replaces the positive genre.
            if traits.contains(where: { $0.group == "style" }) { aspects.insert("style") }
            if text.contains("速度") && text.contains("恢复") { aspects.insert("tempo") }
            keys = aspects
        }

        static func key(_ trait: MusicTrait) -> String {
            trait.group == "instrument" || trait.group == "style" ? trait.rawValue : trait.group
        }

        // A compound instruction can have several independent aspects, e.g.
        // "舒缓的爵士女声". Preserve its other cues when replacing the singer.
        func retaining(except changed: Set<String>) -> [Self] {
            guard !keys.isDisjoint(with: changed) else { return [self] }
            let preserved = traits.filter { !changed.contains(Self.key($0)) && !changed.contains($0.group) }
            guard let direction = Direction.fromTraits(preserved) else { return [] }
            return direction.request.split(separator: "，").map { Self(String($0)) }
        }
    }

    /// Reduce successive spoken changes to the currently effective instructions.
    func adjustFlash(_ input: String) -> Direction {
        var next = self
        let separators = CharacterSet(charactersIn: "，。；,;！!\n")
        var free = request.components(separatedBy: separators).filter { !$0.isEmpty }.map(Clause.init)
        for part in input.components(separatedBy: separators) {
            let fragment = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !fragment.isEmpty else { continue }
            if Self.resets(fragment) {
                next = Direction()
                free.removeAll()
                continue
            }
            let change = Clause(fragment)
            let structured = next.applying(fragment)
            if let update = structured { next = update }
            free = free.filter { $0.text != fragment }.flatMap { $0.retaining(except: change.keys) }
            if structured == nil || !change.keys.isSubset(of: ["piano", "tempo"]) {
                free.append(change)
            }
        }
        // Bound the prompt without cutting a clause or dropping the newest turn.
        while free.count > 1 && free.reduce(0, { $0 + $1.text.count + 1 }) > 301 { free.removeFirst() }
        next.request = String(free.map(\.text).joined(separator: "，").prefix(300))
        return next
    }
}
