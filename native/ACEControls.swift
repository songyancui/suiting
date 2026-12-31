import Foundation

/// Typed input for the pinned local ACE runtime. Only known musical options
/// enter the HTTP request. Device, file and service settings are never parsed.
struct ACEControls: Equatable, Sendable {
    var seed: Int?
    var sampler: String?
    var steps: Int?
    var cfg: Double?
    var score: Bool?
    var streaming: Bool?
    // nil keeps the normal LIVE policy. A speed request is a renderer
    // setting, not evidence that the listener likes a quicker beat.
    var quickRender: Bool?
    var sampling: [String: [String: Double]] = [:]

    /// A musical choice that can be compared across recordings. Numeric
    /// experiments and simultaneous changes to both dimensions are ambiguous.
    enum Preset: String, Codable, CaseIterable, Sendable {
        case standard, varied, steady, lessRepetition, moreRepetition
        var title: String {
            switch self {
            case .standard: "默认变化"
            case .varied: "更多变化"
            case .steady: "旋律更稳"
            case .lessRepetition: "少重复"
            case .moreRepetition: "多重复"
            }
        }
        var edit: Edit? {
            switch self {
            case .standard: nil
            case .varied: .variation(1)
            case .steady: .variation(-1)
            case .lessRepetition: .repetition(1)
            case .moreRepetition: .repetition(-1)
            }
        }
    }
    private(set) var namedPreset: Preset?
    var feedbackPreset: Preset? {
        guard seed == nil, sampler == nil, steps == nil, cfg == nil, score == nil,
              streaming == nil, quickRender == nil else { return nil }
        if sampling.isEmpty { return .standard }
        guard let namedPreset, let edit = namedPreset.edit else { return nil }
        var plain = Self()
        plain.apply(edit)
        return sampling == plain.sampling ? namedPreset : nil
    }

    private static let solvers = ["midpoint", "ab3", "euler", "euler16", "euler50"]
    private static let stages = ["music", "abc", "plan"]
    private static let ranges: [String: ClosedRange<Double>] = [
        "temperature": 0.05...2, "top_k": 1...1000, "top_p": 0.01...1,
        "penalty": 1...2, "window": 0...100
    ]

    var needsFlash: Bool {
        sampler != nil || steps != nil || cfg != nil || score != nil || streaming != nil || quickRender != nil || !sampling.isEmpty
    }

    /// Freeze the same render decision for the POST, preview clock and
    /// continuity checks. Switching LIVE later must not shorten a running song.
    func renderSettings(supported: Bool, shortage: Bool, automatic: Bool, instrumental: Bool,
                        bpm: Int, beats: Int?, duration: Int) -> (fast: Bool, seconds: Int) {
        let autoFast = shortage && instrumental && (24...60).contains(duration)
        let fast = supported && (quickRender ?? autoFast) && sampler == nil && steps == nil
        guard fast, quickRender == nil, automatic, (55...60).contains(duration), bpm > 0, (beats ?? 4) > 0 else {
            return (fast, duration)
        }
        // Two windows cover 51.2 seconds. Align the end to a bar when possible.
        let bar = Double(beats ?? 4) * 60 / Double(bpm)
        let aligned = Int(((48 / bar).rounded() * bar).rounded())
        return (fast, (46...50).contains(aligned) ? aligned : 48)
    }

    var valid: Bool {
        if let seed, !(0...2_147_483_646).contains(seed) { return false }
        if let sampler, !Self.solvers.contains(sampler) { return false }
        if let steps, !(1...100).contains(steps) { return false }
        if let cfg, !(1...20).contains(cfg) { return false }
        for (stage, fields) in sampling {
            guard Self.stages.contains(stage), !fields.isEmpty else { return false }
            for (key, value) in fields {
                guard Self.ranges[key]?.contains(value) == true else { return false }
                if (key == "window" || key == "top_k") && value.rounded() != value { return false }
            }
        }
        return true
    }

    enum Edit: Equatable, Sendable {
        case seed(Int?), sampler(String?), steps(Int?), cfg(Double?), score(Bool?), streaming(Bool?)
        case quickRender(Bool?)
        case sample(String, String, Double?)
        case variation(Int), repetition(Int)
        case reset, invalid(String)

        // Only explicit musical preferences generalize across sessions.
        // An experiment with a particular solver or seed remains local.
        var musical: Bool {
            switch self {
            case .variation, .repetition: return true
            default: return false
            }
        }
    }

    mutating func apply(_ edit: Edit) {
        switch edit {
        case .seed(let n): seed = n
        case .sampler(let name): sampler = name; if name != nil { quickRender = nil }
        case .steps(let n): steps = n; if n != nil { quickRender = nil }
        case .cfg(let n): cfg = n
        case .score(let value): score = value
        case .streaming(let value): streaming = value
        case .quickRender(let value):
            if value == nil || (sampler == nil && steps == nil) { quickRender = value }
        case .sample(let stage, let key, let n):
            namedPreset = nil
            sampling[stage, default: [:]][key] = n
            if sampling[stage]?.isEmpty == true { sampling[stage] = nil }
        case .variation(let amount):
            // Change only the music-token sampler. Do not loosen the plan
            // or rewrite the explicitly requested voice, cast or tempo.
            apply(.sample("music", "temperature", amount == 0 ? nil : amount > 0 ? 1.09 : 0.87))
            apply(.sample("music", "top_k", amount == 0 ? nil : amount > 0 ? 135 : 72))
            apply(.sample("music", "top_p", amount == 0 ? nil : amount > 0 ? 0.97 : 0.90))
            namedPreset = amount == 0 ? nil : amount > 0 ? .varied : .steady
        case .repetition(let amount):
            apply(.sample("music", "penalty", amount == 0 ? nil : amount > 0 ? 1.28 : 1.12))
            apply(.sample("music", "window", amount == 0 ? nil : amount > 0 ? 68 : 40))
            namedPreset = amount == 0 ? nil : amount > 0 ? .lessRepetition : .moreRepetition
        case .reset: self = ACEControls()
        case .invalid: break
        }
    }

    // Match complete clauses. In particular, "生成快一点" controls
    // inference, whereas "再快一点" still means musical tempo.
    private static let renderSpeed = try! NSRegularExpression(pattern:
        #"^(?:(?:我希望|希望|麻烦|能不能|可以)?(?:再)?(?<negative>不要|别|不用|不必)?(?:让|再)?(?:"# +
        #"(?:生成|推理|渲染)(?:的?速度)?(?:再|稍微|更|变)?(?<slower>慢|快)(?:一?点儿?|一?些|点吧)?|"# +
        #"(?:加速|加快|快速|快一?点)(?:生成|推理|渲染)(?:速度)?|生成速度优先)(?:了|吧|吗)?(?:但(?:是)?(?:速度|节奏|拍速)(?:不要变|别快|不变))?|"# +
        #"(?<disable>don't |don’t |do not )?(?:make (?:generation|rendering) faster|(?:render|generate) (?:a little faster|faster|more quickly)|(?:fast|faster) (?:rendering|generation))(?: please)?)$"#)

    private static func speedEdit(_ text: String) -> Edit? {
        guard let match = renderSpeed.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let negative = match.range(withName: "negative").location != NSNotFound ||
            match.range(withName: "disable").location != NSNotFound
        let slow = Range(match.range(withName: "slower"), in: text).map { text[$0] == "慢" } ?? false
        return .quickRender(negative == slow)
    }

    private static let assignment = try! NSRegularExpression(pattern:
        #"^(?:sampling\.)?(?:(音乐|音符|乐谱|谱面|编曲|计划|music|plan|abc)[. ]*)?"# +
        #"(固定种子|起始种子|随机种子|种子|seed|采样器|sampler|采样步数|推理步数|步数|steps|引导强度|引导系数|cfg(?:[_ ]scale)?|采样温度|温度|temperature|top[_ -]?[kp]|重复惩罚|penalty|重复窗口|window|abc|streaming)"# +
        #"\s*(?:改成|改为|设为|设置为|用|为|=|:|：)?\s*(默认|自动|default|auto|[+-]?[0-9]*\.?[0-9]+|[a-z][a-z0-9_-]*|开|关|开启|关闭)(?:步)?$"#)

    static func parse(_ raw: String) -> Edit? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: #"^(?:请帮我|请|帮我|please\s+|我喜欢|喜欢|i like\s+)\s*"#, with: "", options: .regularExpression)
        switch t {
        case "变化丰富一点", "更有变化", "变化多一点", "变化多一些", "多一些变化", "多点变化", "变化大一点",
             "旋律更有变化", "旋律多点变化", "更有创意", "更有新意", "大胆一点", "more variety", "more variation", "more creative":
            return .variation(1)
        case "变化少一点", "变化小一点", "旋律稳定一点", "旋律稳一点", "稳定一点", "保守一点", "不要太多变化",
             "不要变化太大", "less variation", "less variety", "more consistent": return .variation(-1)
        case "恢复默认变化", "变化恢复默认", "reset variation": return .variation(0)
        case "少重复", "少重复一点", "少一点重复", "少一些重复", "别太重复", "不要太重复", "不要重复", "减少重复", "减少旋律重复", "旋律少重复",
             "别老是重复", "less repetition", "less repetitive", "avoid repetition": return .repetition(1)
        case "多重复一点", "多重复", "多重复主旋律", "more repetition": return .repetition(-1)
        case "重复恢复默认", "恢复默认重复", "reset repetition": return .repetition(0)
        case "先写谱", "先写乐谱", "开启乐谱", "开启abc", "开启 abc", "启用乐谱", "先谱曲", "use score", "enable score": return .score(true)
        case "不写谱", "不写乐谱", "关闭乐谱", "关闭abc", "关闭 abc", "跳过写谱", "不要乐谱", "skip score", "disable score": return .score(false)
        case "乐谱自动", "自动写谱", "auto score": return .score(nil)
        case "整首生成", "整曲生成", "整曲渲染", "一次生成整曲", "关闭流式生成", "关闭流式", "关流式",
             "整首生成后播放", "整首生成再播放", "先整首生成再播放", "等整首生成再播放", "整首生成完再听",
             "等整首生成结束再播", "等生成完再播", "等成品再播", "生成完再播放", "整首生成吧",
             "改为整曲生成", "切换到整首生成", "流式生成改成整首生成", "whole song rendering",
             "full song rendering", "disable streaming", "turn off streaming", "turn streaming off":
            return .streaming(false)
        case "流式生成", "开启流式生成", "打开流式生成", "开启流式", "开流式", "用流式生成", "切换到流式生成",
             "边生成边播放", "边生成边听", "流式播放", "整曲生成改成流式生成", "streaming on", "enable streaming",
             "turn streaming on", "turn on streaming": return .streaming(true)
        case "流式自动", "流式生成自动", "渲染方式自动", "自动流式", "自动选择渲染方式", "恢复自动流式生成",
             "恢复默认渲染方式", "根据库存自动切换", "按库存自动选择", "自动随库存", "跟随库存自动切换",
             "切回自动", "恢复自动", "automatic streaming", "reset streaming": return .streaming(nil)
        case "别再加速了", "关闭生成加速", "disable fast rendering": return .quickRender(false)
        case "恢复自动生成速度", "恢复默认生成速度", "自动恢复生成速度", "生成速度自动", "auto render speed":
            return .quickRender(nil)
        case "随机种子", "换个种子", "取消固定种子", "random seed": return .seed(nil)
        case "重置生成参数", "恢复默认生成参数", "重置采样参数", "reset generation settings": return .reset
        default: break
        }
        if let edit = speedEdit(t) { return edit }
        if t.range(of: #"^(?:不要|别|不用|不)(?:开启|打开|用)?(?:流式(?:生成|播放)?|边生成边播放|边生成边听)$|^(?:don't|don’t|do not) (?:enable|turn on) streaming$"#, options: .regularExpression) != nil {
            return .streaming(false)
        }
        if t.range(of: #"^(?:不要|别|不用|不)(?:(?:关闭|关掉|关)流式(?:生成)?|(?:等)?整(?:曲|首歌?)生成(?:完)?(?:再播(?:放)?|再放)?)$|^(?:don't|don’t|do not) (?:disable|turn off) streaming$"#, options: .regularExpression) != nil {
            return .streaming(true)
        }
        guard let match = assignment.firstMatch(in: t, range: NSRange(t.startIndex..., in: t)) else { return nil }
        func group(_ i: Int) -> String {
            guard let r = Range(match.range(at: i), in: t) else { return "" }
            return String(t[r])
        }
        let prefix = group(1), key = group(2), value = group(3)
        let reset = ["默认", "自动", "default", "auto"].contains(value)
        let number = Double(value)
        if prefix.isEmpty {
            switch key {
            case "固定种子", "起始种子", "随机种子", "种子", "seed":
                if reset { return .seed(nil) }
                guard let n = Int(value), (0...2_147_483_646).contains(n) else { return .invalid("种子需为 0 到 2147483646 的整数") }
                return .seed(n)
            case "采样器", "sampler":
                if reset { return .sampler(nil) }
                guard solvers.contains(value) else { return .invalid("采样器可选 midpoint、ab3、euler、euler16 或 euler50") }
                return .sampler(value)
            case "采样步数", "推理步数", "步数", "steps":
                if reset { return .steps(nil) }
                guard let n = Int(value), (1...100).contains(n) else { return .invalid("推理步数需为 1 到 100 的整数") }
                return .steps(n)
            case "引导强度", "引导系数", "cfg", "cfg_scale", "cfg scale":
                if reset { return .cfg(nil) }
                guard let n = number, (1...20).contains(n) else { return .invalid("引导强度范围为 1 到 20") }
                return .cfg(n)
            case "abc", "streaming":
                let flag: Bool?
                if reset { flag = nil }
                else if ["1","true","on","开","开启"].contains(value) { flag = true }
                else if ["0","false","off","关","关闭"].contains(value) { flag = false }
                else { return .invalid("请使用开、关或自动") }
                return key == "abc" ? .score(flag) : .streaming(flag)
            default: break
            }
        }
        let stage: String
        switch prefix {
        case "乐谱", "谱面", "abc": stage = "abc"
        case "计划", "编曲", "plan": stage = "plan"
        default: stage = "music"
        }
        let field: String
        switch key {
        case "采样温度", "温度", "temperature": field = "temperature"
        case "top k", "top-k", "topk", "top_k": field = "top_k"
        case "top p", "top-p", "topp", "top_p": field = "top_p"
        case "重复惩罚", "penalty": field = "penalty"
        case "重复窗口", "window": field = "window"
        default: return nil
        }
        if reset { return .sample(stage, field, nil) }
        guard let range = ranges[field], let n = number, range.contains(n) else {
            let limits = ranges[field]!
            return .invalid("\(key) 取值范围为 \(limits.lowerBound) 到 \(limits.upperBound)")
        }
        if (field == "top_k" || field == "window") && n.rounded() != n { return .invalid("\(key) 需为整数") }
        return .sample(stage, field, n)
    }

    var summary: String? {
        var labels = [String]()
        if let seed { labels.append("起始种子 \(seed)") }
        if let sampler { labels.append(sampler) }
        if let steps { labels.append("\(steps) 步") }
        if let cfg { labels.append("引导 \(cfg)") }
        if let score { labels.append(score ? "先写谱" : "跳过写谱") }
        if let streaming { labels.append(streaming ? "流式生成" : "整首生成") }
        if let quickRender { labels.append(quickRender ? "加快生成 · AB3 15 步" : "关闭生成加速") }
        for stage in Self.stages {
            guard var fields = sampling[stage] else { continue }
            if stage == "music" {
                for amount in [1, -1] {
                    for edit in [Edit.variation(amount), .repetition(amount)] {
                        var preset = Self()
                        preset.apply(edit)
                        guard let values = preset.sampling[stage], values.allSatisfy({ fields[$0.key] == $0.value }) else { continue }
                        switch edit {
                        case .variation: labels.append(amount > 0 ? "更多变化" : "变化更稳")
                        default: labels.append(amount > 0 ? "少重复" : "多重复")
                        }
                        for key in values.keys { fields.removeValue(forKey: key) }
                    }
                }
            }
            let title = stage == "abc" ? "乐谱" : stage == "plan" ? "编曲" : "音乐"
            for key in fields.keys.sorted() {
                if let n = fields[key] { labels.append("\(title) \(key) \(n.formatted(.number.grouping(.never)))") }
            }
        }
        return labels.isEmpty ? nil : labels.joined(separator: " · ")
    }
}
