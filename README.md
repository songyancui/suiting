# 随听 · Suiting

越听越懂你。为 Apple 芯片 Mac 设计的音乐播放器，支持本地试听、LIVE、文字与语音调整、收藏、最近播放和听歌画像。

## 从源码构建

目标系统为 macOS 14 或更新版本。需要 Apple 芯片和 Apple 开发工具。本次本机构建使用 macOS 27.2.1、Command Line Tools、Swift 6.4.2 和 macOS SDK 27.2，未验证其他工具链。请在干净的工作目录运行以下命令。

```bash
bash native/build.sh
open ./随听.app
```

首次打开可以选择「先试听」。构建无需下载模型。选择生成器后会按需下载模型与运行组件。线上功能需要单独授权，可能涉及账号额度。

源码构建使用本地临时签名。开场音乐由内置合成器生成，封面使用程序绘制的风景，角色使用耳机占位。原版的开场录音、封面原画、人物原画、网站、用户数据和模型权重均未随源码分发。此构建与原版安装包的资源和校验值不同。

## 复测

以下命令在仓库根目录运行。下载测试默认使用模拟数据，无需模型或外网。

```bash
tmp=$(mktemp -d)
swiftc -swift-version 5 native/ModelDownload.swift native/tools/DownloadCheck.swift -o "$tmp/DownloadCheck"
"$tmp/DownloadCheck"
```

手动验证时先选「先试听」，播放 10 秒后暂停，等 10 秒再继续，检查进度能否从原位置恢复。更多步骤见 [测试清单](TESTING.md)。涉及完整原画的检查需要额外素材。请勿在问题报告里提交个人音频、账号、登录链接或凭据。

## 组件和素材

Magenta RT 2 Small 的来源见 [NOTICE](native/Resources/Magenta/NOTICE.txt)。ACE Music V1 Flash、ACE-Step 1.5 Turbo 与 SFT 的下载来源及版本见 [模型列表](native/LocalModels.swift)、[Flash 清单](native/ModelDownload.swift) 和 [Step 清单](native/StepAssets.swift)。模型、第三方组件、生成内容与线上服务的授权范围分别核对。
