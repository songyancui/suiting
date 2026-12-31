<p align="center">
  <a href="https://freemusicai.net/index.html"><img src="https://freemusicai.net/assets/brand/suiting.svg" width="64" alt="随听声波标志"></a>
</p>

<h1 align="center">随听 · Suiting</h1>

<p align="center">
  <strong>越听越懂你。</strong><br>
  在 Mac 上免费生成音乐，边听边决定下一段。
</p>

<p align="center">
  <a href="https://freemusicai.net/index.html#install"><strong>Mac 测试版与安装指南</strong></a> ·
  <a href="https://freemusicai.net/index.html#listen">在线试听</a> ·
  <a href="#从源码运行">从源码运行</a> ·
  <a href="#选择本地模型">选择模型</a> ·
  <a href="#安全与权限">安全与权限</a> ·
  <a href="README.en.md">English</a>
</p>

<p align="center">
  <img src="https://freemusicai.net/assets/images/player.png" width="35%" alt="随听播放开场曲《初见》">
  &nbsp;
  <img src="https://freemusicai.net/assets/images/models.png" width="59%" alt="本地模型设置，默认 Flash，另有 Turbo 和 SFT">
</p>
<p align="center"><sub>官网演示界面 · Apple 芯片 Mac · macOS 14+ · 中文界面</sub></p>

随听是一款用 SwiftUI 编写的 AI 音乐播放器。播放你喜欢的歌，想换个心情时按 <kbd>⌘ L</kbd>，输入「钢琴多一些，放慢一点」。已经排好的音乐继续播，新的要求留给接下来生成的歌曲。

| 先听一段 | 这段音乐里有什么 |
| --- | --- |
| [初见 · 24 秒](https://freemusicai.net/assets/audio/flash.m4a) | ACE Music V1 Flash 在 Mac 上生成的开场曲。 |

- **最懂你**　开启「听歌记忆」后，随听会参考你喜欢的音乐、回听的片段和确认过的文字要求。
- **免费**　用本地模型生成、收听音乐都免费。可选的线上服务需另行授权，可能消耗账户额度。
- **独一无二**　同一段吉他可以有两种走向。试试让钢琴接过旋律，或者请弦乐加入伴奏。

## 0.13.7 公开测试版

- **想换声部时**，试试「英文女声，96 BPM」，再说「改成男声」。随听先核对声音、语种和速度，学习到的曲风和乐器可随回听与跳过改变。明确说「硬摇滚」时仍按点名曲风处理。
- **等下一首时**，本机有符合要求的备曲就优先接播。LIVE 库存不足仍可能等待。播放中可查看个人画像、纠正推断，或用「仅本次」避免把这次要求存为养料。
- **离线听收藏**，喜欢的本机录音保存成功后可以从收藏回听。空间不足时请留意待保存提示，退出前确认原件已落盘。

## 从源码运行

> **[在官网查看 Mac 测试版与安装指南](https://freemusicai.net/index.html#install)**　v0.13.7（构建 22）仅使用临时签名，未经 Apple 公证，Gatekeeper 评估未通过，完整验收尚未完成。下载前请阅读风险提示，核对来源和 SHA-256。GitHub 的 Download ZIP 提供源码，官网的 Skill 包只含助手工具。

在搭载 Apple 芯片的 Mac 上使用 macOS 14 或更高版本。需要带 Swift 编译器、macOS SDK 和 `iconutil` 的 Apple 开发工具。构建播放器无需模型。建议在新目录里运行，构建脚本会写入仓库根目录的 `随听.app`。

```bash
git clone https://github.com/songyancui/suiting.git
cd suiting
bash native/build.sh
codesign --verify --deep --strict --verbose=2 ./随听.app
```

确认构建和校验成功后，先调低音量，再在访达中双击 `随听.app`，或在仓库根目录运行 `open ./随听.app`。需要长期使用时，可将它移到个人目录 `~/Applications`。已有同名应用时先保留原版。

1. **先听歌**。打开后可能立即出声。在「选择本地模型」点「先试听」，可离线听开场曲，无需登录、下载权重或授权麦克风。
2. **生成第一首歌**。首次打开时预选 ACE Music V1 Flash。点「下载并使用」才会下载。若已跳过或在用其他模型，到「设置 → 本地」下载 Flash，就绪后点「使用」或「切换」。首次准备模型和运行组件需联网，升级会保留原来的 ACE 选择。
3. **等第一首新歌**。Flash 按首生成。开场曲能播放时，模型可能还在准备。本地 LIVE 备曲用完后会等待新歌。

<details>
<summary>源码版与官网演示有什么不同？</summary>

官网展示的是带原画和开场录音的演示版本。公开源码构建时使用[合成开场曲](native/tools/Opening.swift)、[程序绘制的封面](native/Artwork.swift)和耳机占位图。原画、演示录音、官网代码、用户数据和模型权重均未打包进此仓库。上方截图和试听由官网提供。

[本地打包脚本](native/package.sh)会生成测试 ZIP，并拒绝覆盖同名文件。独立构建的压缩包和代码签名摘要可能不同，请勿套用其他构建的校验值。

</details>

## 选择本地模型

| 模型 | 约需下载 | 适合的体验 |
| --- | ---: | --- |
| [ACE Music V1 Flash](native/ModelDownload.swift) | 10.87 GB | 首次预选。按首生成人声和器乐。 |
| [ACE-Step 1.5 Turbo](native/StepAssets.swift) | 7.71 GB | 8 步生成，速度优先。 |
| [ACE-Step 1.5 SFT](native/StepAssets.swift) | 7.71 GB | 50 步生成，适合提前备曲。 |

播放器和模型分开安装。Turbo 与 SFT 共享部分文件，合计约 12.50 GB。下载时另预留 2.5 GB，运行组件也需要空间。多个模型可并行下载，设置里新下载的模型完成后由你切换。

**LIVE 边听边生成**　开启后，随听一边播放，一边按首备曲。仍可拖动进度、切歌，或按 <kbd>⌘ L</kbd> 调整后续音乐。如果备好的音乐都已播完，播放器会等新歌，累计 5 秒可播放音频后自动续播。支持连续预览的本机 Flash 可提前播放片段。实际等待取决于生成速度、可用库存和模型。等待时点暂停即可取消自动续播。

**从旧版升级**　如果原先启用的模型暂不可用，随听会请你重新选择，也可以点「先试听」。替代模型不会自动启动或下载，原有录音、模型文件和 ACE 下载进度保留。

## 播放与偏好

| 在播放器里 | 操作 |
| --- | --- |
| 播放或暂停 · 下一首 | <kbd>空格</kbd> · <kbd>⌘ →</kbd> |
| 喜欢或取消喜欢 | <kbd>⌘ D</kbd>。喜欢本地歌曲时保存整首原版录音。 |
| 沿着这首听 | <kbd>⇧ ⌘ S</kbd>，延续当前音乐的方向。 |
| 调整后续音乐 | <kbd>⌘ L</kbd> 输入文字，或点麦克风。检查草稿后按回车，取消则不提交。 |

在「设置 → 听歌画像」可关闭「记忆」，暂停记录和使用偏好。点某条养料旁的 × 可以单独忘记它。「清空记忆」会移除偏好、学习记录、养料和最近听过的副本，保留收藏和生成器曲库。

## 安全与权限

**如果 macOS 阻止打开，请停下。** 本仓库的构建脚本使用本机临时签名。`codesign` 验证签名完整性，不能替代 Developer ID 身份验证或 Apple 公证。只有在提示无法验证开发者或无法检查恶意软件，并且已确认来源可信、文件完整且愿意承担风险时，才考虑在「系统设置 → 隐私与安全性 → 安全性」中核对应用名称，选择「仍要打开」并确认。[查看 Apple 官方截图](https://cdsassets.apple.com/live/7WUAS350/images/macos/sequoia/locale/zh-cn/macos-sequoia-system-settings-privacy-and-security-open-app-anyway.png)。没有对应选项或无法核实来源就取消。若提示已损坏或有害，请勿执行，遵循系统提示处理。保留隔离标记和系统防护。[Apple 安全说明](https://support.apple.com/zh-cn/102445)

| 使用场景 | 何时需要授权 | 不授权时怎么办 |
| --- | --- | --- |
| 试听、播放、打字 | 无需麦克风、语音识别或辅助功能。个人目录安装无需管理员权限。 | 直接点「先试听」，用 <kbd>⌘ L</kbd> 输入。 |
| 语音调整 | 点麦克风后先请求「语音识别」。本机中文识别可用时，再请求「麦克风」。 | 拒绝任一项都可以继续打字。 |
| 读取安装包 | 终端或助手读取「下载」目录时，系统可能询问文件夹访问权限。 | 改用访达手动操作，无需完全磁盘访问或屏幕录制。 |
| AI 助手代操作 | 读取播放器状态或代点按钮需要运行工具的终端或助手已有「辅助功能」权限。该权限能控制其他应用。 | 自行操作播放器。仅在必要时给可信工具授权，用完可撤回。 |

在「系统设置 → 隐私与安全性」中选择对应权限，切换相关 App 的开关。部分系统版本称为「隐私与安全」和「无障碍」。[Apple 权限设置指南](https://support.apple.com/zh-cn/guide/mac-help/mchl211c911f/mac)

- [语音输入](native/VoiceInput.swift)要求在本机识别普通话。确认过的文字可能进入听歌记忆。使用线上生成器前，请确认愿意把相应生成要求交给服务商。
- 听歌记忆、近期副本、收藏、模型及运行组件主要位于 `~/Library/Application Support/Suiting/`。不要直接删除整个目录来重置偏好。
- [AI 助手指南](https://freemusicai.net/llms.txt)和[机器可读清单](https://freemusicai.net/agent.json)独立维护。CLI 会核对指定构建。遇到摘要不符、应用冲突或系统拦截时停止，保留已有应用。

## 代码导览

| 从哪里开始 | 负责什么 |
| --- | --- |
| [Player.swift](native/Player.swift) → [Deck.swift](native/Deck.swift) | SwiftUI 主窗口、菜单栏控制、播放队列、切歌与录音衔接。 |
| [GeneratorStore.swift](native/GeneratorStore.swift) → [LocalModels.swift](native/LocalModels.swift) | 管理模型选择、共享文件、并行下载与运行状态。 |
| [FlashClient.swift](native/FlashClient.swift) → [FlashShelf.swift](native/FlashShelf.swift) | 访问本机 ACE 服务，管理已生成的录音。 |
| [Direction.swift](native/Direction.swift) → [ListeningMemory.swift](native/ListeningMemory.swift) | 处理风格要求，维护偏好。播放副本和收藏分别由 [RecentLibrary](native/RecentLibrary.swift) 与 [FavoriteLibrary](native/FavoriteLibrary.swift) 管理。 |

## 复测与反馈

在仓库根目录运行以下离线回归。它使用模拟下载数据，检查校验失败、断点续传、取消和并行传输，无需模型或外网。

```bash
tmp=$(mktemp -d)
swiftc -DSILENT_UI_TEST -swift-version 5 -target arm64-apple-macosx14.0 native/ModelDownload.swift native/tools/DownloadCheck.swift -o "$tmp/DownloadCheck"
"$tmp/DownloadCheck"
```

手动复测可先播放 10 秒，暂停 10 秒再继续，确认从原位置恢复。验证 LIVE 时再单独记录连续播放、改词和跨曲表现。参见 [90 条验收用例](TESTING.md)和 [Swift 检查入口](native/tools)。部分用例需要真实模型、原画或独立设备。通过一项检查不能代表整版验收完成。

本地构建使用 macOS 27.2.1、Apple Command Line Tools、Swift 6.4.2 和 macOS SDK 27.2。最低运行目标为 macOS 14，其他工具链尚未逐一验证。

[提交问题](https://github.com/songyancui/suiting/issues)时请附上系统版本、芯片、所用模型、操作步骤和预期结果。请移除个人音频、登录链接、凭据及未脱敏日志。也可联系 [songyancui@gmail.com](mailto:songyancui@gmail.com)。

## 组件与许可

三款 ACE 模型的来源和版本见上方清单。[实验组件的署名和许可](native/Resources/Magenta/NOTICE.txt)保留在源码中，标准应用不包含该组件。当前仓库未附项目级 LICENSE 文件。使用或分发前，请分别确认代码、模型、第三方组件、生成内容及线上服务的适用条款。
