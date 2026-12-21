import Foundation
import AVFoundation

// Read-only by default. --generate-once creates one new session and never replaces a file.
@main struct FlashCheck {
    static func main() async {
        do { try await run() }
        catch {
            FileHandle.standardError.write(Data("Flash 验证失败：\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let client = FlashClient(port: 23765)
        let state = try await client.probe()
        print("Flash \(state.isFlash) · \(state.state) · busy \(state.busy)")
        guard state.isFlash, state.ready, !state.busy, state.root != nil,
              CommandLine.arguments.dropFirst().first == "--generate-once" else { return }
        let out = URL(fileURLWithPath: "随听-Flash实测.wav")
        guard !FileManager.default.fileExists(atPath: out.path) else { print("文件已存在，跳过生成"); return }
        let bytes = try await client.generate(
            caption: "Instrumental intimate felt piano, slow and serene, warm delicate melody, gentle sustained chords, soft room ambience, no vocals, no drums. A short lyrical miniature with a natural quiet ending.",
            lyrics: "", bpm: 66, duration: 24, seed: 82761,
            progress: { print($0) })
        try bytes.write(to: out, options: .withoutOverwriting)
        let player = try AVAudioPlayer(data: bytes)
        print("已验证 \(player.duration) 秒 · \(player.numberOfChannels) 声道 · \(bytes.count) 字节")
    }
}
