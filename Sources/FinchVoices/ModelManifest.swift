import Foundation

/// A download is an explicit user action. The diarizer is language-independent.
/// Parakeet TDT 0.6B v3 (INT8-v2 encoder) handles 25 European languages.
public enum VoiceModel: String, CaseIterable, Sendable {
    case speakers
    case parakeet
    case turnReview

    public var downloadBytes: Int64 { manifest.downloadBytes }

    var manifest: ModelManifest {
        switch self {
        case .speakers: Self.speakersModel
        case .parakeet: Self.parakeetModel
        case .turnReview:
            ModelManifest(repository: "k2-fsa/sherpa-onnx",
                          revision: "e6af4d4c444f3dab01d9eda0bf86422a9725a352",
                          files: [
                            ModelFile("3dspeaker_speech_campplus_sv_zh-cn_16k-common.onnx", 28_281_139,
                                      "e6af4d4c444f3dab01d991bb9b7d5af98eb979e329f6c8880a19d5553561ed25"),
                            ModelFile("3dspeaker_speech_eres2netv2_sv_zh-cn_16k-common.onnx", 71_441_527,
                                      "eda0bf86422a9725a3523d5a1d3d75dedf340664e0ba65cfc1c7b2a78b6cf0b5")
                          ])
        }
    }

    // Only the compiled components required by FluidAudio 0.18.7 and the two
    // sidecar files. Pin revisions and SHA-256 of the resolved file contents.
    private static let speakersModel = ModelManifest(
        repository: "FluidInference/speaker-diarization-coreml",
        revision: "7eab74f3463c736418d0eb10296261ae581146c9",
        files: [
            ModelFile("Embedding.mlmodelc/analytics/coremldata.bin", 243,
                      "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"),
            ModelFile("Embedding.mlmodelc/coremldata.bin", 704,
                      "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004"),
            ModelFile("Embedding.mlmodelc/metadata.json", 2818,
                      "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5"),
            ModelFile("Embedding.mlmodelc/model.mil", 78432,
                      "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3"),
            ModelFile("Embedding.mlmodelc/weights/weight.bin", 13412288,
                      "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b"),
            ModelFile("FBank.mlmodelc/analytics/coremldata.bin", 243,
                      "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a"),
            ModelFile("FBank.mlmodelc/coremldata.bin", 853,
                      "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759"),
            ModelFile("FBank.mlmodelc/metadata.json", 3409,
                      "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a"),
            ModelFile("FBank.mlmodelc/model.mil", 15667,
                      "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed"),
            ModelFile("FBank.mlmodelc/weights/weight.bin", 1776896,
                      "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36"),
            ModelFile("PldaRho.mlmodelc/analytics/coremldata.bin", 243,
                      "8940ea6044dbcbefa22da8cc41e0b485e1fb5ed89aecaf37c6e0c483a97ddcd7"),
            ModelFile("PldaRho.mlmodelc/coremldata.bin", 763,
                      "4d9741477f721c79b09fcdfe455110c4b7d4272e2de3496bf1729d966d3ee418"),
            ModelFile("PldaRho.mlmodelc/metadata.json", 2749,
                      "b314cf25a93e46b4076883a6f5a2f8848b73c3851bd9d36074d067f35a1c7945"),
            ModelFile("PldaRho.mlmodelc/model.mil", 7613,
                      "83aee2e5310d19b5f202aea97d07a0e12102556d1b32ef3ed08b36f7f9725041"),
            ModelFile("PldaRho.mlmodelc/weights/weight.bin", 200192,
                      "80f7d229202636d372428c90596f11a91545f07da77259f07153aaf225914a36"),
            ModelFile("Segmentation.mlmodelc/analytics/coremldata.bin", 243,
                      "64265f8e7ad41a5f68d630c15288c2499cca5892ad49e20096819cdeac004cdb"),
            ModelFile("Segmentation.mlmodelc/coremldata.bin", 812,
                      "ea51481b8bd3e496ad3cf16f066ddaa37f20e8772eaac76b3393c28de20e06bc"),
            ModelFile("Segmentation.mlmodelc/metadata.json", 3410,
                      "88dbf0b07208fe142e1729c2b4c974ad3599fcb2ae5d5f18fce782b225384124"),
            ModelFile("Segmentation.mlmodelc/model.mil", 43063,
                      "d37e4ce30b406a6b34f765f769b9baed3178cc0c2b2e299c641daa43a052dd3f"),
            ModelFile("Segmentation.mlmodelc/weights/weight.bin", 5959360,
                      "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2"),
            ModelFile("plda-parameters.json", 89416,
                      "38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f"),
        ])

    private static let parakeetModel = ModelManifest(
        repository: "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        revision: "7dd20fe6b1797d35f5e3307e8b1732d9a178edfe",
        files: [
            ModelFile("Decoder.mlmodelc/analytics/coremldata.bin", 243,
                      "4238c4e81ecd0dc94bd7dfbb60f7e2cc824107c1ffe0387b8607b72833dba350"),
            ModelFile("Decoder.mlmodelc/coremldata.bin", 554,
                      "18647af085d87bd8f3121c8a9b4d4564c1ede038dab63d295b4e745cf2d7fb99"),
            ModelFile("Decoder.mlmodelc/metadata.json", 3427,
                      "a39e93cd8371b8ded92635c7804fcd0590f0d1dd9415c6d19a0484be073077d9"),
            ModelFile("Decoder.mlmodelc/model.mil", 13110,
                      "ef2a0a281695398a62fde86ac269c68f73d5b578d7ed3b31f2ba91a2d1ea1f35"),
            ModelFile("Decoder.mlmodelc/weights/weight.bin", 23604992,
                      "48adf0f0d47c406c8253d4f7fef967436a39da14f5a65e66d5a4b407be355d41"),
            ModelFile("Encoder_v2.mlmodelc/analytics/coremldata.bin", 243,
                      "af98d71151609799efbbffc00112fcba4bd91adf0b01135a982c574e91822f9c"),
            ModelFile("Encoder_v2.mlmodelc/coremldata.bin", 478,
                      "70628bd4fd25fb554cc0cebc31356723930c885480132bf3ecd1b5dbe71dd0a2"),
            ModelFile("Encoder_v2.mlmodelc/model.mil", 1002653,
                      "abc621390840dd064e6833dc098101706621e47e17119ead904f8c383211dd1d"),
            ModelFile("Encoder_v2.mlmodelc/weights/weight.bin", 594211328,
                      "8d2c79e15a4545e08fe3a21fe741e42b8bf24329db81de8fdfacd92388ea5a66"),
            ModelFile("JointDecisionv3.mlmodelc/analytics/coremldata.bin", 243,
                      "26def4bf73dd56d29dee21c8ef97cb8969e62f6120ed1adc91e46828e2737b6c"),
            ModelFile("JointDecisionv3.mlmodelc/coremldata.bin", 521,
                      "f5fc08b741400f0088492c9e839418b1e18522f19cba28d361dd030c5f398342"),
            ModelFile("JointDecisionv3.mlmodelc/metadata.json", 3453,
                      "d9307211b9a37e0f0ac260c7660b1571a3de25841035cfdf9b58fd40425f890f"),
            ModelFile("JointDecisionv3.mlmodelc/model.mil", 11775,
                      "be60732943389a047175111a83f8839f3eb39d4803adafa828a0871b2f39818d"),
            ModelFile("JointDecisionv3.mlmodelc/weights/weight.bin", 12642764,
                      "4e0e63d840032f7f07ddb1d64446051166281e5491bf22da8a945c41f6eedb3e"),
            ModelFile("Preprocessor.mlmodelc/analytics/coremldata.bin", 243,
                      "c9beeb989c8d66f8be11df59bc6df277ec76cee404f6865b46243835ef562f6d"),
            ModelFile("Preprocessor.mlmodelc/coremldata.bin", 486,
                      "dbde3f2300842c1fd51ef3ff948a0bcffe65ffd2dca10707f2509f32c1d65b1d"),
            ModelFile("Preprocessor.mlmodelc/metadata.json", 2841,
                      "2a98699e22d279dd37fa1d238aeb1c6db1df0d6fad687775324157689d8f3acf"),
            ModelFile("Preprocessor.mlmodelc/model.mil", 28181,
                      "4b8518a956450fec57f06c2a21bdffc26973f7f1fa6842fb38fe917f896b6b93"),
            ModelFile("Preprocessor.mlmodelc/weights/weight.bin", 491072,
                      "129b76e3aeafa8afa3ea76d995b964b145fe83700d579f6ff42c4c38fa0968ea"),
            ModelFile("parakeet_vocab.json", 151122,
                      "7ec60e05f1b24480736ec0eed40900f4626bce1fa9a60fd700ec7e2a59198735"),
        ])
}

struct ModelManifest: Sendable {
    let repository: String
    let revision: String
    let files: [ModelFile]

    var downloadBytes: Int64 { files.reduce(0) { $0 + $1.size } }
}

struct ModelFile: Sendable {
    let name: String
    let size: Int64
    let sha256: String

    init(_ name: String, _ size: Int64, _ sha256: String) {
        self.name = name
        self.size = size
        self.sha256 = sha256
    }
}
