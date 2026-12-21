import Foundation

extension Piece {
    // Keep retries stable within the app, without starting every launch from the same melody.
    private static let sessionSeed = Int.random(in: 1...2_147_483_646)

    func flashPrompt() -> (caption: String, lyrics: String, bpm: Int, duration: Int, seed: Int) {
        let direction = effectiveDirection
        let index = max(0, id)
        let seed = (Self.sessionSeed + (index % 2_147_483_647) * 104_729) % 2_147_483_647
        let request = String(direction.request.prefix(300)).trimmingCharacters(in: .whitespacesAndNewlines)
        let line = request.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        func mentions(_ terms: String...) -> Bool { terms.contains { line.contains($0) } }

        // Empty lyrics is the Flash API's instrumental mode. Explicit instrumental
        // requests take precedence over both the rotation and any mention of a singer.
        let traits = MusicTrait.fromNote(request)
        let requestedVoice = Direction.voice(in: traits)
        let instrumental = requestedVoice == .instrumental || mentions("禁止人声", "禁止歌声", "禁止唱") ||
            (requestedVoice == nil && (mentions("不唱", "别唱", "不带唱", "novocal", "nolyrics", "nosinging") ||
                line.range(of: "(不想|不要|不带|别|不需要|没有|去掉|避免|不要有|禁止|取消|拿掉|无|沒|無).{0,6}([人男女][声聲]|唱|歌[声聲]|歌[词詞])", options: .regularExpression) != nil))
        let singing = requestedVoice != nil && !instrumental
        let vocalSlots = [3, 7, 10]
        let slot = vocalSlots.firstIndex(of: index % 12)
        let withVoice = !instrumental && (singing || slot != nil)
        let bpm = direction.feel == nil ? [78, 68, 74, 76, 82, 78, 80, 76, 72, 76, 80, 84][index % 12] : direction.bpm
        // End close to a complete 4/4 bar, around one minute.
        let bars = (Double(bpm) * 57 / 240).rounded()
        let duration = min(60, max(55, Int((bars * 240 / Double(bpm)).rounded())))
        var description = [String]()
        var lyrics = ""
        if withVoice {
            let voice = requestedVoice == .femaleVoice ? "female" :
                requestedVoice == .maleVoice ? "male" : (index / 4).isMultiple(of: 2) ? "female" : "male"
            description.append("Soft intimate \(voice) vocal in Mandarin Chinese, clear diction, natural phrasing, brief instrumental opening.")
            let ordinal = singing ? index : (index / 12) * vocalSlots.count + (slot ?? 0)
            lyrics = Self.verses[(ordinal + Self.sessionSeed % Self.verses.count) % Self.verses.count]
        } else {
            description.append("Instrumental only. No vocals, singing, humming or spoken words.")
        }
        if !request.isEmpty { description.append("音乐要求：\(request)。") }
        let arrangement = Self.arrangements[index % Self.arrangements.count]
        switch direction.piano {
        case .more:
            description.append("Prominent acoustic piano, " + Self.pianoParts[index % Self.pianoParts.count])
        case .less:
            let lead = request.isEmpty || (traits == [.instrumental] && !mentions("吉他", "吉它", "guitar"))
                ? "Guitar-led arrangement with " : "Include "
            description.append(lead + "just a few distant piano notes in the background.")
        case .off:
            description.append(request.isEmpty ? "Acoustic strings and guitar only, no piano or keyboards."
                               : "Respect the requested instrumentation, no piano.")
        case nil:
            if request.isEmpty { description.append(arrangement + ".") }
        }
        switch direction.feel {
        case .calm: description.append("Quiet, unhurried, sparse dynamics and long rests. Very little percussion.")
        case .brisk: description.append("Bright and buoyant, a crisp light pulse and a playful syncopated melody.")
        case nil:
            if index == 1 && request.isEmpty { description.append("Calm and unhurried, with plenty of space between phrases.") }
        }
        description.append("\(bpm) BPM, 4/4. " + Self.forms[index % Self.forms.count] + " Resolved ending with a short natural decay.")
        return (description.joined(separator: " "), lyrics, bpm, duration, seed)
    }

    private static let arrangements = [
        "Fingerpicked nylon guitar and muted upright bass",
        "Warm felt piano with a quiet bed of sustained strings",
        "Acoustic guitar with delicate harmonics and a soft cello counterline",
        "Chamber pop with a softly picked guitar and brushed percussion",
        "Light jazz trio with warm bass and muted trumpet",
        "Mellow electric guitar and spacious ambient textures",
        "Bamboo flute answered by gently plucked guzheng, long breath between phrases",
        "Close-miked upright piano beneath a small ensemble of pizzicato strings",
        "Bossa nova guitar, soft rim clicks and a lightly syncopated bass line",
        "Muted vibraphone, hand drums and brushed snare in a small jazz room",
        "Mandarin folk ballad with a bright mandolin and fingerpicked acoustic guitar",
        "Glass-like electronic pads, mallet melody and a quiet low pulse",
        "Clarinet over a rocking harp ostinato with distant viola harmonies",
        "Classical guitar duet in warm natural room acoustics",
        "Clean electric guitar, bass harmonics and a light indie rock backbeat",
        "Soul arrangement with soft organ chords and a gently dancing bass",
        "Lyrical piano trio with violin and cello taking alternating phrases",
        "Ambient marimba echoes over a slowly changing analog synth chord",
        "Muted cornet with sparse jazz piano and a walking upright bass",
        "Folk ballad on acoustic guitar and accordion with a lilting four-beat sway",
        "Gently strummed ukulele with pizzicato strings and hand percussion",
        "Nylon guitar, resonant open notes and subtle fret noises",
        "Quiet electronic soul, plucked synth and lightly swung drums",
        "Warm bass clarinet and flute with softly rippling harp"
    ]

    private static let pianoParts = [
        "flowing broken chords and an expressive melody.",
        "a delicate high register theme above soft sustained chords.",
        "a lyrical left hand answered by short treble phrases.",
        "a repeated two-note figure opening into rich harmonies."
    ]

    // A different cycle from the arrangements gives each return a new phrasing.
    private static let forms = [
        "Clear recurring motif with one gentle variation.",
        "A sparse opening gradually blooms, then returns to its first phrase.",
        "A short question and answer develops into a single long melody.",
        "Start with the hook, then thin the texture for a contrasting middle.",
        "Two interlocking phrases converge in unison near the close."
    ]

    // Original short verses. Rotate whole scenes instead of mixing unrelated lines.
    private static let verses = [
        """
        [Verse]
        最后那班车 绕过了海湾
        我把玻璃上的雾 擦去一半
        [Chorus]
        你看 远处那一盏
        从傍晚 一直等到船靠岸
        """,
        """
        [Verse]
        你从山的那一边寄来一朵云
        邮戳是昨夜的月亮
        [Chorus]
        等它落进窗前那口井
        我就寄回一整天的晴朗
        """,
        """
        [Verse]
        梧桐把影子挪过了长椅
        书还停在你折起的那一页
        [Chorus]
        蝉声歇一歇 风也歇一歇
        让我把这一行 慢慢读给你听
        """,
        """
        [Verse]
        楼下的小店收起了雨棚
        水珠顺着布边排成一行
        [Chorus]
        滴答 滴答 沿着石板响
        我们跟着它 一路唱回家
        """,
        """
        [Verse]
        早市的橘子滚出竹筐
        你追了几步 我弯下腰
        [Chorus]
        我们一人分一半
        半个清晨 都是橘子的香
        """,
        """
        [Verse]
        打开抽屉 找到那张旧船票
        背面画着一座小小的桥
        [Chorus]
        桥下的水还往东流吗
        那只纸船 如今漂到了哪
        """,
        """
        [Verse]
        玻璃房里 第一株薄荷醒了
        推开窗 浓雾散成小小的河
        [Chorus]
        借一阵风 送到你桌上
        替我说一声 早安啊
        """,
        """
        [Verse]
        你在楼顶教我认星座
        每一条线 我都连错
        [Chorus]
        错就错吧 那是我们的
        一只大鲸鱼 游过银河
        """,
        """
        [Verse]
        六点零五 厨房飘来米香
        门口放好 两只旧藤箱
        [Chorus]
        走吧 趁天还没有亮
        去看那座山 慢慢穿上太阳
        """,
        """
        [Verse]
        铜铃晃过 石头铺的小巷
        谁家的白猫 占了车筐
        [Chorus]
        叮铃 叮铃 就让它睡吧
        今天多绕半里路又怎样
        """,
        """
        [Verse]
        我把车停在风车旁边
        一片麦浪 拍到脚尖
        [Chorus]
        你说这里离海很远
        可我也听见了潮水 一遍一遍
        """,
        """
        [Verse]
        衬衫口袋 还剩半张电影票
        恰好留下 那排靠窗的座号
        [Chorus]
        灯又亮了 你还在笑
        那个夏天 怎么也散不了
        """,
        """
        [Verse]
        谁忘了带走 一把红伞
        安静地靠在邮局门边
        [Chorus]
        雨又下了 城里的路都变短
        能不能一起 走过这段
        """,
        """
        [Verse]
        手心的线 牵着一只纸燕
        寻了半天风 它忽然飞上天
        [Chorus]
        高一点 再高一点
        让那条尾巴 扫过童年的屋檐
        """,
        """
        [Verse]
        旧唱针落在 一圈深蓝
        沙沙两声 就到了那年
        [Chorus]
        再转一圈 就一圈
        让那支舞 多跳一小段
        """,
        """
        [Verse]
        天刚放晴 操场上还有水
        你跳过去 踏碎了云堆
        [Chorus]
        我数到三 你尽管往前飞
        那一整片天空 都跟着你追
        """,
        """
        [Verse]
        蛋糕店的灯 亮到很晚
        橱窗里多了 一轮月牙弯
        [Chorus]
        熄掉蜡烛 再许个愿
        让这条街 今夜都尝到甜
        """,
        """
        [Verse]
        枕边传来 细碎的声音
        窗外是雪 压低了松林
        [Chorus]
        轻轻 轻轻 等一等清晨
        我想先听清 你梦里的琴
        """,
        """
        [Verse]
        修表的师傅 摘下镜片
        说分针还会偶尔走偏
        [Chorus]
        就让它慢一点 慢一点
        给拥抱多留 几秒钟时间
        """,
        """
        [Verse]
        河堤上有人放起了烟花
        你的声音 一下被盖住啦
        [Chorus]
        再说一次吧 再说一次吧
        我看见你笑着 张开了嘴巴
        """,
        """
        [Verse]
        奶奶把青梅 装进玻璃罐
        一层是糖 一层是酸
        [Chorus]
        过完这个夏天 再尝一尝
        你看时间 也会把人变软
        """,
        """
        [Verse]
        打烊的花店 留下一枝白兰
        我把它别在 单车把手上
        [Chorus]
        一路香 一路香
        整座小城 都在身后开了花
        """,
        """
        [Verse]
        风从球场那头 跑了过来
        吹开我藏在掌心的纸牌
        [Chorus]
        输了就唱吧 唱到天色白
        反正这场游戏 随时能重来
        """,
        """
        [Verse]
        电车拐弯 经过旧广场
        拉琴的人 还在老地方
        [Chorus]
        一开窗 旋律飞进车厢
        下一站到了 谁都不想下
        """,
        """
        [Verse]
        把满天的雨 收进一段录音
        连同你在伞下 打的喷嚏
        [Chorus]
        每次听到这里 我都会笑
        谁说雨天 只适合想念你
        """,
        """
        [Verse]
        天空刚挂好 新月的钩
        一艘小船 把岸推到身后
        [Chorus]
        不问今晚 会划到哪一头
        只要你在船上 我就不急着走
        """,
        """
        [Verse]
        街角书店 摆着一张地图
        红色的笔 标满了去处
        [Chorus]
        你指向一片 空白的山谷
        笑着说 我们去画一条路
        """,
        """
        [Verse]
        我把围巾 留在北方
        一头还缠着 细小的霜
        [Chorus]
        等到春风 吹绿那面墙
        替我把它 晒在老地方
        """,
        """
        [Verse]
        追着晚霞 跑上了山岗
        鞋带松了 裤脚沾满草香
        [Chorus]
        喊一声吧 让山谷来唱
        我们的名字 一直响到月亮
        """,
        """
        [Verse]
        路灯下你用粉笔画了家
        左边有树 右边留给花
        [Chorus]
        别急着走 还少两笔呀
        画个开着的门 等我们回家
        """
    ]
}
