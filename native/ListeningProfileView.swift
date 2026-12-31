import SwiftUI

// Use the live count at the moment of a destructive change. Neither the
// Settings window nor the editor owns another copy of any pending audio.
extension Deck {
    var memoryClearNotice: String {
        let detail = "将清除本机的偏好、纠正记录、不自动播放的名单、养料、学习记录和最近听过的副本。已保存的收藏和生成器曲库会保留。"
        return unsavedFavoriteCount == 0 ? detail : detail + "\n\n还有 \(unsavedFavoriteCount) 首未保存。清空记忆会放弃这些录音。"
    }

    func confirmFavoriteLoss(for action: String) -> Bool {
        let count = unsavedFavoriteCount
        guard count > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = "还有 \(count) 首收藏未保存"
        alert.informativeText = "\(action)会放弃仍未保存的录音。已保存的收藏会保留。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "放弃待保存并" + action).hasDestructiveAction = true
        return alert.runModal() == .alertSecondButtonReturn
    }
}

private final class ProfileUI: ObservableObject {
    @Published var confirmClear = false
    @Published var resetSampling = false
    @Published var resetLanguage = false
    @Published var resetTempo = false
    @Published var gallery = false
    @Published var showAll = false
}

struct ListeningProfileView: View {
    @ObservedObject var memory: ListeningMemory
    let deck: Deck
    let pine: Color
    let muted: Color
    @StateObject private var ui = ProfileUI()
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let insights = memory.enabled ? memory.insights : []
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("听歌画像").font(.system(size: 17, weight: .semibold))
                Spacer()
                Toggle("记忆", isOn: Binding(get: { memory.enabled }, set: { enabled in
                    guard enabled != memory.enabled,
                          deck.confirmFavoriteLoss(for: enabled ? "恢复记忆" : "暂停记忆") else { return }
                    memory.setEnabled(enabled)
                }))
                    .toggleStyle(.switch).controlSize(.small).tint(pine)
                    .font(.system(size: 12)).foregroundStyle(muted)
                    .iconHint(memory.enabled ? "暂停记录和使用偏好" : "恢复记录和使用偏好", at: .bottomTrailing)
            }.frame(height: 24).zIndex(1)

            if let issue = memory.saveError {
                Text(issue).font(.system(size: 12))
                    .foregroundStyle(scheme == .dark ? Color.orange : Color(red: 0.69, green: 0.28, blue: 0.14))
                    .fixedSize(horizontal: false, vertical: true).padding(.top, 10)
            }

            portrait(insights)
            if memory.hasMemory {
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        preferences(insights)
                        if !memory.excludedRecordings.isEmpty {
                            Divider().padding(.vertical, 12)
                            excludedRecordings
                        }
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
            Button("清空记忆", role: .destructive) { ui.showAll = false; memory.clear() }
        } message: {
            Text(deck.memoryClearNotice)
        }
        .alert("重新学习旋律变化？", isPresented: $ui.resetSampling) {
            Button("取消", role: .cancel) {}
            Button("重新学习", role: .destructive) { memory.resetPresetEvidence() }
        } message: {
            Text("仅用今后的听歌行为判断你喜欢的变化程度和重复方式。保留喜欢、播放记录、主动要求和其他偏好。")
        }
        .alert("重新学习人声语种？", isPresented: $ui.resetLanguage) {
            Button("取消", role: .cancel) {}
            Button("重新学习", role: .destructive) { memory.resetLanguageEvidence() }
        } message: {
            Text("清除之前喜欢和回听对语种推荐的影响。保留收藏、播放记录和你明确指定的语种。")
        }
        .alert("重新学习音乐速度？", isPresented: $ui.resetTempo) {
            Button("取消", role: .cancel) {}
            Button("重新学习", role: .destructive) { memory.resetTempoEvidence() }
        } message: {
            Text("从今后的喜欢、主动回听和跳过重新判断常听的 BPM。保留收藏、播放记录和你明确指定的速度。")
        }
    }

    private func preferences(_ insights: [ListeningMemory.Insight]) -> some View {
        let excluded = memory.excludedTraits
        let defaults = memory.declaredSettings.applying(to: Direction()).label
        let corrected = MusicTrait.allCases.filter(memory.correctedTraits.contains)
        let arrangement = memory.enabled ? memory.learnedArrangement : nil
        let single = arrangement == nil && memory.enabled ? memory.learnedInstrumentRole : nil
        let pattern = memory.currentTimePattern
        let correctedRoles = memory.correctedArrangements
        let ignoredParts = memory.correctedInstrumentRoles
        let band = memory.learnedBand
        let ignoredBands = memory.enabled ? memory.correctedBandColors : []
        let performance = memory.learnedPerformance
        let ignoredPerformances = memory.enabled ? memory.correctedPerformances : []
        let general = insights.filter { $0.trait != band?.color.family }
        let extra = (arrangement == nil && single == nil ? 0 : 1) + (band == nil ? 0 : 1)
        let visibleDetails = extra + (performance == nil ? 0 : 1)
        let count = general.count + visibleDetails
        let declared = memory.declaredSettings
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("听歌偏好").font(.system(size: 13, weight: .semibold))
                if count > 4 {
                    Button(ui.showAll ? "收起" : "查看全部 \(count) 项") { ui.showAll.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(pine)
                }
                Spacer()
                if memory.likedCount > 0 {
                    Text("喜欢记录 · \(memory.likedCount) 首")
                        .font(.system(size: 11)).foregroundStyle(muted)
                        .help("只统计听歌记忆里保存的喜欢。仅本次或暂停记忆时收藏的歌曲可以离线听，不会补记为偏好。")
                }
            }
            if let band { bandRow(band.color, insight: band) }
            ForEach(ignoredBands, id: \.self) { color in
                bandRow(color)
            }
            if let performance { performanceRow(performance.style, insight: performance) }
            ForEach(ignoredPerformances, id: \.self) { style in
                performanceRow(style)
            }
            if !defaults.isEmpty {
                Text("本地偏好 · " + defaults)
                    .font(.system(size: 12)).foregroundStyle(pine)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("来自明确记住的全曲要求。实际录音可能有差异，可在下方忘记对应的养料。")
            }
            if !excluded.isEmpty || !declared.excludedColors.isEmpty {
                let broad = MusicTrait.allCases.filter(excluded.contains).map(\.title)
                let specific = Piece.BandColor.allCases.filter(declared.excludedColors.contains).map(\.rawValue)
                let names = (broad + specific).joined(separator: "、")
                Text("自动选曲时避开\(names)")
                    .font(.system(size: 12)).foregroundStyle(pine)
                    .fixedSize(horizontal: false, vertical: true)
                    .help("想临时换口味，说「今天想听…」。想撤销长期偏好，在下方忘记对应的养料。")
            } else if defaults.isEmpty && count == 0 && corrected.isEmpty && correctedRoles.isEmpty && ignoredParts.isEmpty && ignoredBands.isEmpty && ignoredPerformances.isEmpty {
                Text(memory.enabled ? "听歌记录还不多，偏好会在这里慢慢显现。" : "重新开启记忆后可查看偏好。")
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            if memory.enabled {
                TimelineView(.periodic(from: .now, by: 60)) { _ in
                    let recent = memory.recentFocusTraits
                    if !recent.isEmpty {
                        HStack(spacing: 8) {
                            let names = recent.map(\.title).joined(separator: "、")
                            Text("最近偏向 · " + names)
                                .font(.system(size: 12)).foregroundStyle(pine)
                                .lineLimit(1).truncationMode(.tail)
                                .help("近 6 小时主动回听或连续喜欢的歌曲里有" + names + "。")
                            Spacer(minLength: 0)
                            Button("取消优先") { memory.dismissRecentFocus() }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(muted)
                                .fixedSize()
                                .help("取消这次优先推荐，保留收藏和听歌记录。新的回听和喜欢仍会影响选曲。")
                                .accessibilityLabel("取消最近偏好的优先推荐")
                        }
                    }
                }
            }
            if memory.enabled && (pattern != nil || !memory.usesTimeOfDay) {
                Toggle(isOn: Binding(get: { memory.usesTimeOfDay }, set: { memory.setUsesTimeOfDay($0) })) {
                    VStack(alignment: .leading, spacing: 3) {
                        if let pattern {
                            Text(pattern.period + "偏好 · " + pattern.traits.prefix(3).map(\.title).joined(separator: "、"))
                                .foregroundStyle(pine).fixedSize(horizontal: false, vertical: true)
                            Text("近 30 天有 \(pattern.days) 天在不同时段做了不同选择")
                                .font(.system(size: 11)).foregroundStyle(muted)
                        } else {
                            Text("按时段推荐").foregroundStyle(muted)
                        }
                    }
                }
                .toggleStyle(.switch).controlSize(.mini).tint(pine).font(.system(size: 12))
                .accessibilityLabel("按时段推荐")
                .help("仅根据最近喜欢和主动回听的时间调整选曲。关闭后仍使用长期偏好。")
            }
            if memory.enabled {
                tempoRow
                languageRow
                let inferred = memory.declaredSampling ? nil : memory.inferredPreset
                VStack(alignment: .leading, spacing: 3) {
                    Toggle("按听歌习惯调整旋律变化", isOn: Binding(
                        get: { memory.learnsPresets }, set: { memory.setLearnsPresets($0) }))
                        .toggleStyle(.switch).controlSize(.mini).tint(pine).font(.system(size: 12))
                        .foregroundStyle(pine)
                    HStack(spacing: 6) {
                        Text(inferred.map { "近两周的初步偏好 · " + $0.title } ??
                             (memory.learnsPresets ? "本机 Flash · 明确说过的要求优先" : "已关闭自动调整，仍可主动指定"))
                            .foregroundStyle(muted)
                        if inferred != nil {
                            Spacer(minLength: 0)
                            Button("重新学习") { ui.resetSampling = true }
                                .buttonStyle(.plain).foregroundStyle(pine)
                                .accessibilityLabel("重新学习旋律变化和重复偏好")
                        }
                    }.font(.system(size: 11))
                }
                .help("在相似配器的不同录音间对比喜欢、主动回听、听完和早跳。关闭后不再记录或使用这项推断，保留已有记录。")
            }
            if let arrangement {
                arrangementRow(arrangement.roles, recordings: arrangement.recordings)
            } else if let single {
                instrumentRow(single.role, insight: single)
            }
            ForEach(general.prefix(ui.showAll ? general.count : (4 - visibleDetails))) { insight in
                HStack(spacing: 12) {
                    HStack(spacing: 7) {
                        Text(insight.declared && declared.bandColor?.family == insight.trait
                             ? (declared.bandColor?.rawValue ?? insight.title) : insight.title)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(pine).fixedSize()
                        Text(insight.established ? "长期" : "初步")
                            .font(.system(size: 10)).foregroundStyle(muted).fixedSize()
                        Spacer(minLength: 2)
                        ViewThatFits(in: .horizontal) {
                            Text(insight.evidence).fixedSize()
                            Text(insight.evidence.replacingOccurrences(of: " ", with: ""))
                                .multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                        }
                        .font(.system(size: 11)).foregroundStyle(muted)
                    }
                    .accessibilityElement(children: .combine)
                    if !insight.declared {
                        correctionButton(insight.title, restore: false) {
                            memory.setCorrected(true, trait: insight.trait)
                        }
                    }
                }
            }
            if !corrected.isEmpty || !correctedRoles.isEmpty || !ignoredParts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("已纠正 · 忽略以下推断，仍听你的指令。")
                        .font(.system(size: 11)).foregroundStyle(muted)
                    ForEach(correctedRoles, id: \.self) { roles in
                        arrangementRow(roles)
                    }
                    ForEach(ignoredParts, id: \.self) { role in
                        instrumentRow(role)
                    }
                    ForEach(corrected, id: \.self) { trait in
                        HStack {
                            Text(trait.title).font(.system(size: 12)).foregroundStyle(muted)
                            Spacer()
                            correctionButton(trait.title, restore: true) {
                                memory.setCorrected(false, trait: trait)
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    private var tempoRow: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            let insight = memory.inferredTempo
            let settings = memory.declaredSettings
            VStack(alignment: .leading, spacing: 3) {
                Toggle("按听歌习惯推荐音乐速度", isOn: Binding(
                    get: { memory.learnsTempo }, set: { memory.setLearnsTempo($0) }))
                    .toggleStyle(.switch).controlSize(.mini).tint(pine).font(.system(size: 12))
                    .foregroundStyle(pine)
                HStack(spacing: 6) {
                    if !memory.learnsTempo {
                        Text("已暂停 BPM 学习和推荐")
                    } else if let fixed = settings.bpm {
                        Text("优先使用你指定的 \(fixed) BPM")
                    } else if !settings.excluded.tempos.isEmpty ||
                                memory.declaredTraits.contains(where: { $0.group == "tempo" }) ||
                                memory.excludedTraits.contains(where: { $0.group == "tempo" }) {
                        Text("优先使用你指定的速度要求")
                    } else if memory.restingTempo {
                        Text("最近跳过了两首相近的歌，暂不优先这个速度")
                    } else if let insight {
                        Text("约 \(insight.bpm) BPM · 近 30 天有 \(insight.days) 天选过，共 \(insight.recordings) 首")
                    } else {
                        Text("从不同日子喜欢和主动回听的歌里学习")
                    }
                    if memory.hasTempoEvidence {
                        Spacer(minLength: 0)
                        Button("重新学习") { ui.resetTempo = true }
                            .buttonStyle(.plain).foregroundStyle(pine).fixedSize()
                            .accessibilityLabel("重新学习音乐速度")
                    }
                }.font(.system(size: 11)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
            .help("BPM 表示每分钟的拍数，取自本地歌曲的生成要求。近 30 天内，至少 2 天主动选过 3 首速度相近的歌才会推荐。每五首留一首探索。")
        }
    }

    private var languageRow: some View {
        TimelineView(.periodic(from: .now, by: 60)) { _ in
            let insight = memory.inferredLanguage
            let settings = memory.declaredSettings
            VStack(alignment: .leading, spacing: 3) {
                Toggle("按听歌习惯推荐人声语种", isOn: Binding(
                    get: { memory.learnsLanguage }, set: { memory.setLearnsLanguage($0) }))
                    .toggleStyle(.switch).controlSize(.mini).tint(pine).font(.system(size: 12))
                    .foregroundStyle(pine)
                HStack(spacing: 6) {
                    if !memory.learnsLanguage {
                        Text("已暂停语种学习和推荐")
                    } else if settings.language != nil || !settings.excluded.languages.isEmpty {
                        Text("按你明确指定的语种要求生成")
                    } else if let insight {
                        Text("\(insight.language.rawValue) · 近 30 天中有 \(insight.days) 天选过，共 \(insight.recordings) 首")
                    } else {
                        Text("根据近 30 天的喜欢和主动回听学习")
                    }
                    if memory.hasLanguageEvidence {
                        Spacer(minLength: 0)
                        Button("重新学习") { ui.resetLanguage = true }
                            .buttonStyle(.plain).foregroundStyle(pine).fixedSize()
                            .accessibilityLabel("重新学习人声语种")
                    }
                }.font(.system(size: 11)).foregroundStyle(muted).fixedSize(horizontal: false, vertical: true)
            }
            .help("只统计已知生成语种的本机人声曲。同一首只算一次。至少 2 天、3 首且明显偏向一种语言，才优先推荐。纯音乐仍然是纯音乐。")
        }
    }

    private func bandRow(_ color: Piece.BandColor, insight: ListeningMemory.BandInsight? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(insight == nil ? "已忽略对「" + color.rawValue + "」的推断" : color.rawValue)
                    .font(.system(size: insight == nil ? 12 : 13, weight: .medium))
                    .foregroundStyle(insight == nil ? muted : pine)
                if let insight {
                    Text("近 30 天内喜欢或主动回听 \(insight.recordings) 首，分布在 \(insight.days) 天")
                        .font(.system(size: 11)).foregroundStyle(muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .help(insight == nil ? "恢复后会重新参考已有收听记录" : "来自本地录音的生成要求。点「猜错了」只忽略这个细分风格，保留其他偏好。")
            Spacer(minLength: 0)
            correctionButton(color.rawValue, restore: insight == nil) {
                memory.setCorrected(insight != nil, bandColor: color)
            }
        }
    }

    private func performanceRow(_ style: Piece.BandStyle, insight: ListeningMemory.PerformanceInsight? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(insight == nil ? "已忽略 · " + style.label : style.label)
                    .font(.system(size: insight == nil ? 12 : 13, weight: .medium))
                    .foregroundStyle(insight == nil ? muted : pine)
                if let insight {
                    Text("近 30 天里，有 \(insight.days) 天喜欢或主动回听过，共 \(insight.recordings) 首")
                        .font(.system(size: 11)).foregroundStyle(muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .help(insight == nil ? "恢复后会重新参考已有的喜欢与回听" : "依据这些本地录音的演奏要求推断。只影响同曲风的自动编配，不会改变播放音量。")
            Spacer(minLength: 0)
            correctionButton(style.label, restore: insight == nil) {
                memory.setCorrected(insight != nil, performance: style)
            }
        }
    }

    private func instrumentRow(_ role: ListeningMemory.InstrumentRole, insight: ListeningMemory.RoleInsight? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let insight {
                    Text(role.cue + " · 初步").font(.system(size: 13, weight: .medium)).foregroundStyle(pine)
                    Text("近 30 天里，有 \(insight.days) 天喜欢或主动回听过，共 \(insight.recordings) 首")
                        .font(.system(size: 11)).foregroundStyle(muted)
                } else {
                    Text(role.cue).font(.system(size: 12)).foregroundStyle(muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            .help("根据本地录音生成时指定的主奏或伴奏推断。纠正这项推断会保留对乐器本身的偏好。")
            Spacer(minLength: 0)
            correctionButton(role.cue, restore: insight == nil) {
                memory.setCorrected(insight != nil, instrumentRole: role)
            }
        }
    }

    private func arrangementRow(_ roles: ListeningMemory.Arrangement, recordings: Int? = nil) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let recordings {
                    Text(roles.cue).font(.system(size: 13, weight: .medium)).foregroundStyle(pine)
                    Text("近 90 天喜欢或主动回听过 \(recordings) 首这样的歌")
                        .font(.system(size: 11)).foregroundStyle(muted)
                } else {
                    Text(roles.cue).font(.system(size: 12)).foregroundStyle(muted)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            correctionButton(roles.cue, restore: recordings == nil) {
                memory.setCorrected(recordings != nil, arrangement: roles)
            }
        }
    }

    private func correctionButton(_ subject: String, restore: Bool, action: @escaping () -> Void) -> some View {
        let title = restore ? "恢复" : "猜错了"
        let hint = restore ? "重新根据听歌记录推断这项偏好" : "忽略这项推断，保留收藏和听歌记录"
        return Button(action: action) {
            Text(title).font(.system(size: 11)).fixedSize()
                .frame(minWidth: 36, minHeight: 22, alignment: .trailing).contentShape(Rectangle())
        }
        .buttonStyle(.plain).foregroundStyle(pine)
        .help(hint).accessibilityLabel("\(subject)，\(title)").accessibilityHint(hint)
    }

    private var excludedRecordings: some View {
        let list = memory.excludedRecordings
        return DisclosureGroup {
            LazyVStack(alignment: .leading, spacing: 6) {
                Text("仍可手动回听，其他同风格的歌照常播放。")
                    .font(.system(size: 11)).foregroundStyle(muted)
                ForEach(list) { item in
                    HStack(spacing: 8) {
                        Text(item.title).lineLimit(1).help(item.title)
                        Spacer(minLength: 2)
                        Text(item.date, format: .dateTime.month(.twoDigits).day(.twoDigits))
                            .monospacedDigit().foregroundStyle(muted)
                        Button("恢复") { memory.allowRecording(item.key) }
                            .buttonStyle(.plain).foregroundStyle(pine)
                            .accessibilityLabel("允许自动播放「\(item.title)」")
                            .help("允许自动播放这首歌，当前音乐继续。")
                    }
                }
            }.font(.system(size: 12)).padding(.top, 6)
        } label: {
            Text("不自动播放 · \(list.count) 首").font(.system(size: 13, weight: .semibold))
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
                Text(memory.enabled ? "按 ⌘L 说「记住我喜欢轻柔的钢琴」。只想这次听，可以勾选「仅本次」。"
                                    : "暂停期间，新增的养料只用于本次播放。")
                    .font(.system(size: 12)).foregroundStyle(muted)
            }
            ForEach(entries) { note in
                HStack(spacing: 6) {
                    Text(note.text).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 3)
                    Text(note.date, format: .dateTime.month(.twoDigits).day(.twoDigits).locale(Locale(identifier: "zh_CN")))
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(muted).fixedSize()
                    Button {
                        guard deck.confirmFavoriteLoss(for: "忘记这条养料") else { return }
                        memory.forget(note.id)
                    } label: {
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

    private func portrait(_ insights: [ListeningMemory.Insight]) -> some View {
        let role = ListenerRole.match(insights)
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
