import Foundation

/// DGPP on the Spark (github.com/HawkBearPig/dgpp): a C++/CUDA engine written for the GB10. Spark Control keeps a
/// pinned release in its own folder and serves each model with DGPP's own single-Spark template, reading weights from
/// the shared Hugging Face cache. DGPP has no API key, so a running model answers anyone who can reach its port.
enum DGPP {
    /// Pinned by version and checksum; the catalog's templates are that release's `deploy/` files.
    static let version = "0.4.10"
    static let release = "dgpp-0.4.10+g42236d8a8f07"
    static let url = "https://github.com/HawkBearPig/dgpp/releases/download/v\(version)/\(release).tar.zst"
    static let sha256 = "8dbb39beba4879db7dc084ebce3a4845c60bb33b503bd0174d4884b87d122ced"
    static let dir = "$HOME/.local/share/spark-control/dgpp"
    static let server = "\(dir)/bin/dgpp-serve"
    /// Each model's settings, named by its port, outside `dir` so an update keeps them.
    static let runDir = "$HOME/.local/share/spark-control/dgpp-run"

    struct Model: Identifiable, Hashable {
        var id: String
        var name: String
        var images: Bool
        var note: String
        /// DGPP's `deploy/cluster_<model>_w1.example.json` at `version`, byte for byte.
        var template: String

        /// Download records live in TensorFold's data folder, so they get a prefix no other model has.
        var key: String { "dgpp-" + id }
        private var settings: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(template.utf8))) as? [String: Any] ?? [:] }
        private var engine: [String: Any] { settings["engine"] as? [String: Any] ?? [:] }
        /// Unpinned: DGPP finds a checkpoint through the cache's refs/main.
        var repo: TensorFold.Repo { .init(id: settings["model"] as? String ?? "") }
        var drafter: TensorFold.Repo? { (engine["dflash_model"] as? String).map { .init(id: $0) } }
        var downloads: [TensorFold.Repo] { [repo] + (drafter.map { [$0] } ?? []) }
        /// What /v1/models lists: the template's alias, else the repo ID.
        var served: String { (engine["model_alias"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? repo.id }
    }

    static let catalog: [Model] = [
        Model(id: "qwen4-35b-a3b-fp8", name: "Qwen4 35B-A3B FP8", images: true,
              note: "Qwen's FP8 with MTP ×2 and a 1M-token window. DGPP measured 76–108 tok/s for one request and 197–279 for eight on one Spark.",
              template: #"{"model":"Qwen/Qwen4-35B-A3B-FP8","world_size":1,"release":"","engine":{"max_concurrency":8,"kv_capacity":1048576,"kv_dtype":"fp8","bf16_weights":"bf12+bf16","ngram_table":"mmap","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":2,"l2_prefetch":false,"dense_weights":"fp8","prefill_fp8_gemm":true,"prefill_fp8_experts":false,"prefill_bf16_partials":false,"prefill_attention":"fp8","prefill_dense":"tile","model_alias":"Qwen4-35B-A3B","draft_head":"screen","fp8_head":"mma","prefix_cache_gib":6,"admission":"full","admission_window":256,"admission_gather_ms":10,"prefill_idle_budget_tokens":4096,"prefill_idle_floor_tokens":4096,"sampling_candidates":128,"stats_interval_s":10},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "qwen3.8-27b-nvfp4", name: "Qwen3.8 27B NVFP4", images: true,
              note: "Unsloth's NVFP4 (FP8 attention) with the DFlash2 drafter. DGPP measured 25–60 tok/s for one request and 119–244 for eight on one Spark.",
              template: #"{"model":"unsloth/Qwen3.8-27B-NVFP4","world_size":1,"engine":{"max_concurrency":8,"kv_capacity":1048576,"kv_dtype":"fp8","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"dflash_model":"z-lab/Qwen3.8-27B-DFlash2","draft_head":"screen","dflash_weights":"fp8","prefill_activations":"native","prefill_attention":"fp8","mtp_schedule":true,"mtp_schedule_row_ms":2.0,"mtp_schedule_base_ms":130.0,"mtp_draft_temperature":0.7,"mtp_verify":"block","prefix_cache_gib":16,"admission":"grow","admission_window":256,"model_alias":"Qwen3.8-27B-NVFP4","sampling_candidates":128,"stats_interval_s":10,"bf16_weights":"bf12"},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "qwen3.8-27b-fp8", name: "Qwen3.8 27B FP8", images: true,
              note: "Qwen's FP8 with the DFlash2 drafter and a 256k window.",
              template: #"{"model":"Qwen/Qwen3.8-27B-FP8","world_size":1,"engine":{"max_concurrency":8,"kv_capacity":786432,"kv_dtype":"fp8","dense_weights":"fp8","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"dflash_model":"z-lab/Qwen3.8-27B-DFlash2","draft_head":"screen","dflash_weights":"fp8","prefill_activations":"native","prefill_attention":"fp8","mtp_schedule":true,"mtp_schedule_row_ms":2.0,"mtp_schedule_base_ms":130.0,"mtp_draft_temperature":0.7,"mtp_verify":"block","prefix_cache_gib":20,"admission":"grow","admission_window":256,"model_alias":"Qwen3.8-27B","sampling_candidates":128,"stats_interval_s":10,"bf16_weights":"bf12"},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "muse-glimmer-1.5-30b-nvfp4", name: "Muse Glimmer 1.5 30B NVFP4", images: true,
              note: "NVFP4 text with its NVFP4 DFlash2 assistant drafting. DGPP measured 21–62 tok/s for one request and 131–297 for eight on one Spark.",
              template: #"{"model":"meta-models/Muse-Glimmer-1.5-30B-NVFP4","world_size":1,"release":"","engine":{"max_concurrency":8,"kv_capacity":524288,"kv_dtype":"bf16","activations":"native","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"dflash_model":"meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant","draft_head":"screen","draft_head_blocks":8,"prefix_cache_gib":2,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10},"paths":{"resident_cache":""}}"#),
        Model(id: "inkling-2-mini", name: "Inkling 2 Mini", images: true,
              note: "NVFP4 and MXFP8 experts with the DFlash2 drafter and a 384k window. DGPP measured 56–89 tok/s for one request and 188–259 for eight on one Spark.",
              template: #"{"model":"thinkingmachines/Inkling-2-Mini","world_size":1,"release":"","engine":{"max_concurrency":8,"kv_capacity":393216,"kv_dtype":"bf16","bf16_weights":"bf12+bf16","activations":"native","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"dflash_model":"incoai/Inkling-2-Mini-DFlash2","dflash_weights":"fp8","draft_head":"screen","mtp_schedule":true,"mtp_schedule_min_depth":0,"mtp_schedule_row_ms":3.1,"mtp_schedule_base_ms":25.4,"mtp_schedule_lambda":0,"mtp_schedule_adapt":true,"prefix_cache_gib":3,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10},"paths":{"resident_cache":""}}"#),
        Model(id: "qwen3.8-flash-next-nvfp4", name: "Qwen3.8 Flash-Next NVFP4", images: true,
              note: "NVIDIA's NVFP4 with MTP and a 256k window. DGPP measured 44–52 tok/s for one request on one Spark.",
              template: #"{"model":"nvidia/Qwen3.8-Flash-Next-NVFP4","world_size":1,"engine":{"max_concurrency":4,"kv_capacity":262144,"kv_dtype":"bf16","bf16_weights":"bf12+bf16","ngram_table":"mmap","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":1,"draft_head":"screen","prefix_cache_gib":3,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10,"dense_weights":"fp8","fp8_head":"mma"},"paths":{"resident_cache":""}}"#),
        Model(id: "qwen3.8-flash-next-fp4local", name: "Qwen3.8 Flash-Next FP4-Local", images: true,
              note: "NVIDIA's NVFP4 experts with MXFP8 attention, MTP ×3 and a 1M-token window. DGPP measured 35–76 tok/s for one request and 66–133 for eight on one Spark.",
              template: #"{"model":"nvidia/Qwen3.8-Flash-Next-FP4-Local","world_size":1,"engine":{"max_concurrency":4,"kv_capacity":1048576,"kv_dtype":"fp8","bf16_weights":"bf12+bf16","ngram_table":"mmap","rope_scaling":{"rope_type":"yarn","factor":4.0,"original_max_position_embeddings":262144,"beta_fast":32,"beta_slow":1,"attn_factor":1.0,"mrope_cache_factor":4.0},"default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":3,"draft_head":"screen","lookup_draft":true,"lookup_tail":2,"prefix_cache_gib":3,"admission":"grow","admission_window":256,"model_alias":"Qwen3.8-Flash-Next-FP4","sampling_candidates":128,"stats_interval_s":1,"dense_weights":"fp8","fp8_head":"mma","prefill_attention":"fp8","prefill_idle_floor_tokens":4096,"prefill_dense":"auto"},"nvme_cache":{"enabled":false,"path":"~/dgpp/nvme-cache","capacity_gib":64},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "qwen3.8-flash-next-nvfp4-radixark", name: "Qwen3.8 Flash-Next NVFP4 (RadixArk)", images: true,
              note: "RadixArk's NVFP4 with MTP ×2 and a 256k window.",
              template: #"{"model":"RadixArk/Qwen3.8-Flash-Next-NVFP4","world_size":1,"engine":{"max_concurrency":4,"kv_capacity":262144,"kv_dtype":"bf16","bf16_weights":"bf12+bf16","ngram_table":"mmap","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":2,"draft_head":"screen","lookup_draft":true,"lookup_tail":2,"prefix_cache_gib":3,"admission":"grow","admission_window":256,"model_alias":"Qwen3.8-Flash-Next","sampling_candidates":128,"stats_interval_s":1,"dense_weights":"fp8","mtp_expert_format":"bf16_fused"},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "qwen3.8-flash-next-nvfp4-qad", name: "Qwen3.8 Flash-Next NVFP4 QAD", images: true,
              note: "Quantization-aware NVFP4 experts with MXFP8 dense layers, MTP and a 128k window.",
              template: #"{"model":"local-inference-lab/Qwen3.8-Flash-Next-NVFP4","world_size":1,"engine":{"max_concurrency":4,"kv_capacity":131072,"kv_dtype":"bf16","bf16_weights":"bf12+bf16","ngram_table":"resident","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":1,"draft_head":"screen","prefix_cache_gib":1,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10,"dense_weights":"fp8","fp8_head":"mma"},"paths":{"resident_cache":""}}"#),
        Model(id: "qwen3.8-flash-next-autoround", name: "Qwen3.8 Flash-Next AutoRound int4", images: true,
              note: "AutoRound int4 experts with an int8 head, MTP ×3 and a 256k window.",
              template: #"{"model":"Saren/Qwen3.8-Flash-Next-W4A16-AutoRound-hybrid-MTP_int4RTN","world_size":1,"engine":{"max_concurrency":4,"kv_capacity":262144,"kv_dtype":"bf16","bf16_weights":"bf12+bf16","ngram_table":"mmap","ngram_table_model":"Qwen/Qwen3.8-Flash-Next-FP8","dense_weights":"fp8","prefill_bf16_partials":true,"prefill_fp8_gemm":true,"prefill_idle_floor_tokens":4096,"default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"mtp_depth":3,"prefix_cache_gib":3,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10,"model_alias":"qwen"},"paths":{"resident_cache":""}}"#),
        Model(id: "qwen3.5-122b-a10b-nvfp4", name: "Qwen3.5 122B-A10B NVFP4", images: false,
              note: "NVIDIA's NVFP4 experts with MTP ×2 and a 256k window. Text only; takes most of the Spark's memory.",
              template: #"{"model":"nvidia/Qwen3.5-122B-A10B-NVFP4","world_size":1,"engine":{"max_concurrency":8,"kv_capacity":262144,"kv_dtype":"bf16","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":true,"draft_head":"screen","prefix_cache_gib":1.5,"admission":"grow","admission_window":256,"model_alias":"Qwen3.5-122B-A10B-NVFP4","sampling_candidates":128,"stats_interval_s":10,"bf16_weights":"bf12","mtp_expert_format":"bf16","mtp_depth":2},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
        Model(id: "flint", name: "Flint FP8/NVFP4", images: false,
              note: "FP8 and NVFP4 experts with a 256k window. Text only, no drafting.",
              template: #"{"model":"HawkBearPig/flint-FP8-NVFP4","world_size":1,"release":"","engine":{"max_concurrency":8,"kv_capacity":524288,"kv_dtype":"bf16","bf16_weights":"bf12","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"prefix_cache_gib":3,"admission":"full","admission_window":256,"sampling_candidates":128,"stats_interval_s":10},"paths":{"resident_cache":""}}"#),
        Model(id: "dory1.0-4b-nvfp4", name: "Dory 1.0 4B NVFP4", images: false,
              note: "NVIDIA's small NVFP4 model with a 256k window. Text only.",
              template: #"{"model":"nvidia/NVIDIA-Nemotron-Labs-Dory1.0-4B-NVFP4","world_size":1,"engine":{"max_concurrency":8,"kv_capacity":262144,"dory_loops":2,"dory_kv_cache":"per_loop","default_max_tokens":32768,"queue_limit":8,"max_connections":64,"decode_graph":true,"mtp":false,"prefix_cache_gib":4,"admission":"grow","admission_window":256,"prefill_budget_tokens":2048,"decode_gap_target_ms":3000,"model_alias":"Dory1.0-4B-NVFP4","sampling_candidates":128,"stats_interval_s":10},"paths":{"resident_cache":""},"http":{"bind_host":"0.0.0.0","port":8000}}"#),
    ]

    static func model(_ id: String?) -> Model? { catalog.first { $0.id == id } }

    // MARK: Install

    /// `DGPP|<version>` once installed, else `DGPP|`, then a line per catalog model (see `TensorFold.statusScript`).
    static var statusLines: String {
        #"echo "DGPP|$([ -x "\#(server)" ] && cat "\#(dir)/VERSION" 2>/dev/null)""# + "\n"
            + catalog.map { m in "m \(SSH.quote(m.key)) " + m.downloads.map { SSH.quote($0.cacheName + "@") }.joined(separator: " ") + "\n" }.joined()
    }

    /// Downloads the pinned release, checks the archive and every file in it, and swaps it in. Running models keep
    /// their old files until they stop.
    static let installScript = """
    set -euo pipefail
    L="\(dir)"
    say() { echo "› $*"; }
    fail() { echo "✗ $*"; exit 1; }
    [ "$(uname -m)" = aarch64 ] || fail "This machine's CPU is $(uname -m); expected the Spark's aarch64."
    command -v zstd >/dev/null || fail "zstd isn't installed on the Spark. Install it with: sudo apt install zstd"
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    say "Downloading DGPP \(version) (590 MB)"
    curl -fL --retry 3 -sS -o "$T/d.tar.zst" '\(url)'
    echo "\(sha256)  $T/d.tar.zst" | sha256sum -c --quiet - || fail "The download doesn't match its checksum."
    tar -I zstd -xf "$T/d.tar.zst" -C "$T"
    N="$T/\(release)"
    [ -x "$N/bin/dgpp-serve" ] || fail "The release has no bin/dgpp-serve."
    (cd "$N" && sha256sum -c --quiet MANIFEST.sha256) || fail "The release's files don't match their checksums."
    if ldd "$N/bin/dgpp-serve" | grep -q 'not found'; then
      ldd "$N/bin/dgpp-serve" | grep 'not found'; fail "dgpp-serve is missing the libraries above."
    fi
    echo "\(version)" > "$N/VERSION"
    rm -rf "$L.old"; [ -d "$L" ] && mv "$L" "$L.old"; mkdir -p "$(dirname "$L")"; mv "$N" "$L"; rm -rf "$L.old"
    say "Installed DGPP \(version)"
    """

    /// Ubuntu 24.04's FFmpeg 6 runtime, which dgpp-serve links for video input. Not on a stock Spark; apt has it.
    static let ffmpegPackages = ["libavformat60", "libavcodec60", "libavutil58", "libswscale7"]
    /// Exits 1 when one of the libraries is missing.
    static let ffmpegCheck = "for l in libavformat.so.60 libavcodec.so.60 libavutil.so.58 libswscale.so.7; do "
        + "/sbin/ldconfig -p | grep -qF \"$l \" || exit 1; done"
    /// Run as root. A broken third-party apt source shouldn't stop it, so a failed update is ignored.
    static let ffmpegInstall = "sh -c " + SSH.quote("echo '› Installing FFmpeg libraries'; apt-get update -qq; "
        + "DEBIAN_FRONTEND=noninteractive apt-get install -y -q " + ffmpegPackages.joined(separator: " "))

    /// Downloaded models stay, as for every engine.
    static let removeScript = "rm -rf \"\(dir)\" \"\(runDir)\" && echo '› Removed DGPP'"

    // MARK: Download

    /// Downloads with the Spark's `hf` CLI, detached from SSH. Unpinned, so `hf` writes refs/main, which is how DGPP
    /// finds a checkpoint; files another engine already fetched at the same revision aren't downloaded again.
    static func downloadScript(_ m: Model) -> String {
        let pulls = m.downloads.map { "\"$HF\" download \(SSH.quote($0.id))" }.joined(separator: " && ")
        let job = Backup.copyModels(m.downloads) + """
        [ -x "$HF" ] || { echo "✗ The Hugging Face CLI isn't installed on the Spark. Install it under Tools on the Hugging Face page, then retry."; exit 1; }
        export HF_HUB_CACHE="$H"
        \(pulls) && touch "$D/\(m.key).ok"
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

    static func deleteScript(_ m: Model) -> String { VLLM.deleteScript(key: m.key, downloads: m.downloads) }

    // MARK: Serving

    /// The template with its HTTP settings swapped for this model's port. Every other byte stays as published: DGPP
    /// rejects unknown keys and wrong types, and re-encoding would turn 130.0 into 130.
    static func config(_ m: Model, port: Int) -> String? {
        let b = [UInt8](m.template.utf8)
        guard let members = Transform.topLevelMembers(b) else { return nil }
        let kept = members.filter { $0.key != "http" }.map { "\"\($0.key)\":" + String(decoding: b[$0.value], as: UTF8.self) }
        return "{" + (kept + [#""http":{"bind_host":"0.0.0.0","port":\#(port)}"#]).joined(separator: ",") + "}"
    }

    /// Writes the settings, then runs in the foreground so the log reaches Logs and a crash fails the start.
    static func startCommand(_ m: Model, port: Int) -> String {
        let file = "\(runDir)/\(port).json"
        return "mkdir -p \"\(runDir)\" && printf '%s\\n' \(SSH.quote(config(m, port: port) ?? m.template)) > \"\(file)\" && "
            + "HF_HUB_CACHE=\"\(TensorFold.hubDir)\" exec \"\(server)\" --config \"\(file)\""
    }

    /// SIGINT, which DGPP's own launcher stops it with, then SIGKILL if it hangs. Only the model on `port`.
    /// `[d]` keeps the pattern from matching the shell that runs it.
    static func stopCommand(port: Int) -> String {
        let pat = "[d]gpp-serve --config [^ ]*/dgpp-run/\(port)[.]json"
        return "pkill -INT -f '\(pat)'; for i in $(seq 60); do pgrep -f '\(pat)' >/dev/null || exit 0; sleep 1; done; pkill -KILL -f '\(pat)'"
    }

    /// Runs DGPP's start-up memory check on the model's settings without loading it (`--memory-plan`), printing the
    /// lines `plan` reads. Download size says little: an mmap'ed n-gram table (54 GB in Qwen3.8 Flash-Next) never
    /// takes memory.
    static func planScript(_ m: Model, port: Int) -> String {
        "F=$(mktemp) && printf '%s\\n' \(SSH.quote(config(m, port: port) ?? m.template)) > \"$F\" && "
            + "HF_HUB_CACHE=\"\(TensorFold.hubDir)\" timeout 300 \"\(server)\" --config \"$F\" --memory-plan 2>&1 "
            + "| grep -E 'memory plan total|request context limit'; rm -f \"$F\""
    }

    /// The memory the plan allocates plus the driver's page records, in GB with 2 GB spare, and the longest request
    /// (the lesser of the model's positional limit and its KV pool).
    static func plan(_ log: String) -> (memoryGB: Double?, context: Int?) {
        let mem = log.firstMatch(of: #/memory plan total ([0-9.]+) GiB.*?\+ ([0-9.]+) GiB of driver page records/#)
            .flatMap { m in Double(m.1).flatMap { a in Double(m.2).map { ((a + $0) * 1.073741824 + 2).rounded(.up) } } }
        let ctx = log.firstMatch(of: #/request context limit ([0-9]+) tokens/#).flatMap { Int($0.1) }
        return (mem, ctx)
    }
}
