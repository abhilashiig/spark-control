import SwiftUI
import AppKit

// MARK: Actions

extension AppState {
    /// `quick` reads only drives and transfers, keeping the folder sizes and backups from the last full read.
    func backupRefresh(quick: Bool = false) async {
        guard let res = await tfRun(quick ? Backup.quickScript : Backup.statusScript, timeout: quick ? 30 : 600),
              res.output.contains("HOST|") else { return }
        var new = Backup.parse(res.output)
        if quick, let old = backup { (new.folders, new.saved) = (old.folders, old.saved) }
        backup = new
    }

    static let backupNeedsPassword = "This needs your Spark password for sudo."

    /// Runs `user`; if that fails, `root` under sudo: `sudo -n` without a password, `sudo -S` with one over stdin.
    /// Returns an error, or nil.
    func backupPrivileged(_ s: (user: String?, root: String), password: String?) async -> String? {
        if password == nil, let user = s.user, let r = await tfRun(user, timeout: 60), r.code == 0 { return nil }
        let sudo = password == nil ? "sudo -n" : "sudo -S -p ''"
        guard let r = await tfRun("\(sudo) bash -c \(SSH.quote(s.root)) _ \"$(id -u)\" \"$(id -g)\" \"$(hostname -s)\"",
                                  timeout: 900, input: password) else { return "The Spark is unreachable." }
        if r.code == 0 { return nil }
        let out = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if out.contains("password") { return password == nil ? Self.backupNeedsPassword : "Wrong password." }
        return out.split(separator: "\n").last.map(String.init) ?? "Failed."
    }

    func backupMount(_ d: Backup.Drive, password: String? = nil) async -> String? {
        let e = await backupPrivileged(Backup.prepareScripts(d.device), password: password)
        if e == nil, d.mount == nil { event("Mounted \(d.name) on the Spark") }
        await backupRefresh(quick: d.mount != nil)
        return e
    }

    func backupEject(_ d: Backup.Drive, password: String? = nil) async -> String? {
        let e = await backupPrivileged(Backup.ejectScripts(d.device), password: password)
        if e == nil { event("Ejected \(d.name). It can be unplugged.") }
        await backupRefresh()
        return e
    }

    func backupFormat(_ d: Backup.Drive, password: String? = nil) async -> String? {
        let e = await backupPrivileged((nil, Backup.formatScript(d)), password: password)
        if e == nil { event("Formatted \(d.name) as ext4 for backups") }
        await backupRefresh()
        return e
    }

    /// Makes sure the drive is mounted with this Spark's folder on it, then starts the backup.
    func backupStart(_ d: Backup.Drive, sources: [String], password: String? = nil) async -> String? {
        if let e = await backupMount(d, password: password) { return e }
        guard let d = backup?.drives.first(where: { $0.id == d.id }), d.mount != nil else { return "The drive isn't mounted." }
        let res = await tfRun(Backup.backupScript(d, sources: sources), timeout: 30)
        guard res?.code == 0 else { return "Couldn't start the backup: \(res?.output ?? "Spark unreachable")" }
        event("Backing up \(sources.map(Backup.display).joined(separator: ", ")) to \(d.name)")
        await backupRefresh(quick: true)
        return nil
    }

    func backupRestore(_ s: Backup.Saved, merge: Backup.Merge) async {
        let res = await tfRun(Backup.restoreScript(s, merge: merge), timeout: 30)
        event(res?.code == 0 ? "Restoring \(Backup.display(s.source)) from \(s.host)'s backup"
                             : "Couldn't start restoring \(Backup.display(s.source)): \(res?.output ?? "Spark unreachable")")
        await backupRefresh(quick: true)
    }

    func backupCancel(_ key: String) async {
        _ = await tfRun(TensorFold.cancelScript(key), timeout: 30)
        await backupRefresh()
    }

    /// Gives root's files the copy tripped on back to the user, then clears the failed transfer.
    func backupFixOwner(_ quoted: String, key: String, password: String? = nil) async -> String? {
        if let e = await backupPrivileged((nil, Backup.ownScript(quoted)), password: password) { return e }
        event("Fixed the owner of \(quoted)")
        await backupDismiss(key)
        return nil
    }

    func backupDismiss(_ key: String) async {
        _ = await tfRun(Backup.dismissScript(key), timeout: 30)
        await backupRefresh(quick: true)
    }

    /// Returns why the folder can't be added, or nil.
    func backupAdd(_ path: String) async -> String? {
        guard let res = await tfRun(Backup.addScript(path), timeout: 30) else { return "The Spark is unreachable." }
        guard res.code == 0 else { return res.output.trimmingCharacters(in: .whitespacesAndNewlines) }
        await backupRefresh()
        return nil
    }

    func backupRemove(_ source: String) async {
        _ = await tfRun(Backup.removeScript(source), timeout: 30)
        await backupRefresh()
    }

    func backupList(mount: String, path: [String] = []) async -> Backup.Listing {
        let fallback = Backup.backupPath(mount: mount, path: path)
        guard let res = await tfRun(Backup.listScript(mount: mount, path: path), timeout: 30) else {
            return Backup.Listing(path: fallback, error: "The Spark is unreachable.")
        }
        return Backup.parseListing(res.output, fallbackPath: fallback, exitCode: res.code)
    }
}

// MARK: Page

struct BackupView: View {
    @Environment(AppState.self) private var state
    @State private var driveID: String?
    @State private var working = false
    @State private var ask: SudoAsk?
    @State private var problem: String?
    @State private var restoring: Backup.Saved?
    @State private var adding = false
    @State private var formatting: Backup.Drive?
    @State private var browsing: BrowseTarget?

    private struct BrowseTarget: Identifiable {
        let id = UUID()
        var drive: Backup.Drive
        var mount: String
        var initialPath: [String]
    }

    private struct SudoAsk: Identifiable {
        let id = UUID()
        var title: String
        var button: String
        var error: String
        var run: (String) async -> String?
    }

    private var status: Backup.Status? { state.backup }
    private var drives: [Backup.Drive] { status?.drives ?? [] }
    private var ready: [Backup.Drive] { drives.filter { $0.linux && $0.mount != nil } }
    private var drive: Backup.Drive? { ready.first { $0.id == driveID } ?? ready.first }
    private var busy: Bool { working || status?.running == true || state.route == nil }
    /// Backups and restores also need rsync; mounting and ejecting don't.
    private var cantCopy: Bool { busy || status?.rsync == false }
    private var folders: [Backup.Folder] { status?.folders ?? [] }

    var body: some View {
        Form {
            Section("Drives") {
                if status == nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else if drives.isEmpty {
                    Text("Connect a USB drive to the Spark.").foregroundStyle(.secondary)
                }
                ForEach(drives) { driveRow($0) }
                if status?.rsync == false {
                    Label("rsync isn't installed on the Spark. Install it with sudo apt install rsync.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }

            let jobs = transfers
            if !jobs.isEmpty {
                Section("Transfers") {
                    ForEach(jobs, id: \.key) { jobRow($0.key, $0.title, $0.job) }
                }
            }

            if status != nil {
                Section {
                    ForEach(folders) { folderRow($0) }
                    Button("Add Folder…") { adding = true }
                        .buttonStyle(.borderless)
                        .disabled(state.route == nil)
                } header: {
                    Text(drive.map { "Back Up to \($0.name)" } ?? "Folders")
                }
            }

            if let drive {
                let saved = savedOn(drive)
                Section("Backups on \(drive.name)") {
                    if saved.isEmpty {
                        HStack {
                            Text("No backups yet.").foregroundStyle(.secondary)
                            Spacer()
                            if let mount = drive.mount {
                                Button("Browse…") {
                                    browsing = BrowseTarget(drive: drive, mount: mount, initialPath: [])
                                }
                                .disabled(state.route == nil)
                            }
                        }
                    }
                    ForEach(saved) { savedRow($0) }
                }
            }
        }
        .page()
        .pageHeader("Backup") {
            Button { Task { await state.backupRefresh() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh")
                .disabled(state.route == nil)
            Button("Back Up All") { backUp(folders.filter { $0.bytes != nil }.map(\.source)) }
                .buttonStyle(.borderedProminent)
                .disabled(drive == nil || cantCopy || !folders.contains { $0.bytes != nil } || tooBig(folders))
        }
        .task {
            await state.backupRefresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(4))
                let before = state.backup
                await state.backupRefresh(quick: true)
                // A drive plugged in, mounted or removed, or a transfer that ended: read sizes and backups again.
                if before.map(mounts) != state.backup.map(mounts) || (before?.running == true && state.backup?.running == false) {
                    await state.backupRefresh()
                }
            }
        }
        .sheet(item: $ask) { a in
            SudoPasswordSheet(title: a.title, button: a.button, target: state.sshTarget ?? "", error: a.error, run: a.run)
        }
        .sheet(isPresented: $adding) { AddBackupFolderSheet() }
        .sheet(item: $browsing) { target in
            BackupBrowserSheet(drive: target.drive, mount: target.mount, initialPath: target.initialPath)
        }
        .confirmationDialog("Erase \(formatting?.name ?? "")?", isPresented: Binding { formatting != nil } set: { if !$0 { formatting = nil } },
                            presenting: formatting) { d in
            Button("Erase and Format", role: .destructive) {
                run(title: "Format \(d.name)", button: "Format") { await state.backupFormat(d, password: $0) }
            }
        } message: { d in
            Text(eraseMessage(d))
        }
        .alert(problem ?? "", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {}
        .confirmationDialog("Restore \(restoring.map { Backup.display($0.source) } ?? "")?",
                            isPresented: Binding { restoring != nil } set: { if !$0 { restoring = nil } },
                            presenting: restoring) { s in
            if s.exists {
                ForEach(Backup.Merge.allCases, id: \.self) { m in
                    Button(m.title, role: m == .replace ? .destructive : nil) { Task { await state.backupRestore(s, merge: m) } }
                }
            } else {
                Button("Restore") { Task { await state.backupRestore(s, merge: .keepNewer) } }
            }
        } message: { s in
            let size = s.bytes.formatted(.byteCount(style: .file))
            Text(s.exists ? "\(target(s)) is already on the Spark. Files only on the Spark are kept."
                          : "Copies \(size) to \(target(s)).")
        }
    }

    private func eraseMessage(_ d: Backup.Drive) -> String {
        var what = "Everything on it"
        if let free = d.free { what += ", \((d.size - free).formatted(.byteCount(style: .file))) in use," }
        let backups = (status?.saved ?? []).filter { $0.mount == d.mount }.count
        if backups > 0 { what += " including \(backups) backup\(backups == 1 ? "" : "s")," }
        return "\(what) is erased for good and the drive is formatted as ext4 for backups."
    }

    private func mounts(_ s: Backup.Status) -> [String] { s.drives.map { "\($0.device)|\($0.mount ?? "")" } }

    private func target(_ s: Backup.Saved) -> String { s.source == Backup.hf ? "The Hugging Face cache" : s.source }

    /// This Spark's backup of the folder on the chosen drive.
    private func last(_ f: Backup.Folder) -> Backup.Saved? {
        guard let drive else { return nil }
        return status?.saved.first { $0.mount == drive.mount && $0.host == status?.host && $0.source == f.source }
    }

    /// Clearly more than the drive has free, counting what's already backed up there. Only a first look: files gone
    /// from the Spark but kept in the backup make it low, so the backup itself measures with a dry run.
    private func tooBig(_ fs: [Backup.Folder]) -> Bool {
        fs.reduce(Int64(0)) { $0 + max(0, ($1.bytes ?? 0) - (last($1)?.bytes ?? 0)) } > (drive?.free ?? .max)
    }

    /// This Spark's backups first.
    private func savedOn(_ d: Backup.Drive) -> [Backup.Saved] {
        (status?.saved ?? []).filter { $0.mount == d.mount }
            .sorted { ($0.host == status?.host ? "" : $0.host, Backup.display($0.source)) < ($1.host == status?.host ? "" : $1.host, Backup.display($1.source)) }
    }

    private var transfers: [(key: String, title: String, job: Job)] {
        let b = (status?.backups ?? []).map { (Jobs.key("backup", $0.id), $0.state == .running ? "Backing up" : "Couldn't back up", $0) }
        let r = (status?.restores ?? []).map { (Jobs.key("restore", $0.id), $0.state == .running ? "Restoring" : "Couldn't restore", $0) }
        return (b + r).filter { $0.2.state != .done }.map { (key: $0.0, title: $0.1, job: $0.2) }
    }

    private func backUp(_ sources: [String]) {
        guard let d = drive else { return }
        run(title: "Back Up", button: "Back Up") { await state.backupStart(d, sources: sources, password: $0) }
    }

    /// Runs `action` without a password; if sudo needs one, asks for it and runs `action` again with it.
    private func run(title: String, button: String, _ action: @escaping (String?) async -> String?) {
        working = true
        Task {
            defer { working = false }
            guard let e = await action(nil) else { return }
            if e == AppState.backupNeedsPassword {
                ask = SudoAsk(title: title, button: button, error: e) { await action($0) }
            } else {
                problem = e
            }
        }
    }

    private func driveRow(_ d: Backup.Drive) -> some View {
        var facts = [d.formatName, d.size.formatted(.byteCount(style: .file))]
        if d.format.isEmpty {}
        else if !d.linux { facts.append("Needs a Linux format such as ext4") }
        else if let free = d.free { facts.append("\(free.formatted(.byteCount(style: .file))) free") }
        else { facts.append("Not mounted") }
        let chosen = d.id == drive?.id
        return HStack(spacing: 10) {
            if ready.count > 1, d.mount != nil, d.linux {
                Button { driveID = d.id } label: { Image(systemName: chosen ? "largecircle.fill.circle" : "circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(chosen ? "\(d.name), chosen" : "Choose \(d.name)")
            }
            Image(systemName: "externaldrive").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(d.name).lineLimit(1)
                Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(d.linux ? Color.secondary : Color.orange).lineLimit(1)
            }
            Spacer()
            Button("Format…", role: .destructive) { formatting = d }
                .disabled(busy)
            if d.mount != nil {
                Button("Eject") { run(title: "Eject \(d.name)", button: "Eject") { await state.backupEject(d, password: $0) } }
                    .disabled(busy)
            } else if d.linux {
                Button("Mount") { run(title: "Mount \(d.name)", button: "Mount") { await state.backupMount(d, password: $0) } }
                    .disabled(busy)
            }
        }
        .padding(.vertical, 2)
    }

    private func folderRow(_ f: Backup.Folder) -> some View {
        let saved = last(f)
        let big = tooBig([f])
        var facts: [String] = []
        if let bytes = f.bytes {
            facts.append(bytes.formatted(.byteCount(style: .file)))
            if drive != nil {
                if let t = saved?.time { facts.append("Backed up " + t.formatted(.relative(presentation: .named))) }
                else { facts.append(saved == nil ? "Not backed up yet" : "Last backup didn't finish") }
            }
            if big { facts.append("More than the drive has free") }
        } else {
            facts.append("Not on the Spark")
        }
        return HStack(spacing: 10) {
            Image(systemName: f.source == Backup.hf ? "face.smiling" : "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(Backup.display(f.source)).font(f.source == Backup.hf ? .body : .body.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(big ? Color.red : Color.secondary).lineLimit(1)
            }
            Spacer()
            if f.source != Backup.hf {
                Button("Remove") { Task { await state.backupRemove(f.source) } }
                    .disabled(state.route == nil)
                    .help("Stop backing up this folder. Nothing is deleted.")
            }
            Button("Back Up") { backUp([f.source]) }
                .disabled(drive == nil || cantCopy || f.bytes == nil || big)
        }
        .padding(.vertical, 2)
    }

    private func savedRow(_ s: Backup.Saved) -> some View {
        var facts = [s.bytes.formatted(.byteCount(style: .file)),
                     s.time.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Unfinished"]
        if s.host != status?.host { facts.insert("From \(s.host)", at: 0) }
        return HStack(spacing: 10) {
            Image(systemName: s.source == Backup.hf ? "face.smiling" : "folder").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(Backup.display(s.source)).font(s.source == Backup.hf ? .body : .body.monospaced())
                    .lineLimit(1).truncationMode(.middle)
                Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text("\(Backup.root)/\(s.host)/\(s.name)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if let drive {
                Button("Browse…") {
                    browsing = BrowseTarget(drive: drive, mount: s.mount, initialPath: [s.host, s.name])
                }
                .disabled(state.route == nil)
            }
            Button("Restore…") { restoring = s }.disabled(cantCopy)
        }
        .padding(.vertical, 2)
    }

    private func jobRow(_ key: String, _ title: String, _ j: Job) -> some View {
        let step = status?.steps[key]?.split(separator: "|", maxSplits: 1).map(String.init)
        var name = title
        if let step, step.count == 2 {
            name += " " + step[1]
            if j.state == .running, let n = step[0].split(separator: "/").last, n != "1" { name += " (\(step[0].replacingOccurrences(of: "/", with: " of ")))" }
        }
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(name).lineLimit(1).truncationMode(.middle)
                if j.state == .running {
                    ProgressView(value: j.percent ?? 0)
                    Text(j.last.isEmpty ? "Starting…" : Backup.progress(j.last)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                } else {
                    Text(j.last.isEmpty ? "Failed" : j.last).font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
            Spacer()
            if j.state == .running {
                Button("Cancel") { Task { await state.backupCancel(key) } }
            } else {
                if let p = Backup.ownerFix(j.last) {
                    Button("Fix Owner") { run(title: "Fix Owner", button: "Fix") { await state.backupFixOwner(p, key: key, password: $0) } }
                        .disabled(working)
                }
                Button("Dismiss") { Task { await state.backupDismiss(key) } }
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AddBackupFolderSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var path = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Folder").font(.headline)
            TextField("Folder on the Spark, e.g. ~/projects", text: $path)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
                .disabled(working)
                .onSubmit(submit)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(path.trimmingCharacters(in: .whitespaces).isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func submit() {
        guard !path.trimmingCharacters(in: .whitespaces).isEmpty, !working else { return }
        working = true
        Task {
            error = await state.backupAdd(path)
            working = false
            if error == nil { dismiss() }
        }
    }
}

private struct BackupBrowserSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss

    let drive: Backup.Drive
    let mount: String

    @State private var path: [String]
    @State private var listing: Backup.Listing?
    @State private var loading = true
    @State private var retry = 0

    private struct LoadKey: Equatable {
        var path: [String]
        var retry: Int
    }

    init(drive: Backup.Drive, mount: String, initialPath: [String]) {
        self.drive = drive
        self.mount = mount
        _path = State(initialValue: initialPath)
    }

    private var currentPath: String { Backup.backupPath(mount: mount, path: path) }
    private var status: Backup.Status? { state.backup }

    private var currentSaved: Backup.Saved? {
        guard path.count >= 2 else { return nil }
        return status?.saved.first { $0.mount == mount && $0.host == path[0] && $0.name == path[1] }
    }

    private var entries: [Backup.Entry] {
        (listing?.entries ?? []).sorted { a, b in
            if a.isHidden != b.isHidden { return !a.isHidden }
            if a.navigable != b.navigable { return a.navigable }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive").foregroundStyle(.secondary)
                Text(drive.name).font(.headline).lineLimit(1)
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            breadcrumbs
            content
            if let listing, listing.error == nil, !listing.missing {
                Text(listing.total > listing.entries.count
                     ? "Showing first \(listing.entries.count) of \(listing.total) items"
                     : "\(entries.count) \(entries.count == 1 ? "item" : "items")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .frame(width: 660, height: 480)
        .background(Color.pageBackground)
        .task(id: LoadKey(path: path, retry: retry)) {
            await load()
        }
    }

    private var breadcrumbs: some View {
        HStack(spacing: 6) {
            Button {
                if !path.isEmpty { path.removeLast() }
            } label: {
                Image(systemName: "chevron.left")
            }
            .buttonStyle(.borderless)
            .disabled(path.isEmpty)
            .keyboardShortcut(.upArrow, modifiers: .command)
            .help("Up one folder (⌘↑)")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        crumbButton(Backup.root, active: path.isEmpty) { path = [] }
                            .id(-1)
                        ForEach(Array(path.enumerated()), id: \.offset) { idx, part in
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                            crumbButton(part, active: idx == path.count - 1) {
                                path = Array(path.prefix(idx + 1))
                            }
                            .id(idx)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .onChange(of: path, initial: true) {
                    proxy.scrollTo(path.isEmpty ? -1 : path.count - 1, anchor: .trailing)
                }
            }

            CopyButton(text: currentPath)
                .help("Copy \(currentPath)")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.well, in: RoundedRectangle(cornerRadius: .corner(7), style: .continuous))
    }

    private func crumbButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: active ? .semibold : .regular, design: .monospaced))
                .foregroundStyle(active ? Color.text : Color.text2)
                .lineLimit(1)
        }
        .buttonStyle(.borderless)
        .disabled(active)
    }

    @ViewBuilder
    private var content: some View {
        Group {
            if loading {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = listing?.error {
                VStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 8) {
                        if !path.isEmpty { Button("Go to \(Backup.root)") { path = [] } }
                        Button("Retry") { retry += 1 }
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if listing?.missing == true {
                Text("No \(Backup.root) folder on \(drive.name) yet.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                Text("This folder is empty.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(entries) { entry in
                            BrowseRow(
                                entry: entry,
                                subtitle: annotation(for: entry),
                                subtitleWarning: entry.broken,
                                sizeText: sizeLabel(for: entry),
                                fullPath: currentPath + "/" + entry.name,
                                onOpen: {
                                    guard entry.navigable else { return }
                                    path.append(entry.name)
                                }
                            )
                            if entry.id != entries.last?.id {
                                Hairline()
                            }
                        }
                    }
                }
            }
        }
        .background(Color.cardBackground, in: RoundedRectangle(cornerRadius: .corner(10), style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: .corner(10), style: .continuous).strokeBorder(Color.cardBorder))
    }

    private func savedMatch(for entry: Backup.Entry) -> Backup.Saved? {
        guard path.count == 1 else { return nil }
        return status?.saved.first { $0.mount == mount && $0.host == path[0] && $0.name == entry.name }
    }

    private func sizeLabel(for entry: Backup.Entry) -> String {
        if let bytes = entry.kind == .dir ? savedMatch(for: entry)?.bytes : entry.bytes {
            return bytes.formatted(.byteCount(style: .file))
        }
        if entry.kind == .dir, let n = entry.items {
            if n == 0 { return "Empty" }
            if n > 1000 { return "1,000+ items" }
            return "\(n) \(n == 1 ? "item" : "items")"
        }
        return "—"
    }

    private func annotation(for entry: Backup.Entry) -> String? {
        if entry.kind == .link {
            let arrow = entry.target.map { "→ \($0)" } ?? "Symbolic link"
            if entry.broken { return "\(arrow) · Missing target" }
            if entry.outside { return "\(arrow) · Outside backup folder" }
            return arrow
        }
        if path.isEmpty, entry.kind == .dir {
            let n = (status?.saved ?? []).filter { $0.mount == mount && $0.host == entry.name }.count
            var parts: [String] = []
            if entry.name == status?.host { parts.append("This Spark") }
            if n > 0 { parts.append("\(n) \(n == 1 ? "backup" : "backups")") }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }
        if path.count == 1 {
            if let s = savedMatch(for: entry) {
                let when = s.time.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Unfinished"
                return "\(Backup.display(s.source)) · \(when)"
            }
            if entry.name == ".spark-control" { return "Backup manifest" }
        }
        if path.count == 2, currentSaved?.source == Backup.hf, entry.kind == .dir || entry.navigable {
            return Backup.hfRepoLabel(entry.name)
        }
        return nil
    }

    private func load() async {
        loading = true
        listing = nil
        let res = await state.backupList(mount: mount, path: path)
        guard !Task.isCancelled else { return }
        listing = res
        loading = false
    }
}

private struct BrowseRow: View {
    let entry: Backup.Entry
    let subtitle: String?
    let subtitleWarning: Bool
    let sizeText: String
    let fullPath: String
    let onOpen: () -> Void

    @State private var hovering = false

    private var iconName: String {
        switch entry.kind {
        case .dir: "folder.fill"
        case .file: "doc"
        case .link: entry.navigable ? "folder" : "link"
        case .other: "questionmark.square"
        }
    }

    private var iconColor: Color {
        if entry.broken { return .orange }
        return entry.navigable ? Color.link : Color.text2
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(entry.isHidden ? Color.text2 : Color.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(subtitleWarning ? Color.orange : Color.text2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 8)

            Text(sizeText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.text2)
                .lineLimit(1)

            if let modified = entry.modified {
                Text(modified.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(Color.text2)
                    .lineLimit(1)
                    .frame(minWidth: 124, alignment: .trailing)
            }

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .opacity(entry.navigable ? 1 : 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(hovering && entry.navigable ? Color.overlay(0.05) : Color.clear)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { if entry.navigable { onOpen() } }
        .contextMenu {
            if entry.navigable { Button("Open", action: onOpen) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fullPath, forType: .string)
            }
        }
    }
}
