import Foundation

/// GGUF models on vLLM, through Ora Computing's ora-vllm plugin (github.com/OraLLMCompress/ora-vllm): an image built
/// on the Spark from the app's vLLM image plus the plugin. The plugin reads the GGUF's tensors as they are and takes the
/// config and tokenizer from the model it was quantized from.
enum OraVLLM {
    static let version = "0.1.1"
    /// `Recipe.vllm` of these models: vLLM's API key, memory and container handling, without a catalog entry.
    static let id = "ora-gguf"
    /// Saved start commands name it, so it stays the same across versions; its label says what's inside.
    static let image = "spark-control/ora-vllm"
    static let release = "\(version) on vLLM \(VLLM.version)"
    static let wheel = "https://files.pythonhosted.org/packages/47/9e/04116019567f5436deedb5b2563c438b57ff0be1ffd6878822ae07376155/ora_vllm-0.1.1-py3-none-any.whl#sha256=54813b84196c5ab07c31ff513e5f3336056ed6c8c78468e13656e891975b7cc2"

    // MARK: Supported models

    struct Arch {
        /// Base model types the plugin accepts for this architecture.
        var baseTypes: Set<String>
        var flags: [String] = []
        var drafter: Drafter?
    }

    /// A model that drafts tokens for this one. Its weights are a download of their own, so using it is a choice.
    struct Drafter {
        var repo: String
        var size: String
        var flags: String
    }

    /// By the GGUF's architecture.
    static let archs: [String: Arch] = [
        // Ora's 3.1bpw GGUF on a GB10 (2026-12-31), decode of one request / 4 at once: 21 / 73 tok/s without the drafter,
        // 33-88 / 100 with 15 drafts (stories slowest), 35 GB at 0.27. On vLLM 0.36.0, 7 drafts: 38-74 / 117. llama.cpp on
        // the same file: 21 / 21.
        "muse-glimmer": Arch(baseTypes: ["muse_glimmer"],
                             flags: ["--language-model-only"] + VLLM.museParsers,
                             drafter: Drafter(repo: museDrafter, size: "1.9 GB",
                                              flags: #"--speculative-config '{"method":"dflash","attention_backend":"TRITON_ATTN","model":"\#(museDrafter)","num_speculative_tokens":15}'"#)),
        "qwen3": Arch(baseTypes: ["qwen3"], flags: qwen3Parsers),
        "qwen3moe": Arch(baseTypes: ["qwen3_moe"], flags: qwen3Parsers),
        "qwen2": Arch(baseTypes: ["qwen2"], flags: hermes),
        "llama": Arch(baseTypes: ["llama", "mistral"]),
    ]
    private static let museDrafter = "meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant"
    private static let hermes = ["--enable-auto-tool-choice", "--tool-call-parser", "hermes"]
    private static let qwen3Parsers = ["--reasoning-parser", "qwen3"] + hermes

    /// Whether the plugin can run this quant: its architecture, a base model of a matching type, and tensors in a
    /// format it has kernels for (no unquantized files or legacy Q4_0-style quants, and no Q8_0 experts). Not a split
    /// one: the plugin follows the cache's link to a blob, whose name no longer says which part it is, and stops.
    static func supports(_ g: HF.GGUF?, quant: HF.Quant) -> Bool {
        guard let g, g.context > 0, quant.files.count == 1, g.base != nil, let type = g.baseType, archs[g.arch]?.baseTypes.contains(type) == true else { return false }
        let bad = g.arch == "qwen3moe" ? #/(?i)(^|[-_.])(Q[45]_[01]|TQ[0-9]_[0-9]|B?F16|F32|Q8_0)([-_.]|$)/#
            : #/(?i)(^|[-_.])(Q[45]_[01]|TQ[0-9]_[0-9]|B?F16|F32)([-_.]|$)/#
        return !quant.tag.contains(bad)
    }

    // MARK: Install

    /// `ORA|<release>` once its image is built, else `ORA|`.
    static let statusLine = #"echo "ORA|$(docker image inspect -f '{{index .Config.Labels "release"}}' \#(image) 2>/dev/null)""#

    /// TODO: drop the sed once a plugin release does this. ora-vllm 0.1.1 reads vLLM's compiled weight-name patterns as
    /// strings and crashes on models that have some, as Muse Glimmer does since vLLM's 1.5 support.
    static let installScript = VLLM.pullScript + "\n" + """
    echo "› Adding ora-vllm \(version)"
    docker build -q -t \(image) --label "release=\(release)" - <<'EOF'
    FROM \(VLLM.image)
    RUN pip install --no-deps "ora-vllm @ \(wheel)" && cd /usr/local/lib/python3*/dist-packages/ora_vllm/plugin \
      && sed -i 's/anchored = pat.startswith/pat = getattr(pat, "pattern", pat); anchored = pat.startswith/' recipe.py && grep -q 'getattr(pat, "pattern", pat)' recipe.py
    EOF
    echo "› ora-vllm \(version) is ready"
    """

    /// vLLM's image stays: vLLM's page removes it.
    static let removeScript = "docker ps -aq --filter name=^spark-gguf- | xargs -r docker rm -f >/dev/null 2>&1; "
        + "docker rmi \(image) >/dev/null && echo '› Removed ora-vllm'"

    // MARK: Serving

    static func container(_ served: String) -> String { "spark-gguf-" + served }

    static func stopCommand(_ served: String) -> String {
        "docker stop -t 30 \(container(served)) >/dev/null 2>&1; docker rm -f \(container(served)) >/dev/null 2>&1; true"
    }

    /// ponytail: weights plus 15%, 5 GB for activations and CUDA graphs, and a KV cache for 64k tokens guessed from
    /// the parameter count (more layers and heads need more). Reading the base's config would give the exact figure.
    static func memoryGB(bytes: Int64, parameters: Int64) -> Double {
        (Double(bytes) / 1e9 * 1.15 + 15 + Double(parameters) / 1e9 * 0.25).rounded(.up)
    }

    /// Fetches the base model's config and tokenizer (a few MB), skipped when current; a cached copy does offline. The
    /// drafter is fetched only when it isn't on the Spark. Then serves the GGUF from the Hugging Face cache.
    /// `--init`: ora-vllm runs vLLM as a child and, as PID 1, would ignore docker stop's SIGTERM.
    /// `--pull never`: the image is built on the Spark; one of that name on Docker Hub would be somebody else's.
    static func startCommand(repo: String, model: String, gguf: HF.GGUF, name: String, port: Int, memoryGB: Double,
                             drafter: Bool, total: Double = VLLM.gb10Memory) -> String {
        let c = "models--" + repo.replacingOccurrences(of: "/", with: "--"), base = SSH.quote(gguf.base ?? "")
        let arch = archs[gguf.arch], draft = drafter ? arch?.drafter : nil
        let hub = "/root/.cache/huggingface/hub"
        let args = ["H=\"\(TensorFold.hubDir)\"; S=\"$H/\(c)\"; HF=\"$(command -v hf || echo \"$HOME/.local/bin/hf\")\";",
                    "\"$HF\" download \(base) --include '*.json' --include '*.jinja' --include '*.model' --include '*.txt' || echo '› Using the copy already on the Spark';"]
            + (draft.map { ["D=\"$H/models--\($0.repo.replacingOccurrences(of: "/", with: "--"))\"; [ -e \"$D/snapshots/$(cat \"$D/refs/main\" 2>/dev/null)/model.safetensors\" ] || \"$HF\" download \(SSH.quote($0.repo)) || { echo \"✗ Couldn't download the drafter\"; exit 1; };"] } ?? [])
            + ["docker rm -f \(container(name)) >/dev/null 2>&1;",
                    "VLLM_API_KEY=\"$(cat \"\(TensorFold.dataDir)/api-key\")\" exec docker run --pull never --rm --init --name \(container(name))",
                    "-e VLLM_API_KEY --gpus all --ipc=host -p \(port):8000",
                    "-v \"$H:\(hub)\" -v \"$HOME/.cache/spark-control-vllm:/root/.cache\" -e HF_HUB_OFFLINE=1",
                    "--entrypoint ora-vllm \(image) serve \"\(hub)/\(c)/snapshots/$(cat \"$S/refs/main\")/\"\(SSH.quote(model))",
                    "--base-model \(base) --served-model-name \(name)",
                    "--max-num-seqs 4 --enable-prefix-caching --enable-prompt-tokens-details --enable-per-request-metrics"]
            + (arch?.flags ?? []) + (draft.map { [$0.flags] } ?? [])
        return VLLM.withMemory(VLLM.withContext(args.joined(separator: " "), min(gguf.context, LlamaCpp.defaultContext)), memoryGB, total: total)
    }
}
