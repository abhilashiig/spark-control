import Foundation

/// A download running detached on the Spark (an Ollama pull, a Hugging Face download), read from its records in
/// TensorFold's data folder: `<key>.log`, `.pid`, and `.ok` once it finished.
struct Job: Identifiable, Hashable {
    enum State: String { case running, done, failed }
    var id: String
    var state: State
    var last: String
    var percent: Double? {
        guard let m = last.firstMatch(of: try! Regex(#"(\d+)%"#)), let s = m.output[1].substring else { return nil }
        return Double(s).map { $0 / 100 }
    }
}

enum Jobs {
    /// "/" can't be in a file name.
    static func key(_ prefix: String, _ name: String) -> String { prefix + "-" + name.replacingOccurrences(of: "/", with: "~") }

    /// Runs `job` detached from SSH, so it survives the Mac sleeping. The job touches "$D/$K.ok" when it succeeds.
    /// Keys carry names read from the Spark (cache folders, scraped model names), so they only reach bash as $K.
    static func launch(_ key: String, _ job: String) -> String {
        """
        export D="\(TensorFold.dataDir)" K=\(SSH.quote(key)); mkdir -p "$D"; rm -f "${D:?}/$K.ok"
        nohup bash -c \(SSH.quote(job)) > "$D/$K.log" 2>&1 < /dev/null &
        echo $! > "$D/$K.pid"
        """
    }

    /// `JOB|<prefix>|<name>|<state>|<last line>` per job, the last line without ANSI codes or \r redraws. A finished
    /// job's records are removed once reported: what it downloaded shows elsewhere from then on.
    static func lines(_ prefix: String) -> String {
        #"""
        D="\#(TensorFold.dataDir)"
        for l in "$D"/\#(prefix)-*.log; do
          [ -f "$l" ] || continue; k=${l%.log}; k=${k##*/}
          if [ -f "$D/$k.pid" ] && kill -0 "$(cat "$D/$k.pid")" 2>/dev/null; then st=running
          elif [ -f "$D/$k.ok" ]; then st=done; else st=failed; fi
          echo "JOB|\#(prefix)|${k#\#(prefix)-}|$st|$(tail -c 3000 "$l" | tr '\r' '\n' | sed 's/\x1b\[[0-9;?]*[A-Za-z]//g' | grep -v '^[[:space:]]*$' | tail -1)"
          if [ $st = done ]; then rm -f "${D:?}/${k:?}.log" "${D:?}/${k:?}.pid" "${D:?}/${k:?}.ok"; fi
        done
        """#
    }

    static func parse(_ output: String, _ prefix: String) -> [Job] {
        output.split(separator: "\n").compactMap { line in
            let f = line.split(separator: "|", maxSplits: 4, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 5, f[0] == "JOB", f[1] == prefix, let st = Job.State(rawValue: f[3]) else { return nil }
            return Job(id: f[2].replacingOccurrences(of: "~", with: "/"), state: st, last: f[4].trimmingCharacters(in: .whitespaces))
        }
    }

    static func dismiss(_ key: String) -> String {
        "D=\"\(TensorFold.dataDir)\" K=\(SSH.quote(key)); rm -f \"${D:?}/$K.log\" \"${D:?}/$K.pid\" \"${D:?}/$K.ok\""
    }
}

/// The Hugging Face cache and CLI on the Spark: what is downloaded or downloading, whether the Spark is signed in,
/// and the scripts that install `hf`, sign in and delete. Repos come from the cache folders, so downloads made by
/// TensorFold, vLLM's container or by hand all show.
enum HF {
    /// Where `hf auth login` keeps the token; vLLM's download container mounts the same file.
    static let tokenPath = "${HF_TOKEN_PATH:-${HF_HOME:-$HOME/.cache/huggingface}/token}"

    struct Repo: Identifiable, Hashable {
        enum State: String { case idle = "", downloading = "download", inUse = "serve" }
        /// model, dataset or space.
        var type: String
        var repo: String
        /// On disk, following hf 2.x's links into the shared blob store.
        var bytes: Int64
        /// Unfinished files (`*.incomplete`), included in `bytes`.
        var partial: Int64
        var state: State
        /// The command line of the process downloading or serving it.
        var user: String
        var id: String { cacheName }
        var cacheName: String { "\(type)s--" + repo.replacingOccurrences(of: "/", with: "--") }
    }

    struct Status: Equatable {
        /// nil when the `hf` CLI isn't installed.
        var version: String?
        var signedIn = false
        var repos: [Repo] = []
        /// Free bytes where the cache lives.
        var free: Int64?
        var downloads: [Job] = []
        /// Spark Control's llama.cpp release, nil when it isn't installed.
        var llama: String?
    }

    /// A repo is in use when a process names it (`tensorfold serve ORG/NAME`, `vllm serve ORG/NAME@REV`) or its
    /// cache path; downloading when that process downloads or pulls, or an unfinished file changed in the last 2 min.
    /// Spark Control's own scripts (`bash -c …`) are skipped: their text names catalog repos.
    static let statusScript = #"""
    H="\#(TensorFold.hubDir)"; HF=$(command -v hf || echo "$HOME/.local/bin/hf"); T="\#(tokenPath)"
    echo "HF|$([ -x "$HF" ] && NO_COLOR=1 "$HF" version 2>/dev/null | awk '/version:/{print $NF; exit}')|$([ -s "$T" ] && echo 1)"
    f="$H"; [ -d "$f" ] || f="$HOME"; echo "FREE|$(df -Pk "$f" | awk 'NR==2{print $4 * 1024}')"
    P=$(ps -eo args= | grep -vE '^(ba)?sh -i?c ' | cut -c1-400)
    for d in "$H"/models--* "$H"/datasets--* "$H"/spaces--*; do
      [ -d "$d" ] && [ ! -L "$d" ] || continue  # a link is a repo's new name pointing at its old folder (TensorFold.adoptScript)
      n=${d##*/}; id=${n#*--}; id=${id//--//}
      u=$(printf '%s\n' "$P" | awk -v id="$id" -v n="$n" '{for (i = 1; i <= NF; i++) if ($i == id || index($i, id "@") == 1 || index($i "/", "/" n "/")) { print; exit }}')
      st=; [ -n "$u" ] && st=serve
      case " $u " in *" download "*|*" pull "*|*snapshot_download*) st=download;; esac
      [ -n "$(find "$d" -name '*.incomplete' -mmin -2 2>/dev/null | head -1)" ] && st=download
      echo "REPO|${n%%s--*}|$id|$(du -sbL "$d" 2>/dev/null | cut -f1)|$(find "$d" -name '*.incomplete' -printf '%s\n' 2>/dev/null | awk '{s += $1} END {print s + 0}')|$st|$u"
    done
    """# + "\n" + LlamaCpp.statusLine + "\n" + Jobs.lines("hf")

    static func parseStatus(_ output: String) -> Status {
        var s = Status()
        for line in output.split(separator: "\n") {
            let f = line.split(separator: "|", maxSplits: 6, omittingEmptySubsequences: false).map(String.init)
            if f.first == "HF", f.count >= 3 { (s.version, s.signedIn) = (f[1].isEmpty ? nil : f[1], f[2] == "1") }
            if f.first == "FREE", f.count == 2 { s.free = Int64(f[1]) }
            if f.first == "LLAMA", f.count == 2, !f[1].isEmpty { s.llama = f[1] }
            if f.first == "REPO", f.count == 7 {
                s.repos.append(Repo(type: f[1], repo: f[2], bytes: Int64(f[3]) ?? 0, partial: Int64(f[4]) ?? 0,
                                    state: Repo.State(rawValue: f[5]) ?? .idle, user: f[6]))
            }
        }
        s.repos.sort { $0.bytes > $1.bytes }
        s.downloads = Jobs.parse(output, "hf")
        return s
    }

    // MARK: Search and download

    struct Result: Identifiable, Hashable {
        var id: String
        var downloads: Int
        var likes: Int
        /// gguf, mlx, transformers…
        var library: String?
        var gated: Bool
        /// text-generation, image-text-to-text…
        var task: String?
        var updated: Date?
    }

    enum Sort: String, CaseIterable {
        case trending = "trendingScore", downloads, likes, updated = "lastModified"
        var label: String {
            switch self {
            case .trending: "Trending"
            case .downloads: "Most Downloaded"
            case .likes: "Most Liked"
            case .updated: "Recently Updated"
            }
        }
    }

    /// What a page of results answers; an empty query browses every model.
    struct Search: Hashable {
        var query: String
        var sort: Sort
    }

    static func searchURL(_ query: String, sort: Sort = .trending) -> URL {
        var c = URLComponents(string: "https://huggingface.co/api/models")!
        c.queryItems = [URLQueryItem(name: "search", value: query), URLQueryItem(name: "sort", value: sort.rawValue),
                        URLQueryItem(name: "direction", value: "-1"), URLQueryItem(name: "limit", value: "30")]
            + ["downloads", "likes", "gated", "library_name", "pipeline_tag", "lastModified"].map { URLQueryItem(name: "expand[]", value: $0) }
        return c.url!
    }

    /// `gated` is false, or "auto"/"manual" for repos whose terms must be accepted first.
    static func parseSearch(_ data: Data) -> [Result] {
        let date = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return ((try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []).compactMap { m in
            guard let id = m["id"] as? String else { return nil }
            return Result(id: id, downloads: m["downloads"] as? Int ?? 0, likes: m["likes"] as? Int ?? 0,
                          library: m["library_name"] as? String, gated: m["gated"] is String,
                          task: m["pipeline_tag"] as? String, updated: (m["lastModified"] as? String).flatMap { try? date.parse($0) })
        }
    }

    /// One page of matches. nil if Hugging Face can't be read.
    static func search(_ query: String, sort: Sort) async -> [Result]? {
        guard let (data, resp) = try? await URLSession.shared.data(from: searchURL(query, sort: sort)),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return parseSearch(data)
    }

    struct File: Hashable {
        var path: String
        var size: Int64
    }

    /// Every file of a repo. One request, made only when a repo's Download… opens, so searching stays within
    /// Hugging Face's rate limit for anonymous clients. nil if it can't be read.
    static func files(_ repo: String) async -> [File]? {
        guard let url = URL(string: "https://huggingface.co/api/models/\(repo)/tree/main?recursive=true"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else { return nil }
        return list.compactMap { f in
            guard f["type"] as? String == "file", let path = f["path"] as? String else { return nil }
            return File(path: path, size: (f["size"] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// One quant of a GGUF repo: a single file, or the parts of a split one.
    struct Quant: Identifiable, Hashable {
        /// Its quant label (Q4_K_M, UD-Q4_K_XL, BF16), or the file name when several files share one.
        var tag: String
        /// Paths in the repo, first part first.
        var files: [String]
        var bytes: Int64
        var id: String { files[0] }
    }

    private static let quantLabel = try! Regex(#"(?i)(?:^|[-_.])((?:UD-)?(?:I?Q[0-9]+(?:_[A-Z0-9]+)*|TQ[0-9]_[0-9]|MXFP4(?:_MOE)?|BF16|F16|F32))(?=[-_.]|$)"#)
    private static let splitSuffix = try! Regex(#"-[0-9]{5}-of-[0-9]{5}$"#)

    private static func isModel(_ path: String) -> Bool {
        let low = (path.split(separator: "/").last.map(String.init) ?? path).lowercased()
        return low.hasSuffix(".gguf") && !low.contains("mmproj") && !low.contains("imatrix") && !low.contains("lora")
            && !low.hasPrefix("mtp-") && !low.hasPrefix("dflash-")
    }

    /// The model quants of a repo's GGUF files, smallest first. Vision projectors (see `projector`), MTP drafts,
    /// imatrix and LoRA files are left out.
    static func quants(_ files: [File]) -> [Quant] {
        var groups: [String: Quant] = [:]
        for f in files.sorted(by: { $0.path < $1.path }) where isModel(f.path) {
            var stem = String(f.path.dropLast(5))
            stem.replace(splitSuffix, with: "")
            let name = String(stem.split(separator: "/").last ?? "")
            let tag = name.matches(of: quantLabel).last?.output[1].substring.map { $0.uppercased() } ?? name
            groups[stem, default: Quant(tag: tag, files: [], bytes: 0)].files.append(f.path)
            groups[stem]?.bytes += f.size
        }
        var list = Array(groups.values)
        let counts = Dictionary(list.map { ($0.tag, 1) }, uniquingKeysWith: +)
        for i in list.indices where counts[list[i].tag, default: 0] > 1 {
            list[i].tag = String(list[i].files[0].split(separator: "/").last ?? "").replacing(splitSuffix, with: "")
                .replacingOccurrences(of: ".gguf", with: "")
        }
        return list.sorted { ($0.bytes, $0.tag) < ($1.bytes, $1.tag) }
    }

    /// The vision projector a GGUF repo ships, F16 first (llama.cpp reads any; F32 is twice the size for nothing).
    static func projector(_ files: [File]) -> File? {
        let p = files.filter { $0.path.lowercased().hasSuffix(".gguf") && $0.path.lowercased().contains("mmproj") }
        func rank(_ f: File) -> Int {
            let l = f.path.lowercased()
            return l.contains("bf16") ? 1 : l.contains("f16") ? 0 : l.contains("f32") ? 3 : 2
        }
        return p.min { (rank($0), $0.size) < (rank($1), $1.size) }
    }


    static func key(_ repo: String) -> String { Jobs.key("hf", repo) }

    /// Downloads a model repo into the cache with `hf`, detached, with the Spark's sign-in for gated repos: every
    /// file, or only `files` (a GGUF quant and its projector).
    static func downloadScript(_ repo: String, files: [String] = []) -> String {
        Jobs.launch(key(repo), """
        HF=$(command -v hf || echo "$HOME/.local/bin/hf")
        [ -x "$HF" ] || { echo "✗ The Hugging Face CLI isn't installed. Install it above, then retry."; exit 1; }
        "$HF" download \(([repo] + files).map(SSH.quote).joined(separator: " ")) && touch "$D/$K.ok"
        """)
    }

    /// The GGUF files of a repo's main snapshot that are complete, one path per line relative to the snapshot.
    static func localGGUFScript(_ repo: String) -> String {
        let c = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        return "H=\"\(TensorFold.hubDir)/\(c)\"; [ -f \"$H/refs/main\" ] || exit 0; "
            + "cd \"$H/snapshots/$(cat \"$H/refs/main\")\" 2>/dev/null && find -L . -name '*.gguf' -type f -printf '%P\\n'"
    }

    /// `hfrm CACHE-FOLDER` deletes a repo from the cache at $H. hf 2.x keeps blobs in a store shared between repos
    /// (hub/blobs), which only `hf cache rm` knows how to release; plain rm frees nothing there. hf skips a repo whose
    /// ref ends in a newline (earlier Spark Control versions wrote those), so refs are tidied first. rm -rf takes what's left.
    static let removeFunction = #"""
    hfrm() {
      for f in "$H/$1"/refs/*; do [ -f "$f" ] && printf %s "$(cat "$f")" > "$f"; done
      local HF id=${1#*--}; HF=$(command -v hf || echo "$HOME/.local/bin/hf")
      [ -x "$HF" ] && "$HF" cache rm "${1%%s--*}/${id//--//}" -y >/dev/null 2>&1
      rm -rf "${H:?}/$1"
    }

    """#

    /// `hfprune <cache name> <revision>...` removes the repo's other snapshots (keeping any a refs/ file names), the
    /// blob links only they used, and the shared-store files those pointed to once no repo links to them. Moving a pin
    /// otherwise leaves the old revision's changed files on disk. Unfinished downloads are left for Clean Up.
    static let pruneFunction = #"""
    hfprune() {
      local n=$1 r f t used keep gone=(); shift; keep=" $* "
      for f in "$H/$n"/refs/*; do [ -f "$f" ] && keep+="$(cat "$f") "; done
      for r in "$H/$n"/snapshots/*; do [ -d "$r" ] && [[ $keep != *" ${r##*/} "* ]] && rm -rf "$r"; done
      used=" $(find "$H/$n/snapshots" -type l -exec readlink {} + 2>/dev/null | sed 's#.*/##' | tr '\n' ' ') "
      for f in "$H/$n"/blobs/*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        [[ $f == *.incomplete || $used == *" ${f##*/} "* ]] && continue
        [ -L "$f" ] && gone+=("$(readlink "$f")")
        rm -f "$f"
      done
      for t in "${gone[@]}"; do
        [ -n "$(find "$H" -lname "*/${t##*/}" -print -quit 2>/dev/null)" ] || rm -f "$H/$n/blobs/$t"
      done
    }

    """#

    /// Deletes a repo and clears the download marks of catalog models that use it (`records`), so their pages offer
    /// Download again instead of claiming the files are there.
    static func deleteScript(_ r: Repo, records: [String]) -> String {
        "H=\"\(TensorFold.hubDir)\"; D=\"\(TensorFold.dataDir)\"\n" + removeFunction
            + "hfrm \(SSH.quote(r.cacheName)) && echo \(SSH.quote("› Deleted \(r.repo)"))\n"
            + records.map { "rm -f \"$D/\"\(SSH.quote($0)).ok \"$D/\"\(SSH.quote($0)).keep\n" }.joined()
    }

    /// Removes a repo's leftover partial files: an interrupted download leaves `*.incomplete` behind even after a
    /// later one finishes, and hf never cleans them up. Files touched in the last 2 minutes are left alone. Unlike
    /// `hf cache prune`, it doesn't touch revisions no ref points to (vLLM serves pinned ones).
    static func cleanScript(_ r: Repo) -> String {
        "H=\"\(TensorFold.hubDir)\"; find \"$H\"/\(SSH.quote(r.cacheName)) -name '*.incomplete' -mmin +2 -delete && echo \(SSH.quote("› Removed unfinished files of \(r.repo)"))"
    }

    /// Hugging Face's own installer: its own Python environment, linked into ~/.local/bin. No sudo.
    static let installScript = """
    set -euo pipefail
    command -v curl >/dev/null || { echo "✗ curl is missing."; exit 1; }
    curl -LsSf https://hf.co/cli/install.sh | bash
    """

    /// Reads the token from stdin and saves it where `hf auth login` would, owner-only.
    static let loginScript = """
    T="\(tokenPath)"; mkdir -p "$(dirname "$T")"; umask 077; IFS= read -r t; printf %s "$t" > "$T" && echo "› Signed in"
    """

    static let logoutScript = "rm -f \"\(tokenPath)\" && echo '› Signed out'"

    /// Asks Hugging Face who the Spark's token belongs to. The header goes through stdin (printf is a builtin), so the
    /// token never shows in the process list.
    static let whoamiScript = """
    T="\(tokenPath)"; [ -s "$T" ] || exit 0
    printf 'Authorization: Bearer %s' "$(cat "$T")" | curl -fsS -m 15 -H @- https://huggingface.co/api/whoami-v2
    """

    /// The account name in a whoami-v2 answer.
    static func accountName(_ json: String) -> String? {
        (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["name"] as? String
    }

    /// Checks a token with Hugging Face before it goes to the Spark. Returns the account name, or nil if it's refused.
    static func whoami(token: String) async -> String? {
        var req = URLRequest(url: URL(string: "https://huggingface.co/api/whoami-v2")!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return accountName(String(decoding: data, as: UTF8.self))
    }
}

/// Ollama on the Spark: install, search ollama.com's library with each tag's download size, and pull. ollama.com has
/// no search API, so results are read from its pages.
enum Ollama {
    /// Ollama's own default, so it can run beside models on the Spark's model port. Set OLLAMA_HOST=0.0.0.0:11434
    /// on the Spark so this Mac can reach it.
    static let defaultPort = 11434

    /// Start and stop commands that need nothing but a stock install: start the service if it's down (the way pulls
    /// do), then load the model and keep it loaded until stopped. Embedding models only accept /api/embed; others
    /// load with an empty /api/generate. Stopping unloads the model and leaves the service up.
    static func commands(_ name: String, embedding: Bool) -> (start: String, stop: String) {
        let api = "http://localhost:\(defaultPort)/api"
        let e = JSONEncoder()
        e.outputFormatting = .withoutEscapingSlashes
        let model = String(decoding: (try? e.encode(name)) ?? Data(), as: UTF8.self)
        func call(_ keep: Int) -> String {
            let body = embedding ? #"{"model":\#(model),"input":"x","keep_alive":\#(keep)}"# : #"{"model":\#(model),"keep_alive":\#(keep)}"#
            // Ollama's error (an unknown architecture or projector) goes to the log, not just "error: 500".
            return "o=$(curl -sS --fail-with-body \(api)/\(embedding ? "embed" : "generate") -d \(SSH.quote(body))) || { echo \"$o\"; exit 22; }"
        }
        let start = "curl -sf \(api)/version >/dev/null || sudo -n systemctl start ollama; "
            + "for i in $(seq 60); do curl -sf \(api)/version >/dev/null && break; sleep 1; done; " + call(-1)
        return (start, call(0))
    }

    struct Tag: Hashable {
        /// What `ollama pull` takes, e.g. qwen3.8:27b-q4_K_M.
        var name: String
        var bytes: Int64
    }

    struct Result: Identifiable, Hashable {
        var id: String
        var summary: String
        var tags: [Tag]
    }

    struct Status: Equatable {
        /// nil when Ollama isn't installed.
        var version: String?
        var pulls: [Job] = []
    }

    // MARK: Search

    /// Local models only (cloud-only ones can't be pulled), most popular first (the default order).
    static func searchURL(_ query: String) -> URL {
        var c = URLComponents(string: "https://ollama.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "c", value: "local")]
        return c.url!
    }

    /// Each result is `<a href="/library/NAME" …><h2 …>` with a `line-clamp-2` paragraph for its summary.
    static func parseSearch(_ html: String) -> [(name: String, summary: String)] {
        html.components(separatedBy: "<a href=\"/library/").dropFirst().compactMap { part in
            guard let name = part.split(separator: "\"", maxSplits: 1).first.map(String.init),
                  !name.contains(":"), !name.contains("/"), part.prefix(2000).contains("<h2") else { return nil }
            let summary = part.firstMatch(of: try! Regex(#"<p class="mt-1 line-clamp-2[^"]*">([^<]*)</p>"#))?.output[1].substring.map(String.init) ?? ""
            return (name, entities(summary).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Each tag has a mobile row, `<a href="/library/NAME:TAG" class="md:hidden …">`, whose text reads
    /// `DIGEST • 18GB • 256K context window`. Cloud tags have no size and are skipped.
    static func parseTags(_ html: String) -> [Tag] {
        var seen = Set<String>()
        return html.components(separatedBy: "href=\"/library/").compactMap { part in
            guard let q = part.firstIndex(of: "\""), part[q...].hasPrefix("\" class=\"md:hidden") else { return nil }
            let name = String(part[..<q])
            guard name.contains(":"), !name.hasSuffix("cloud"), seen.insert(name).inserted,
                  let m = part.firstMatch(of: try! Regex(#"• ([0-9.]+)\s*([KMGT]?B) •"#)),
                  let n = m.output[1].substring.flatMap({ Double($0) }), let u = m.output[2].substring else { return nil }
            let unit: Double = ["KB": 1e3, "MB": 1e6, "GB": 1e9, "TB": 1e12][String(u)] ?? 1
            return Tag(name: name, bytes: Int64(n * unit))
        }
    }

    private static func entities(_ s: String) -> String {
        [("&amp;", "&"), ("&#39;", "'"), ("&quot;", "\""), ("&lt;", "<"), ("&gt;", ">")]
            .reduce(s) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    private static func page(_ url: URL) async -> String? {
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The first page of results (20 models) with every tag's size, fetched side by side. nil if ollama.com can't be read.
    static func search(_ query: String) async -> [Result]? {
        guard let html = await page(searchURL(query)) else { return nil }
        let found = parseSearch(html)
        let tags = await withTaskGroup(of: (String, [Tag]).self) { group in
            for f in found {
                group.addTask {
                    let url = URL(string: "https://ollama.com/library")!.appending(path: f.name).appending(path: "tags")
                    return (f.name, await page(url).map(parseTags) ?? [])
                }
            }
            return await group.reduce(into: [String: [Tag]]()) { $0[$1.0] = $1.1 }
        }
        return found.map { Result(id: $0.name, summary: $0.summary, tags: tags[$0.name] ?? []) }
    }

    /// ponytail: weights only, plus the system reserve; the KV cache for a long context needs more on top.
    static func fits(_ bytes: Int64, memory: Int64, reserve: Int64) -> Bool { bytes + reserve <= memory }

    // MARK: Pulls

    static func key(_ name: String) -> String { Jobs.key("ollama", name) }

    /// Runs `cmd` with Ollama's server up, leaving its exit code in $r. If the server isn't up, it's started with
    /// `sudo -n` (a stock install keeps it running; a setup that starts it on demand allows that without a password)
    /// and stopped again afterwards unless a model was loaded meanwhile. Run it in an interactive shell, so an
    /// OLLAMA_HOST set in ~/.bashrc points the client at the right port.
    static func withServer(_ cmd: String) -> String {
        """
        up() { ollama list >/dev/null 2>&1; }
        s=; if ! up; then sudo -n systemctl start ollama 2>/dev/null && s=1; for i in $(seq 30); do up && break; sleep 1; done; fi
        if ! up; then [ -n "$s" ] && sudo -n systemctl stop ollama; echo "✗ Ollama isn't running on the Spark and couldn't be started without a password. Start it (sudo systemctl start ollama), then retry."; exit 1; fi
        \(cmd); r=$?
        [ -n "$s" ] && [ -z "$(ollama ps 2>/dev/null | tail -n +2)" ] && sudo -n systemctl stop ollama
        """
    }

    /// Pulls detached from SSH, like every other download.
    static func pullScript(_ name: String) -> String {
        Jobs.launch(key(name), withServer("ollama pull \(SSH.quote(name))") + "\n[ $r = 0 ] && touch \"$D/$K.ok\"; exit $r")
    }

    /// Blobs another model shares stay; Ollama frees only what no other model uses.
    static func deleteScript(_ name: String) -> String {
        withServer("ollama rm \(SSH.quote(name))") + "\nexit $r"
    }

    /// The installed version, and each pull (see `Jobs.lines`).
    static let statusScript = #"""
    command -v ollama >/dev/null && echo "OLLAMA|$(ollama -v 2>&1 | grep -o '[0-9]*\.[0-9]*\.[0-9]*' | tail -1)"
    """# + "\n" + Jobs.lines("ollama")

    static func parseStatus(_ output: String) -> Status {
        var s = Status()
        for line in output.split(separator: "\n") where line.hasPrefix("OLLAMA|") {
            let v = line.dropFirst("OLLAMA|".count)
            s.version = v.isEmpty ? "?" : String(v)
        }
        s.pulls = Jobs.parse(output, "ollama")
        return s
    }

    static func dismissScript(_ name: String) -> String { Jobs.dismiss(key(name)) }

    /// ollama.com's installer, run as root: it adds a system service, which over SSH can't ask for a password midway.
    /// The service listens only on localhost by default; the drop-in opens it to this Mac on the default port.
    static let installCommand = "sh -c " + SSH.quote("""
        curl -fsSL https://ollama.com/install.sh | sh && mkdir -p /etc/systemd/system/ollama.service.d \
        && printf '[Service]\\nEnvironment="OLLAMA_HOST=0.0.0.0:\(defaultPort)"\\n' > /etc/systemd/system/ollama.service.d/spark-control.conf \
        && systemctl daemon-reload && systemctl restart ollama
        """)
}
