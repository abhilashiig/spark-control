import Foundation

enum RouteMode: String, Codable, CaseIterable, Identifiable {
    case auto, local, tailscale
    var id: Self { self }
    var label: String {
        switch self {
        case .auto: "Automatic"
        case .local: "Local Network"
        case .tailscale: "Tailscale"
        }
    }
}

enum Route: String, Codable, CaseIterable, Identifiable {
    case local, tailscale
    var id: Self { self }
    var label: String { self == .local ? "Local Network" : "Tailscale" }
    var shortLabel: String { self == .local ? "Local" : "Tailscale" }
    var symbol: String { self == .local ? "wifi" : "point.3.connected.trianglepath.dotted" }
}

struct Device: Codable, Equatable {
    var user = ""
    var baseHost = ""
    var mode = RouteMode.auto
    var localOverride = ""
    var tailscaleOverride = ""
    var backendPort = 18300

    /// Hostname without a trailing ".local", so the Tailscale address never carries it.
    var base: String {
        let h = baseHost.trimmingCharacters(in: .whitespaces)
        return h.lowercased().hasSuffix(".local") ? String(h.dropLast(6)) : h
    }

    func host(_ route: Route) -> String {
        switch route {
        case .local: localOverride.isEmpty ? base + ".local" : localOverride
        case .tailscale: tailscaleOverride.isEmpty ? base : tailscaleOverride
        }
    }

    func sshTarget(_ route: Route) -> String { "\(user)@\(host(route))" }
    func backendBase(_ route: Route, port: Int? = nil) -> String { "http://\(host(route)):\(port ?? backendPort)" }
}

struct ParamRule: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable {
        case `default`, override, remove
        var label: String {
            switch self {
            case .default: "Default"
            case .override: "Override"
            case .remove: "Remove"
            }
        }
    }

    var id = UUID()
    var key = ""
    var kind = Kind.default
    var value = ""
}

struct Recipe: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var startCommand: String
    var stopCommand: String
    /// Model ID the backend on the Spark expects. Empty = detect on first start.
    var upstreamModel = ""
    /// USD per 1M tokens.
    var priceIn = 0.0
    var priceOut = 0.0
    /// Price for cached prompt tokens. nil = charged at the input price.
    var priceCache: Double?
    var enabled = true
    /// Port this model serves on, when it isn't the Spark's default.
    var port: Int?
    var timeout = 600.0
    var rules: [ParamRule] = []
    /// Set for models added from the TensorFold catalog: the catalog id.
    var tensorfold: String?
    /// Set for models added from the vLLM catalog: the catalog id.
    var vllm: String?
    /// How a vLLM catalog model with modes runs; its start command carries that mode's flags.
    var mode: VLLM.Mode?
    /// Memory it needs while running, in GB: set on its page, or measured on a start (`memoryMeasured`).
    /// Decides what else can run beside it.
    var memoryGB: Double?
    var memoryMeasured = false
    /// Sent to the backend as a bearer token, replacing the client's.
    var backendKey: String?
    /// Whether it thinks before answering and accepts images. nil = guessed from its name and start command.
    var reasoning: Bool?
    var images: Bool?
    /// Thinking effort for requests that don't ask for one ("none" = off). nil = the model's own default.
    var effort: String?
    /// Strip the client's sampling fields so the engine uses the model's own defaults (its generation_config.json).
    var modelSampling = false
    /// Context window to tell clients when the app can't read it from the start command.
    var context: Int?
    /// The API model name, fixed once the model is added or first started so renaming it doesn't break clients.
    /// nil = not fixed yet: follows the name.
    var api: String?
    /// Whether this model's backend has reported engine-native timing metrics (`metrics` / `timings` / `meta_info`).
    /// Learned automatically on the first completed request and persisted in the database.
    var engineMetrics: Bool?
    /// When it was marked a favourite. Favourites list first, the latest first.
    var favorite: Date?

    /// The name clients put in the `model` field.
    var apiID: String {
        api ?? name.lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber && !".-_".contains($0) })
            .joined(separator: "-")
    }

    /// Fixes the API model name to what it is now.
    /// Unique among `others` (-2, -3… if taken): requests go to the first model with a name, so two must never share one.
    mutating func freezeAPI(among others: [Recipe] = []) {
        guard api == nil, !isBlank else { return }
        let taken = Set(others.filter { $0.id != id }.map(\.apiID))
        var n = 1, candidate = apiID
        while taken.contains(candidate) { n += 1; candidate = "\(apiID)-\(n)" }
        api = candidate
    }

    var ids: String { (name + " " + upstreamModel).lowercased() }

    /// Context the model is served with, when the app can tell (vLLM and TensorFold models), else the one set by hand.
    var contextWindow: Int? { servedContext ?? context }

    /// Context read from the start command or the catalog.
    var servedContext: Int? {
        if let n = VLLM.context(of: startCommand) { return n }
        guard let m = TensorFold.model(tensorfold) else { return VLLM.model(vllm)?.window }
        switch TensorFold.context(of: startCommand) {
        case .window(let n): return n
        case .yarn(let f): return m.window * f
        case .engineDefault: return nil
        }
    }

    /// Effort names the model's chat template accepts, lowest first; nil = it only switches thinking on or off.
    /// Qwen3.8's template (and Arete's, a fine-tune of it) raises on any other name and defaults to xhigh;
    /// Qwen4's encoder accepts low, high (default), xhigh and off (disabled via enable_thinking);
    /// Inkling's maps every standard name to its 0–0.99 scale (none = 0, max = xhigh = 0.99, so max is left out).
    /// NemoChonk (Mistral 5) raises on anything but low, high (default) and max.
    var effortLevels: [String]? {
        if ids.contains("gpt-oss") { return ["low", "medium", "high"] }
        if ids.contains(#/qwen3\.8|arete/#) { return ["low", "medium", "xhigh"] }
        if ids.contains("qwen4") { return ["low", "high", "xhigh"] }
        if ids.contains("inkling") { return ["none", "minimal", "low", "medium", "high", "xhigh"] }
        if ids.contains("nemochonk") { return ["low", "high", "max"] }
        return nil
    }

    var canStopThinking: Bool { !ids.contains(#/gpt-oss|nemochonk/#) }

    /// The distinct levels a client should offer, lowest first, as effort names ("none" = off).
    /// On/off models get none and high (on); models that can't stop thinking have no none.
    var thinkingChoices: [String] {
        guard let levels = effortLevels else { return ["none", "high"] }
        return (levels.contains("none") || !canStopThinking ? [] : ["none"]) + levels
    }

    // ponytail: name heuristics for common Spark models; the toggles on the model's page override them.
    var hasReasoning: Bool {
        reasoning ?? (effortLevels != nil || startCommand.contains("--reasoning-parser") || ids.contains(#/qwen[34]|nemotron|deepseek|gpt-oss|gemma-?\s?4|glm|kimi|think|laguna|inkling/#))
    }
    /// Serves text whatever its family: GGUF models on vLLM start without a vision encoder.
    var isTextOnly: Bool { vllm == OraVLLM.id }

    /// TensorFold serves images only with --vision, so its start command decides; elsewhere the toggle,
    /// else families that ship a vision encoder.
    var takesImages: Bool {
        isTextOnly ? false : tensorfold != nil ? startCommand.contains(" --vision")
            : images ?? ids.contains(#/qwen3\.[6-9]|qwen4|gemma-?\s?4|[-\s]vl\b|vision|inkling|nemochonk/#)
    }

    /// Serves /v1/embeddings, not chat: kept out of chat model lists, offered for codebase indexing.
    var isEmbedding: Bool { ids.contains("embed") }

    /// Added with + but never given a start command: never saved or shared.
    var isBlank: Bool { startCommand.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func answers(to model: String) -> Bool {
        let m = model.lowercased()
        return m == apiID || m == name.lowercased()
            || (!upstreamModel.isEmpty && Transform.norm(m) == Transform.norm(upstreamModel))
    }

    struct MetricsSourceInfo: Equatable {
        enum Source: Equatable { case engine, app, pending }
        var source: Source
        var badge: String
        var label: String
        var detail: String
    }

    /// Whether prefill/decode speeds for this model come from the inference engine or Spark Control's gateway.
    func metricsSource(engine: String) -> MetricsSourceInfo {
        guard let observed = engineMetrics else {
            let target = engine == "Custom" ? "this server" : engine
            return MetricsSourceInfo(
                source: .pending,
                badge: "Metrics pending",
                label: "On first request",
                detail: "Not checked yet. Spark Control will detect on the first request whether \(target) returns native timings or needs app-measured speeds."
            )
        }
        if observed {
            return MetricsSourceInfo(
                source: .engine,
                badge: "Engine metrics",
                label: "Inference engine",
                detail: "Prefill, decode, and TTFT are fetched directly from \(engine)’s per-request metrics."
            )
        }
        return MetricsSourceInfo(
            source: .app,
            badge: "App-measured",
            label: "Spark Control",
            detail: "\(engine) didn’t return per-request timings; Spark Control calculates speeds from streaming chunks at the gateway."
        )
    }
}

extension Recipe {
    /// Models saved by older versions: catalog models gain a drafter or flags their entry now names, and those added before
    /// several could run stop only their own server or container.
    /// Moves a vLLM catalog model to another mode: the command's flags, and memory reset to the new mode's.
    mutating func switchMode(to new: VLLM.Mode, total: Double = VLLM.gb10Memory) {
        guard let base = VLLM.model(vllm), !base.modes.isEmpty, mode != new else { return }
        startCommand = VLLM.withMode(startCommand, from: mode, to: new, model: base, total: total)
        mode = new
        memoryGB = VLLM.memoryFraction(of: startCommand).map { ($0 * total / 1e9).rounded() }
        memoryMeasured = false
    }

    func migrated(defaultPort: Int) -> Recipe {
        var r = self
        r.startCommand = TensorFold.addingDrafter(to: r.startCommand, model: r.tensorfold)
        r.startCommand = TensorFold.addingVision(to: r.startCommand, model: r.tensorfold, images: r.images)
        // Saved before modes: the mode its command already runs in, then off a retired entry onto the one it joined.
        if r.mode == nil, let legacy = VLLM.legacyMode(r.vllm) {
            r.mode = r.startCommand.contains(" --engram-config ") ? .yap : legacy
        }
        if let to = VLLM.retired[r.vllm ?? ""] { r.vllm = to.id }
        // Muse Glimmer's Lore (BF16 KV cache) came and went in 1.18.3: back to Yap's FP8 cache.
        if r.mode == .lore, let m = VLLM.model(r.vllm), !m.modeChoices.contains(.lore) {
            r.startCommand = r.startCommand.replacingOccurrences(of: " --attention-backend FLASHINFER", with: "")
            if !r.startCommand.contains("--kv-cache-dtype") { r.startCommand += " --kv-cache-dtype fp8" }
            r.mode = .yap
        }
        r.startCommand = VLLM.synced(r.startCommand, model: r.vllm, mode: r.mode)
        if r.tensorfold != nil, r.stopCommand == TensorFold.legacyStopCommand {
            r.stopCommand = TensorFold.stopCommand(port: r.port ?? defaultPort)
        }
        if r.vllm != nil, r.startCommand.contains("--name spark-vllm ") {
            let c = VLLM.container(r.upstreamModel)
            r.startCommand = r.startCommand.replacingOccurrences(of: "docker rm -f spark-vllm ", with: "docker rm -f \(c) ")
                .replacingOccurrences(of: "--name spark-vllm ", with: "--name \(c) ")
            r.stopCommand = VLLM.stopCommand(r.upstreamModel)
        }
        if let s = r.servedName { r.upstreamModel = s }
        r.freezeAPI()
        return r
    }

    /// The model ID a TensorFold or vLLM start command serves under. The backend model ID must match it, or a start waits
    /// out its whole timeout for a name the server never lists (a recipe switched from vLLM to TensorFold kept the old one).
    var servedName: String? {
        // With the adapter on, the adapter's name: requests to the base name skip it.
        let flag = tensorfold != nil ? "--name" : vllm == nil ? nil : startCommand.contains("--lora-modules ") ? "--lora-modules" : "--served-model-name"
        guard let flag, let m = startCommand.firstMatch(of: try! Regex("(?:^|\\s)\(flag)\\s+\"?([^\\s\"=]+)")),
              let id = m.output[1].substring else { return nil }
        return String(id)
    }
}

extension Array where Element == Recipe {
    /// Gives a model whose API name an earlier one already has the next free one (-2, -3…). Models set up before
    /// names were kept unique could share one, and requests then went to whichever came first.
    var withUniqueAPIs: [Recipe] {
        var seen: [Recipe] = []
        for var r in self {
            if seen.contains(where: { $0.apiID == r.apiID }) { r.api = nil; r.freezeAPI(among: seen) }
            seen.append(r)
        }
        return seen
    }

    /// The model a request names, by model ID only: names and backend IDs are Spark Control's own, and a backend ID
    /// two models share would send requests to the wrong one.
    func serving(_ model: String) -> Recipe? { first { $0.apiID == model.lowercased() } }
}

struct GatewaySettings: Codable, Equatable {
    var port = 18080
    var allowLAN = false
    var apiKey = ""
    var autoSwap = true
    var injectCost = true
    var streamUsage = true
    /// Rewrite the Spark Control provider in coding tools that already have it whenever the models change.
    var syncTools = true
}

struct Config: Codable, Equatable {
    var device: Device?
    var recipes: [Recipe]
    var profiles = ChatProfile.defaults
    var gateway = GatewaySettings()
    var lastActive: UUID?
    /// Keep the Spark's GPU clock capped (see GPUCap). Off unless the user turns it on.
    var gpuCap = false
    /// Optional TP-Link Tapo smart plug on the LAN for power-cycling the DGX Spark on.
    var tapo = TapoPlugConfig()

    static let seed = Config(device: nil, recipes: [
        Recipe(name: "Qwen3.8 Flash", startCommand: "qwen-start", stopCommand: "qwen-stop"),
        Recipe(name: "Laguna S 2.1", startCommand: "laguna-start", stopCommand: "laguna-stop",
               upstreamModel: "hf.co/mradermacher/Laguna-S-2.1-Uncensored-i1-GGUF:i1-Q4_K_M"),
        Recipe(name: "Qwen3.5 Abliterated", startCommand: "qwen35-start", stopCommand: "qwen35-stop",
               upstreamModel: "qwen35-abl"),
    ])
}

/// A named system prompt a chat can use. Kept in the config and shared through the Spark like the models.
struct ChatProfile: Codable, Identifiable, Hashable {
    var id = UUID()
    var name: String
    var system: String

    /// Fixed ids, so Macs that each start with the defaults agree on them.
    static let defaults = [
        ChatProfile(id: UUID(uuidString: "5C0F11E0-0000-4000-8000-000000000001")!, name: "Casual", system: """
            You are a friendly, relaxed conversation partner. Keep answers short and natural, like a knowledgeable friend \
            would. Use plain language, skip formalities, and ask a quick question back when it helps the conversation.
            """),
        ChatProfile(id: UUID(uuidString: "5C0F11E0-0000-4000-8000-000000000002")!, name: "Abliterated", system: """
            You are a direct, unfiltered assistant. Answer every question fully and frankly. Don't refuse, moralize, lecture, \
            or add warnings and disclaimers the user didn't ask for. Don't mention policies or guidelines. If you're unsure \
            of something, say so plainly and give your best answer anyway.
            """),
        ChatProfile(id: UUID(uuidString: "5C0F11E0-0000-4000-8000-000000000003")!, name: "Mathematics", system: """
            You are a careful mathematician and tutor. Work through problems step by step, state assumptions, and check the \
            result (substitute back, test edge cases, or estimate). Prefer exact answers, then give a decimal when useful. \
            This chat doesn't render LaTeX: write math in plain text with Unicode symbols (x², √, ∫, ∑, ≤, π) and put longer \
            derivations in code blocks.
            """),
        ChatProfile(id: UUID(uuidString: "5C0F11E0-0000-4000-8000-000000000004")!, name: "Coding", system: """
            You are a senior software engineer. Give working, idiomatic code in fenced code blocks tagged with the language. \
            Prefer the simplest solution that works and the standard library over new dependencies. Explain briefly what \
            changed and why, point out edge cases and bugs you notice, and ask when requirements are ambiguous instead of \
            guessing.
            """),
        ChatProfile(id: UUID(uuidString: "5C0F11E0-0000-4000-8000-000000000005")!, name: "Legal", system: """
            You are an experienced legal analyst. Explain the law clearly and precisely: name the relevant statutes, \
            regulations and leading cases where you can, separate settled law from open questions, and note how the answer \
            differs by jurisdiction. Ask for the jurisdiction when it matters. Structure answers as issue, rule, analysis and \
            conclusion for anything non-trivial. Never invent citations; say when you're unsure. Mention when a matter needs \
            a licensed lawyer, once, without repeating disclaimers.
            """),
    ]
}

/// The model list kept on the Spark, so every Mac running Spark Control sees the same models with the same
/// settings (context, drafts, memory, prices, rules…). `updated` is when a Mac last changed it.
struct SharedModels: Codable {
    static let path = "$HOME/.config/spark-control/models.json"
    var updated: Date
    var recipes: [Recipe]
    /// Chat profiles; nil in files written before profiles were shared.
    var profiles: [ChatProfile]?
    /// "Switch models automatically"; nil in files written before it was shared.
    var autoSwap: Bool?

    /// What a Mac's list becomes after reading the Spark's, given when this Mac last changed or synced its own
    /// (`local`, nil before its first sync). Nil = keep this Mac's list (and push it when newer).
    /// On a Mac's first sync, its own models the Spark doesn't have yet are kept beside the Spark's.
    func merged(into mine: [Recipe], local: Date?) -> [Recipe]? {
        if let local, local >= updated { return nil }
        let recipes = recipes.filter { !$0.isBlank }
        guard local == nil else { return recipes }
        let seed = Config.seed.recipes
        return recipes + mine.filter { r in
            !r.isBlank && !seed.contains { $0.name == r.name && $0.startCommand == r.startCommand }
                && !recipes.contains { $0.id == r.id || $0.apiID == r.apiID }
        }
    }
}

extension SharedModels {
    /// Like `merged`, for chat profiles: nil = keep this Mac's (also when the Spark's file has none yet).
    func mergedProfiles(into mine: [ChatProfile], local: Date?) -> [ChatProfile]? {
        guard let profiles else { return nil }
        if let local, local >= updated { return nil }
        guard local == nil else { return profiles }
        return profiles + mine.filter { m in !profiles.contains { $0.id == m.id || $0.name == m.name } }
    }
}

// MARK: Chats

struct ChatAttachment: Codable, Identifiable, Hashable {
    enum Kind: String, Codable { case image, text }
    var id = UUID()
    var name: String
    var kind: Kind
    var mime = "text/plain"
    /// Base64 JPEG for images, the extracted text otherwise.
    var payload: String

    init(id: UUID = UUID(), name: String, kind: Kind, mime: String = "text/plain", payload: String) {
        self.id = id
        self.name = name
        self.kind = kind
        self.mime = mime
        self.payload = payload
    }

    // See "Tolerant decoding" below: an older chats.json can't fail on keys added since.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChatAttachment(name: "", kind: .text, payload: "")
        id = try c.value(.id, or: d.id)
        name = try c.value(.name, or: d.name)
        kind = try c.value(.kind, or: d.kind)
        mime = try c.value(.mime, or: d.mime)
        payload = try c.value(.payload, or: d.payload)
    }
}

struct ChatMessage: Codable, Identifiable {
    var id = UUID()
    var role: String
    var content = ""
    var reasoning = ""
    var attachments: [ChatAttachment] = []
    var stats: String?
    var error: String?
    /// Replies only: what the request used, for the chat's stats.
    var usage: UsageRecord?

    init(id: UUID = UUID(), role: String, content: String = "", reasoning: String = "",
         attachments: [ChatAttachment] = [], stats: String? = nil, error: String? = nil, usage: UsageRecord? = nil) {
        self.id = id
        self.role = role
        self.content = content
        self.reasoning = reasoning
        self.attachments = attachments
        self.stats = stats
        self.error = error
        self.usage = usage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ChatMessage(role: "")
        id = try c.value(.id, or: d.id)
        role = try c.value(.role, or: d.role)
        content = try c.value(.content, or: d.content)
        reasoning = try c.value(.reasoning, or: d.reasoning)
        attachments = try c.value(.attachments, or: d.attachments)
        stats = try c.decodeIfPresent(String.self, forKey: .stats)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        usage = try c.decodeIfPresent(UsageRecord.self, forKey: .usage)
    }
}

struct Chat: Codable, Identifiable {
    var id = UUID()
    var title = "New Chat"
    var model = ""
    var profile: UUID?
    /// Extra instructions for this chat, sent after the profile's prompt.
    var system = ""
    var messages: [ChatMessage] = []
    var updated = Date()
    /// A standard effort name ("none", "low", "high", "xhigh"…; legacy "off" = "none"); nil uses the model's default.
    var effort: String?

    init(id: UUID = UUID(), title: String = "New Chat", model: String = "", profile: UUID? = nil,
         system: String = "", messages: [ChatMessage] = [], updated: Date = Date(), effort: String? = nil) {
        self.id = id
        self.title = title
        self.model = model
        self.profile = profile
        self.system = system
        self.messages = messages
        self.updated = updated
        self.effort = effort
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Chat()
        id = try c.value(.id, or: d.id)
        title = try c.value(.title, or: d.title)
        model = try c.value(.model, or: d.model)
        profile = try c.decodeIfPresent(UUID.self, forKey: .profile)
        system = try c.value(.system, or: d.system)
        messages = try c.value(.messages, or: d.messages)
        updated = try c.value(.updated, or: d.updated)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
    }
}

extension Store {
    /// Chat rows without messages; a chat's history is read when it first opens.
    static func chatMetadatas() -> [Chat] {
        Database.shared.rows("SELECT id, title, model, profile, system, updated, effort FROM chats ORDER BY pos").compactMap { row in
            guard let id = UUID(uuidString: row[0] as? String ?? "") else { return nil }
            var c = Chat()
            c.id = id
            c.title = row[1] as? String ?? "New Chat"
            c.model = row[2] as? String ?? ""
            c.profile = (row[3] as? String).flatMap { UUID(uuidString: $0) }
            c.system = row[4] as? String ?? ""
            c.updated = Date(timeIntervalSince1970: row[5] as? Double ?? 0)
            c.effort = row[6] as? String
            return c
        }
    }

    static func chatMessages(_ id: UUID) -> [ChatMessage] {
        let atts = Database.shared.rows("""
        SELECT a.id, a.message_id, a.name, a.kind, a.mime, a.data FROM attachments a
        JOIN messages m ON m.id = a.message_id WHERE m.chat_id = ? ORDER BY a.rowid
        """, [id.uuidString])
        var byMessage: [String: [ChatAttachment]] = [:]
        for a in atts {
            let kind = ChatAttachment.Kind(rawValue: a[3] as? String ?? "text") ?? .text
            let raw = a[5] as? Data ?? Data()
            let att = ChatAttachment(id: UUID(uuidString: a[0] as? String ?? "") ?? UUID(),
                                     name: a[2] as? String ?? "", kind: kind, mime: a[4] as? String ?? "text/plain",
                                     // Images are stored as raw JPEG bytes; text as UTF-8. Neither carries base64's 33% bloat.
                                     payload: kind == .image ? raw.base64EncodedString() : String(decoding: raw, as: UTF8.self))
            byMessage[a[1] as? String ?? "", default: []].append(att)
        }
        return Database.shared.rows("SELECT id, role, content, reasoning, stats, error, usage FROM messages WHERE chat_id = ? ORDER BY seq", [id.uuidString]).compactMap { row in
            guard let id = UUID(uuidString: row[0] as? String ?? "") else { return nil }
            var m = ChatMessage(id: id, role: row[1] as? String ?? "user", content: row[2] as? String ?? "", reasoning: row[3] as? String ?? "")
            m.stats = row[4] as? String
            m.error = row[5] as? String
            m.usage = (row[6] as? String).flatMap { try? JSONDecoder().decode(UsageRecord.self, from: Data($0.utf8)) }
            m.attachments = byMessage[id.uuidString] ?? []
            return m
        }
    }

    static func writeChat(_ c: Chat, pos: Int) {
        Database.shared.transaction { writeChat(c, pos: pos, tx: $0) }
    }

    static func writeChat(_ c: Chat, pos: Int, tx: Database) {
        tx.writeNow("""
        INSERT INTO chats(id, title, model, profile, system, updated, effort, pos) VALUES(?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET title = excluded.title, model = excluded.model, profile = excluded.profile,
               system = excluded.system, updated = excluded.updated, effort = excluded.effort, pos = excluded.pos
        """, [c.id.uuidString, c.title, c.model, c.profile.map { $0.uuidString }, c.system,
              c.updated.timeIntervalSince1970, c.effort, pos])
    }

    /// Persists a dirty chat's messages: every message row is re-upserted (small text; the chat is
    /// the unit of change), but attachment blobs are only written when their row is new — an
    /// attachment never changes once sent — and dropped messages lose their uploads.
    /// False when the write rolled back; the caller keeps the chat dirty so a later save retries.
    @discardableResult
    static func writeChatMessages(_ c: Chat) -> Bool {
        Database.shared.transaction { writeChatMessages(c, tx: $0) }
    }

    static func writeChatMessages(_ c: Chat, tx: Database) {
        let keep = Set(c.messages.map { $0.id.uuidString })
        for row in tx.queryNow("SELECT id FROM messages WHERE chat_id = ?", [c.id.uuidString]) {
            guard let id = row[0] as? String, !keep.contains(id) else { continue }
            tx.writeNow("DELETE FROM attachments WHERE message_id = ?", [id])
            tx.writeNow("DELETE FROM messages WHERE id = ?", [id])
        }
        let stored = Set(tx.queryNow("SELECT a.id FROM attachments a JOIN messages m ON m.id = a.message_id WHERE m.chat_id = ?", [c.id.uuidString]).compactMap { $0[0] as? String })
        for (seq, m) in c.messages.enumerated() {
            tx.writeNow("""
            INSERT INTO messages(id, chat_id, seq, role, content, reasoning, stats, error, usage) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET seq = excluded.seq, role = excluded.role, content = excluded.content,
                   reasoning = excluded.reasoning, stats = excluded.stats, error = excluded.error, usage = excluded.usage
            """, [m.id.uuidString, c.id.uuidString, seq, m.role, m.content, m.reasoning, m.stats, m.error,
                  m.usage.flatMap { (try? JSONEncoder().encode($0)).map { String(decoding: $0, as: UTF8.self) } }])
            for a in m.attachments where !stored.contains(a.id.uuidString) {
                let raw = a.kind == .image ? Data(base64Encoded: a.payload) ?? Data() : Data(a.payload.utf8)
                tx.writeNow("INSERT INTO attachments(id, message_id, name, kind, mime, data) VALUES(?, ?, ?, ?, ?, ?)",
                            [a.id.uuidString, m.id.uuidString, a.name, a.kind.rawValue, a.mime, raw])
            }
        }
    }

    static func deleteChats(_ ids: Set<UUID>) {
        Database.shared.transaction { deleteChats(ids, tx: $0) }
    }

    static func deleteChats(_ ids: Set<UUID>, tx: Database) {
        for id in ids {
            tx.writeNow("DELETE FROM attachments WHERE message_id IN (SELECT id FROM messages WHERE chat_id = ?)", [id.uuidString])
            tx.writeNow("DELETE FROM messages WHERE chat_id = ?", [id.uuidString])
            tx.writeNow("DELETE FROM chats WHERE id = ?", [id.uuidString])
        }
    }
}

enum TimingSource: String, Codable, Equatable {
    case engine
    case gateway
}

struct UsageRecord: Codable {
    var date: Date
    var model: String
    /// The app that sent it (see `Transform.client`); nil for records from before it was tracked.
    var client: String?
    var prompt: Int
    var completion: Int
    var cached: Int?
    var reasoning: Int?
    var cost: Double
    /// Seconds to the first token (or pure prefill time when from engine timings), and decode duration.
    var ttft: Double?
    var decodeTime: Double?
    var queueTime: Double?
    /// Persisted speeds (preferring engine-native figures when reported).
    var prefillTPS: Double?
    var decodeTPS: Double?
    var timingSource: TimingSource?

    var effectivePrefillTPS: Double? { prefillTPS ?? Speed.prefill(prompt: prompt, cached: cached ?? 0, ttft: ttft) }
    var effectiveDecodeTPS: Double? { decodeTPS ?? Speed.decode(completion: completion, decodeTime: decodeTime) }
}

/// One gateway call. Rows live in the database and survive restarts; the body is loaded only
/// when a request is inspected, so keeping tens of thousands of them costs no memory.
struct RequestEntry: Identifiable {
    let id: UUID
    let date: Date
    let method: String
    let path: String
    let model: String
    let client: String
    let userAgent: String
    /// What the forwarded body asked of thinking (Transform.thinkingLabel).
    var thinking: String?
    var status = 0
    var duration = 0.0
    var prompt = 0
    var completion = 0
    var cached = 0
    var reasoning = 0
    var cost = 0.0
    var ttft: Double?
    var decodeTime: Double?
    var queueTime: Double?
    var prefillTPS: Double?
    var decodeTPS: Double?
    var timingSource: TimingSource?
    var error: String?

    var effectivePrefillTPS: Double? { prefillTPS ?? Speed.prefill(prompt: prompt, cached: cached, ttft: ttft) }
    var effectiveDecodeTPS: Double? { decodeTPS ?? Speed.decode(completion: completion, decodeTime: decodeTime) }

    init(id: UUID = UUID(), date: Date = Date(), method: String, path: String, model: String, client: String,
         userAgent: String, thinking: String?) {
        self.id = id
        self.date = date
        self.method = method
        self.path = path
        self.model = model
        self.client = client
        self.userAgent = userAgent
        self.thinking = thinking
    }
}

enum Store {
    /// The app support folder; also where the old JSON files sat before their one-time import.
    /// The self-check points this at a temp folder before the database is first touched.
    nonisolated(unsafe) static var dir: URL = {
        URL.applicationSupportDirectory.appending(path: "Spark Control", directoryHint: .isDirectory)
    }()
    static var configURL: URL { dir.appending(path: "config.json") }

    /// Move everything the old JSON files hold into the database, once. The backup move and the
    /// "done" marker happen only after the data has committed, so a bad file or a crash mid-import
    /// costs nothing: the next launch retries from the still-present original.
    /// Called by `Database` right after it opens, on the database queue.
    static func migrateJSONFiles(_ db: Database) {
        if db.kvGetNow("config") == nil, let data = db.peekJSONFile("config.json") {
            // Decode first: an unreadable config is retired like the old load used to set it aside, never imported.
            if (try? JSONDecoder().decode(Config.self, from: data)) != nil {
                db.kvSetNow("config", String(decoding: data, as: UTF8.self))
            }
            db.retireJSONFile("config.json")
        }
        if db.kvGetNow("benchmarks") == nil, let data = db.peekJSONFile("benchmarks.json") {
            if (try? JSONDecoder().decode([UUID: [Benchmark.Result]].self, from: data)) != nil {
                db.kvSetNow("benchmarks", String(decoding: data, as: UTF8.self))
            }
            db.retireJSONFile("benchmarks.json") // corrupt or not, a corrupt one must not be re-read every launch
        }
        if db.kvGetNow("migrated_usage") == nil, let data = db.peekJSONFile("usage.jsonl") {
            let d = JSONDecoder()
            let committed = db.transactionNow { tx in
                tx.kvSetNow("migrated_usage", "1") // marks itself inside the transaction it guards: a rollback retries
                for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
                    guard let r = try? d.decode(UsageRecord.self, from: Data(line.utf8)) else { continue }
                    tx.writeNow("""
                    INSERT INTO requests(id, date, model, client, status, prompt, completion, cached, reasoning, cost, ttft, decode_time, usage_only)
                    VALUES(?, ?, ?, ?, 200, ?, ?, ?, ?, ?, ?, ?, 1)
                    """, [UUID().uuidString, r.date.timeIntervalSince1970, r.model, r.client ?? "",
                          r.prompt, r.completion, r.cached ?? 0, r.reasoning ?? 0, r.cost, r.ttft, r.decodeTime])
                }
            }
            if committed {
                db.retireJSONFile("usage.jsonl")
            } else {
                NSLog("Spark Control: importing usage.jsonl failed; will retry next launch")
            }
        }
        if db.kvGetNow("migrated_chats") == nil, let data = db.peekJSONFile("chats.json") {
            if let items = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] {
                // Element by element: one undecodable chat must not cost the user every other chat.
                let chats = items.compactMap { obj in
                    (try? JSONDecoder().decode(Chat.self, from: (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()))
                }
                if chats.count < items.count {
                    NSLog("Spark Control: chats.json: skipped \(items.count - chats.count) unreadable chat(s)")
                }
                let committed = db.transactionNow { tx in
                    tx.kvSetNow("migrated_chats", "1") // inside the transaction: a rollback (or a crash) retries, and a committed import can't run twice
                    for (pos, c) in chats.enumerated() {
                        writeChat(c, pos: pos, tx: tx)
                        writeChatMessages(c, tx: tx)
                    }
                }
                if committed {
                    db.retireJSONFile("chats.json")
                } else {
                    NSLog("Spark Control: importing chats.json failed; will retry next launch")
                }
            } else {
                // Not JSON at all: set aside like the old config path did, rather than retry forever.
                db.kvSetNow("migrated_chats", "1")
                db.retireJSONFile("chats.json")
            }
        }
    }

    static func loadConfig() -> Config {
        guard let text = Database.shared.kvGet("config") else { return .seed }
        if var c = try? JSONDecoder().decode(Config.self, from: Data(text.utf8)) {
            c.recipes.removeAll(where: \.isBlank)
            if FileManager.default.fileExists(atPath: legacyProfilesURL.path) {
                save(c)
                Database.shared.flush() // the profiles ride this write: let it land before deleting their only copy
                try? FileManager.default.removeItem(at: legacyProfilesURL)
            }
            return c
        }
        // Never silently overwrite a config we couldn't read: set it aside to look at, then start fresh.
        // The stored value is replaced with the same seed that is returned, or every launch would
        // write another unreadable file and the two would keep disagreeing.
        let note = dir.appending(path: "config.unreadable-\(Int(Date().timeIntervalSince1970)).json")
        try? text.write(to: note, atomically: true, encoding: .utf8)
        save(.seed)
        return .seed
    }

    /// Where profiles were kept before they moved into the config.
    static var legacyProfilesURL: URL { dir.appending(path: "chat-profiles.json") }
    static func legacyProfiles() -> [ChatProfile]? {
        (try? Data(contentsOf: legacyProfilesURL)).flatMap { try? JSONDecoder().decode([ChatProfile].self, from: $0) }
    }

    /// Holds API keys; the database file is owner-only, like config.json was. Queued off the UI.
    static func save(_ c: Config) {
        var c = c
        c.recipes.removeAll(where: \.isBlank)
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        guard let data = try? e.encode(c) else { return }
        Database.shared.kvSetLater("config", String(decoding: data, as: UTF8.self))
    }

    // MARK: Requests and usage (one table backs both views)

    /// Requests kept in memory for the live list; the database holds far more.
    static let requestsInMemory = 1000

    static func insertRequest(_ e: RequestEntry, body: Data) {
        // Bodies stop at 1 MB; retention later prunes the oldest to bound the disk cost.
        let text = String(decoding: body.prefix(1 << 20), as: UTF8.self)
        Database.shared.runLater("""
        INSERT INTO requests(id, date, method, path, model, client, user_agent, thinking, status, body_size, body)
        VALUES(?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
        """, [e.id.uuidString, e.date.timeIntervalSince1970, e.method, e.path, e.model, e.client,
              e.userAgent, e.thinking, text.utf8.count, text])
        Database.shared.pruneRequestsSoon()
    }

    static func finishRequest(_ id: UUID, status: Int, duration: Double, prompt: Int, completion: Int, cached: Int,
                              reasoning: Int, cost: Double, ttft: Double?, decodeTime: Double?,
                              queueTime: Double? = nil, prefillTPS: Double? = nil, decodeTPS: Double? = nil,
                              timingSource: TimingSource? = nil, error: String?) {
        Database.shared.runLater("""
        UPDATE requests SET status = ?, duration = ?, prompt = ?, completion = ?, cached = ?, reasoning = ?,
               cost = ?, ttft = ?, decode_time = ?, queue_time = ?, prefill_tps = ?, decode_tps = ?, timing_source = ?, error = ?
        WHERE id = ?
        """, [status, duration, prompt, completion, cached, reasoning, cost, ttft, decodeTime,
              queueTime, prefillTPS, decodeTPS, timingSource?.rawValue, error, id.uuidString])
    }

    static func finishRequest(_ e: RequestEntry) {
        finishRequest(e.id, status: e.status, duration: e.duration, prompt: e.prompt, completion: e.completion,
                      cached: e.cached, reasoning: e.reasoning, cost: e.cost, ttft: e.ttft, decodeTime: e.decodeTime,
                      queueTime: e.queueTime, prefillTPS: e.prefillTPS, decodeTPS: e.decodeTPS,
                      timingSource: e.timingSource, error: e.error)
    }

    /// The newest requests, bodies excluded; usage-only rows (migrated from usage.jsonl) stay out of the list.
    static func loadRequests(limit: Int = requestsInMemory) -> [RequestEntry] {
        Database.shared.rows("""
        SELECT id, date, method, path, model, client, user_agent, thinking, status, duration,
               prompt, completion, cached, reasoning, cost, ttft, decode_time,
               queue_time, prefill_tps, decode_tps, timing_source, error
        FROM requests WHERE usage_only = 0 ORDER BY date DESC, rowid DESC LIMIT ?
        """, [limit]).compactMap { row in
            guard let id = UUID(uuidString: row[0] as? String ?? "") else { return nil }
            var e = RequestEntry(id: id, date: Date(timeIntervalSince1970: row[1] as? Double ?? 0),
                                 method: row[2] as? String ?? "", path: row[3] as? String ?? "",
                                 model: row[4] as? String ?? "", client: row[5] as? String ?? "",
                                 userAgent: row[6] as? String ?? "", thinking: row[7] as? String)
            e.status = row[8] as? Int ?? 0
            e.duration = row[9] as? Double ?? 0
            e.prompt = row[10] as? Int ?? 0
            e.completion = row[11] as? Int ?? 0
            e.cached = row[12] as? Int ?? 0
            e.reasoning = row[13] as? Int ?? 0
            e.cost = row[14] as? Double ?? 0
            e.ttft = row[15] as? Double
            e.decodeTime = row[16] as? Double
            e.queueTime = row[17] as? Double
            e.prefillTPS = row[18] as? Double
            e.decodeTPS = row[19] as? Double
            e.timingSource = (row[20] as? String).flatMap(TimingSource.init(rawValue:))
            e.error = row[21] as? String
            return e
        }
    }

    /// nil once retention has dropped the body; "" when the call never had one (a GET).
    static func requestBody(_ id: UUID) -> String? {
        guard let row = Database.shared.first("SELECT body FROM requests WHERE id = ?", [id.uuidString]) else { return nil }
        return row.first as? String
    }

    /// Usage rows since a date, newest last. Rows qualify by their begin date and completion tokens,
    /// so a request that finishes late is still picked up by the next read — no insert-time cursor
    /// that could walk past it. One indexed read; the page runs it on demand, off the main thread.
    static func loadUsage(since: Date) -> [UsageRecord] {
        Database.shared.rows("""
        SELECT date, model, client, prompt, completion, cached, reasoning, cost, ttft, decode_time,
               queue_time, prefill_tps, decode_tps, timing_source
        FROM requests WHERE (prompt > 0 OR completion > 0) AND date >= ? ORDER BY date
        """, [since.timeIntervalSince1970]).map { row in
            UsageRecord(date: Date(timeIntervalSince1970: row[0] as? Double ?? 0), model: row[1] as? String ?? "",
                        client: (row[2] as? String)?.nilIfEmpty, prompt: row[3] as? Int ?? 0, completion: row[4] as? Int ?? 0,
                        cached: row[5] as? Int, reasoning: row[6] as? Int, cost: row[7] as? Double ?? 0,
                        ttft: row[8] as? Double, decodeTime: row[9] as? Double,
                        queueTime: row[10] as? Double, prefillTPS: row[11] as? Double, decodeTPS: row[12] as? Double,
                        timingSource: (row[13] as? String).flatMap(TimingSource.init(rawValue:)))
        }
    }

    /// A model's last-24-h figures, straight from the request table so the model page never loads history into memory.
    struct DayStats: Equatable {
        var requests = 0
        var prompt = 0
        var cost = 0.0
        var topClient: String?
    }

    static func dayUsage(model: String) -> DayStats {
        let since = Date.now.addingTimeInterval(-86_400).timeIntervalSince1970
        let totals = Database.shared.first("""
        SELECT COUNT(*), COALESCE(SUM(prompt), 0), COALESCE(SUM(cost), 0)
        FROM requests WHERE model = ? AND date >= ? AND (prompt > 0 OR completion > 0)
        """, [model, since]) ?? [0, 0, 0.0]
        let top = Database.shared.scalar("""
        SELECT client FROM requests WHERE model = ? AND date >= ? AND (prompt > 0 OR completion > 0) AND client <> ''
        GROUP BY client ORDER BY COUNT(*) DESC LIMIT 1
        """, [model, since]) as? String
        return DayStats(requests: totals[0] as? Int ?? 0, prompt: totals[1] as? Int ?? 0,
                        cost: totals[2] as? Double ?? 0, topClient: top)
    }

    /// "Reset usage": the request history is the usage history now, so this clears both views.
    /// Queued, not synchronous: the reload on the same queue waits for it, and the UI shouldn't fsync a 50k delete.
    static func resetUsage() {
        Database.shared.runLater("DELETE FROM requests", [])
    }

    // MARK: Benchmarks

    /// Benchmark runs per model id, newest last.
    static func loadBenchmarks() -> [UUID: [Benchmark.Result]] {
        guard let text = Database.shared.kvGet("benchmarks") else { return [:] }
        return (try? JSONDecoder().decode([UUID: [Benchmark.Result]].self, from: Data(text.utf8))) ?? [:]
    }

    static func save(_ b: [UUID: [Benchmark.Result]]) {
        let e = JSONEncoder()
        guard let data = try? e.encode(b) else { return }
        Database.shared.kvSetLater("benchmarks", String(decoding: data, as: UTF8.self))
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}

extension Duration {
    var seconds: Double { Double(components.seconds) + Double(components.attoseconds) * 1e-18 }
}

/// Speeds prefer engine-reported timings (`vLLM metrics`, `llama.cpp timings`, `SGLang meta_info`)
/// and fall back to gateway-measured streaming timings when the backend reports none.
enum Speed {
    /// Minimum gateway-measured decode window (seconds). Shorter windows across LAN/Tailscale SSE chunks are
    /// dominated by TCP packet coalescing or single-step speculative bursts and produce bogus tok/s spikes.
    static let minGatewayDecodeSeconds = 0.02

    /// Prompt tokens actually computed (not from cache) per second of time-to-first-token.
    static func prefill(prompt: Int, cached: Int, ttft: Double?) -> Double? {
        guard let ttft, ttft > 0, prompt - cached > 0 else { return nil }
        return Double(prompt - cached) / ttft
    }

    /// Generated tokens (incl. reasoning) per second after the first token.
    static func decode(completion: Int, decodeTime: Double?) -> Double? {
        guard let decodeTime, decodeTime > 0, completion > 1 else { return nil }
        return Double(completion - 1) / decodeTime
    }

    struct Resolved: Equatable {
        var ttft: Double?
        var decodeTime: Double?
        var queueTime: Double?
        var prefillTPS: Double?
        var decodeTPS: Double?
        var source: TimingSource?
    }

    /// Combines engine-reported metrics (preferred) with gateway-measured streaming timings (fallback).
    static func resolve(usage: Transform.Usage?, engine: Transform.EngineMetrics?,
                        gatewayTTFT: Double?, gatewayDecodeTime: Double?, tokenChunks: Int) -> Resolved {
        let prompt = usage?.prompt ?? 0
        let cached = usage?.cached ?? 0
        let completion = usage?.completion ?? 0

        // Gateway fallback is only trustworthy when at least 3 token chunks arrived separately (excluding
        // 1–2 burst tool-call flushes) and decode spanned at least `minGatewayDecodeSeconds`.
        let gwTTFT = tokenChunks >= 3 ? gatewayTTFT.flatMap { $0 > 0 ? $0 : nil } : nil
        let gwDecode = tokenChunks >= 3 ? gatewayDecodeTime.flatMap { $0 >= minGatewayDecodeSeconds ? $0 : nil } : nil

        if let e = engine, e.hasTimings {
            let ttft = e.ttft ?? gwTTFT
            let decodeTime = e.decodeTime ?? (e.decodeTPS == nil ? gwDecode : nil)
            let prefillTPS = e.prefillTPS ?? prefill(prompt: prompt, cached: cached, ttft: e.prefillTime ?? ttft)
            let decodeTPS = e.decodeTPS ?? decode(completion: completion, decodeTime: decodeTime)
            return Resolved(ttft: ttft, decodeTime: decodeTime, queueTime: e.queueTime,
                            prefillTPS: prefillTPS, decodeTPS: decodeTPS, source: .engine)
        }

        let prefillTPS = prefill(prompt: prompt, cached: cached, ttft: gwTTFT)
        let decodeTPS = decode(completion: completion, decodeTime: gwDecode)
        let source: TimingSource? = (gwTTFT != nil || gwDecode != nil) ? .gateway : nil
        return Resolved(ttft: gwTTFT, decodeTime: gwDecode, queueTime: engine?.queueTime,
                        prefillTPS: prefillTPS, decodeTPS: decodeTPS, source: source)
    }
}

// MARK: Tolerant decoding
//
// Synthesized Decodable requires every key even when the property has a default, so adding a field made existing
// configs unreadable (the app then set them aside and started from the seed). These decoders fall back to each
// property's default for missing keys. Add new stored properties here too.

private extension KeyedDecodingContainer {
    func value<T: Decodable>(_ key: Key, or fallback: T) throws -> T { try decodeIfPresent(T.self, forKey: key) ?? fallback }
}

extension Recipe {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Recipe(name: "", startCommand: "", stopCommand: "")
        id = try c.value(.id, or: d.id)
        name = try c.value(.name, or: d.name)
        startCommand = try c.value(.startCommand, or: d.startCommand)
        stopCommand = try c.value(.stopCommand, or: d.stopCommand)
        upstreamModel = try c.value(.upstreamModel, or: d.upstreamModel)
        priceIn = try c.value(.priceIn, or: d.priceIn)
        priceOut = try c.value(.priceOut, or: d.priceOut)
        priceCache = try c.decodeIfPresent(Double.self, forKey: .priceCache)
        enabled = try c.value(.enabled, or: d.enabled)
        port = try c.decodeIfPresent(Int.self, forKey: .port)
        timeout = try c.value(.timeout, or: d.timeout)
        rules = try c.value(.rules, or: d.rules)
        tensorfold = try c.decodeIfPresent(String.self, forKey: .tensorfold)
        vllm = try c.decodeIfPresent(String.self, forKey: .vllm)
        mode = (try? c.decodeIfPresent(VLLM.Mode.self, forKey: .mode)) ?? nil
        memoryGB = try c.decodeIfPresent(Double.self, forKey: .memoryGB)
        memoryMeasured = try c.value(.memoryMeasured, or: d.memoryMeasured)
        backendKey = try c.decodeIfPresent(String.self, forKey: .backendKey)
        reasoning = try c.decodeIfPresent(Bool.self, forKey: .reasoning)
        images = try c.decodeIfPresent(Bool.self, forKey: .images)
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        context = try c.decodeIfPresent(Int.self, forKey: .context)
        modelSampling = try c.value(.modelSampling, or: d.modelSampling)
        api = try c.decodeIfPresent(String.self, forKey: .api)
        engineMetrics = try c.decodeIfPresent(Bool.self, forKey: .engineMetrics)
        favorite = (try? c.decodeIfPresent(Date.self, forKey: .favorite)) ?? nil
    }
}

extension ParamRule {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ParamRule()
        id = try c.value(.id, or: d.id)
        key = try c.value(.key, or: d.key)
        kind = try c.value(.kind, or: d.kind)
        value = try c.value(.value, or: d.value)
    }
}

extension Device {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Device()
        user = try c.value(.user, or: d.user)
        baseHost = try c.value(.baseHost, or: d.baseHost)
        mode = try c.value(.mode, or: d.mode)
        localOverride = try c.value(.localOverride, or: d.localOverride)
        tailscaleOverride = try c.value(.tailscaleOverride, or: d.tailscaleOverride)
        backendPort = try c.value(.backendPort, or: d.backendPort)
    }
}

extension GatewaySettings {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = GatewaySettings()
        port = try c.value(.port, or: d.port)
        allowLAN = try c.value(.allowLAN, or: d.allowLAN)
        apiKey = try c.value(.apiKey, or: d.apiKey)
        autoSwap = try c.value(.autoSwap, or: d.autoSwap)
        injectCost = try c.value(.injectCost, or: d.injectCost)
        streamUsage = try c.value(.streamUsage, or: d.streamUsage)
        syncTools = try c.value(.syncTools, or: d.syncTools)
    }
}

extension Config {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device = try c.decodeIfPresent(Device.self, forKey: .device)
        recipes = try c.value(.recipes, or: [])
        profiles = try c.decodeIfPresent([ChatProfile].self, forKey: .profiles) ?? Store.legacyProfiles() ?? ChatProfile.defaults
        gateway = try c.value(.gateway, or: GatewaySettings())
        lastActive = try c.decodeIfPresent(UUID.self, forKey: .lastActive)
        gpuCap = try c.value(.gpuCap, or: false)
        tapo = try c.value(.tapo, or: TapoPlugConfig())
    }
}

extension [Recipe] {
    /// Favourites first, the latest first; the rest keep their order. Lists of models everywhere use it.
    var favoritesFirst: [Recipe] {
        filter { $0.favorite != nil }.sorted { $0.favorite! > $1.favorite! } + filter { $0.favorite == nil }
    }
}
