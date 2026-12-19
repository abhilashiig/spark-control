import Foundation

/// llama.cpp's `llama-server` on the Spark, for GGUF models set up from the Hugging Face page. It runs any GGUF whose
/// architecture llama.cpp knows, with the chat template inside the file (`--jinja`) and its vision projector.
/// Spark Control keeps its own copy, so updating or removing Unsloth Studio (which carries the same build) leaves
/// these models alone.
enum LlamaCpp {
    /// Unsloth's prebuilt llama.cpp: CUDA 13 for arm64, compiled for the GB10 (sm_121). Pinned by tag and checksum;
    /// it's the build Unsloth Studio installed and that loads Muse Glimmer 1.5 with its projector.
    static let release = "b13171-mix-036ab38"
    static let url = "https://github.com/unslothai/llama.cpp/releases/download/\(release)/app-\(release)-linux-arm64-cuda13-portable.tar.gz"
    static let sha256 = "4513b27ef713592d954bae189ee80d731bfd6647db32000ac7ab2553d768bcc2"
    static let dir = "$HOME/.local/share/spark-control/llama.cpp"
    /// Where a model's server is started from, so the stop command can find it by its port.
    static let server = "\(dir)/llama-server"
    /// The context a new model starts with: long enough for coding tools, small enough for its KV cache to stay a
    /// few GB. Change it on the model's page (`-c`).
    static let defaultContext = 65536

    /// `LLAMA|<release>` once installed, else `LLAMA|`.
    static let statusLine = #"echo "LLAMA|$([ -x "\#(dir)/llama-server" ] && cat "\#(dir)/RELEASE" 2>/dev/null)""#

    /// Downloads the pinned build, checks it, and swaps it in. Running servers keep their old files until they stop.
    static let installScript = """
    set -euo pipefail
    L="\(dir)"
    say() { echo "› $*"; }
    fail() { echo "✗ $*"; exit 1; }
    [ "$(uname -m)" = aarch64 ] || fail "This machine's CPU is $(uname -m); expected the Spark's aarch64."
    T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
    say "Downloading llama.cpp \(release) (370 MB)"
    curl -fL --retry 3 -sS -o "$T/l.tgz" \(url)
    echo "\(sha256)  $T/l.tgz" | sha256sum -c --quiet - || fail "The download doesn't match its checksum."
    mkdir "$T/new" && tar xzf "$T/l.tgz" -C "$T/new"
    "$T/new/llama-server" --version 2>&1 | grep -q "build " || fail "llama-server doesn't run on this machine."
    "$T/new/llama-server" --list-devices 2>&1 | grep -q CUDA || fail "llama-server can't see the GPU."
    echo "\(release)" > "$T/new/RELEASE"
    rm -rf "$L.old"; [ -d "$L" ] && mv "$L" "$L.old"; mkdir -p "$(dirname "$L")"; mv "$T/new" "$L"; rm -rf "$L.old"
    say "Installed llama.cpp \(release)"
    """

    /// Serves a GGUF from the Hugging Face cache. Files are named relative to the repo's snapshot, found through
    /// refs/main the way `hf download` leaves it. A split model names its first part; llama.cpp finds the rest.
    static func startCommand(repo: String, model: String, projector: String?, alias: String, port: Int,
                             context: Int = defaultContext) -> String {
        let c = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        return "H=\"\(TensorFold.hubDir)/\(c)\"; S=\"$H/snapshots/$(cat \"$H/refs/main\")\"; "
            + "exec \"\(server)\" -m \"$S/\"\(SSH.quote(model))"
            + (projector.map { " --mmproj \"$S/\"\(SSH.quote($0))" } ?? "")
            + " --alias \(SSH.quote(alias)) --host 0.0.0.0 --port \(port) -ngl 999 -c \(context) -np 1 --jinja"
    }

    /// SIGTERM, then SIGKILL if it hangs. Only the server on `port`, so other llama.cpp models keep running.
    /// `[l]` keeps the pattern from matching the shell that runs it.
    static func stopCommand(port: Int) -> String {
        let pat = "[l]lama.cpp/llama-server .*--port \(port)( |$)"
        return "pkill -TERM -f '\(pat)'; for i in $(seq 30); do pgrep -f '\(pat)' >/dev/null || exit 0; sleep 1; done; pkill -KILL -f '\(pat)'"
    }

    /// ponytail: weights and projector plus 15%, and ~10 GB for a 64k KV cache, activations and CUDA graphs. A
    /// rough start for `makeRoom`; the first start measures the real figure.
    static func memoryGB(bytes: Int64) -> Double { (Double(bytes) / 1e9 * 1.15 + 10).rounded(.up) }
}
