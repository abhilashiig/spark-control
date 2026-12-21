import Foundation

/// vLLM on the Spark: the official image pinned by digest, NVFP4 models with an MTP head that drafts from the
/// checkpoint itself, and the commands that serve them in Docker. Downloads, records and the API key share
/// TensorFold's folders so both engines see the same Hugging Face cache.
enum VLLM {
    static let version = "0.36.0rc1"
    /// vllm/vllm-openai:nightly-bbeefbde4d0914d96e92674cce4458e0bcce4b22 (0.36.0rc1.dev355, multi-arch; the Spark pulls the
    /// arm64 build). A nightly because no release yet serves Qwen4 or Muse Glimmer 1.5. Bump with `version`.
    static let image = "vllm/vllm-openai@sha256:2abda28d50bf84be954eb207cbe0f0bae70579b7c457761cdf0b4131b86e0c1e"
    /// Images earlier versions pulled: 0.33.0, and the Qwen4 and Inkling previews. Update removes them.
    static let retiredImages = [
        "vllm/vllm-openai@sha256:d825baf9ce4b1b6bfc5ecc7b79880c7e6748c65a72d697ce3d47607aafa84c6e",
        "vllm/vllm-openai@sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286",
        "vllm/vllm-openai@sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e",
    ]
    /// Each model runs in its own container, so several can run side by side.
    static func container(_ served: String) -> String { "spark-vllm-" + served }
    /// What vLLM's --gpu-memory-utilization is a fraction of on a GB10 (torch's 124,544 MiB).
    static let gb10Memory = 130_594_021_376.0

    struct Model: Identifiable, Hashable {
        /// Also the served model name, after the `vllm-` record prefix is dropped.
        var id: String
        var name: String
        var repo: TensorFold.Repo
        /// A separate MTP drafter (Gemma 4's assistant checkpoints); nil drafts from the model's own MTP head.
        var drafter: TensorFold.Repo?
        /// A LoRA adapter the page can switch on (pinned revision). vLLM serves it as a second model named
        /// `<served>-super`, which the gateway then sends requests to.
        var adapter: TensorFold.Repo?
        /// Its own vLLM image, for a model no vLLM release serves yet: Download pulls it, Delete removes it.
        var image: String?
        /// A model file from an unmerged vLLM PR, mounted over the image's copy. Download fetches it and checks its sha256.
        var patch: Patch?
        /// Drafted tokens per step that measured fastest on a Spark, or 2 where nobody has published a sweep.
        var suggested = 2
        /// The --speculative-config entries besides the drafter and the token count.
        var spec = #""method":"mtp""#
        /// The drafter only takes `suggested` (DSpark: its block size - 1), so the page offers just that or off.
        var fixedDrafts = false
        var parsers: [String] = []
        var flags: [String] = []
        var window = 262_144
        /// Context new models start with, when the full window leaves too little room for the KV cache.
        var startWindow: Int?
        /// Memory it may take, in GB: weights plus room for context. vLLM claims all of it at start.
        var memoryGB: Double = 50
        /// Requests decoded together (--max-num-seqs).
        var maxSeqs = 4
        /// Measured memory besides the KV cache (weights, activations, CUDA graphs), in GB. With it the KV cache gets
        /// a fixed size (memory minus this), which skips vLLM's start-up memory profiling: on the GB10's unified
        /// memory that check fails ("Error in memory profiling") whenever free memory moves while it measures.
        var footprintGB: Double?
        /// Measured on a GB10 with vLLM's own KV cache sizing: memory besides the KV cache, and the KV cache one 1M-token
        /// request needs, in GB. With both, picking a context raises Memory to what that context needs.
        var baseGB: Double?
        var kvGBPerMillion: Double?
        var note: String
        /// Other measured recipes for the same weights, picked on the model's page. The entry itself is Yap.
        var modes: [Variant] = []

        /// Download records live in TensorFold's data folder, so they get a prefix no TensorFold model has.
        var key: String { "vllm-" + id }
        var downloads: [TensorFold.Repo] { [repo] + (drafter.map { [$0] } ?? []) + (adapter.map { [$0] } ?? []) }
        var runImage: String { image ?? VLLM.image }
        /// Yap first, when it has modes.
        var modeChoices: [Mode] { modes.isEmpty ? [] : [.yap] + modes.map(\.mode) }

        /// The entry as `mode` runs it: that variant's drafting, flags and measured memory in place of Yap's.
        func tuned(_ mode: Mode?) -> Model {
            guard let v = modes.first(where: { $0.mode == mode }) else { return self }
            var m = self
            m.spec = v.spec; m.flags = v.flags; m.startWindow = v.startWindow
            m.memoryGB = v.memoryGB; m.baseGB = v.baseGB; m.kvGBPerMillion = v.kvGBPerMillion
            return m
        }
    }

    struct Patch: Hashable {
        var url: String
        var sha256: String
        /// Where the image keeps the file it replaces.
        var path: String
    }

    /// How a model with modes runs: Yap for the fastest replies, Lore for reading long prompts fastest, OG for the
    /// published recipe as it is.
    enum Mode: String, Codable, CaseIterable, Identifiable {
        case yap, lore, og
        var id: Self { self }
        var label: String { self == .og ? "OG" : rawValue.capitalized }
        var summary: String {
            switch self {
            case .yap: "Fastest replies"
            case .lore: "Fastest long prompts"
            case .og: "Published recipe"
            }
        }
        var icon: String {
            switch self {
            case .yap: "bolt.fill"
            case .lore: "books.vertical.fill"
            case .og: "seal.fill"
            }
        }
    }

    /// A mode's own recipe, with the memory measured for it.
    struct Variant: Hashable {
        var mode: Mode
        var spec: String
        var flags: [String]
        var startWindow: Int?
        var memoryGB: Double
        var baseGB: Double?
        var kvGBPerMillion: Double?
    }

    static let qwenParsers = ["--reasoning-parser", "qwen3", "--enable-auto-tool-choice", "--tool-call-parser", "qwen3_coder"]
    static let qwen4Parsers = ["--reasoning-parser", "qwen4", "--enable-auto-tool-choice", "--tool-call-parser", "qwen4"]
    static let qwen4Spec = #""method":"mtp","index_share_for_mtp_iteration":true"#
    /// An NVFP4 copy of the drafter's output layer, read on every draft step.
    static let qwen4FastSpec = qwen4Spec + #","draft_lm_head_quantization":"nvfp4""#
    static let qwen4Flags = ["--trust-remote-code", "--disable-flashinfer-autotune", "--kv-cache-dtype", "fp8", "--attention-config.indexer_kv_dtype", "fp8"]
    static let museParsers = ["--reasoning-parser", "muse_glimmer", "--enable-auto-tool-choice", "--tool-call-parser", "muse_glimmer"]
    static let musePatch = Patch(url: "https://raw.githubusercontent.com/vllm-project/vllm/9a768a06047ee64ea7c9b8598d4f3c67e3174162/vllm/model_executor/models/muse_glimmer.py",
                                 sha256: "011a7fa301754b0cea34303bbaa6b7f8db51ff57fb0347f6845646f2f650d963",
                                 path: "/usr/local/lib/python3.14/dist-packages/vllm/model_executor/models/muse_glimmer.py")
    static let museFastSpec = #""method":"dflash","attention_backend":"TRITON_ATTN""#
    static let museFast = [#"--limit-mm-per-prompt '{"video":0}'"#,
                           #"--kernel-config '{"linear_backend_per_quant":{"nvfp4_w4a4":"flashinfer_cudnn","nvfp4_w4a16":"humming"}}'"#,
                           "--performance-mode interactivity", "--kv-cache-dtype fp8", "--max-num-batched-tokens 16384"]
    static let museOG = ["--kv-cache-dtype fp8", "--max-num-batched-tokens 8192"]
    /// Lifts MTP's 2048-token prefill cap.
    static let bigPrefill = ["--max-num-batched-tokens", "16384"]
    /// The BF16 GDN, shared-expert and attention projections quantized to FP8 per channel at load, and the 20.5 GB
    /// N-gram table left on disk (page cache) instead of in vLLM's memory.
    static let qwen4Yap = ["--quantization-config", #"'{"targets":{"re:.*\\.linear_attn\\.(in_proj_qkvz|out_proj)$":"fp8_per_channel","re:.*\\.mlp\\.shared_expert\\.(gate_up_proj|down_proj)$":"fp8_per_channel","re:.*\\.self_attn\\.(qkv_proj|o_proj)$":"fp8_per_channel"}}'"#,
                           "--engram-config", #"'{"disk_offload":true}'"#]
    static let modelopt = ["--quantization", "modelopt_mixed"]
    static let nemotronParsers = ["--reasoning-parser", "nemotron_v3", "--enable-auto-tool-choice", "--tool-call-parser", "qwen3_coder"]

    /// Checkpoints that fit one GB10 and carry MTP. Sources for each suggestion are in the README.
    static let catalog: [Model] = [
        // All measured on a GB10 on vLLM's qwen4 preview image (sha256:63a160da…), before the shared image moved to the
        // nightly. FP8 KV cache: that image had no CAKE kernels for an NVFP4 one on SM12x.
        // OG: vLLM's official recipe (recipes.vllm.ai/Qwen/Qwen4-35B-A3B), MTP x3. 39.7 GB FP8 weights + the 20.5 GB FP8
        // N-gram table in host RAM (the same unified memory). 2026-12-04, 262k: 74.2 GiB besides the KV cache.
        // Lore: OG plus an NVFP4 copy of the drafter's lm_head (decode 36 → 45 tok/s) and 16384 batched tokens (30k-token
        // prompt 24 s → 15 s to first token). Measured no gain: 4 drafts; b12x for the head; --moe-backend marlin (51 tok/s
        // but 39 s to first token). 75.9 GiB besides the KV cache at 262k.
        // Yap: Lore plus, from github.com/prestonlogan/Qwen4-35B-FP8-Single-DGX-Spark (2026-12-05), triton (block-FP8
        // experts as W8A8), the trunk in FP8 and the N-gram table on disk. Decode 44 → 56 tok/s prose, 61 → 78 code, 4 code
        // requests 140 → 192 in all; thinking-on coding tasks with a 12k-token context 56 → 71 tok/s median (7/8 vs 6/8
        // passed). Prefill ~15% slower (99k tokens 17.4 → 20.0 s): triton, the FP8 trunk and the disk table each cost ~1 s
        // there; 32768 batched tokens didn't help. Measured no gain: their DFlash2 drafter (103 tok/s on short code, 38-40
        // at a 41k-token context). 42.1 GiB besides the KV cache, 15.4 GB of KV per 1M-token request.
        // All measured with the original MTP head (4d35041); Qwen's 1207 update changes only MTP (shards 31-33, 8.1 GB).
        // Yap with 1207 (2026-12-08, app benchmark): decode after 32k-200k prompts 72-74 → 81-86 tok/s, 1/2/4 requests
        // 76/121/168 → 90/144/204; prefill, time to first token and memory unchanged.
        Model(id: "qwen4-35b-a3b", name: "Qwen4 35B-A3B",
              repo: .init(id: "Qwen/Qwen4-35B-A3B-FP8", revision: "aeea6b313e3ce2b4df043194bcb0aa3a5a25ec9c"),
              suggested: 3, spec: qwen4FastSpec,
              parsers: qwen4Parsers,
              flags: qwen4Flags + bigPrefill + ["--moe-backend", "triton"] + qwen4Yap,
              window: 1_048_576, memoryGB: 70, baseGB: 45.2, kvGBPerMillion: 15.4,
              note: "Official FP8 with images, FP8 KV cache, MTP ×3 and a 1M-token window. Yap needs 70 GB for the full window; Lore and OG start at 262k in 98 GB.",
              modes: [
                .init(mode: .lore, spec: qwen4FastSpec, flags: qwen4Flags + bigPrefill, startWindow: 262_144, memoryGB: 98,
                      baseGB: 81.5, kvGBPerMillion: 14.55),
                .init(mode: .og, spec: qwen4Spec, flags: qwen4Flags, startWindow: 262_144, memoryGB: 98,
                      baseGB: 79.7, kvGBPerMillion: 14.55),
              ]),
        // ModelOpt MIXED_PRECISION: NVFP4 routed experts + FP8 PLE N-gram table, BF16 attention/vision/MTP (~26.4 GB GPU + 20.5 GB host RAM).
        // OG: 2026-12-04, 262k: 61.6 GiB besides the KV cache. Lore: OG with the FP8 entry's Lore changes (2026-12-05):
        // decode 39 → 52 tok/s prose, 53 → 70 code; 30k-word prompt 5.9 s → 4.7 s to first token; 62.6 GiB besides the KV cache.
        // Yap: Lore with the FP8 entry's trunk and disk-table flags (2026-12-05): decode 51 → 61 tok/s prose, 69 → 79 code,
        // 4 requests 133 → 196 prose and 174 → 225 code; 41k-token source prompt 65-69 → 77-83 tok/s; prefill ~10% slower
        // (99k tokens 16.5 → 18.2 s); thinking-on coding tasks 70 → 79 tok/s median (8/8 vs 6/8 passed), 4 agents 128 → 142 in
        // all. Measured worse: their NVFP4 weight-only GDN/shared experts (+8-13% at one request but
        // 155 vs 196 at 4; 4 coding agents 118, below Lore). 30.9 GB besides the KV cache, 15.3 GB of KV per 1M-token request.
        // All measured with the original MTP head (7d83fac); b5e5f10 syncs Qwen's 1207 MTP (shards 10-11, 6.4 GB) and the
        // tokenizer and chat template files, now identical to the FP8 entry's. Yap with it (2026-12-08, app benchmark):
        // decode after 32k-200k prompts 73-82 → 91-93 tok/s, 1/2/4 requests 82/140/203 → 102/160/248; prefill, time to
        // first token and memory unchanged.
        Model(id: "qwen4-35b-a3b-nvfp4", name: "Qwen4 35B-A3B NVFP4",
              repo: .init(id: "RadixArk/Qwen4-35B-A3B-NVFP4", revision: "b5e5f103d0413640b83981af5b9cb932fd0e6d53"),
              suggested: 3, spec: qwen4FastSpec,
              parsers: qwen4Parsers,
              flags: modelopt + qwen4Flags + bigPrefill + qwen4Yap,
              window: 1_048_576, memoryGB: 54, baseGB: 30.9, kvGBPerMillion: 15.3,
              note: "RadixArk ModelOpt NVFP4 routed experts + FP8 N-gram table with images, FP8 KV cache, MTP ×3 and a 1M-token window. Yap needs 54 GB for the full window; Lore and OG start at 262k in 81 GB. Validated on SGLang; served with --quantization modelopt_mixed.",
              modes: [
                .init(mode: .lore, spec: qwen4FastSpec, flags: modelopt + qwen4Flags + bigPrefill, startWindow: 262_144, memoryGB: 81,
                      baseGB: 67.0, kvGBPerMillion: 14.55),
                .init(mode: .og, spec: qwen4Spec, flags: modelopt + qwen4Flags, startWindow: 262_144, memoryGB: 81,
                      baseGB: 66.1, kvGBPerMillion: 14.55),
              ]),
        Model(id: "qwen3.6-35b-a3b", name: "Qwen3.6 35B-A3B",
              repo: .init(id: "nvidia/Qwen3.6-35B-A3B-NVFP4", revision: "1355db6a052410cfd62085d94b58866fd0f2c3c5"),
              suggested: 3, parsers: qwenParsers,
              note: "NVIDIA NVFP4. MTP ×3 measured about 100 tok/s single-stream on a GB10, +45% over no drafts."),
        Model(id: "qwen3.8-27b", name: "Qwen3.8 27B",
              repo: .init(id: "nvidia/Qwen3.8-27B-NVFP4", revision: "482ca0f3832238542f8f5295dde86b5f22711d80"),
              // Rank 96, trained on the bf16 base with RL inside pi, Hermes Agent and OpenCode.
              adapter: .init(id: "harness-hub/Qwen3.8-27B-super-adapter", revision: "3358a71529ce56aba0095addd6a60a66d7c4228b"),
              parsers: qwenParsers,
              note: "NVIDIA NVFP4, the model NVIDIA's Spark vLLM playbook picks for 128 GB. Dense, so slower per token than the MoE models. Includes Harness Hub's coding-agent adapter, off until you turn it on."),
        // llm-compressor mixed precision (NVFP4 MLPs, FP8 attention and a calibrated FP8 KV cache, read from
        // config.json), so no --quantization or --kv-cache-dtype. Gated with auto-approval on Hugging Face.
        Model(id: "qwen3.8-27b-uncensored", name: "Qwen3.8 27B Uncensored",
              repo: .init(id: "orcarouter/Qwen3.8-27B-Uncensored-NVFP4", revision: "d350e02d82203d5bf07a1e203c997581f235f407"),
              // 8 requests at once: 151 tok/s in all on code at 8 (GB10, MTP x2), where 4 capped it. Footprint
              // measured 29.1-30.1 GiB at 0.38 (KV 17.2-18.2 GiB), plus margin.
              parsers: qwenParsers, memoryGB: 50, maxSeqs: 8, footprintGB: 32.5,
              note: "Abliterated (refusals removed) NVFP4 + FP8 build with images and MTP. Accept its terms on Hugging Face and sign the Spark in with hf auth login before downloading."),
        Model(id: "nemotron-3.5-lightning", name: "Nemotron 3.5 Lightning 30B-A3B",
              repo: .init(id: "nvidia/NVIDIA-Nemotron-3.5-Lightning-30B-A3B-NVFP4", revision: "bee7596271d1495f6992ae224aefde4410e816b8"),
              parsers: nemotronParsers, flags: ["--trust-remote-code"], window: 1_048_576, startWindow: 262_144,
              note: "NVIDIA NVFP4 with a 1M-token window; starts at 262k."),
        Model(id: "nemotron-3-super", name: "Nemotron 3 Super 120B-A12B",
              repo: .init(id: "nvidia/NVIDIA-Nemotron-3-Super-120B-A12B-NVFP4", revision: "ff433f5493e25d631c9f12b5d55c674229923d02"),
              parsers: nemotronParsers, flags: ["--trust-remote-code"], startWindow: 131_072, memoryGB: 105,
              note: "NVIDIA NVFP4, the model vLLM's own Spark guide serves (about 23 tok/s without drafts). 75 GiB of weights, so it starts at 131k."),
        Model(id: "gemma-4-26b-a4b", name: "Gemma 4 26B-A4B",
              repo: .init(id: "nvidia/Gemma-4-26B-A4B-NVFP4", revision: "a19cfe00be84568a6867111c9a68c9c44fdcffe6"),
              drafter: .init(id: "google/gemma-4-26B-A4B-it-assistant"), memoryGB: 45,
              note: "NVIDIA NVFP4 with Google's MTP assistant. Two drafted tokens measured 1.7–1.8× over none on a GB10, and beat four."),
        // Flags and drafts from vLLM's DGX Spark recipe. Memory measured on vLLM's inkling-2-mini preview image (sha256:c2dc759f…).
        Model(id: "inkling-2-mini", name: "Inkling 2 Mini 26B-A3B",
              repo: .init(id: "thinkingmachines/Inkling-2-Mini", revision: "ed40e7da625f594fc9c4990f5f66be24873c22d7"),
              suggested: 7, spec: #""method":"dspark","draft_sample_method":"probabilistic""#, fixedDrafts: true,
              parsers: ["--reasoning-parser", "inkling", "--enable-auto-tool-choice", "--tool-call-parser", "inkling"],
              // 512k at 0.38: 46.22 GiB granted, 21.69 GiB left for the KV cache, 22.41 GiB needed (2026-11-21).
              window: 1_048_576, startWindow: 262_144, baseGB: 26.3, kvGBPerMillion: 48.1,
              note: "Thinking Machines' looped MoE with images, NVFP4 + MXFP8, 1M-token window; starts at 262k."),
        // No vLLM release serves 1.5 yet: tonyd2wild's DGX Spark recipe, this nightly plus muse_glimmer.py from
        // the open draft PR #75696 at 9a768a06 (the path below is this image's). Their GB10 run: 24.7 GiB weights + runtime, 8.3 GiB peak activations,
        // FP8 KV 64.3 GiB = 9.62M tokens (2026-12).
        // OG, their recipe (2026-12-19, app benchmark): decode 89/106/77/59 tok/s after 32k/64k/128k/200k prompts, prefill
        // 1,949 → 1,360 tok/s, 1/2/4 requests 86/165/282; 50.3 GB peak at 0.41, KV pool 2.55M tokens.
        // Yap (2026-12-19, same Spark and image): cuDNN W4A4 + Humming W4A16 kernels (auto picks CUTLASS + Marlin on
        // sm_121), interactivity mode, 16384 batched tokens, Triton attention for the drafter (FlashInfer can't update its
        // metadata in place in full CUDA graphs) and no video (encoder profiling 169 s → 12 s; images still work).
        // Prefill +28-50% (32k prompt 16.8 s → 11.2 s to first token); fixed prompts decode 101 → 119 at 1 request but
        // 202 → 175 at 2 and 385 → 369 at 4; same coding outputs. KV pool 3.05M tokens at 0.41, 56.9 GB peak.
        // Yap in the app benchmark (2026-12-19): prefill 2,899 → 1,736 tok/s over 32k-200k (+28-49% on OG), decode a tie
        // (80.4 vs 82.8 average, 1/2/4 requests 91/157/299), 57.0 GB peak.
        // Dropped Lore, Yap with a BF16 KV cache on FlashInfer (lossless; the checkpoint has no calibrated FP8 scales):
        // prefill 2-4% faster than Yap, but decode 17% slower at every prompt length (66.9 average), 56.7 GB peak.
        // Measured worse: b12x linear (prefill -15-38%) and B12X attention (-48%, HTTP 500 at 2+ requests).
        // Yap's baseGB derived from its pool size at 7.6 GB of KV per 1M tokens, rounded up.
        Model(id: "muse-glimmer-1.5-30b", name: "Muse Glimmer 1.5 30B",
              repo: .init(id: "meta-models/Muse-Glimmer-1.5-30B-NVFP4", revision: "10be8b0abc62ea899ac715f7d9ad29517b203604"),
              drafter: .init(id: "meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant"),
              patch: musePatch,
              suggested: 15, spec: museFastSpec, fixedDrafts: true,
              parsers: museParsers,
              flags: museFast,
              window: 1_048_576, memoryGB: 54, baseGB: 31.5, kvGBPerMillion: 7.6,
              note: "Meta's dense 30B with images, NVFP4, DFlash-2 drafts and a 1M-token window. Yap takes images but not video. Runs with the model file from a draft vLLM PR, which Download fetches. Reasoning can't be switched off, and response_format isn't enforced.",
              modes: [
                .init(mode: .og, spec: #""method":"dflash""#, flags: museOG,
                      memoryGB: 54, baseGB: 35.5, kvGBPerMillion: 7.6),
              ]),
        // Blackfrost's derisked (DWM, refusals removed) ModelOpt 0.48 MIXED_PRECISION build: NVFP4 MLPs, FP8 attention,
        // BF16 embeddings/lm_head/vision (~23.58 GiB weights, ~2 GiB more than Meta's NVFP4). Shares the DFlash-2
        // drafter and patched muse_glimmer.py; memory estimated at 58 GB (unmeasured on a GB10).
        Model(id: "muse-glimmer-1.5-30b-derisked", name: "Muse Glimmer 1.5 30B Derisked",
              repo: .init(id: "Blackfrost-Research/Muse-Glimmer-1.5-30B-DERISKED-NVFP4", revision: "19405e396fc33acbbc9a9447ec632b2ad8e357dd"),
              drafter: .init(id: "meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant"),
              patch: musePatch,
              suggested: 15, spec: museFastSpec, fixedDrafts: true,
              parsers: museParsers,
              flags: museFast,
              window: 1_048_576, memoryGB: 58,
              note: "Blackfrost's derisked (refusals removed) ModelOpt NVFP4 + FP8 build with BF16 vision, DFlash-2 drafts and a 1M-token window. Shares the drafter with stock Muse Glimmer 1.5. Yap takes images but not video. Runs with the patched model file from a draft vLLM PR, which Download fetches. Reasoning can't be switched off, and response_format isn't enforced.",
              modes: [
                .init(mode: .og, spec: #""method":"dflash""#, flags: museOG, memoryGB: 58),
              ]),
    ]

    static func model(_ id: String?) -> Model? { catalog.first { $0.id == id } }

    // MARK: Status, install, download

    /// Lines for TensorFold's status script: whether the image is pulled (`old`: only an earlier version's), and `m` per model.
    static var statusLines: String {
        "if docker image inspect \(image) >/dev/null 2>&1; then echo 'VLLM|ready'; elif ! command -v docker >/dev/null; then echo 'VLLM|nodocker'; "
            + "elif docker image inspect \(retiredImages.joined(separator: " ")) 2>/dev/null | grep -q '\"Id\"'; then echo 'VLLM|old'; else echo 'VLLM|none'; fi\n"
            + catalog.map { m in
                (m.image.map { "IMG=\(SSH.quote($0)) " } ?? "") + "m \(SSH.quote(m.key)) " + m.downloads.map { SSH.quote($0.cacheName + "@" + $0.snapshot) }.joined(separator: " ") + "\n"
            }.joined()
    }

    static let pullScript = """
    set -eo pipefail
    command -v docker >/dev/null || { echo "✗ Docker isn't installed on the Spark."; exit 1; }
    docker info >/dev/null 2>&1 || { echo "✗ This user can't run Docker. Add it to the docker group: sudo usermod -aG docker $USER"; exit 1; }
    echo "› Pulling vLLM \(version) (about 27 GB on disk)"
    docker pull \(image) 2>&1 | grep --line-buffered -v -E 'Waiting|Downloading|Extracting|Verifying|Pulling fs layer' || true
    docker image inspect \(image) >/dev/null
    echo "› vLLM \(version) is ready"
    """

    static func removeScript(keeping commands: [String]) -> String {
        "docker ps -aq --filter name=^spark-vllm | xargs -r docker rm -f >/dev/null 2>&1; docker rmi \(image) && echo '› Removed the vLLM image'; "
            + retiredScript(keeping: commands)
    }

    /// Removes the images earlier versions pulled, once no container uses them, keeping any a saved start command
    /// (a custom model's) still runs.
    static func retiredScript(keeping commands: [String]) -> String {
        let gone = retiredImages.filter { i in !commands.contains { $0.contains(i) } }
        return "for i in \(gone.joined(separator: " ")); do docker rmi $i >/dev/null 2>&1 && echo '› Removed an older vLLM image'; done; true"
    }

    /// Downloads with the Spark's `hf` CLI when installed (using the host's network, DNS and xet cache),
    /// falling back to `hf` inside the vLLM image so the Spark needs nothing else installed, as the Spark's
    /// user so the cache stays theirs (TensorFold and `hf` can still update or delete it). Detached from SSH;
    /// the `.ok` marker is written only when every repo downloaded. Drafters follow `main`, which is what
    /// vLLM resolves offline.
    static func downloadScript(_ m: Model) -> String {
        let localPulls = m.downloads.map { r in
            "\"$HF\" download \(SSH.quote(r.id))" + (r.revision.map { " --revision \($0)" } ?? "")
        }.joined(separator: " && ")
        let containerPulls = m.downloads.map { r in
            "hf download \(SSH.quote(r.id))" + (r.revision.map { " --revision \($0)" } ?? "")
        }.joined(separator: " && ")
        // The container's HOME is /tmp, so it can't see `hf auth login`'s token: mount it read-only (gated repos
        // need it) and pass HF_TOKEN through when set, keeping the token itself out of the process list.
        let pull = m.image.map { i in
            "echo '› Pulling its vLLM image'; docker pull \(i) 2>&1 | grep --line-buffered -v -E 'Waiting|Downloading|Extracting|Verifying|Pulling fs layer' || true\n"
        } ?? ""
        // Once every repo is down, drop other revisions of the pinned ones this app downloaded (not ones in .keep),
        // keeping every revision a catalog entry pins.
        let prunes = m.downloads.filter { $0.revision != nil }.map { r in
            let pins = Set((catalog.flatMap(\.downloads) + TensorFold.catalog.flatMap(\.downloads))
                .filter { $0.cacheName == r.cacheName }.compactMap(\.revision)).sorted()
            return "grep -qxF \(SSH.quote(r.cacheName)) \"$D/\(m.key).keep\" 2>/dev/null || hfprune \(SSH.quote(r.cacheName)) "
                + pins.map(SSH.quote).joined(separator: " ") + "\n"
        }.joined()
        let fetch = m.patch.map { p in
            "curl -fsSL \(SSH.quote(p.url)) -o \"$D/\(m.key).py\" && echo '\(p.sha256)  '\"$D/\(m.key).py\" | sha256sum -c --quiet - && "
        } ?? ""
        let job = HF.pruneFunction + Backup.copyModels(m.downloads) + pull + """
        if [ -x "$HF" ]; then
          export HF_HUB_CACHE="$H"
          \(localPulls)
        else
          T="${HF_TOKEN_PATH:-${HF_HOME:-$HOME/.cache/huggingface}/token}"; A=(); [ -f "$T" ] && A=(-v "$T:/tmp/hf-token:ro" -e HF_TOKEN_PATH=/tmp/hf-token)
          docker run --rm --user "$(id -u):$(id -g)" --entrypoint bash -v "$H:/hub" -e HF_HUB_CACHE=/hub -e HOME=/tmp -e HF_TOKEN "${A[@]}" \(m.runImage) -c \(SSH.quote(containerPulls))
        fi && \(fetch){
        \(prunes)touch "$D/\(m.key).ok"; }
        """
        return """
        export D="\(TensorFold.dataDir)" H="\(TensorFold.hubDir)" HF="$(command -v hf || echo "$HOME/.local/bin/hf")"
        mkdir -p "$D" "$H"; rm -f "$D/\(m.key).ok"
        if [ ! -e "$D/\(m.key).log" ]; then
          : > "$D/\(m.key).keep"
          for n in \(m.downloads.map { SSH.quote($0.cacheName) }.joined(separator: " ")); do [ -d "$H/$n" ] && echo "$n" >> "$D/\(m.key).keep"; done
        fi
        nohup bash -c \(SSH.quote(job)) > "$D/\(m.key).log" 2>&1 < /dev/null &
        echo $! > "$D/\(m.key).pid"
        """
    }

    static func deleteScript(_ m: Model) -> String { deleteScript(key: m.key, downloads: m.downloads, image: m.image) }

    /// Deletes a catalog model's repos, except those already on the Spark before its first download (its `.keep`).
    static func deleteScript(key: String, downloads: [TensorFold.Repo], image: String? = nil) -> String {
        "H=\"\(TensorFold.hubDir)\"; D=\"\(TensorFold.dataDir)\"\n" + HF.removeFunction
            + downloads.map {
                let n = SSH.quote($0.cacheName)
                return "grep -qxF \(n) \"$D/\(key).keep\" 2>/dev/null && echo \"› Kept \"\(n)\" (it was there before)\" || hfrm \(n)\n"
            }.joined()
            + (image.map { "docker rmi \($0) >/dev/null 2>&1 && echo '› Removed its vLLM image'\n" } ?? "")
            + "rm -f \"$D/\(key)\".py \"$D/\(key)\".ok \"$D/\(key)\".log \"$D/\(key)\".pid \"$D/\(key)\".keep\n"
    }

    // MARK: Serving

    /// Runs in the foreground so its log reaches Logs and a crash fails the start. Offline, so it serves only
    /// what's downloaded. vLLM, FlashInfer and Triton compile caches persist between starts.
    static func startCommand(_ m: Model, port: Int, name: String, total: Double = gb10Memory) -> String {
        var args = ["docker rm -f \(container(name)) >/dev/null 2>&1;", "VLLM_API_KEY=\"$(cat \"\(TensorFold.dataDir)/api-key\")\" exec docker run --rm --name \(container(name))",
                    "-e VLLM_API_KEY", // from the environment, so the key isn't on any command line in ps
                    "--gpus all --ipc=host -p \(port):8000",
                    "-v \"\(TensorFold.hubDir):/root/.cache/huggingface/hub\"",
                    "-v \"$HOME/.cache/spark-control-vllm:/root/.cache\"",
                    "-e HF_HUB_OFFLINE=1"] + (m.patch.map { ["-v \"\(TensorFold.dataDir)/\(m.key).py:\($0.path):ro\""] } ?? []) + [m.runImage,
                    m.repo.id] + (m.repo.revision.map { ["--revision", $0] } ?? [])
        args += ["--served-model-name", name,
                 "--max-num-seqs \(m.maxSeqs)", "--enable-prefix-caching --enable-prompt-tokens-details --enable-per-request-metrics"]
        args += m.parsers + m.flags
        let cmd = withMemory(withContext(args.joined(separator: " "), m.startWindow ?? m.window), m.memoryGB, total: total,
                             footprint: m.footprintGB)
        return withDrafts(fitted(cmd, m, total: total), m.suggested, model: m)
    }

    /// Memory one request at `context` tokens needs, with 2 GB of headroom, when the entry has measurements.
    static func memoryNeeded(_ m: Model, context: Int) -> Double? {
        guard let b = m.baseGB, let k = m.kvGBPerMillion else { return nil }
        return (b + k * Double(context) / 1_048_576 + 2).rounded(.up)
    }

    /// Raises the command's memory when its context or the adapter needs more: vLLM refuses to start when one
    /// full-length request doesn't fit in what's left after the weights. Never lowers it.
    static func fitted(_ command: String, _ m: Model, total: Double = gb10Memory) -> String {
        var need = context(of: command).flatMap { memoryNeeded(m, context: $0) }
        if adapterOn(command) { need = (need ?? m.memoryGB) + adapterGB }
        guard let need, (memoryFraction(of: command) ?? 0) * total / 1e9 < need - 0.5 else { return command }
        return withMemory(command, need, total: total, footprint: m.footprintGB)
    }

    static func stopCommand(_ served: String) -> String {
        "docker stop -t 30 \(container(served)) >/dev/null 2>&1; docker rm -f \(container(served)) >/dev/null 2>&1; true"
    }

    /// The share of the Spark's memory the command lets vLLM take.
    static func memoryFraction(of command: String) -> Double? {
        flagValue("--gpu-memory-utilization", in: command).flatMap { Double($0) }
    }

    /// Sets --gpu-memory-utilization, which the app counts memory by, and with a measured footprint the fixed
    /// KV cache size that goes with it.
    static func withMemory(_ command: String, _ gb: Double, total: Double = gb10Memory, footprint: Double? = nil) -> String {
        let f = min(0.95, max(0.05, gb * 1e9 / total))
        let plain = command.replacing(try! Regex(" --(gpu-memory-utilization|kv-cache-memory-bytes)(=| +)[^ ]+"), with: "")
        let kv = footprint.map { String(format: " --kv-cache-memory-bytes %.0f", max(2, gb - $0) * 1e9) } ?? ""
        return plain + String(format: " --gpu-memory-utilization %.2f", f) + kv
    }

    /// Keeps a saved command of a model with a measured footprint in step with its entry: the fixed KV cache (at
    /// the memory the command already has); once, when that first appears, the request limit; and flags an earlier
    /// version added that measured no gain. Other models' commands are left as they are.
    static func synced(_ command: String, model id: String?, mode: Mode? = nil) -> String {
        guard let m = model(id)?.tuned(mode) else { return command }
        // Without it vLLM reports 0 cached tokens even on prefix-cache hits.
        var command = command.contains("--enable-prompt-tokens-details") ? command
            : command.replacingOccurrences(of: " --enable-prefix-caching", with: " --enable-prefix-caching --enable-prompt-tokens-details")
        // Engine-reported per-request timing metrics (TTFT, decode time, queue time). Respect an explicit --disable.
        if !command.contains("--enable-per-request-metrics"), !command.contains("--disable-per-request-metrics") {
            command = command.contains(" --enable-prompt-tokens-details")
                ? command.replacingOccurrences(of: " --enable-prompt-tokens-details", with: " --enable-prompt-tokens-details --enable-per-request-metrics")
                : command + " --enable-per-request-metrics"
        }
        // A moved pin: serve the revision Download fetches, since that download removes the old one.
        if let rev = m.repo.revision {
            command = command.replacing(try! Regex(" " + NSRegularExpression.escapedPattern(for: m.repo.id) + " --revision [0-9a-f]{40}"),
                                        with: " \(m.repo.id) --revision \(rev)")
        }
        // An older vLLM image: serve this version's.
        for old in retiredImages { command = command.replacingOccurrences(of: " \(old) ", with: " \(m.runImage) ") }
        // The Qwen4 preview image's NVFP4 KV cache needed CAKE kernels it didn't ship on SM12x (GB10), so the model
        // failed to load. FP8 needs more memory, so lift those commands to the entry's. Untested on the nightly.
        if m.parsers == qwen4Parsers, command.contains(" --kv-cache-dtype nvfp4") {
            command = command.replacingOccurrences(of: " --kv-cache-dtype nvfp4", with: " --kv-cache-dtype fp8")
            if (memoryFraction(of: command) ?? 0) * gb10Memory / 1e9 < m.memoryGB - 0.5 { command = withMemory(command, m.memoryGB) }
        }
        guard m.footprintGB != nil else { return fitted(command, m) }
        var c = command
        if !c.contains("--kv-cache-memory-bytes") {
            c = c.replacing(try! Regex(" --max-num-seqs(=| +)[0-9]+"), with: " --max-num-seqs \(m.maxSeqs)")
        }
        for dropped in [" --async-scheduling", #" --compilation-config '{"pass_config":{"fuse_act_quant":true},"max_cudagraph_capture_size":64}'"#,
                        #" --kernel-config '{"enable_flashinfer_autotune":true}'"#, " --max-num-batched-tokens 8192"] {
            c = c.replacingOccurrences(of: dropped, with: "")
        }
        if let f = memoryFraction(of: c) { c = withMemory(c, f * gb10Memory / 1e9, footprint: m.footprintGB) }
        return c
    }

    // MARK: Modes

    /// Entries folded into another as one of its modes: saved models keep their command and move over in that mode.
    static let retired: [String: (id: String, mode: Mode)] = [
        "qwen4-35b-a3b-fast": ("qwen4-35b-a3b", .lore), "qwen4-35b-a3b-nvfp4-fast": ("qwen4-35b-a3b-nvfp4", .lore),
    ]

    /// The mode a model saved before modes existed ran in: a retired entry's, or OG for the entry with modes itself.
    static func legacyMode(_ id: String?) -> Mode? {
        if let id, let r = retired[id] { return r.mode }
        return model(id)?.modes.isEmpty == false ? .og : nil
    }

    /// Moves a command to another mode: flags only the old mode had come out, the new mode's go in, drafts keep their
    /// count, and memory resets to the new mode's, grown to fit the context. Other edits stay.
    static func withMode(_ command: String, from old: Mode?, to new: Mode, model base: Model, total: Double = gb10Memory) -> String {
        let a = items(base.tuned(old).flags), m = base.tuned(new), b = items(m.flags)
        var c = command
        for i in a where !b.contains(i) { c = c.replacingOccurrences(of: " " + i, with: "") }
        for i in b where !c.contains(" " + i) { c += " " + i }
        c = withDrafts(c, drafts(of: c), model: m)
        return fitted(withMemory(c, m.memoryGB, total: total, footprint: m.footprintGB), m, total: total)
    }

    /// Flags grouped with their values: ["--a", "1", "--b"] → ["--a 1", "--b"].
    static func items(_ flags: [String]) -> [String] {
        flags.reduce(into: []) { r, f in
            if f.hasPrefix("--") || r.isEmpty { r.append(f) } else { r[r.count - 1] += " " + f }
        }
    }

    // MARK: Flags

    static func context(of command: String) -> Int? {
        flagValue("--max-model-len", in: command).flatMap { Int($0) }
    }

    static func withContext(_ command: String, _ tokens: Int) -> String {
        command.replacing(try! Regex(" --max-model-len(=| +)[^ ]+"), with: "") + " --max-model-len \(tokens)"
    }

    static func contextOptions(_ m: Model) -> [Int] {
        Set([32_768, 65_536, 131_072, 262_144, 524_288, m.startWindow ?? m.window, m.window].filter { $0 <= m.window }).sorted()
    }

    /// Drafted tokens per step in the command's --speculative-config; 0 when there is none.
    static func drafts(of command: String) -> Int {
        guard let m = command.firstMatch(of: try! Regex(#"--speculative-config '[^']*"num_speculative_tokens": *(\d+)"#)) else { return 0 }
        return m.output[1].substring.flatMap { Int($0) } ?? 0
    }

    static func withDrafts(_ command: String, _ n: Int, model m: Model) -> String {
        let plain = command.replacing(try! Regex(" --speculative-config '[^']*'"), with: "")
        guard n > 0 else { return plain }
        let draft = m.drafter.map { #""model":"\#($0.id)","# } ?? ""
        return plain + #" --speculative-config '{\#(m.spec),\#(draft)"num_speculative_tokens":\#(n)}'"#
    }

    static func adapterOn(_ command: String) -> Bool { command.contains(" --enable-lora ") }

    /// Memory the adapter adds to the model's own, in GB: the 27B's weights took 22.8 GiB with it, about 2 GiB more,
    /// and its rank-128 LoRA buffers come on top. At the model's 50 GB, 262k context fell 0.08 GiB short (2026-11-26).
    static let adapterGB = 4.0

    /// Serves the model's adapter beside the base model, from its pinned snapshot (the server runs offline); `fitted`
    /// raises Memory by what it takes. Off leaves Memory as it is. 128 is vLLM's next allowed --max-lora-rank above
    /// the adapter's 96.
    static func withAdapter(_ command: String, _ on: Bool, model m: Model, total: Double = gb10Memory) -> String {
        guard adapterOn(command) != on else { return command }
        let plain = command.replacing(try! Regex(" --enable-lora --max-lora-rank [0-9]+ --lora-modules [^ ]+"), with: "")
        guard on, let a = m.adapter, let rev = a.revision, let name = flagValue("--served-model-name", in: plain) else { return plain }
        return fitted(plain + " --enable-lora --max-lora-rank 128 --lora-modules \(name)-super=/root/.cache/huggingface/hub/\(a.cacheName)/snapshots/\(rev)",
                      m, total: total)
    }

    private static func flagValue(_ flag: String, in command: String) -> String? {
        guard let m = command.firstMatch(of: try! Regex(" \(flag)(=| +)([^ ]+)")) else { return nil }
        return m.output[2].substring.map(String.init)
    }
}
