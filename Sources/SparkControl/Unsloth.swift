import Foundation

/// Unsloth Studio on the Spark for fine-tuning: Unsloth's own installer, pinned to a commit and kept in Spark
/// Control's folder, and a server that listens only on the Spark itself. The Mac reaches it through an SSH tunnel;
/// Studio sees a loopback client there and fills in its first-login password itself.
/// Not an inference engine here: models it exports go through vLLM, TensorFold or llama.cpp as usual.
enum Unsloth {
    /// The `unsloth` release the pinned installer installs at least (it takes the newest one on PyPI).
    static let version = "2026.12.12"
    /// install.sh at tag v0.1.939-beta, the same file unsloth.ai/install.sh served on 2026-12-19.
    static let installer = "https://raw.githubusercontent.com/unslothai/unsloth/f1476d3006c1bb3caec020d714f5791ddf34e58b/install.sh"
    /// Studio's whole install: Python environment, llama.cpp, its database, datasets, checkpoints and exports.
    static let dir = "$HOME/.local/share/spark-control/unsloth"
    /// On the Spark, bound to 127.0.0.1 only (Studio's default 8888 is JupyterLab's too).
    static let port = 8890
    /// On the Mac, the tunnel's end.
    static let localPort = 18890
    /// The Studio server, whichever way `unsloth studio` launches it. `[s]` keeps pgrep off its own shell.
    static let serverPattern = #"[s]park-control/unsloth/.*(bin/unsloth studio|studio/backend/run\.py)"#

    // MARK: Status

    /// A line for TensorFold's status script: the installed `unsloth` version and whether Studio runs.
    static var statusLines: String {
        """
        U="\(dir)"
        if [ -f "$U/installed" ]; then
          v=$(ls -d "$U"/unsloth_studio/lib/python3*/site-packages/unsloth-*.dist-info 2>/dev/null | head -1 | sed 's/.*unsloth-\\(.*\\)\\.dist-info/\\1/')
          echo "UNSLOTH|${v:-?}|$(pgrep -f '\(serverPattern)' >/dev/null && echo running)"
        else echo "UNSLOTH||"; fi

        """
    }

    // MARK: Install

    /// Runs Unsloth's installer with its home in Spark Control's folder: it fetches its own Python with uv, PyTorch
    /// for the GB10, Unsloth and a prebuilt llama.cpp. No sudo; build tools it would like are optional.
    /// Run again, it updates in place and keeps Studio's data; a failed update rolls back and stays installed.
    /// Only a first install that gets to the end marks it installed.
    /// The installer claims `dir` as its own only if it's missing or empty, so it's downloaded elsewhere: without
    /// that claim, a first install that fails partway can't be retried.
    static let installScript = """
    set -euo pipefail
    U="\(dir)"
    say() { echo "› $*"; }
    fail() { echo "✗ $*"; exit 1; }
    [ "$(uname -m)" = aarch64 ] || fail "This machine's CPU is $(uname -m); expected the Spark's aarch64."
    command -v curl >/dev/null || fail "curl is missing."
    [ "$(df -Pk "$HOME" | awk 'NR==2{print $4}')" -gt 20971520 ] || fail "Less than 20 GB free in $HOME."
    I=$(mktemp); trap 'rm -f "$I"' EXIT
    say "Downloading Unsloth's installer"
    curl -fsSL --retry 3 -o "$I" \(installer)
    say "Installing Unsloth Studio with PyTorch (a few GB, up to half an hour)"
    UNSLOTH_STUDIO_HOME="$U" UNSLOTH_SKIP_AUTOSTART=1 NO_COLOR=1 sh "$I" < /dev/null
    "$U/unsloth_studio/bin/python" -c 'import torch; assert torch.cuda.is_available(), "PyTorch cannot see the GPU"; print("› GPU:", torch.cuda.get_device_name(0), "· PyTorch", torch.__version__)'
    touch "$U/installed"
    say "Installed Unsloth Studio"
    """

    /// Also removes what the installer put outside its home, but only where it points into this install.
    static let removeScript = """
    U="\(dir)"
    \(stopCommand)
    S="$HOME/.local/bin/unsloth"; case "$(readlink "$S" 2>/dev/null)" in "$U"/*) rm -f "$S" ;; esac
    for f in "$HOME/.local/share/applications/unsloth-studio.desktop" "$HOME/Desktop/unsloth-studio.desktop"; do
      grep -qsF "$U" "$f" && rm -f "$f"
    done
    rm -rf "$U" && echo "› Removed Unsloth Studio and its data"
    """

    // MARK: Server

    /// Starts Studio detached, on the Spark's loopback only, and waits until it answers. A first start sets up
    /// its database and can take a few minutes.
    static let startScript = """
    U="\(dir)"; L="$U/server.log"
    pgrep -f '\(serverPattern)' >/dev/null && exit 0
    cd "$U"
    UNSLOTH_STUDIO_HOME="$U" nohup "$U/unsloth_studio/bin/unsloth" studio -H 127.0.0.1 -p \(port) > "$L" 2>&1 < /dev/null &
    for i in $(seq 300); do
      curl -fs -o /dev/null http://127.0.0.1:\(port)/api/health && { echo "› Unsloth Studio is ready"; exit 0; }
      kill -0 $! 2>/dev/null || pgrep -f '\(serverPattern)' >/dev/null || { tail -20 "$L"; exit 1; }
      sleep 1
    done
    echo "✗ Unsloth Studio didn't answer within 5 minutes"; tail -20 "$L"; exit 1
    """

    /// Everything running from this install: Studio, its training workers and its llama.cpp server.
    /// Ends a training run in progress, so nothing calls it to make room for a model.
    static let stopCommand = #"pkill -TERM -f '[s]park-control/unsloth/' && sleep 3; pkill -KILL -f '[s]park-control/unsloth/'; true"#
}
