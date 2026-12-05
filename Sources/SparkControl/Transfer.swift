import Foundation

/// Copies files and folders between this Mac and the Spark with the system rsync over the shared SSH connection.
/// `--partial` keeps a half-copied file, so running the same copy again resumes it instead of starting over.
enum Transfer {
    struct Entry: Identifiable, Hashable {
        var name: String
        var isDir: Bool
        var bytes: Int64
        var modified: Date?
        var id: String { name }
        var isHidden: Bool { name.hasPrefix(".") }
    }

    /// `bash -c script _ PATH`, `~` allowed. Prints the folder's absolute path, then one `type\tsize\tmtime\tname`
    /// record per entry (links by their target's type), all NUL-terminated so any name survives.
    static let listScript = #"""
    p=$1; case $p in "~") p=$HOME ;; "~/"*) p=$HOME/${p#"~/"} ;; esac
    cd -- "$p" 2>/dev/null || { echo "There's no folder $1 on the Spark, or it can't be opened."; exit 1; }
    printf '%s\0' "$PWD"
    find . -mindepth 1 -maxdepth 1 -printf '%Y\t%s\t%T@\t%f\0' 2>/dev/null | head -z -n 5000
    """#

    static func parseListing(_ output: String) -> (path: String, entries: [Entry])? {
        let records = output.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        guard records.count > 1, records[0].hasPrefix("/") else { return nil }
        let entries = records.dropFirst().compactMap { r -> Entry? in
            let f = r.split(separator: "\t", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
            guard f.count == 4, !f[3].isEmpty else { return nil }
            return Entry(name: f[3], isDir: f[0] == "d", bytes: Int64(f[1]) ?? 0, modified: Double(f[2]).map(Date.init(timeIntervalSince1970:)))
        }
        // Folders first, hidden entries last, then by name as Finder sorts.
        let rank = { (e: Entry) in (e.isHidden ? 2 : 0) + (e.isDir ? 0 : 1) }
        return (records[0], entries.sorted {
            rank($0) != rank($1) ? rank($0) < rank($1) : $0.name.localizedStandardCompare($1.name) == .orderedAscending
        })
    }

    /// `path`'s parent, or nil at `/`.
    static func parent(_ path: String) -> String? {
        guard path != "/" else { return nil }
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    /// rsync's address for a path on the Spark. openrsync hands remote paths to the Spark's shell, so they're quoted.
    static func remote(_ target: String, _ path: String) -> String { target + ":" + SSH.quote(path) }

    /// Copies `sources` (local paths, or `remote(…)` addresses) into the folder `destination`. A source folder
    /// without a trailing slash is copied as itself, so it lands as `destination/name`.
    static func arguments(sources: [String], destination: String) -> [String] {
        ["-a", "--partial", "--progress", "-e", SSH.rsyncShell] + sources
            + [destination.hasSuffix("/") ? destination : destination + "/"]
    }

    /// Bytes copied so far, from rsync's `--progress` output: each file's bytes climb on one line (rewritten with
    /// `\r`), and the line that finishes it ends with `(xfer#N, …)`. Other lines name the file in flight.
    struct Progress {
        var finished: Int64 = 0
        var current: Int64 = 0
        var file = ""
        var done: Int64 { finished + current }

        mutating func feed(_ line: String) {
            let t = line.split(separator: " ", omittingEmptySubsequences: true)
            if t.count >= 2, t[1].hasSuffix("%"), let n = Int64(t[0]) {
                if line.contains("xfer#") { finished += n; current = 0 } else { current = n }
            } else if !t.isEmpty, !line.hasSuffix("/") {
                file = (line.trimmingCharacters(in: .whitespaces) as NSString).lastPathComponent
            }
        }
    }

    /// Bytes under a local file or folder, as rsync will count them (regular files only, links not followed).
    static func localBytes(_ url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        func size(_ u: URL) -> Int64 {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { return 0 }
            return Int64(v.fileSize ?? 0)
        }
        guard let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else { return size(url) }
        return e.reduce(size(url)) { $0 + size($1 as! URL) }
    }

    /// `bash -c script _ PATH`: apparent bytes under PATH on the Spark.
    static let remoteBytesScript = #"du -sb -- "$1" 2>/dev/null | cut -f1"#

    /// The line to show when rsync fails: what it said last, or what to do when the Spark has no rsync.
    static func failure(_ errors: [String], code: Int32) -> String {
        if errors.contains(where: { $0.contains("rsync: command not found") || $0.contains("rsync: not found") }) {
            return "rsync isn't installed on the Spark (sudo apt install rsync)."
        }
        let last = errors.last { !$0.hasPrefix("rsync error") && !$0.isEmpty } ?? errors.last
        return last ?? "rsync stopped with code \(code)."
    }
}
