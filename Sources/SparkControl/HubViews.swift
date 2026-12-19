import SwiftUI

// MARK: Actions

extension AppState {
    func hfRefresh() async {
        guard let res = await tfRun(HF.statusScript, timeout: 60), res.code == 0 else { return }
        hf = HF.parseStatus(res.output)
        if hf?.signedIn != true { hfAccount = nil }
        // A finished download is reported once: read which of its GGUF files are now there.
        for j in hf?.downloads ?? [] where j.state == .done { await hfLoadLocal(j.id) }
    }

    func llamaInstall() async {
        guard !tfBusy else { return }
        tfBusy = true
        tfLog = []
        defer { tfBusy = false }
        event("Installing llama.cpp on the Spark")
        let res = await tfRun(LlamaCpp.installScript, timeout: 900, stream: "HF")
        event(res?.code == 0 ? "llama.cpp installed" : "Installing llama.cpp failed")
        await hfRefresh()
    }

    func hfLoadAccount() async {
        guard let res = await tfRun(HF.whoamiScript, timeout: 30) else { return }
        hfAccount = HF.accountName(res.output)
    }

    func hfInstall() async {
        guard !tfBusy else { return }
        tfBusy = true
        tfLog = []
        defer { tfBusy = false }
        event("Installing the Hugging Face CLI on the Spark")
        let res = await tfRun(HF.installScript, timeout: 900, stream: "HF")
        event(res?.code == 0 ? "Hugging Face CLI installed" : "Installing the Hugging Face CLI failed")
        await hfRefresh()
    }

    /// Checks the token with Hugging Face, then saves it on the Spark. Returns an error message, or nil.
    func hfSignIn(token: String) async -> String? {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name = await HF.whoami(token: t) else { return "Hugging Face didn't accept that token." }
        guard let res = await tfRun(HF.loginScript, timeout: 30, input: t), res.code == 0 else {
            return "Couldn't save the token on the Spark."
        }
        hfAccount = name
        event("Signed the Spark in to Hugging Face as \(name)")
        await hfRefresh()
        return nil
    }

    func hfSignOut() async {
        _ = await tfRun(HF.logoutScript, timeout: 30)
        event("Signed the Spark out of Hugging Face")
        await hfRefresh()
    }

    /// Catalog models that download this repo, by record name (TensorFold ids, vLLM keys).
    func hfRecords(_ r: HF.Repo) -> [String] {
        TensorFold.catalog.filter { $0.downloads.contains { $0.id == r.repo } }.map(\.id)
            + VLLM.catalog.filter { $0.downloads.contains { $0.id == r.repo } }.map(\.key)
    }

    /// Spark Control models that would need the repo downloaded again.
    func hfModels(_ r: HF.Repo) -> [Recipe] {
        let tf = Set(TensorFold.catalog.filter { $0.downloads.contains { $0.id == r.repo } }.map(\.id))
        let vl = Set(VLLM.catalog.filter { $0.downloads.contains { $0.id == r.repo } }.map(\.id))
        return config.recipes.filter {
            tf.contains($0.tensorfold ?? "") || vl.contains($0.vllm ?? "") || $0.startCommand.contains(r.repo)
                || $0.startCommand.contains("/\(r.cacheName)\"")
        }
    }

    func hfDelete(_ r: HF.Repo) async {
        let res = await tfRun(HF.deleteScript(r, records: hfRecords(r)), timeout: 300)
        event(res?.code == 0 ? "Deleted \(r.repo) from the Spark" : "Deleting \(r.repo) failed: \(res?.output ?? "Spark unreachable")")
        await hfRefresh()
        await tfRefresh()
    }

    func hfClean(_ r: HF.Repo) async {
        let res = await tfRun(HF.cleanScript(r), timeout: 120)
        event(res?.code == 0 ? "Removed \(r.partial.formatted(.byteCount(style: .file))) of unfinished files from \(r.repo)"
                             : "Removing unfinished files of \(r.repo) failed: \(res?.output ?? "Spark unreachable")")
        await hfRefresh()
    }

    /// A newer search cancels this one.
    func hfSearch(_ s: HF.Search) async {
        hfSearching = true
        hfSearchFailed = false
        let results = await HF.search(s.query, sort: s.sort)
        guard !Task.isCancelled else { return }
        hfSearching = false
        guard let results else { hfSearchFailed = true; return }
        hfResults = results
        hfSearched = s
    }

    /// Returns false if Hugging Face can't be read.
    func hfLoadFiles(_ repo: String) async -> Bool {
        guard let files = await HF.files(repo) else { return false }
        hfFiles[repo] = files
        return true
    }

    /// The whole repo, as `hf download` fetches it; nil until its files are read.
    func hfRepoSize(_ repo: String) -> Int64? { hfFiles[repo].map { $0.reduce(0) { $0 + $1.size } } }

    /// Which GGUF files of a repo are complete on the Spark.
    func hfLoadLocal(_ repo: String) async {
        guard let res = await tfRun(HF.localGGUFScript(repo), timeout: 30), res.code == 0 else { return }
        hfLocal[repo] = Set(res.output.split(separator: "\n").map(String.init))
    }

    /// The llama.cpp model set up from this file of a repo.
    func recipeID(forGGUF repo: String, file: String) -> UUID? {
        let c = "models--" + repo.replacingOccurrences(of: "/", with: "--")
        return config.recipes.first { $0.startCommand.contains("/\(c)\"") && $0.startCommand.contains(SSH.quote(file)) }?.id
    }

    /// A llama.cpp model for one quant, on a port of its own so it can run beside others.
    func addRecipe(fromGGUF repo: String, quant: HF.Quant, projector: HF.File?) -> UUID {
        var name = String(repo.split(separator: "/").last ?? "")
        if name.lowercased().hasSuffix("-gguf") { name.removeLast(5) }
        var r = Recipe(name: name + " " + quant.tag, startCommand: "", stopCommand: "")
        // The same quant may already run under Ollama with this name.
        if config.recipes.contains(where: { $0.apiID == r.apiID }) { r.name += " llama.cpp" }
        let port = freePort(from: config.device?.backendPort ?? 18300)
        r.port = port
        // The served alias is the API name, fixed before the start command that carries it.
        r.startCommand = "-"
        r.freezeAPI(among: config.recipes)
        r.upstreamModel = r.apiID
        r.startCommand = LlamaCpp.startCommand(repo: repo, model: quant.files[0], projector: projector?.path, alias: r.apiID, port: port)
        r.stopCommand = LlamaCpp.stopCommand(port: port)
        // An estimate; marked measured so the first start replaces it with what it really takes.
        r.memoryGB = LlamaCpp.memoryGB(bytes: quant.bytes + (projector?.size ?? 0))
        r.memoryMeasured = true
        r.context = LlamaCpp.defaultContext
        if projector != nil { r.images = true }
        config.recipes.append(r)
        return r.id
    }

    /// Every file of the repo, or only `files` (`expected` bytes, for its progress).
    func hfDownload(_ repo: String, files: [String] = [], expected: Int64? = nil) async {
        hfExpected[repo] = expected
        event("Downloading \(files.first.map { "\($0) from \(repo)" } ?? repo) from Hugging Face")
        let res = await tfRun(HF.downloadScript(repo, files: files), timeout: 30)
        if res?.code != 0 { event("Couldn't start downloading \(repo): \(res?.output ?? "Spark unreachable")") }
        await hfRefresh()
    }

    func hfCancel(_ repo: String) async {
        _ = await tfRun(TensorFold.cancelScript(HF.key(repo)), timeout: 30)
        event("Cancelled downloading \(repo)")
        await hfRefresh()
    }

    func hfDismiss(_ repo: String) async {
        _ = await tfRun(Jobs.dismiss(HF.key(repo)), timeout: 30)
        await hfRefresh()
    }

    func ollamaRefresh() async {
        guard let res = await tfRun(Ollama.statusScript, timeout: 30), res.code == 0 else { return }
        let new = Ollama.parseStatus(res.output)
        ollama = new
        if new.pulls.contains(where: { $0.state == .done }) { await discover() }
    }

    /// Without a password it tries passwordless sudo; with one, `sudo -S` over stdin. Returns an error message, or nil.
    func ollamaInstall(password: String? = nil) async -> String? {
        guard !tfBusy else { return nil }
        tfBusy = true
        tfLog = []
        defer { tfBusy = false }
        event("Installing Ollama on the Spark")
        let cmd = (password == nil ? "sudo -n " : "sudo -S -p '' ") + Ollama.installCommand
        let res = await tfRun(cmd, timeout: 1800, stream: "Ollama", input: password)
        await ollamaRefresh()
        if res?.code == 0 {
            event("Ollama installed")
            await discover()
            return nil
        }
        event("Installing Ollama failed")
        if password == nil, res?.output.contains("password") == true { return "Installing Ollama needs your Spark password for sudo." }
        return password == nil ? "Installing Ollama failed. See the log on the Ollama page." : "Installing Ollama failed. Check the password, or the log on the Ollama page."
    }

    func ollamaSearch(_ query: String) async {
        ollamaSearching = true
        defer { ollamaSearching = false }
        guard let results = await Ollama.search(query.trimmingCharacters(in: .whitespaces)) else {
            event("Couldn't search ollama.com")
            return
        }
        ollamaResults = results
        ollamaQuery = query
    }

    func ollamaPull(_ name: String) async {
        event("Pulling \(name) with Ollama")
        let res = await tfRun(Ollama.pullScript(name), timeout: 30, interactive: true)
        if res?.code != 0 { event("Couldn't start pulling \(name): \(res?.output ?? "Spark unreachable")") }
        await ollamaRefresh()
    }

    func ollamaCancel(_ name: String) async {
        _ = await tfRun(TensorFold.cancelScript(Ollama.key(name)), timeout: 30)
        event("Cancelled pulling \(name)")
        await ollamaRefresh()
    }

    /// Recipes that run this Ollama model.
    func recipes(forOllama name: String) -> [Recipe] {
        config.recipes.filter { !$0.upstreamModel.isEmpty && Transform.norm($0.upstreamModel) == Transform.norm(name) }
    }

    func ollamaDelete(_ name: String) async {
        let res = await tfRun(Ollama.deleteScript(name), timeout: 120, interactive: true)
        event(res?.code == 0 ? "Deleted \(name) from Ollama" : "Deleting \(name) failed: \(res?.output ?? "Spark unreachable")")
        await discover()
    }

    func ollamaDismiss(_ name: String) async {
        _ = await tfRun(Ollama.dismissScript(name), timeout: 30)
        await ollamaRefresh()
    }
}

// MARK: Hugging Face

struct HuggingFaceView: View {
    private enum Tab { case spark, discover }

    @Environment(AppState.self) private var state
    @Binding var selection: Pane?
    @State private var deleting: HF.Repo?
    @State private var signingIn = false
    /// The repo whose Download… popover is open.
    @State private var getting: String?
    @State private var tab = Tab.spark
    @State private var query = ""
    @AppStorage("hfSort") private var sort = HF.Sort.trending

    private var search: HF.Search { HF.Search(query: query.trimmingCharacters(in: .whitespaces), sort: sort) }

    var body: some View {
        Group {
            switch tab {
            case .spark: sparkForm
            case .discover: discoverForm
            }
        }
        .pageHeader("Hugging Face") {
            Segments(selection: $tab, options: [(.spark, "On the Spark"), (.discover, "Discover")])
            HeaderSearch(text: $query, prompt: "Search Hugging Face", width: 240)
            Button {
                Task {
                    await state.hfRefresh()
                    if tab == .discover { await state.hfSearch(search) }
                }
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh")
                .disabled(state.route == nil)
        }
        .onChange(of: query) { if !query.isEmpty { tab = .discover } }
        // Typing waits for a pause; a newer search cancels this one.
        .task(id: tab == .discover ? search : nil) {
            guard tab == .discover, state.hfSearched != search || state.hfResults == nil || state.hfSearching else { return }
            if !search.query.isEmpty {
                try? await Task.sleep(for: .milliseconds(300))
                if Task.isCancelled { return }
            }
            await state.hfSearch(search)
        }
        .task {
            await state.hfRefresh()
            if state.hf?.signedIn == true { await state.hfLoadAccount() }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                if state.hf?.repos.contains(where: { $0.state == .downloading }) == true
                    || state.hf?.downloads.contains(where: { $0.state == .running }) == true { await state.hfRefresh() }
            }
        }
        .sheet(isPresented: $signingIn) { HFSignInSheet() }
        .confirmationDialog("Delete \(deleting?.repo ?? "") from the Spark?",
                            isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                            presenting: deleting) { r in
            Button("Delete", role: .destructive) { Task { await state.hfDelete(r) } }
        } message: { r in
            let models = state.hfModels(r).map(\.name)
            Text("Frees \(r.bytes.formatted(.byteCount(style: .file))).\(models.isEmpty ? "" : " \(models.joined(separator: ", ")) will need it downloaded again.") This can't be undone.")
        }
    }

    private var sparkForm: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    IconTile(symbol: "face.smiling.inverse", tint: .yellow, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(state.hf?.version.map { "Hugging Face CLI \($0)" } ?? (state.hf == nil ? "Hugging Face CLI" : "The Hugging Face CLI isn't installed"))
                            .font(.headline)
                        Text(cliSubtitle).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.tfBusy {
                        ProgressView().controlSize(.small)
                    } else if state.hf != nil, state.hf?.version == nil {
                        Button("Install") { Task { await state.hfInstall() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.route == nil)
                    }
                }
                .padding(.vertical, 2)
                if state.tfLogOwner == "HF", !state.tfLog.isEmpty { LogBox(lines: state.tfLog) }
                HStack(spacing: 12) {
                    IconTile(symbol: "person.crop.circle.fill", tint: .blue, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(accountTitle).font(.headline)
                        Text("Needed for gated models like Llama and Gemma.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.hf?.signedIn == true {
                        Button("Sign Out") { Task { await state.hfSignOut() } }
                    } else {
                        Button("Sign In…") { signingIn = true }.disabled(state.route == nil)
                    }
                }
                .padding(.vertical, 2)
                HStack(spacing: 12) {
                    IconTile(symbol: "cpu", tint: .purple, size: 40)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(state.hf?.llama.map { "llama.cpp \($0)" } ?? (state.hf == nil ? "llama.cpp" : "llama.cpp isn't installed"))
                            .font(.headline)
                        Text("Runs the GGUF models you set up here.").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if state.hf != nil, state.hf?.llama != LlamaCpp.release, !state.tfBusy {
                        Button(state.hf?.llama == nil ? "Install" : "Update") { Task { await state.llamaInstall() } }
                            .buttonStyle(.borderedProminent)
                            .disabled(state.route == nil)
                    }
                }
                .padding(.vertical, 2)
            } header: {
                Text("Tools")
            }

            let jobs = (state.hf?.downloads ?? []).filter { $0.state != .done }
            if !jobs.isEmpty {
                Section("Downloads") {
                    ForEach(jobs) { jobRow($0) }
                }
            }

            let repos = state.hf?.repos ?? []
            let running = Set(jobs.filter { $0.state == .running }.map(\.id))
            let downloading = repos.filter { $0.state == .downloading && !running.contains($0.repo) }
            if !downloading.isEmpty {
                Section("Downloading") {
                    ForEach(downloading) { RepoRow(repo: $0, deleting: $deleting, selection: $selection) }
                }
            }
            Section {
                if state.hf == nil {
                    ProgressView().frame(maxWidth: .infinity)
                } else if repos.allSatisfy({ $0.state == .downloading }) {
                    HStack {
                        Text("Nothing downloaded yet.").foregroundStyle(.secondary)
                        Spacer()
                        Button("Discover Models") { tab = .discover }
                    }
                }
                ForEach(repos.filter { $0.state != .downloading }) { RepoRow(repo: $0, deleting: $deleting, selection: $selection) }
            } header: {
                Text("Downloaded")
            }
        }
        .page()
    }

    private var discoverForm: some View {
        Form {
            let q = search.query
            let local = q.isEmpty ? [] : (state.hf?.repos ?? []).filter { $0.repo.localizedCaseInsensitiveContains(q) }
            if !local.isEmpty {
                Section("On the Spark") {
                    ForEach(local) { RepoRow(repo: $0, deleting: $deleting, selection: $selection) }
                }
            }
            Section {
                if state.hfSearchFailed {
                    HStack {
                        Label("Couldn't reach Hugging Face. Check this Mac's internet connection.", systemImage: "wifi.exclamationmark")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Try Again") { Task { await state.hfSearch(search) } }
                    }
                } else if let results = state.hfResults {
                    if results.isEmpty, !state.hfSearching {
                        Text("No models match “\(state.hfSearched?.query ?? q)”.").foregroundStyle(.secondary)
                    }
                    ForEach(results) { resultRow($0) }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            } header: {
                HStack(spacing: 8) {
                    Text(q.isEmpty ? "Hugging Face Models" : "Results for “\(q)”").lineLimit(1)
                    if state.hfSearching, state.hfResults != nil { ProgressView().controlSize(.mini) }
                    Spacer()
                    Picker("Sort", selection: $sort) {
                        ForEach(HF.Sort.allCases, id: \.self) { Text($0.label) }
                    }
                    .pickerStyle(.menu).labelsHidden().fixedSize()
                    .textCase(nil)
                }
            } footer: {
                Text("Download fetches every file in the repo.")
            }
        }
        .page()
        .opacity(state.hfSearching && state.hfSearched != search && state.hfResults != nil ? 0.6 : 1)
        .animation(.easeOut(duration: 0.15), value: state.hfSearching)
    }

    private func jobRow(_ j: Job) -> some View {
        let got = state.hf?.repos.first { $0.repo == j.id }?.bytes ?? 0
        let size = state.hfExpected[j.id] ?? state.hfRepoSize(j.id)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(j.id).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                if j.state == .running, let size, size > 0 {
                    ProgressView(value: min(Double(got) / Double(size), 1))
                    Text("\(got.formatted(.byteCount(style: .file))) of \(size.formatted(.byteCount(style: .file)))")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text(j.state == .running ? "\(got.formatted(.byteCount(style: .file))) so far" : j.last.isEmpty ? "Failed" : j.last)
                        .font(.caption).foregroundStyle(j.state == .failed ? .red : .secondary).lineLimit(2)
                }
            }
            Spacer()
            if j.state == .running {
                Button("Cancel") { Task { await state.hfCancel(j.id) } }
            } else {
                Button("Retry") { Task { await state.hfDownload(j.id) } }
                Button("Dismiss") { Task { await state.hfDismiss(j.id) } }
            }
        }
        .padding(.vertical, 2)
    }

    private func resultRow(_ r: HF.Result) -> some View {
        let have = state.hf?.repos.first { $0.type == "model" && $0.repo == r.id }
        let job = state.hf?.downloads.first { $0.id == r.id && $0.state == .running }
        let owner = r.id.split(separator: "/").dropLast().joined(separator: "/")
        let name = r.id.split(separator: "/").last.map(String.init) ?? r.id
        var facts: [String] = [r.task.map { $0.replacingOccurrences(of: "-", with: " ").capitalized }, r.library,
                     "↓ " + r.downloads.formatted(.number.notation(.compactName)),
                     "♥ " + r.likes.formatted(.number.notation(.compactName))].compactMap { $0 }
        if let d = r.updated { facts.append("Updated " + d.formatted(.relative(presentation: .named))) }
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(Text(owner.isEmpty ? "" : owner + "/").foregroundStyle(Color.text3))\(Text(name).fontWeight(.medium))")
                    .font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(facts.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if r.gated {
                    Text(state.hf?.signedIn == true ? "Gated: accept its terms on huggingface.co first" : "Gated: sign in first")
                        .font(.caption).foregroundStyle(.orange)
                }
                if job != nil {
                    let got = have?.bytes ?? 0, size = state.hfExpected[r.id] ?? state.hfRepoSize(r.id)
                    if let size, size > 0 { ProgressView(value: min(Double(got) / Double(size), 1)).padding(.top, 2) }
                    Text(size.map { "\(got.formatted(.byteCount(style: .file))) of \($0.formatted(.byteCount(style: .file)))" }
                         ?? "\(got.formatted(.byteCount(style: .file))) so far")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if job != nil {
                Button("Cancel") { Task { await state.hfCancel(r.id) } }
            } else {
                if let have, have.partial == 0, have.state != .downloading {
                    Label("On the Spark", systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green)
                }
                Button("Download…") { getting = r.id }
                    .popover(isPresented: Binding { getting == r.id } set: { if !$0 { getting = nil } }, arrowEdge: .bottom) {
                        GetModelPopover(repo: r.id, gated: r.gated, selection: $selection) { getting = nil }
                    }
            }
            Link(destination: URL(string: "https://huggingface.co")!.appending(path: r.id)) {
                Image(systemName: "arrow.up.right.square")
            }
            .foregroundStyle(Color.text3)
            .help("Open on huggingface.co")
            .accessibilityLabel("Open \(r.id) on huggingface.co")
        }
        .padding(.vertical, 2)
    }

    private var cliSubtitle: String {
        if state.route == nil { return "The Spark is unreachable." }
        if state.hf?.version != nil { return "Downloads gated models and models that skip unused folders." }
        return "Installs with Hugging Face's own installer into ~/.local on the Spark. No sudo needed."
    }

    private var accountTitle: String {
        guard state.hf?.signedIn == true else { return "Not signed in" }
        return state.hfAccount.map { "Signed in as \($0)" } ?? "Signed in"
    }
}

/// A GGUF repo's quants, each downloaded on its own and set up as a llama.cpp model; any other repo downloads whole.
private struct GetModelPopover: View {
    @Environment(AppState.self) private var state
    let repo: String
    let gated: Bool
    @Binding var selection: Pane?
    let close: () -> Void
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let files = state.hfFiles[repo] {
                let quants = HF.quants(files)
                if quants.isEmpty { wholeRepo(files) } else { quantList(quants, projector: HF.projector(files)) }
            } else if failed {
                Text("Couldn't read this repo's files from Hugging Face.").foregroundStyle(.secondary)
                Button("Try Again") { Task { failed = await !state.hfLoadFiles(repo) } }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 60)
            }
        }
        .padding(16)
        .frame(width: 400)
        .task {
            if state.hfFiles[repo] == nil { failed = await !state.hfLoadFiles(repo) }
            if state.hf?.repos.contains(where: { $0.repo == repo }) == true { await state.hfLoadLocal(repo) }
        }
    }

    private func quantList(_ quants: [HF.Quant], projector: HF.File?) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Choose a Quant").font(.headline)
                Text("Downloads only that quant\(projector == nil ? "" : " and its vision projector"). Runs with llama.cpp.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(quants) { q in
                        quantRow(q, projector: projector)
                        if q.id != quants.last?.id { Divider() }
                    }
                }
            }
            // A popover gives a ScrollView only its minimum height, so it's sized to its rows, up to ten.
            .frame(height: min(CGFloat(quants.count), 10) * 37)
            if state.hf?.llama == nil {
                Text("Install llama.cpp under Tools to run these.").font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func quantRow(_ q: HF.Quant, projector: HF.File?) -> some View {
        let files = q.files + (projector.map { [$0.path] } ?? [])
        let bytes = q.bytes + (projector?.size ?? 0)
        let fits = Ollama.fits(bytes, memory: state.sparkMemoryTotal, reserve: AppState.systemReserve)
        let have = state.hfLocal[repo].map { local in files.allSatisfy(local.contains) } == true
        let busy = state.hf?.downloads.contains { $0.id == repo && $0.state == .running } == true
        return HStack(spacing: 10) {
            Text(q.tag).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                .help(q.files.count > 1 ? "\(q.files.count) parts" : q.files[0])
            Spacer()
            Text(bytes.formatted(.byteCount(style: .file)))
                .font(.callout.monospacedDigit())
                .foregroundStyle(fits ? Color.secondary : Color.red)
            Group {
                if let id = state.recipeID(forGGUF: repo, file: q.files[0]) {
                    Button("Open") { selection = .model(id); close() }
                } else if have {
                    Button("Set Up…") {
                        selection = .model(state.addRecipe(fromGGUF: repo, quant: q, projector: projector))
                        close()
                    }
                } else if busy {
                    ProgressView().controlSize(.small)
                } else if !fits {
                    Text("Too big").font(.caption).foregroundStyle(.red).help("More than the Spark's memory")
                } else {
                    Button("Download") {
                        Task { await state.hfDownload(repo, files: files, expected: bytes) }
                        close()
                    }
                    .disabled(bytes > (state.hf?.free ?? .max) || state.hf?.version == nil || state.route == nil)
                    .help(bytes > (state.hf?.free ?? .max) ? "More than the Spark has free"
                          : state.hf?.version == nil ? "Install the Hugging Face CLI first" : "")
                }
            }
            .frame(width: 80, alignment: .trailing)
        }
        .padding(.vertical, 6)
    }

    private func wholeRepo(_ files: [HF.File]) -> some View {
        let size = files.reduce(0) { $0 + $1.size }
        let have = state.hf?.repos.first { $0.type == "model" && $0.repo == repo }
        let tooBig = size > (state.hf?.free ?? .max) - (have?.bytes ?? 0)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Download to the Spark").font(.headline)
            HStack {
                Text("Every file in the repo").foregroundStyle(.secondary)
                Spacer()
                Text(size.formatted(.byteCount(style: .file))).monospacedDigit().foregroundStyle(tooBig ? Color.red : Color.secondary)
            }
            if tooBig { Text("More than the Spark has free.").font(.caption).foregroundStyle(.red) }
            if gated, state.hf?.signedIn != true { Text("Gated: sign in first.").font(.caption).foregroundStyle(.orange) }
            HStack {
                Spacer()
                if let have, have.partial == 0, have.state != .downloading {
                    Label("On the Spark", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                } else {
                    Button(have != nil ? "Resume" : "Download") { Task { await state.hfDownload(repo) }; close() }
                        .buttonStyle(.borderedProminent)
                        .disabled(tooBig || state.hf?.version == nil || state.route == nil)
                }
            }
        }
    }
}

private struct RepoRow: View {
    @Environment(AppState.self) private var state
    let repo: HF.Repo
    @Binding var deleting: HF.Repo?
    @Binding var selection: Pane?
    @State private var settingUp = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: repo.type == "model" ? "cube" : repo.type == "dataset" ? "tablecells" : "app")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(repo.repo).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if repo.state == .downloading {
                ProgressView().controlSize(.small)
            } else {
                if repo.type == "model", repo.repo.lowercased().contains("gguf") {
                    Button("Set Up…") { settingUp = true }
                        .popover(isPresented: $settingUp, arrowEdge: .bottom) {
                            GetModelPopover(repo: repo.repo, gated: false, selection: $selection) { settingUp = false }
                        }
                }
                if repo.partial > 0 {
                    Button("Clean Up") { Task { await state.hfClean(repo) } }
                        .disabled(repo.state != .idle || state.route == nil)
                        .help("Remove leftovers from an interrupted download")
                }
                Button("Delete…", role: .destructive) { deleting = repo }
                    .disabled(repo.state != .idle || state.route == nil)
                    .help(repo.state == .inUse ? "In use by \(SparkMonitor.processName(repo.user))" : "Delete from the Spark")
            }
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        let done = repo.state == .downloading ? repo.bytes : repo.bytes - repo.partial
        var parts = [done.formatted(.byteCount(style: .file)) + (repo.state == .downloading ? " so far" : "")]
        if repo.type != "model" { parts.append(repo.type.capitalized) }
        switch repo.state {
        case .downloading: parts.append("by " + SparkMonitor.processName(repo.user))
        case .inUse: parts.append("In use by " + SparkMonitor.processName(repo.user))
        case .idle: if repo.partial > 0 { parts.append("plus \(repo.partial.formatted(.byteCount(style: .file))) left by interrupted downloads") }
        }
        let models = state.hfModels(repo).map(\.name)
        if !models.isEmpty, repo.state == .idle { parts.append("Used by " + models.joined(separator: ", ")) }
        return parts.joined(separator: " · ")
    }
}

/// Takes an access token, checks it with Hugging Face and saves it on the Spark. The Mac never keeps it.
private struct HFSignInSheet: View {
    @Environment(AppState.self) private var state
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Sign In to Hugging Face").font(.headline)
            Text("A Read token is enough. Saved on the Spark.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Link("Create a token on huggingface.co", destination: URL(string: "https://huggingface.co/settings/tokens")!)
            SecureField("hf_…", text: $token)
                .textFieldStyle(.roundedBorder)
                .disabled(working)
                .onSubmit(submit)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                if working { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Sign In", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(token.trimmingCharacters(in: .whitespaces).isEmpty || working)
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func submit() {
        guard !token.isEmpty, !working else { return }
        working = true
        Task {
            error = await state.hfSignIn(token: token)
            working = false
            if error == nil { token = ""; dismiss() }
        }
    }
}

// MARK: Ollama

struct DiscoveredView: View {
    @Environment(AppState.self) private var state
    @Binding var selection: Pane?
    @State private var query = ""
    @AppStorage("ollamaFitsOnly") private var fitsOnly = true
    @State private var installError: String?
    @State private var deleting: String?

    var body: some View {
        Form {
            Section {
                engineRow
                if state.tfLogOwner == "Ollama", !state.tfLog.isEmpty { LogBox(lines: state.tfLog) }
            } header: {
                Text("Engine")
            }

            if let pulls = state.ollama?.pulls.filter({ $0.state != .done }), !pulls.isEmpty {
                Section("Pulling") {
                    ForEach(pulls) { pullRow($0) }
                }
            }

            Section {
                if let names = state.discovered, !names.isEmpty {
                    ForEach(names, id: \.self) { installedRow($0) }
                } else if state.discovering {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Text(state.discovered == nil ? "Not scanned yet." : "No models pulled yet. Search below, or pull with `ollama pull` on the Spark.")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("On the Spark")
            }

            Section {
                if state.ollamaSearching {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let results = state.ollamaResults {
                    let shown = results.compactMap(filtered)
                    if shown.isEmpty { Text("No matching models\(fitsOnly ? " that fit in memory" : "").").foregroundStyle(.secondary) }
                    ForEach(shown) { resultRow($0) }
                } else {
                    Text("Search ollama.com above.").foregroundStyle(.secondary)
                }
            } header: {
                Text(state.ollamaQuery.isEmpty ? "Popular on ollama.com" : "Results for “\(state.ollamaQuery)”")
            } footer: {
                Text(fitsOnly
                     ? "Sizes up to \(limit.formatted(.byteCount(style: .memory))). Long contexts need more."
                     : "Some sizes won't fit in memory.")
            }
        }
        .page()
        .pageHeader("Ollama") {
            Segments(selection: $fitsOnly, options: [(false, "All Sizes"), (true, "Fits in Memory")])
                .help("Show only sizes that fit in the Spark's memory")
            HeaderSearch(text: $query, prompt: "Search ollama.com") { Task { await state.ollamaSearch(query) } }
            Button {
                Task { await state.discover(); await state.ollamaRefresh() }
            } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .help("Refresh")
                .disabled(state.discovering || state.route == nil)
        }
        .task {
            if state.route != nil {
                await state.ollamaRefresh()
                if state.discovered == nil { await state.discover() }
            }
            if state.ollamaResults == nil { await state.ollamaSearch("") }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                if state.ollama?.pulls.contains(where: { $0.state == .running }) == true { await state.ollamaRefresh() }
            }
        }
        .confirmationDialog("Delete \(deleting ?? "") from the Spark?",
                            isPresented: Binding { deleting != nil } set: { if !$0 { deleting = nil } },
                            presenting: deleting) { name in
            Button("Delete", role: .destructive) { Task { await state.ollamaDelete(name) } }
        } message: { name in
            let models = state.recipes(forOllama: name).map(\.name)
            Text("\(models.isEmpty ? "" : "\(models.joined(separator: ", ")) will need it pulled again. ")This can't be undone.")
        }
        .sheet(isPresented: Binding(get: { installError != nil }, set: { if !$0 { installError = nil } })) {
            SudoPasswordSheet(title: "Install Ollama", button: "Install", target: state.sshTarget ?? "", error: installError) {
                await state.ollamaInstall(password: $0)
            }
        }
    }

    private var limit: Int64 { state.sparkMemoryTotal - AppState.systemReserve }

    /// With Fits in Memory on, only the tags that fit, and no model without one.
    private func filtered(_ r: Ollama.Result) -> Ollama.Result? {
        guard fitsOnly else { return r }
        var r = r
        r.tags = r.tags.filter { Ollama.fits($0.bytes, memory: state.sparkMemoryTotal, reserve: AppState.systemReserve) }
        return r.tags.isEmpty ? nil : r
    }

    private var engineRow: some View {
        HStack(spacing: 12) {
            IconTile(symbol: "magnifyingglass", tint: .brown, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.ollama?.version.map { "Ollama \($0)" } ?? (state.ollama == nil ? "Ollama" : "Ollama isn't installed"))
                    .font(.headline)
                Text(state.route == nil ? "The Spark is unreachable."
                     : state.ollama?.version != nil ? "Runs GGUF models in many sizes. Pulls go straight to the Spark."
                     : "Installs with ollama.com's installer as a system service, so it needs sudo.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if state.tfBusy {
                ProgressView().controlSize(.small)
            } else if state.ollama != nil, state.ollama?.version == nil {
                Button("Install") { Task { installError = await state.ollamaInstall() } }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.route == nil)
            }
        }
        .padding(.vertical, 2)
    }

    private func installedRow(_ name: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "shippingbox").foregroundStyle(.secondary)
            Text(name).font(.body.monospaced()).lineLimit(1).truncationMode(.middle)
            Spacer()
            if let id = state.recipeID(forOllama: name) {
                Button("Configured") { selection = .model(id) }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
            } else {
                Button("Set Up…") { selection = .model(state.addRecipe(fromOllama: name)) }
            }
            let loaded = state.recipes(forOllama: name).contains { state.phase(for: $0) == .ready || state.phase(for: $0).busy }
            Button("Delete…", role: .destructive) { deleting = name }
                .disabled(loaded || state.route == nil)
                .help(loaded ? "Stop the model first" : "Delete from the Spark")
        }
        .padding(.vertical, 2)
    }

    private func pullRow(_ p: Job) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(p.id).font(.body.monospaced()).lineLimit(1)
                if p.state == .running, let f = p.percent { ProgressView(value: f) }
                Text(p.last.isEmpty ? "Starting…" : p.last)
                    .font(.caption).foregroundStyle(p.state == .failed ? .red : .secondary).lineLimit(2)
            }
            Spacer()
            if p.state == .running {
                Button("Cancel") { Task { await state.ollamaCancel(p.id) } }
            } else {
                Button("Retry") { Task { await state.ollamaPull(p.id) } }
                Button("Dismiss") { Task { await state.ollamaDismiss(p.id) } }
            }
        }
        .padding(.vertical, 2)
    }

    private func resultRow(_ r: Ollama.Result) -> some View {
        DisclosureGroup {
            ForEach(r.tags, id: \.self) { t in
                let pulled = state.discovered?.contains(t.name) == true
                let pulling = state.ollama?.pulls.contains { $0.id == t.name && $0.state == .running } == true
                let fits = Ollama.fits(t.bytes, memory: state.sparkMemoryTotal, reserve: AppState.systemReserve)
                HStack {
                    Text(t.name).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Text(t.bytes.formatted(.byteCount(style: .file)))
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(fits ? Color.secondary : Color.red)
                        .help(fits ? "Fits in the Spark's memory" : "Too big for the Spark's memory")
                    Button(pulled ? "Pulled" : "Pull") { Task { await state.ollamaPull(t.name) } }
                        .disabled(pulled || pulling || state.ollama?.version == nil || state.route == nil)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(r.id).font(.headline)
                if !r.summary.isEmpty { Text(r.summary).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
        }
    }
}
