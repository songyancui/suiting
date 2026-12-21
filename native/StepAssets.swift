/// acemusic 0.3.2 for ACE-Step 1.5, 0.6B LM, official VAE (MIT model cards).
/// Paths are relative to --models, which is shared by the Turbo and SFT presets.
/// Digests match the pinned LFS objects and Git blob contents. No remote code.
enum StepAssets {
    static let revision = "19671f406d603126926c1b7e2adc169acbcade22"
    static let sftRevision = "c410d249e71ea9385a7b586865e65b1473e1098d"
    private static let lmRevision = "148d8ea0225bdab342ee1ae3a354275ccd60ca80"

    private static let base = "https://hf-mirror.com/ACE-Music/"

    private static func language(_ file: String, _ size: Int64, _ sha: String) -> ModelDownload.File {
        let model = "acestep-5Hz-lm-0.6B"
        return .init("step15/\(model)/\(file)", size, sha, source: base + "\(model)/resolve/\(lmRevision)/\(file)")
    }

    private static func step(_ file: String, _ size: Int64, _ sha: String) -> ModelDownload.File {
        .init("step15/\(file)", size, sha, source: base + "Ace-Step1.5/resolve/\(revision)/\(file)")
    }

    private static func sft(_ file: String, _ size: Int64, _ sha: String) -> ModelDownload.File {
        let model = "acestep-v15-sft"
        return .init("step15/\(model)/\(file)", size, sha, source: base + "\(model)/resolve/\(sftRevision)/\(file)")
    }

    private static let shared: [ModelDownload.File] = [
        language("added_tokens.json", 2217787, "db08b66a515fb5d6acca0b3492d25bb44e0deda6241fc1113ac0679d40558c48"),
        language("chat_template.jinja", 4168, "a55ee1b1660128b7098723e0abcd92caa0788061051c62d51cbe87d9cf1974d8"),
        language("config.json", 1386, "873ca63808b74e1e008ab950114765553b898b489b9e077e80db83348a118384"),
        language("merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        language("model.safetensors", 1325804024, "5d92a60806e2e88c04de58ddc6dde93f2bc8f1336162b3ad5853886c9bcc6b82"),
        language("special_tokens_map.json", 1824199, "76e233bfc357b0b03d7b6e6ba8e799244f358552575a7cdadb78d3d19106b298"),
        language("tokenizer.json", 24321939, "35af56c3f5cb3ea2cc578aa28a8937770981d504f183ac5c8c38baf4bbd4af4d"),
        language("tokenizer_config.json", 14072925, "6cd70cdd89425971794f5235562edcc608b0629a6c4686ae51a8b8c8b8ba5e95"),
        language("vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
        step("Qwen3-Embedding-0.6B/added_tokens.json", 707, "c0284b582e14987fbd3d5a2cb2bd139084371ed9acbae488829a1c900833c680"),
        step("Qwen3-Embedding-0.6B/chat_template.jinja", 4116, "87a2728cb8dc9fe424d624542f6060ec05a1d285ebbec578bb078900e33396b5"),
        step("Qwen3-Embedding-0.6B/config.json", 1359, "bb23c1607cfe059a58d8f0196cf1cebb52082b1056b8e358a579da80a5759420"),
        step("Qwen3-Embedding-0.6B/merges.txt", 1671853, "8831e4f1a044471340f7c0a83d7bd71306a5b867e95fd870f74d0c5308a904d5"),
        step("Qwen3-Embedding-0.6B/model.safetensors", 1191586416, "0437e45c94563b09e13cb7a64478fc406947a93cb34a7e05870fc8dcd48e23fd"),
        step("Qwen3-Embedding-0.6B/special_tokens_map.json", 613, "76862e765266b85aa9459767e33cbaf13970f327a0e88d1c65846c2ddd3a1ecd"),
        step("Qwen3-Embedding-0.6B/tokenizer.json", 11423705, "def76fb086971c7867b829c23a26261e38d9d74e02139253b38aeb9df8b4b50a"),
        step("Qwen3-Embedding-0.6B/tokenizer_config.json", 5404, "443bfa629eb16387a12edbf92a76f6a6f10b2af3b53d87ba1550adfcf45f7fa0"),
        step("Qwen3-Embedding-0.6B/vocab.json", 2776833, "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
        step("vae/config.json", 425, "14e019904df567f26df750317a70e2bd08f9f8f3c40ff4a24c97d1cd3f20ccd2"),
        step("vae/diffusion_pytorch_model.safetensors", 337431388, "da17edb604c40deaf09e9b24974e590d1ca83a374070e5d0884cfa4bed9a99b0"),
    ]

    static let files: [ModelDownload.File] = shared + [
        step("acestep-v15-turbo/config.json", 1968, "74745ff704ea49164c3d2d1c99fc0670f3fc635a869f0aec2d1311e6a52d400a"),
        step("acestep-v15-turbo/model.safetensors", 4787825604, "3f6e0797fad420a39bd33979eb6e840e30989e34a3794e843d23b60ec6e422d7"),
        step("acestep-v15-turbo/silence_latent.pt", 3841215, "a778e9dd942f5e8b2c09c55370782d318834432b03dabbcdf70e6ed49ad6358b"),
    ]

    static let sftFiles: [ModelDownload.File] = shared + [
        sft("config.json", 1940, "9bb4f832f2e5e6c8bf7bddab3c6a6da1b13c01d072efbf0ed3c830536c473359"),
        sft("model.safetensors", 4787825604, "d4dd3a93870f06720027965b90771f529ab02094b3d29e2518f1d5e097e1af7e"),
        sft("silence_latent.pt", 3841215, "a778e9dd942f5e8b2c09c55370782d318834432b03dabbcdf70e6ed49ad6358b"),
    ]
}
