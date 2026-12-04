import Foundation

/// Backs up the Spark's Hugging Face cache and chosen folders to a USB drive plugged into the Spark, and restores
/// them. Everything goes to `SparkBackups/<hostname>/` on the drive; nothing is ever deleted there or on the Spark
/// (rsync without --delete). Only Linux formats are offered: the cache is symlinks into a blob store, which exFAT,
/// FAT and NTFS can't hold. Transfers run detached (see `Jobs`), so they survive the Mac sleeping.
enum Backup {
    static let root = "SparkBackups"
    static let linuxFormats: Set<String> = ["ext2", "ext3", "ext4", "btrfs", "xfs", "f2fs"]
    /// The custom folders, one per line: `~/x` under the home folder, else absolute.
    static let foldersFile = "$HOME/.local/share/spark-control/backup-folders"
    /// Source of the Hugging Face cache, wherever HF_HOME puts it on this Spark.
    static let hf = "hf"

    struct Drive: Identifiable, Hashable {
        var device: String
        var model: String
        var label: String
        var format: String
        var uuid = ""
        /// The disk's, also for its partitions.
        var serial = ""
        var size: Int64
        /// Only while mounted.
        var free: Int64?
        var mount: String?
        var id: String { device }
        var linux: Bool { linuxFormats.contains(format) }
        var name: String { !label.isEmpty ? label : !model.isEmpty ? model : device }
        var formatName: String { format.isEmpty ? "Not formatted" : ["vfat": "FAT32", "exfat": "exFAT", "ntfs": "NTFS", "ntfs3": "NTFS", "hfsplus": "Mac OS Extended", "apfs": "APFS"][format] ?? format }
    }

    struct Folder: Identifiable, Hashable {
        /// `hf`, `~/x` or `/x`.
        var source: String
        /// nil when it isn't on the Spark (any more).
        var bytes: Int64?
        var id: String { source }
    }

    struct Saved: Identifiable, Hashable {
        var mount: String
        var host: String
        /// The folder's name under `SparkBackups/<host>/`.
        var name: String
        var source: String
        /// The last finished backup; nil while the first one hasn't finished.
        var time: Date?
        var bytes: Int64
        /// Whether the restore target already exists on this Spark.
        var exists: Bool
        var id: String { "\(mount)|\(host)|\(name)" }
    }

    enum Merge: CaseIterable {
        case keepNewer, addMissing, replace
        var title: String {
            switch self {
            case .keepNewer: "Keep Newer Files"
            case .addMissing: "Add Missing Files Only"
            case .replace: "Replace with Backup"
            }
        }
        var flag: String {
            switch self {
            case .keepNewer: " --update"
            case .addMissing: " --ignore-existing"
            case .replace: ""
            }
        }
    }

    struct Status: Equatable {
        var host = ""
        var rsync = true
        var drives: [Drive] = []
        var folders: [Folder] = []
        var saved: [Saved] = []
        var backups: [Job] = []
        var restores: [Job] = []
        /// `n/total|name` of a running job, by job key.
        var steps: [String: String] = [:]
        var running: Bool { (backups + restores).contains { $0.state == .running } }
    }

    static func display(_ source: String) -> String { source == hf ? "Hugging Face cache" : source }

    /// `src SOURCE` prints where a source lives on this Spark.
    static let prelude = #"""
    H="\#(TensorFold.hubDir)"; D="\#(TensorFold.dataDir)"; F="\#(foldersFile)"; HOST=$(hostname -s)
    src() { case "$1" in hf) printf %s "$H";; "~") printf %s "$HOME";; "~/"*) printf %s "$HOME/${1#"~/"}";; *) printf %s "$1";; esac; }

    """#

    /// Drives and transfers only: cheap enough to poll for a drive being plugged in.
    static let quickScript = prelude + #"""
    echo "HOST|$HOST|$(command -v rsync >/dev/null && echo 1)"
    echo "LSBLK|$(lsblk -J -b -p -o NAME,TYPE,TRAN,FSTYPE,LABEL,UUID,SIZE,FSAVAIL,MOUNTPOINT,MODEL,SERIAL 2>/dev/null | tr -d '\n')"
    for f in "$D"/backup-*.step "$D"/restore-*.step; do [ -f "$f" ] && k=${f##*/} && echo "STEP|${k%.step}|$(cat "$f")"; done
    """# + "\n" + Jobs.lines("backup") + "\n" + Jobs.lines("restore")

    /// Adds each folder's size and every backup on any mounted drive (lsblk -r escapes spaces as \x20). A folder is
    /// measured as the backup copies it: without other mounted disks (the drive) or the cache inside it.
    static let statusScript = quickScript + "\n" + #"""
    Hr=$(cd "$H" 2>/dev/null && pwd -P)
    { echo hf; [ -f "$F" ] && cat "$F"; } | while IFS= read -r s; do
      [ -n "$s" ] || continue; p=$(cd "$(src "$s")" 2>/dev/null && pwd -P) || { echo "FOLDER||$s"; continue; }
      b=$(du -sbx "$p" 2>/dev/null | cut -f1)
      case "$Hr/" in "$p/"?*) [ "$(stat -c %d "$Hr")" = "$(stat -c %d "$p")" ] && b=$(( b - $(du -sbx "$Hr" | cut -f1) ));; esac
      echo "FOLDER|$b|$s"
    done
    lsblk -rno MOUNTPOINT | while IFS= read -r m; do
      [ -n "$m" ] || continue; m=$(printf '%b' "$m")
      for mf in "${m%/}"/\#(root)/*/.spark-control; do
        [ -f "$mf" ] || continue; r=${mf%/*}
        while IFS=$'\t' read -r n s t; do
          [ -n "$n" ] && [ -d "$r/$n" ] || continue
          e=; [ -e "$(src "$s")" ] && e=1
          echo "SAVED|$m|${r##*/}|$n|$t|$(du -sb "$r/$n" 2>/dev/null | cut -f1)|$e|$s"
        done < "$mf"
      done
    done
    """#

    static func parse(_ output: String) -> Status {
        var s = Status()
        for line in output.split(separator: "\n") {
            let f = line.split(separator: "|", maxSplits: 7, omittingEmptySubsequences: false).map(String.init)
            switch f.first {
            case "HOST" where f.count >= 3: (s.host, s.rsync) = (f[1], f[2] == "1")
            case "LSBLK": s.drives = drives(String(line.dropFirst("LSBLK|".count)))
            case "STEP" where f.count >= 3: s.steps[f[1]] = f[2...].joined(separator: "|")
            case "FOLDER":
                let f = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                if f.count == 3 { s.folders.append(Folder(source: f[2], bytes: Int64(f[1]))) }
            case "SAVED" where f.count == 8:
                s.saved.append(Saved(mount: f[1], host: f[2], name: f[3], source: f[7],
                                     time: Double(f[4]).map { Date(timeIntervalSince1970: $0) },
                                     bytes: Int64(f[5]) ?? 0, exists: f[6] == "1"))
            default: break
            }
        }
        s.backups = Jobs.parse(output, "backup")
        s.restores = Jobs.parse(output, "restore")
        return s
    }

    /// File systems on USB disks, from `lsblk -J -b`: a disk's partitions, or the disk itself when it has no table.
    /// One without a file system (a blank disk or partition) is listed too, so it can be formatted, but only from 1 GB
    /// up: smaller ones are helper partitions (Windows' 16 MB reserved one, an MBR extended container), and size 0 is
    /// an empty card-reader slot.
    /// Older lsblk writes numbers as strings.
    static func drives(_ json: String) -> [Drive] {
        guard let top = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let disks = top["blockdevices"] as? [[String: Any]] else { return [] }
        func str(_ v: Any?) -> String { (v as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }
        func num(_ v: Any?) -> Int64? { (v as? NSNumber)?.int64Value ?? (v as? String).flatMap { Int64($0) } }
        return disks.filter { str($0["tran"]) == "usb" }.flatMap { disk in
            ((disk["children"] as? [[String: Any]]) ?? [disk]).compactMap { p -> Drive? in
                let size = num(p["size"]) ?? 0
                guard size > 0, !str(p["fstype"]).isEmpty || size >= 1_000_000_000 else { return nil }
                let mount = str(p["mountpoint"])
                return Drive(device: str(p["name"]), model: str(disk["model"]), label: str(p["label"]), format: str(p["fstype"]),
                             uuid: str(p["uuid"]), serial: str(disk["serial"]), size: size, free: mount.isEmpty ? nil : num(p["fsavail"]), mount: mount.isEmpty ? nil : mount)
            }
        }
    }

    // MARK: Drive

    /// Mounts the drive if it isn't, and makes this Spark's folder on it. `user` tries without sudo (udisks mounts
    /// at /media/$USER for a local session); `root` runs under sudo with uid, gid and hostname as $1 $2 $3.
    /// The shared SparkBackups folder is sticky and open to all, like /tmp, so several Sparks can share a drive.
    static func prepareScripts(_ device: String) -> (user: String, root: String) {
        let head = "set -e; DEV=\(SSH.quote(device))\nmp() { printf '%b' \"$(lsblk -rno MOUNTPOINT \"$DEV\" | head -1)\"; }\nM=$(mp)\n"
        return (head + """
            HOST=$(hostname -s)
            if [ -z "$M" ]; then udisksctl mount -b "$DEV" --no-user-interaction >/dev/null; M=$(mp); fi
            mkdir -p "$M/\(root)/$HOST" 2>/dev/null; [ -w "$M/\(root)/$HOST" ]
            """,
                head + """
            U=$1 G=$2 HOST=$3
            if [ -z "$M" ]; then M="/mnt/spark-backup/${DEV##*/}"; mkdir -p "$M"; mount "$DEV" "$M"; fi
            # The drive may come from anywhere: a link here would point root's chmod and chown at the Spark's own folders.
            for f in "$M/\(root)" "$M/\(root)/$HOST"; do [ ! -L "$f" ] || { echo "$f on the drive is a link. Remove it, then retry."; exit 1; }; done
            [ -d "$M/\(root)" ] || mkdir "$M/\(root)"
            [ "$(stat -c %u "$M/\(root)")" = "$U" ] || chmod 1777 "$M/\(root)"
            [ -d "$M/\(root)/$HOST" ] || install -d -o "$U" -g "$G" "$M/\(root)/$HOST"
            [ "$(stat -c %u "$M/\(root)/$HOST")" = "$U" ] || chown -R "$U:$G" "$M/\(root)/$HOST"
            """)
    }

    /// Flushes and unmounts, so the drive can be unplugged.
    static func ejectScripts(_ device: String) -> (user: String, root: String) {
        let d = SSH.quote(device)
        return ("sync; udisksctl unmount -b \(d) --no-user-interaction >/dev/null",
                "sync; umount \(d) && { rmdir /mnt/spark-backup/\(SSH.quote(String(device.split(separator: "/").last ?? ""))) 2>/dev/null; true; }")
    }

    /// Erases the drive as ext4 (keeping its name when it fits ext4's 16 bytes), then mounts it and makes this Spark's
    /// folder, like `prepareScripts`. Root only. Refuses anything that isn't on a USB disk, whatever the app asked for.
    /// No reserved blocks: the drive holds only backups, so root needs no spare room on it. Linux reuses device names,
    /// so it also refuses unless the device still has the UUID and size of the drive that was confirmed, on a disk with
    /// the same serial (blank drives have no UUID).
    static func formatScript(_ d: Drive) -> String {
        let label = !d.label.isEmpty && d.label.utf8.count <= 16 ? d.label : "SparkBackup"
        return """
        set -e; DEV=\(SSH.quote(d.device))
        lsblk -sno TRAN "$DEV" | grep -qw usb || { echo "$DEV isn't a USB drive. Refusing to format it."; exit 1; }
        k=$(lsblk -pno PKNAME "$DEV" | head -1)
        [ "$(lsblk -dno UUID "$DEV")" = \(SSH.quote(d.uuid)) ] && [ "$(lsblk -bdno SIZE "$DEV" | tr -d ' ')" = \(d.size) ] \
          && [ "$(lsblk -dno SERIAL "${k:-$DEV}" | tr -d ' ')" = \(SSH.quote(d.serial.replacingOccurrences(of: " ", with: ""))) ] \
          || { echo "$DEV is no longer the drive you chose. Nothing was erased."; exit 1; }
        sync
        lsblk -rno MOUNTPOINT "$DEV" | grep -q . && umount "$DEV"
        mkfs.ext4 -F -q -m 0 -L \(SSH.quote(label)) "$DEV"
        udevadm settle 2>/dev/null || true

        """ + prepareScripts(d.device).root
    }

    // MARK: Transfers

    static func backupKey(_ d: Drive) -> String { Jobs.key("backup", String(d.device.split(separator: "/").last ?? "drive")) }
    static func restoreKey(_ s: Saved) -> String { Jobs.key("restore", s.name) }
    /// A failed job keeps its step (which folder) and rsync's errors until dismissed.
    static func dismissScript(_ key: String) -> String {
        Jobs.dismiss(key) + "; rm -f \"${D:?}/$K.step\" \"${D:?}/$K.err\""
    }

    /// `copy SRC DST WHAT [rsync flags]` copies SRC's contents into DST. A dry run first measures what would really
    /// be copied (files kept on one side but gone from the other don't offset new ones), and stops unless it fits.
    /// rsync's errors go to `$K.err`, not the log, so the job's last line is a plain verdict: for files it may not
    /// read or write (say a root-owned folder a container downloaded), how many, one of them, its owner and the
    /// chown that fixes it. Files that vanish mid-copy (exit 24, e.g. a download finishing) aren't a failure.
    private static let copy = #"""
    copy() {
      local s=$1 t=$2 w=$3 e bytes free r=0 u f o top rel fix; shift 3
      e=$t; while [ ! -d "$e" ]; do e=${e%/*}; e=${e:-/}; done
      bytes=$(rsync -aHn --stats "$@" "$s/" "$t/" 2>/dev/null | awk -F': ' '/^Total transferred file size/ {gsub(/[^0-9]/, "", $2); print $2}')
      free=$(df -PB1 "$e" | awk 'NR==2{print $4}')
      [ "${bytes:-0}" -le "${free:-0}" ] || { echo "✗ Not enough space for $w: needs $(numfmt --to=iec "${bytes:-0}")B, $(numfmt --to=iec "${free:-0}")B free."; exit 1; }
      mkdir -p "$t" || exit 1
      rsync -aH --no-inc-recursive --info=progress2 "$@" "$s/" "$t/" 2> "$D/$K.err" || r=$?
      [ $r = 0 ] || [ $r = 24 ] && return 0
      echo
      u=$(grep -c 'Permission denied' "$D/$K.err")
      if [ $r = 23 ] && [ "$u" -gt 0 ]; then
        f=$(sed -n 's/^[^"]*"\([^"]*\)".*Permission denied.*/\1/p' "$D/$K.err" | head -1)
        o=$(stat -c %U "$f" 2>/dev/null || stat -c %U "${f%/*}" 2>/dev/null)
        case "$f" in "$s"/?*) top=$s;; "$t"/?*) top=$t;; *) top=;; esac
        rel=${f#"$top/"}; [ -z "$top" ] || top="$top/${rel%%/*}"
        # Only for root's files inside the home folder (what a container leaves behind): a chown -R pasted for /etc,
        # /, or a database container's own data folder would break them.
        fix=; case "$top" in "$HOME"/?*) [ "$o" = root ] && fix=" Fix with: sudo chown -R $(id -un): $(printf %q "$top")";; esac
        echo "✗ $u file$([ "$u" = 1 ] || echo s) in $w couldn't be copied (permission denied): ${rel:-$f}${o:+, owned by $o}.$fix"
      else
        f=$(grep -v '^rsync error' "$D/$K.err" | tail -1)
        echo "✗ Copying $w failed: ${f:-rsync stopped with code $r}"
      fi
      exit 1
    }

    """#

    /// Backs up each source in turn into `SparkBackups/<host>/<name>`. A folder keeps its name across backups through
    /// the `.spark-control` list (name, source, time of the last finished backup), written before copying so an
    /// interrupted backup resumes in the same folder. rsync copies only what changed and deletes nothing.
    /// Unfinished downloads and hf's lock files are left out of the cache. A folder holding the cache or the drive
    /// itself (say ~ or /media) leaves those out, so the cache isn't copied twice and the drive never copies itself.
    static func backupScript(_ d: Drive, sources: [String]) -> String {
        Jobs.launch(backupKey(d), prelude + copy + """
        rm -f "$D/$K.step" "$D/$K.err"
        trap '[ -f "$D/$K.ok" ] && rm -f "$D/$K.step" "$D/$K.err"' EXIT
        command -v rsync >/dev/null || { echo "✗ rsync isn't installed on the Spark (sudo apt install rsync)."; exit 1; }
        M=\(SSH.quote(d.mount ?? "/nonexistent")); R="$M/\(root)/$HOST"; MF="$R/.spark-control"
        mkdir -p "$R" && touch "$MF" || exit 1
        set -- \(sources.map(SSH.quote).joined(separator: " "))
        i=0
        for s in "$@"; do
          i=$((i + 1)); p=$(src "$s")
          echo "$i/$#|${p##*/}" > "$D/$K.step"
          [ -d "$p" ] || { echo "✗ $p isn't on the Spark."; exit 1; }
          p=$(cd "$p" && pwd -P)
          n=$(awk -F'\\t' -v s="$s" '$2 == s {print $1; exit}' "$MF")
          if [ -z "$n" ]; then
            if [ "$s" = hf ]; then b=huggingface-hub; else b=${p##*/}; b=${b#.}; fi
            n=$b; j=2
            while [ -e "$R/$n" ] || awk -F'\\t' -v n="$n" '$1 == n {f = 1} END {exit !f}' "$MF"; do n=$b-$j; j=$((j + 1)); done
            printf '%s\\t%s\\t\\n' "$n" "$s" >> "$MF"
          fi
          echo "$i/$#|$n" > "$D/$K.step"
          x=(); [ "$s" = hf ] && x=(--exclude='*.incomplete' --exclude=.locks/)
          for o in "$(cd "$H" 2>/dev/null && pwd -P)" "$(cd "$M" && pwd -P)"; do
            case "$o/" in "$p/"?*) x+=(--exclude="/${o#"$p/"}/");; esac
          done
          copy "$p" "$R/$n" "$(basename "$p")" "${x[@]}"
          awk -F'\\t' -v OFS='\\t' -v n="$n" -v t="$(date +%s)" '$1 == n {$3 = t} {print}' "$MF" > "$MF.tmp" && mv "$MF.tmp" "$MF"
        done
        sync; touch "$D/$K.ok"
        """)
    }

    /// Copies a backup back to where it came from on this Spark (the cache to this Spark's cache), merged per `merge`.
    /// Files only on the Spark are kept whatever the choice.
    static func restoreScript(_ s: Saved, merge: Merge) -> String {
        Jobs.launch(restoreKey(s), prelude + copy + """
        rm -f "$D/$K.step" "$D/$K.err"
        trap '[ -f "$D/$K.ok" ] && rm -f "$D/$K.step" "$D/$K.err"' EXIT
        command -v rsync >/dev/null || { echo "✗ rsync isn't installed on the Spark (sudo apt install rsync)."; exit 1; }
        S=\(SSH.quote("\(s.mount)/\(root)/\(s.host)/\(s.name)")); T=$(src \(SSH.quote(s.source)))
        [ -d "$S" ] || { echo "✗ The backup isn't on the drive any more."; exit 1; }
        echo "1/1|\(s.name)" > "$D/$K.step"
        copy "$S" "$T" "$(basename "$T")"\(merge.flag)
        sync; touch "$D/$K.ok"
        """)
    }

    /// rsync's progress2 line, `1,234,567  45%  110.25MB/s  0:01:23 (xfr#…)`, as `45% · 110.25MB/s · 0:01:23 left`.
    static func progress(_ line: String) -> String {
        let f = line.split(separator: " ")
        guard f.count >= 4, f[1].hasSuffix("%") else { return line }
        return "\(f[1]) · \(f[2]) · \(f[3]) left"
    }

    // MARK: Folders

    /// Adds a folder on the Spark to the list, stored as `~/x` when under the home folder. Prints why not otherwise.
    static func addScript(_ path: String) -> String {
        prelude + """
        p=\(SSH.quote(path.trimmingCharacters(in: .whitespaces))); case "$p" in "~") p=$HOME;; "~/"*) p="$HOME/${p#"~/"}";; esac
        [ -d "$p" ] || { echo "There's no folder at $p on the Spark."; exit 1; }
        p=$(cd "$p" && pwd -P)
        [ "$p" != / ] || { echo "Choose a folder, not the whole disk."; exit 1; }
        lsblk -sno TRAN "$(df -P "$p" | awk 'NR==2{print $1}')" 2>/dev/null | grep -qw usb && { echo "That folder is on a USB drive."; exit 1; }
        case "$p" in "$HOME") s="~";; "$HOME"/*) s="~/${p#"$HOME"/}";; *) s=$p;; esac
        [ "$p" = "$(src hf)" ] && { echo "The Hugging Face cache is already backed up."; exit 1; }
        mkdir -p "${F%/*}"; touch "$F"; grep -qxF -- "$s" "$F" || echo "$s" >> "$F"
        """
    }

    /// Takes a folder off the list. Its files and backups stay.
    static func removeScript(_ source: String) -> String {
        prelude + "{ grep -vxF -- \(SSH.quote(source)) \"$F\" || true; } > \"$F.tmp\" && mv \"$F.tmp\" \"$F\""
    }
}
