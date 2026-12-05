import Foundation

/// vLLM on the Spark: the official image pinned by digest, NVFP4 models with an MTP head that drafts from the
/// checkpoint itself, and the commands that serve them in Docker. Downloads, records and the API key share
/// TensorFold's folders so both engines see the same Hugging Face cache.
enum VLLM {
    static let version = "0.33.0"
    /// vllm/vllm-openai:v0.33.0 (multi-arch; the Spark pulls the arm64 build). Bump with `version`.
    static let image = "vllm/vllm-openai@sha256:d825baf9ce4b1b6bfc5ecc7b79880c7e6748c65a72d697ce3d47607aafa84c6e"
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

        /// Download records live in TensorFold's data folder, so they get a prefix no TensorFold model has.
        var key: String { "vllm-" + id }
        var downloads: [TensorFold.Repo] { [repo] + (drafter.map { [$0] } ?? []) + (adapter.map { [$0] } ?? []) }
        var runImage: String { image ?? VLLM.image }
    }

    static let qwenParsers = ["--reasoning-parser", "qwen3", "--enable-auto-tool-choice", "--tool-call-parser", "qwen3_coder"]
    static let qwen4Parsers = ["--reasoning-parser", "qwen4", "--enable-auto-tool-choice", "--tool-call-parser", "qwen4"]
    /// vllm/vllm-openai:qwen4 (multi-arch amd64 + arm64-cu132), pinned by digest.
    static let qwen4Image = "vllm/vllm-openai@sha256:63a160daa7b2c7eac713d2097c6d84d52d4ccf9a935788acdd610a563d39d286"
    /// Triton W8A8 for the block-FP8 experts, the BF16 projections quantized to FP8 at load, and the N-gram table left on
    /// disk (page cache) instead of in vLLM's memory. Each is a flag and its JSON value, so saved commands can gain them.
    static let qwen4FP8Speedups = ["--moe-backend", "triton",
        "--quantization-config", #"'{"targets":{"re:.*\\.linear_attn\\.(in_proj_qkvz|out_proj)$":"fp8_per_channel","re:.*\\.mlp\\.shared_expert\\.(gate_up_proj|down_proj)$":"fp8_per_channel","re:.*\\.self_attn\\.(qkv_proj|o_proj)$":"fp8_per_channel"}}'"#,
        "--engram-config", #"'{"disk_offload":true}'"#]
    static let nemotronParsers = ["--reasoning-parser", "nemotron_v3", "--enable-auto-tool-choice", "--tool-call-parser", "qwen3_coder"]

    /// Checkpoints that fit one GB10 and carry MTP. Sources for each suggestion are in the README.
    static let catalog: [Model] = [
        // No vLLM release serves Qwen4 yet: vLLM's qwen4 preview image, pinned by digest (multi-arch amd64 + arm64-cu132).
        // Flags and MTP x3 from vLLM's official Qwen4-35B-A3B recipe (recipes.vllm.ai/Qwen/Qwen4-35B-A3B).
        // 39.7 GB FP8 weights on GPU + 20.5 GB FP8 N-gram table offloaded to host RAM (shared on GB10 unified memory).
        // FP8 KV cache: the image has no CAKE kernels for an NVFP4 one on SM12x. Measured on a GB10 (2026-12-04, 262k):
        // 74.2 GiB besides the KV cache, 13.55 GiB KV per 1M tokens; starts at 0.75.
        Model(id: "qwen4-35b-a3b", name: "Qwen4 35B-A3B",
              repo: .init(id: "Qwen/Qwen4-35B-A3B-FP8", revision: "4d35041fcd017a5608bd83bb65388757919d029c"),
              image: qwen4Image,
              suggested: 3, spec: #""method":"mtp","index_share_for_mtp_iteration":true"#,
              parsers: qwen4Parsers,
              flags: ["--trust-remote-code", "--disable-flashinfer-autotune", "--kv-cache-dtype", "fp8", "--attention-config.indexer_kv_dtype", "fp8"],
              window: 1_048_576, startWindow: 262_144, memoryGB: 98, baseGB: 79.7, kvGBPerMillion: 14.55,
              note: "Official FP8 with images, FP8 KV cache, MTP ×3 and a 1M-token window; starts at 262k. Needs ~80 GB plus its context (~15 GB per 1M tokens). Runs on vLLM's Qwen4 preview image (11 GB), which Download pulls and Delete removes; the vLLM install above isn't needed."),
        // The entry above, tuned by A/B on a GB10 (2026-12-04, batch 1, 30k-token prompt): an NVFP4 copy of the drafter's
        // lm_head (read on every draft step) took decode from 36 to 45 tok/s; 16384 batched tokens lifted MTP's 2048-token
        // prefill cap, 24 s → 15 s to first token. Measured no gain: 4 drafts (41 tok/s); b12x over the default Marlin
        // kernel for the head. --moe-backend marlin decodes at 51 tok/s but takes 39 s to first token.
        // Then, from github.com/prestonlogan/Qwen4-35B-FP8-Single-DGX-Spark, A/B on a GB10 (2026-12-05): triton runs the
        // block-FP8 experts as W8A8, fp8_per_channel quantizes the 160 BF16 GDN/attention/shared-expert projections at load,
        // and disk_offload leaves the 20.5 GB N-gram table in page cache. Decode 44 → 56 tok/s prose, 61 → 78 code, 4 code
        // requests 140 → 192 in all; thinking-on coding tasks with a 12k-token context 56 → 71 tok/s median (7/8 vs 6/8
        // passed). Prefill ~20% slower: 31k tokens 5.3 → 6.1-6.6 s, 99k 17.4 → 20.3 s. Measured no gain: their DFlash2
        // drafter (103 tok/s on short code but 38-40 at a 41k-token context, against 69-77 for this).
        // Measured: 42.1 GiB besides the KV cache, 15.4 GB of KV per 1M-token request (49.2 GiB held 3.59M tokens at 0.75).
        Model(id: "qwen4-35b-a3b-fast", name: "Qwen4 35B-A3B Fast",
              repo: .init(id: "Qwen/Qwen4-35B-A3B-FP8", revision: "4d35041fcd017a5608bd83bb65388757919d029c"),
              image: qwen4Image,
              suggested: 3, spec: #""method":"mtp","index_share_for_mtp_iteration":true,"draft_lm_head_quantization":"nvfp4""#,
              parsers: qwen4Parsers,
              flags: ["--trust-remote-code", "--disable-flashinfer-autotune", "--kv-cache-dtype", "fp8", "--attention-config.indexer_kv_dtype", "fp8",
                      "--max-num-batched-tokens", "16384"] + qwen4FP8Speedups,
              window: 1_048_576, memoryGB: 70, baseGB: 45.2, kvGBPerMillion: 15.4,
              note: "The official FP8 above with Triton FP8 experts, its other layers in FP8, the N-gram table read from disk and an NVFP4 copy of its drafter's output layer: about 30% faster decode (56 vs 44 tok/s on a GB10, 78 vs 61 on code) in 70 GB for the full 1M window. Long prompts take about a fifth longer to read. Uses the same weights and image, so nothing new to download if that one is."),
        // ModelOpt MIXED_PRECISION: NVFP4 routed experts + FP8 PLE N-gram table, BF16 attention/vision/MTP (~26.4 GB GPU + 20.5 GB host RAM).
        // Measured on a GB10 (2026-12-04, 262k): 61.6 GiB besides the KV cache, 13.55 GiB KV per 1M tokens; starts at 0.62.
        Model(id: "qwen4-35b-a3b-nvfp4", name: "Qwen4 35B-A3B NVFP4",
              repo: .init(id: "RadixArk/Qwen4-35B-A3B-NVFP4", revision: "7d83fac3c8f038eebf69d6373e332853fb5001a7"),
              image: qwen4Image,
              suggested: 3, spec: #""method":"mtp","index_share_for_mtp_iteration":true"#,
              parsers: qwen4Parsers,
              flags: ["--quantization", "modelopt_mixed", "--trust-remote-code", "--disable-flashinfer-autotune", "--kv-cache-dtype", "fp8", "--attention-config.indexer_kv_dtype", "fp8"],
              window: 1_048_576, startWindow: 262_144, memoryGB: 81, baseGB: 66.1, kvGBPerMillion: 14.55,
              note: "RadixArk ModelOpt NVFP4 routed experts + FP8 N-gram table (~66 GB plus its context) with images, FP8 KV cache, MTP ×3 and a 1M-token window; starts at 262k. Validated on SGLang; served on vLLM's Qwen4 preview image (11 GB) with --quantization modelopt_mixed."),
        // The entry above with the FP8 Fast entry's two changes, A/B on a GB10 (2026-12-05, 262k): decode at 1 request
        // 39 → 52 tok/s prose, 53 → 70 code; at 4 requests 122 → 145 and 182 → 193 in all; 30k-word prompt 5.9 s → 4.7 s
        // to first token. Measured 62.6 GiB besides the KV cache, 0.8 GiB more than the entry above.
        Model(id: "qwen4-35b-a3b-nvfp4-fast", name: "Qwen4 35B-A3B NVFP4 Fast",
              repo: .init(id: "RadixArk/Qwen4-35B-A3B-NVFP4", revision: "7d83fac3c8f038eebf69d6373e332853fb5001a7"),
              image: qwen4Image,
              suggested: 3, spec: #""method":"mtp","index_share_for_mtp_iteration":true,"draft_lm_head_quantization":"nvfp4""#,
              parsers: qwen4Parsers,
              flags: ["--quantization", "modelopt_mixed", "--trust-remote-code", "--disable-flashinfer-autotune", "--kv-cache-dtype", "fp8", "--attention-config.indexer_kv_dtype", "fp8",
                      "--max-num-batched-tokens", "16384"],
              window: 1_048_576, startWindow: 262_144, memoryGB: 81, baseGB: 67.0, kvGBPerMillion: 14.55,
              note: "The NVFP4 above with an NVFP4 copy of its drafter's output layer and a larger prefill batch: about a third faster decode (52 vs 39 tok/s on a GB10) and long prompts start a fifth sooner, with the same output. Uses the same weights and image, so nothing new to download if that one is."),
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
        // No vLLM release serves it yet (0.35.0 will): vLLM's inkling-2-mini image, pinned by digest. Flags and
        // drafts from vLLM's DGX Spark recipe; memory is the default, not measured here yet.
        Model(id: "inkling-2-mini", name: "Inkling 2 Mini 26B-A3B",
              repo: .init(id: "thinkingmachines/Inkling-2-Mini", revision: "ed40e7da625f594fc9c4990f5f66be24873c22d7"),
              image: "vllm/vllm-openai@sha256:c2dc759f5984f69c1e2418c6af7c26eb756f5ed2a8934c768ae1253645d1449e",
              suggested: 7, spec: #""method":"dspark","draft_sample_method":"probabilistic""#, fixedDrafts: true,
              parsers: ["--reasoning-parser", "inkling", "--enable-auto-tool-choice", "--tool-call-parser", "inkling"],
              // 512k at 0.38: 46.22 GiB granted, 21.69 GiB left for the KV cache, 22.41 GiB needed (2026-11-21).
              window: 1_048_576, startWindow: 262_144, baseGB: 26.3, kvGBPerMillion: 48.1,
              note: "Thinking Machines' looped MoE with images, NVFP4 + MXFP8, 1M-token window; starts at 262k. Runs on vLLM's preview image (11 GB more), which Download pulls and Delete removes; the vLLM install above isn't needed."),
    ]

    static func model(_ id: String?) -> Model? { catalog.first { $0.id == id } }

    // MARK: Status, install, download

    /// Lines for TensorFold's status script: whether the image is pulled, and `m` per model.
    static var statusLines: String {
        "docker image inspect \(image) >/dev/null 2>&1 && echo 'VLLM|ready' || { command -v docker >/dev/null && echo 'VLLM|none' || echo 'VLLM|nodocker'; }\n"
            + catalog.map { m in
                (m.image.map { "IMG=\(SSH.quote($0)) " } ?? "") + "m \(SSH.quote(m.key)) " + m.downloads.map { SSH.quote($0.cacheName + "@" + $0.snapshot) }.joined(separator: " ") + "\n"
            }.joined()
    }

    static let pullScript = """
    set -eo pipefail
    command -v docker >/dev/null || { echo "✗ Docker isn't installed on the Spark."; exit 1; }
    docker info >/dev/null 2>&1 || { echo "✗ This user can't run Docker. Add it to the docker group: sudo usermod -aG docker $USER"; exit 1; }
    echo "› Pulling vLLM \(version) (about 26 GB on disk)"
    docker pull \(image) 2>&1 | grep --line-buffered -v -E 'Waiting|Downloading|Extracting|Verifying|Pulling fs layer' || true
    docker image inspect \(image) >/dev/null
    echo "› vLLM \(version) is ready"
    """

    static let removeScript = "docker ps -aq --filter name=^spark-vllm | xargs -r docker rm -f >/dev/null 2>&1; docker rmi \(image) && echo '› Removed the vLLM image'"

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
        let job = pull + """
        if [ -x "$HF" ]; then
          export HF_HUB_CACHE="$H"
          \(localPulls)
        else
          T="${HF_TOKEN_PATH:-${HF_HOME:-$HOME/.cache/huggingface}/token}"; A=(); [ -f "$T" ] && A=(-v "$T:/tmp/hf-token:ro" -e HF_TOKEN_PATH=/tmp/hf-token)
          docker run --rm --user "$(id -u):$(id -g)" --entrypoint bash -v "$H:/hub" -e HF_HUB_CACHE=/hub -e HOME=/tmp -e HF_TOKEN "${A[@]}" \(m.runImage) -c \(SSH.quote(containerPulls))
        fi && touch "$D/\(m.key).ok"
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

    static func deleteScript(_ m: Model) -> String {
        "H=\"\(TensorFold.hubDir)\"; D=\"\(TensorFold.dataDir)\"\n" + HF.removeFunction
            + m.downloads.map {
                let n = SSH.quote($0.cacheName)
                return "grep -qxF \(n) \"$D/\(m.key).keep\" 2>/dev/null && echo \"› Kept \"\(n)\" (it was there before)\" || hfrm \(n)\n"
            }.joined()
            + (m.image.map { "docker rmi \($0) >/dev/null 2>&1 && echo '› Removed its vLLM image'\n" } ?? "")
            + "rm -f \"$D/\(m.key)\".ok \"$D/\(m.key)\".log \"$D/\(m.key)\".pid \"$D/\(m.key)\".keep\n"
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
                    "-e HF_HUB_OFFLINE=1", m.runImage,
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
    static func synced(_ command: String, model id: String?) -> String {
        guard let m = model(id) else { return command }
        // Without it vLLM reports 0 cached tokens even on prefix-cache hits.
        var command = command.contains("--enable-prompt-tokens-details") ? command
            : command.replacingOccurrences(of: " --enable-prefix-caching", with: " --enable-prefix-caching --enable-prompt-tokens-details")
        // Engine-reported per-request timing metrics (TTFT, decode time, queue time). Respect an explicit --disable.
        if !command.contains("--enable-per-request-metrics"), !command.contains("--disable-per-request-metrics") {
            command = command.contains(" --enable-prompt-tokens-details")
                ? command.replacingOccurrences(of: " --enable-prompt-tokens-details", with: " --enable-prompt-tokens-details --enable-per-request-metrics")
                : command + " --enable-per-request-metrics"
        }
        // The Qwen4 image's NVFP4 KV cache needs CAKE kernels it doesn't ship on SM12x (GB10), so the model
        // fails to load. FP8 needs more memory, so lift those commands to the entry's.
        if m.runImage == qwen4Image, command.contains(" --kv-cache-dtype nvfp4") {
            command = command.replacingOccurrences(of: " --kv-cache-dtype nvfp4", with: " --kv-cache-dtype fp8")
            if (memoryFraction(of: command) ?? 0) * gb10Memory / 1e9 < m.memoryGB - 0.5 { command = withMemory(command, m.memoryGB) }
        }
        // Flags measured into an entry after its command was saved: added once, at the end.
        for i in stride(from: 0, to: qwen4FP8Speedups.count, by: 2) where m.flags.contains(qwen4FP8Speedups[i]) && !command.contains(" \(qwen4FP8Speedups[i]) ") {
            command += " \(qwen4FP8Speedups[i]) \(qwen4FP8Speedups[i + 1])"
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

    // MARK: Flags

    static func context(of command: String) -> Int? {
        flagValue("--max-model-len", in: command).flatMap { Int($0) }
    }

    static func withContext(_ command: String, _ tokens: Int) -> String {
        command.replacing(try! Regex(" --max-model-len(=| +)[^ ]+"), with: "") + " --max-model-len \(tokens)"
    }

    static func contextOptions(_ m: Model) -> [Int] {
        Set([32_768, 65_536, 131_072, 524_288, m.startWindow ?? m.window, m.window].filter { $0 <= m.window }).sorted()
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
