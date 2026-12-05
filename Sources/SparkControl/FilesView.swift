import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// One rsync copy between this Mac and the Spark. Retrying runs the same copy again, which resumes it.
@MainActor @Observable
final class TransferJob: Identifiable {
    enum Status: Equatable { case running, done, failed(String), cancelled }

    let id = UUID()
    let name: String
    let upload: Bool
    let sources: [String]
    let destination: String
    /// The Spark folder an upload goes into, or the Mac file a download makes.
    let remoteFolder: String?
    let localResult: URL?
    var total: Int64
    var progress = Transfer.Progress()
    var status = Status.running
    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var cancelled = false

    init(name: String, upload: Bool, sources: [String], destination: String, total: Int64, remoteFolder: String? = nil, localResult: URL? = nil) {
        (self.name, self.upload, self.sources, self.destination, self.total) = (name, upload, sources, destination, total)
        (self.remoteFolder, self.localResult) = (remoteFolder, localResult)
    }

    /// Nil until the size is known. Files already on the other side are skipped and never counted, so a resumed
    /// copy can finish below 100%.
    var fraction: Double? { total > 0 ? min(1, Double(progress.done) / Double(total)) : nil }

    func run() {
        status = .running
        progress = .init()
        cancelled = false
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        p.arguments = Transfer.arguments(sources: sources, destination: destination)
        let out = Pipe(), err = Pipe()
        (p.standardOutput, p.standardError, p.standardInput) = (out, err, FileHandle.nullDevice)
        let pending = Box(Data()), errors = Box(Data())
        // --progress rewrites its line with \r, so both \r and \n end a line.
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            var buf = pending.value + h.availableData
            var lines: [String] = []
            while let i = buf.firstIndex(where: { $0 == 10 || $0 == 13 }) {
                lines.append(String(decoding: buf[buf.startIndex..<i], as: UTF8.self))
                buf.removeSubrange(buf.startIndex...i)
            }
            pending.value = buf
            guard !lines.isEmpty else { return }
            DispatchQueue.main.async { MainActor.assumeIsolated { lines.forEach { self?.progress.feed($0) } } }
        }
        err.fileHandleForReading.readabilityHandler = { h in errors.value += h.availableData }
        p.terminationHandler = { [weak self] p in
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            let tail = errors.value + err.fileHandleForReading.readDataToEndOfFile()
            let lines = String(decoding: tail, as: UTF8.self).split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
            let code = p.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.process = nil
                    self.status = self.cancelled ? .cancelled : code == 0 ? .done : .failed(Transfer.failure(lines, code: code))
                }
            }
        }
        do { try p.run(); process = p } catch { status = .failed(error.localizedDescription) }
    }

    func cancel() {
        cancelled = true
        process?.terminate()
    }
}

extension AppState {
    /// Copies Mac files and folders into `folder` on the Spark, replacing what has the same name.
    func upload(_ urls: [URL], to folder: String) {
        guard let target = sshTarget, !urls.isEmpty else { return }
        let name = urls.count == 1 ? urls[0].lastPathComponent : "\(urls.count) items"
        let job = TransferJob(name: name, upload: true, sources: urls.map(\.path), destination: Transfer.remote(target, folder) + "/",
                              total: 0, remoteFolder: folder)
        transfers.insert(job, at: 0)
        job.run()
        Task.detached { let n = urls.reduce(0) { $0 + Transfer.localBytes($1) }; await MainActor.run { job.total = n } }
    }

    /// Copies `entry` in `folder` on the Spark into ~/Downloads, as `name 2` when `name` is taken. Resume copies onto
    /// that same name again, keeping what already arrived.
    func download(_ entry: Transfer.Entry, from folder: String) {
        guard let target = sshTarget else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        let path = (folder as NSString).appendingPathComponent(entry.name)
        // rsync names a file only once it has all of it, so another download's name counts as taken too.
        let local = downloads.appending(path: Transfer.freeName(entry.name, isDir: entry.isDir) { name in
            FileManager.default.fileExists(atPath: downloads.appending(path: name).path) || transfers.contains { $0.localResult?.lastPathComponent == name }
        })
        // A folder is copied as its contents into its (possibly renamed) folder; a file straight to its name.
        let job = TransferJob(name: entry.name, upload: false, sources: [Transfer.remote(target, path) + (entry.isDir ? "/" : "")],
                              destination: local.path + (entry.isDir ? "/" : ""), total: entry.isDir ? 0 : entry.bytes, localResult: local)
        transfers.insert(job, at: 0)
        job.run()
        guard entry.isDir else { return }
        Task {
            let res = await SSH.run(target, "bash -c \(SSH.quote(Transfer.remoteBytesScript)) _ \(SSH.quote(path))", timeout: 120)
            if let n = Int64(res.output.trimmingCharacters(in: .whitespacesAndNewlines)) { job.total = n }
        }
    }
}

/// Browse a folder on the Spark, drop Mac files onto it to upload, and download what's there to ~/Downloads.
struct FilesView: View {
    @Environment(AppState.self) private var state
    @AppStorage("filesFolder") private var folder = "~"
    @State private var listing: (path: String, entries: [Transfer.Entry])?
    @State private var error: String?
    @State private var typed = ""
    @State private var targeted = false
    @State private var reload = 0
    /// Uploads waiting for a yes, as some of their names are already in the folder.
    @State private var replacing: [URL]?

    var body: some View {
        let path = listing?.path
        Form {
            if !state.transfers.isEmpty {
                Section {
                    ForEach(state.transfers) { TransferRow(job: $0) }
                } header: {
                    HStack {
                        Text("Transfers")
                        Spacer()
                        if state.transfers.contains(where: { $0.status != .running }) {
                            Button("Clear Finished") { state.transfers.removeAll { $0.status != .running } }
                                .buttonStyle(.borderless).font(.system(size: 12))
                        }
                    }
                }
            }
            Section {
                HStack(spacing: 8) {
                    Button { if let p = path.flatMap(Transfer.parent) { folder = p } } label: { Label("Up", systemImage: "chevron.up") }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("Up one folder")
                        .disabled(path.flatMap(Transfer.parent) == nil)
                    TextField("Folder", text: $typed)
                        .textFieldStyle(.plain).font(.system(size: 12.5, design: .monospaced))
                        .onSubmit { folder = typed.isEmpty ? "~" : typed }
                }
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Color.danger)
                } else if let listing {
                    if listing.entries.isEmpty { Text("Empty folder. Drop files here to upload.").foregroundStyle(.secondary) }
                    ForEach(listing.entries) { row($0, in: listing.path) }
                } else if state.sshTarget != nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } footer: {
                if listing != nil { Text("Downloads go to your Downloads folder.") }
            }
        }
        .overlay {
            if listing == nil, error == nil, state.sshTarget == nil {
                ContentUnavailableView("Spark unreachable", systemImage: "bolt.horizontal.circle")
            }
        }
        .overlay {
            if targeted {
                RoundedRectangle(cornerRadius: .corner(10)).strokeBorder(Color.accentColor, lineWidth: 2).padding(8).allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard path != nil, state.sshTarget != nil else { return false }
            upload(urls.filter(\.isFileURL))
            return true
        } isTargeted: { targeted = $0 }
        .page()
        .pageHeader("Files") {
            Button(action: chooseUpload) { Label("Upload", systemImage: "square.and.arrow.up") }.help("Upload")
                .disabled(path == nil || state.sshTarget == nil)
            Button { reload += 1 } label: { Label("Refresh", systemImage: "arrow.clockwise") }.help("Refresh")
                .disabled(state.sshTarget == nil)
        }
        .task(id: "\(state.sshTarget ?? "")|\(folder)|\(reload)") { await load() }
        // An upload into this folder shows up when it finishes.
        .onChange(of: state.transfers.filter { $0.status == .done && $0.remoteFolder == path }.count) { reload += 1 }
        .confirmationDialog(replaceTitle, isPresented: Binding(get: { replacing != nil }, set: { if !$0 { replacing = nil } })) {
            Button("Replace", role: .destructive) { if let urls = replacing, let path { state.upload(urls, to: path) } }
        } message: {
            Text("Files with the same name on the Spark are overwritten, and folders are merged.")
        }
    }

    private func row(_ e: Transfer.Entry, in folder: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: e.isDir ? "folder.fill" : "doc").foregroundStyle(e.isDir ? Color.link : Color.text2).frame(width: 18)
            Text(e.name).font(.system(size: 12.5, design: .monospaced)).foregroundStyle(e.isHidden ? Color.text2 : Color.text)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            if !e.isDir { Text(e.bytes.formatted(.byteCount(style: .file))).font(.caption.monospacedDigit()).foregroundStyle(Color.text2) }
            if let m = e.modified {
                Text(m.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(Color.text2)
                    .frame(minWidth: 124, alignment: .trailing)
            }
            Button { state.download(e, from: folder) } label: { Label("Download", systemImage: "arrow.down.circle") }
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("Download \(e.name)")
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if e.isDir { self.folder = (folder as NSString).appendingPathComponent(e.name) } }
        .contextMenu {
            if e.isDir { Button("Open") { self.folder = (folder as NSString).appendingPathComponent(e.name) } }
            Button("Download") { state.download(e, from: folder) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString((folder as NSString).appendingPathComponent(e.name), forType: .string)
            }
        }
    }

    private func chooseUpload() {
        let panel = NSOpenPanel()
        (panel.canChooseFiles, panel.canChooseDirectories, panel.allowsMultipleSelection) = (true, true, true)
        panel.prompt = "Upload"
        guard panel.runModal() == .OK else { return }
        upload(panel.urls)
    }

    /// Uploads into the folder shown, asking first when that would replace something there.
    private func upload(_ urls: [URL]) {
        guard let listing, !urls.isEmpty else { return }
        let names = Set(listing.entries.map(\.name))
        if urls.contains(where: { names.contains($0.lastPathComponent) }) { replacing = urls } else { state.upload(urls, to: listing.path) }
    }

    private var replaceTitle: String {
        let names = Set(listing?.entries.map(\.name) ?? [])
        let clash = (replacing ?? []).map(\.lastPathComponent).filter(names.contains)
        return clash.count == 1 ? "Replace “\(clash[0])” on the Spark?" : "Replace \(clash.count) items on the Spark?"
    }

    private func load() async {
        typed = folder
        guard let target = state.sshTarget else { return }
        let res = await SSH.run(target, "bash -c \(SSH.quote(Transfer.listScript)) _ \(SSH.quote(folder))", timeout: 20)
        guard !Task.isCancelled else { return }
        if res.code == 0, let l = Transfer.parseListing(res.output) {
            (listing, error, typed) = (l, nil, l.path)
        } else {
            listing = nil // so nothing uploads into the folder shown before
            error = res.output.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "\n").last.map(String.init)
                ?? "Couldn't read the folder."
        }
    }
}

private struct TransferRow: View {
    let job: TransferJob

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.upload ? "arrow.up.circle" : "arrow.down.circle").foregroundStyle(Color.text2).frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(job.name).lineLimit(1).truncationMode(.middle)
                switch job.status {
                case .running:
                    if let f = job.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                    Text(detail).font(.caption.monospacedDigit()).foregroundStyle(Color.text2).lineLimit(1).truncationMode(.middle)
                case .done: Text(job.upload ? "Uploaded" : "Downloaded").font(.caption).foregroundStyle(Color.text2)
                case .cancelled: Text("Stopped").font(.caption).foregroundStyle(Color.text2)
                case .failed(let why): Text(why).font(.caption).foregroundStyle(Color.danger).lineLimit(3).textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            switch job.status {
            case .running:
                Button("Stop") { job.cancel() }
            case .done:
                if let url = job.localResult { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
            case .failed, .cancelled:
                Button(job.upload ? "Resume Upload" : "Resume Download") { job.run() }
            }
        }
    }

    private var detail: String {
        let done = job.progress.done.formatted(.byteCount(style: .file))
        let of = job.total > 0 ? " of " + job.total.formatted(.byteCount(style: .file)) : ""
        return done + of + (job.progress.file.isEmpty ? "" : " · " + job.progress.file)
    }
}
