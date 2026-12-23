#if SUITING_MAGENTA
import Foundation

/// Google Magenta RealTime 2 Small (CC BY 4.0), MLX text-conditioned generation.
/// Paths, sizes and hashes correspond to 非ACE实测/Magenta/files.json.
enum MagentaAssets {
    static let directoryName = "Magenta-RT-2-Small"
    static let revision = "696c73aabc7e667da01503ed99fa93be70a3b97e"
    static let repository = URL(string: "https://huggingface.co/google/magenta-realtime-2")!

    private static func file(_ path: String, _ size: Int64, _ sha: String) -> ModelDownload.File {
        .init(path, size, sha, source: "https://hf-mirror.com/google/magenta-realtime-2/resolve/\(revision)/\(path)")
    }

    static let files: [ModelDownload.File] = [
        file("models/mrt2_small/mrt2_small.mlxfn", 454996538,
             "72d90625354c621e045e347b18f56889e6881994ec206781213b5ffa71c9bb39"),
        file("models/mrt2_small/mrt2_small_state.safetensors", 8677122,
             "2f159cf033176b2cccc7a8c25057ffcc72734463da3c01fe76748a515fcd46a1"),
        file("resources/musiccoca/mapper.tflite", 86166664,
             "2f9743cc8f121a588b69c7f4d79a2a4111ce81864cbde8830054cd5e97f3d717"),
        file("resources/musiccoca/pretrained_vector_quantizer.tflite", 72422108,
             "7a8a19e2119ad405818eae84a331a970f1a582b3389d4bfd27814f75b455a444"),
        file("resources/musiccoca/spm.model", 517448,
             "ff325a99b61ba5726cf6437cde6eefbb633dbaa363a684f7a97ed99b55202cca"),
        file("resources/musiccoca/text_encoder.tflite", 418674324,
             "e1222e3418cbe8cc2623939571bae8e9ab6f0d511404b0d83da69f4e6e11b272"),
    ]
}
#endif
