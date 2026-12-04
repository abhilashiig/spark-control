import Foundation

/// Pure request/response rewriting. Everything passes through untouched unless a rule applies.
enum Transform {
    /// prompt includes cached tokens; completion includes reasoning tokens (OpenAI convention).
    typealias Usage = (prompt: Int, completion: Int, cached: Int, reasoning: Int)

    static func norm(_ s: String) -> String {
        let l = s.lowercased()
        return l.hasSuffix(":latest") ? String(l.dropLast(7)) : l
    }

    /// A rule value is JSON when it parses (0.6, true, {...}), otherwise plain text.
    static func value(_ s: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed)) ?? s
    }

    static let samplingKeys = ["temperature", "top_p", "top_k", "min_p", "presence_penalty", "frequency_penalty", "repetition_penalty"]

    /// Applies the recipe's rules and model rewrite. Returns the top-level keys it changed.
    @discardableResult
    static func apply(_ body: inout [String: Any], recipe: Recipe, path: String, streamUsage: Bool) -> Set<String> {
        var changed = Set<String>()
        // Before the rules, so a rule can still set one of these on purpose.
        if recipe.modelSampling {
            for k in samplingKeys where body.removeValue(forKey: k) != nil { changed.insert(k) }
        }
        if path.hasSuffix("chat/completions") { changed.formUnion(thinking(&body, recipe: recipe)) }
        for rule in recipe.rules where !rule.key.isEmpty {
            switch rule.kind {
            case .remove:
                if body.removeValue(forKey: rule.key) != nil { changed.insert(rule.key) }
            case .default:
                if body[rule.key] == nil { body[rule.key] = value(rule.value); changed.insert(rule.key) }
            case .override:
                body[rule.key] = value(rule.value); changed.insert(rule.key)
            }
        }
        if !recipe.upstreamModel.isEmpty, body["model"] as? String != recipe.upstreamModel {
            body["model"] = recipe.upstreamModel
            changed.insert("model")
        }
        if streamUsage, body["stream"] as? Bool == true, path.hasSuffix("completions") {
            var options = body["stream_options"] as? [String: Any] ?? [:]
            if options["include_usage"] == nil {
                options["include_usage"] = true
                body["stream_options"] = options
                changed.insert("stream_options")
            }
        }
        return changed
    }

    /// Standard effort names, lowest first.
    static let efforts = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

    static func effortLabel(_ e: String) -> String {
        switch e { case "none": "Off"; case "xhigh": "X-High"; default: e.capitalized }
    }

    /// The thinking level a client asked for, from `reasoning_effort` (Pi) or `reasoning.effort`/`enabled`
    /// (OpenRouter's SDK, Kilo), else the model's default effort, turned into something its template accepts:
    /// a name from `effortLevels` (the nearest one at or above the ask), or `enable_thinking` for on/off models
    /// and for off where the levels have no "none". Templates raise on names they don't know, so nothing else
    /// is sent. A numeric or unknown effort is the client's own business and passes untouched.
    static func thinking(_ body: inout [String: Any], recipe: Recipe) -> Set<String> {
        guard recipe.hasReasoning else { return [] }
        let r = body["reasoning"] as? [String: Any]
        if body["reasoning_effort"] != nil, !(body["reasoning_effort"] is String) { return [] }
        let kw = body["chat_template_kwargs"] as? [String: Any]
        let asked = body["reasoning_effort"] as? String ?? r?["effort"] as? String
            ?? (r?["enabled"] as? Bool == false || kw?["enable_thinking"] as? Bool == false ? "none" : nil)
        guard let e = (asked ?? recipe.effort)?.lowercased(),
              let rank = efforts.firstIndex(of: e == "off" ? "none" : e)
        else { return [] }

        var level: String? // nil = thinking off (or on, for on/off models) through enable_thinking
        var thinks = rank > 1 // on/off models: minimal is as good as off
        if let levels = recipe.effortLevels {
            let rankOf = { efforts.firstIndex(of: $0) ?? 0 }
            let canTurnOff = !recipe.ids.contains("gpt-oss")
            if levels.contains(efforts[rank]) { level = efforts[rank] }
            else if rank == 0 && canTurnOff { level = nil }
            else { level = levels.first { rankOf($0) >= rank } ?? levels.last }
            thinks = level != nil
        }

        var changed = Set<String>()
        if let level {
            if body["reasoning_effort"] as? String != level { body["reasoning_effort"] = level; changed.insert("reasoning_effort") }
            return changed
        }
        if body.removeValue(forKey: "reasoning_effort") != nil { changed.insert("reasoning_effort") }
        var kwargs = body["chat_template_kwargs"] as? [String: Any] ?? [:]
        if kwargs["enable_thinking"] == nil { // the client's own switch wins
            kwargs["enable_thinking"] = thinks
            body["chat_template_kwargs"] = kwargs
            changed.insert("chat_template_kwargs")
        }
        return changed
    }

    /// What a forwarded body asks of thinking: Off/On, an effort level, or nil when it leaves the model's default.
    static func thinkingLabel(_ body: [String: Any]?) -> String? {
        let on = (body?["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool
        if on == false { return "Off" }
        switch body?["reasoning_effort"] {
        case let e as String: return effortLabel(e)
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
        default: return on == true ? "On" : nil
        }
    }

    /// JSONSerialization prints 0.7 as 0.69999999999999996. Swap floats for decimals of their
    /// shortest form so rewritten bodies keep the client's exact numbers.
    static func serialize(_ obj: Any) -> Data? {
        func clean(_ v: Any) -> Any {
            switch v {
            case let d as [String: Any]: return d.mapValues(clean)
            case let a as [Any]: return a.map(clean)
            case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID() && CFNumberIsFloatType(n):
                return NSDecimalNumber(string: "\(n.doubleValue)")
            default: return v
            }
        }
        return try? JSONSerialization.data(withJSONObject: clean(obj), options: [.withoutEscapingSlashes, .fragmentsAllowed])
    }

    /// Rebuilds a request body keeping the client's original bytes for every top-level field
    /// that wasn't changed. Re-serializing the whole body reorders keys inside `tools` and
    /// `messages`, which changes the rendered prompt and kills the backend's prefix cache.
    static func rebuild(_ original: Data, _ new: [String: Any], changed: Set<String>) -> Data? {
        let bytes = [UInt8](original)
        guard let members = topLevelMembers(bytes) else { return nil }
        func field(_ key: String, _ value: Data) -> Data? { serialize(key).map { $0 + Data(":".utf8) + value } }
        var parts: [Data] = []
        for m in members {
            if !changed.contains(m.key) {
                guard let f = field(m.key, Data(bytes[m.value])) else { return nil }
                parts.append(f)
            } else if let v = new[m.key] { // nil = removed by a rule
                guard let d = serialize(v), let f = field(m.key, d) else { return nil }
                parts.append(f)
            }
        }
        for key in changed.subtracting(members.map(\.key)).sorted() {
            if let v = new[key], let d = serialize(v), let f = field(key, d) { parts.append(f) }
        }
        return Data("{".utf8) + Data(parts.joined(separator: Data(",".utf8))) + Data("}".utf8)
    }

    /// Byte ranges of a JSON object's top-level values, in order. nil if it isn't a well-formed object.
    static func topLevelMembers(_ b: [UInt8]) -> [(key: String, value: Range<Int>)]? {
        var i = 0
        func isSpace(_ c: UInt8) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 }
        func skipSpace() { while i < b.count, isSpace(b[i]) { i += 1 } }
        func skipString() -> Bool { // i is at the opening quote
            i += 1
            while i < b.count {
                if b[i] == 92 { i += 2; continue } // backslash escape
                if b[i] == 34 { i += 1; return true }
                i += 1
            }
            return false
        }
        skipSpace()
        guard i < b.count, b[i] == 123 else { return nil }
        i += 1
        var out: [(key: String, value: Range<Int>)] = []
        while true {
            skipSpace()
            guard i < b.count else { return nil }
            if b[i] == 125 { return out }
            if !out.isEmpty {
                guard b[i] == 44 else { return nil }
                i += 1
                skipSpace()
            }
            guard i < b.count, b[i] == 34 else { return nil }
            let keyStart = i
            guard skipString(),
                  let key = (try? JSONSerialization.jsonObject(with: Data(b[keyStart..<i]), options: .fragmentsAllowed)) as? String
            else { return nil }
            skipSpace()
            guard i < b.count, b[i] == 58 else { return nil }
            i += 1
            skipSpace()
            let start = i
            var depth = 0
            while i < b.count {
                let c = b[i]
                if c == 34 { guard skipString() else { return nil }; continue }
                if c == 123 || c == 91 { depth += 1 }
                else if c == 125 || c == 93 { if depth == 0 { break }; depth -= 1 }
                else if c == 44, depth == 0 { break }
                i += 1
            }
            var end = i
            while end > start, isSpace(b[end - 1]) { end -= 1 }
            guard end > start else { return nil }
            out.append((key, start..<end))
        }
    }

    /// Long text in pieces of at most `size` characters, cut after a newline where one is near, so each piece fits
    /// in one SwiftUI Text (a single Text of a megabyte draws nothing yet still takes its full height).
    static func chunks(_ s: String, size: Int = 4000) -> [Substring] {
        var out: [Substring] = [], rest = s[...]
        while rest.count > size {
            let window = rest.prefix(size)
            let end = window.lastIndex(of: "\n").map { rest.index(after: $0) } ?? window.endIndex
            out.append(rest[..<end])
            rest = rest[end...]
        }
        if !rest.isEmpty || out.isEmpty { out.append(rest) }
        return out
    }

    /// The conversation in a request body, in order: OpenAI chat, Anthropic messages and Responses `input`.
    static func messages(_ body: [String: Any]) -> [(role: String, text: String)] {
        var out: [(role: String, text: String)] = []
        for key in ["system", "instructions"] {
            if let s = body[key] { let t = text(s); if !t.isEmpty { out.append(("system", t)) } }
        }
        if let s = body["input"] as? String { out.append(("user", s)) }
        for m in (body["messages"] ?? body["input"]) as? [[String: Any]] ?? [] {
            let calls = (m["tool_calls"] as? [Any] ?? []).map { text(($0 as? [String: Any])?["function"] ?? $0) }
            let t = ([text(m["content"] ?? m["output"] ?? (m["name"] != nil ? m : ""))] + calls).filter { !$0.isEmpty }
            let type = m["type"] as? String ?? ""
            out.append((m["role"] as? String ?? (type.hasSuffix("output") ? "tool" : "assistant"), t.joined(separator: "\n\n")))
        }
        return out
    }

    /// Readable text of a content value: plain text, parts, tool calls as `→ name(args)`, other parts as `[type]`.
    static func text(_ v: Any) -> String {
        switch v {
        case let s as String: return s
        case let a as [Any]: return a.map(text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        case let d as [String: Any]:
            if let t = d["text"] as? String { return t }
            if let name = d["name"] as? String {
                let args = d["arguments"] ?? d["input"] ?? ""
                let s = args as? String ?? serialize(args).map { String(decoding: $0, as: UTF8.self) } ?? ""
                return "→ \(name)(\(s))"
            }
            if let c = d["content"] ?? d["output"] { return text(c) }
            return "[\(d["type"] as? String ?? "part")]"
        default: return ""
        }
    }

    /// A model's chat-title reply, minus any thinking, quotes, markdown and "Title:" prefix.
    static func chatTitle(_ raw: String) -> String? {
        var t = raw
        if let end = t.range(of: "</think>") { t = String(t[end.upperBound...]) }
        let junk = CharacterSet(charactersIn: "\"'`*#.").union(.whitespaces)
        t = (t.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines).first ?? "").trimmingCharacters(in: junk)
        if t.lowercased().hasPrefix("title:") { t = String(t.dropFirst(6)).trimmingCharacters(in: junk) }
        return t.isEmpty ? nil : String(t.prefix(60))
    }

    /// Server-reported timing breakdown from an inference engine's response payload
    /// (vLLM `metrics`, TensorFold `tensorfold`, Ollama/llama.cpp `timings`, SGLang `meta_info`, or Ollama native ns fields).
    struct EngineMetrics: Equatable {
        /// Engine-measured TTFT (vLLM/TensorFold/SGLang) or pure prompt eval time (Ollama/llama.cpp), in seconds.
        var ttft: Double?
        /// Engine-measured pure prefill duration when reported separately from TTFT (e.g. TensorFold `prefill_seconds`).
        var prefillTime: Double?
        /// Engine-measured pure decode duration, in seconds.
        var decodeTime: Double?
        /// Engine-measured scheduler queue wait, in seconds (vLLM `queue_time_ms`, SGLang `queue_time`).
        var queueTime: Double?
        /// Engine-computed prefill speed (tok/s) when directly reported (e.g. Ollama/llama.cpp `prompt_per_second`).
        var prefillTPS: Double?
        /// Engine-computed decode speed (tok/s) when directly reported (e.g. TensorFold `tokens_per_second`, Ollama/llama.cpp `predicted_per_second`, vLLM `mean_itl_ms` fallback).
        var decodeTPS: Double?
        /// Cached prompt tokens from timings (e.g. llama.cpp `cache_n`, SGLang `cached_tokens`) when `usage` omitted them.
        var cachedTokens: Int?

        var hasTimings: Bool { ttft != nil || prefillTime != nil || decodeTime != nil || prefillTPS != nil || decodeTPS != nil }
    }

    static func usage(_ obj: [String: Any]) -> Usage? {
        let u = (obj["usage"] as? [String: Any])
            ?? ((obj["response"] as? [String: Any])?["usage"] as? [String: Any])
            ?? ((obj["message"] as? [String: Any])?["usage"] as? [String: Any])
        guard let u else { return nil }
        let p = u["prompt_tokens"] as? Int ?? u["input_tokens"] as? Int
        let c = u["completion_tokens"] as? Int ?? u["output_tokens"] as? Int
        guard p != nil || c != nil else { return nil }
        let details = u["prompt_tokens_details"] as? [String: Any] ?? u["input_tokens_details"] as? [String: Any]
        let outDetails = u["completion_tokens_details"] as? [String: Any] ?? u["output_tokens_details"] as? [String: Any]
        let cached = details?["cached_tokens"] as? Int ?? u["cache_read_input_tokens"] as? Int ?? 0
        return (p ?? 0, c ?? 0, cached, outDetails?["reasoning_tokens"] as? Int ?? 0)
    }

    /// Combines split usage events (e.g. Anthropic's `message_start` input counts + `message_delta` output counts).
    static func mergeUsage(_ a: Usage?, _ b: Usage) -> Usage {
        guard let a else { return b }
        return (b.prompt > 0 ? b.prompt : a.prompt,
                b.completion > 0 ? b.completion : a.completion,
                b.cached > 0 ? b.cached : a.cached,
                b.reasoning > 0 ? b.reasoning : a.reasoning)
    }

    /// Merges non-nil engine metrics across chunks.
    static func mergeMetrics(_ a: EngineMetrics?, _ b: EngineMetrics) -> EngineMetrics {
        guard let a else { return b }
        return EngineMetrics(ttft: b.ttft ?? a.ttft,
                             prefillTime: b.prefillTime ?? a.prefillTime,
                             decodeTime: b.decodeTime ?? a.decodeTime,
                             queueTime: b.queueTime ?? a.queueTime,
                             prefillTPS: b.prefillTPS ?? a.prefillTPS,
                             decodeTPS: b.decodeTPS ?? a.decodeTPS,
                             cachedTokens: b.cachedTokens ?? a.cachedTokens)
    }

    private static func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }

    /// Reads engine-native timing metrics from a response object when present:
    /// - vLLM (`--enable-per-request-metrics`): `metrics.{time_to_first_token_ms, generation_time_ms, queue_time_ms, mean_itl_ms}`
    /// - TensorFold: `tensorfold.{time_to_first_token, prefill_seconds, seconds, tokens_per_second}`
    /// - Ollama / llama.cpp: `timings.{prompt_n, prompt_ms, prompt_per_second, predicted_n, predicted_ms, predicted_per_second, cache_n}`
    /// - SGLang: `meta_info.{queue_time, prefill_latency, e2e_latency, cached_tokens}`
    /// - Ollama native nanosecond fields: `prompt_eval_duration`, `eval_duration`
    static func engineMetrics(_ obj: [String: Any]) -> EngineMetrics? {
        // 1. vLLM per-request metrics (also inside Responses API `response.metrics`)
        let metricsObj = (obj["metrics"] as? [String: Any])
            ?? ((obj["response"] as? [String: Any])?["metrics"] as? [String: Any])
        if let m = metricsObj {
            let ttft = num(m["time_to_first_token_ms"]).flatMap { $0 > 0 ? $0 / 1000 : nil }
            let gen = num(m["generation_time_ms"]).flatMap { $0 > 0 ? $0 / 1000 : nil }
            let queue = num(m["queue_time_ms"]).flatMap { $0 >= 0 ? $0 / 1000 : nil }
            // Do not read vLLM's `tokens_per_second`: it is end-to-end (includes prefill), not decode speed.
            // Use `mean_itl_ms` only as a decode-speed fallback when `generation_time_ms` is absent.
            let itlTPS = gen == nil ? num(m["mean_itl_ms"]).flatMap { $0 > 0 ? 1000 / $0 : nil } : nil
            let out = EngineMetrics(ttft: ttft, prefillTime: nil, decodeTime: gen, queueTime: queue,
                                    prefillTPS: nil, decodeTPS: itlTPS, cachedTokens: nil)
            if out.hasTimings || out.queueTime != nil { return out }
        }

        // 2. TensorFold native `tensorfold` runtime block
        let tfObj = (obj["tensorfold"] as? [String: Any])
            ?? ((obj["response"] as? [String: Any])?["tensorfold"] as? [String: Any])
        if let tf = tfObj {
            let prefill = num(tf["prefill_seconds"]).flatMap { $0 > 0 ? $0 : nil }
            let ttft = (num(tf["time_to_first_token"]).flatMap { $0 > 0 ? $0 : nil }) ?? prefill
            let decode = num(tf["seconds"]).flatMap { $0 > 0 ? $0 : nil }
            let decodeTPS = num(tf["tokens_per_second"]).flatMap { $0 > 0 ? $0 : nil }
            let out = EngineMetrics(ttft: ttft, prefillTime: prefill, decodeTime: decode, queueTime: nil,
                                    prefillTPS: nil, decodeTPS: decodeTPS, cachedTokens: nil)
            if out.hasTimings { return out }
        }

        // 3. Ollama / llama.cpp OpenAI-compatible `timings`
        if let t = obj["timings"] as? [String: Any] {
            let pMS = num(t["prompt_ms"]).flatMap { $0 > 0 ? $0 : nil }
            let pN = num(t["prompt_n"]).flatMap { $0 > 0 ? $0 : nil }
            let pTPS = num(t["prompt_per_second"]).flatMap { $0 > 0 ? $0 : nil }
                ?? pN.flatMap { n in pMS.map { n / ($0 / 1000) } }
            let dMS = num(t["predicted_ms"]).flatMap { $0 > 0 ? $0 : nil }
            let dN = num(t["predicted_n"]).flatMap { $0 > 0 ? $0 : nil }
            let dTPS = num(t["predicted_per_second"]).flatMap { $0 > 0 ? $0 : nil }
                ?? dN.flatMap { n in dMS.map { n / ($0 / 1000) } }
            let cacheN = (t["cache_n"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let out = EngineMetrics(ttft: pMS.map { $0 / 1000 }, prefillTime: pMS.map { $0 / 1000 },
                                    decodeTime: dMS.map { $0 / 1000 }, queueTime: nil,
                                    prefillTPS: pTPS, decodeTPS: dTPS, cachedTokens: cacheN)
            if out.hasTimings { return out }
        }

        // 4. SGLang `meta_info` (top-level or inside choices[0])
        let meta = (obj["meta_info"] as? [String: Any])
            ?? ((obj["choices"] as? [[String: Any]])?.first?["meta_info"] as? [String: Any])
        if let mi = meta {
            let queue = num(mi["queue_time"]).flatMap { $0 >= 0 ? $0 : nil }
            let prefill = (num(mi["prefill_latency"]) ?? num(mi["ttft"])).flatMap { $0 > 0 ? $0 : nil }
            let e2e = num(mi["e2e_latency"]).flatMap { $0 > 0 ? $0 : nil }
            let decode: Double? = if let e2e, let prefill {
                { let d = e2e - (queue ?? 0) - prefill; return d > 0 ? d : nil }()
            } else { nil }
            let cached = (mi["cached_tokens"] as? Int).flatMap { $0 > 0 ? $0 : nil }
            let out = EngineMetrics(ttft: prefill, prefillTime: prefill, decodeTime: decode, queueTime: queue,
                                    prefillTPS: nil, decodeTPS: nil, cachedTokens: cached)
            if out.hasTimings || out.queueTime != nil { return out }
        }

        // 5. Ollama native nanosecond fields (e.g. `/api/chat` or adapters forwarding them)
        let pDur = num(obj["prompt_eval_duration"]).flatMap { $0 > 0 ? $0 / 1e9 : nil }
        let eDur = num(obj["eval_duration"]).flatMap { $0 > 0 ? $0 / 1e9 : nil }
        if pDur != nil || eDur != nil {
            let pN = num(obj["prompt_eval_count"]).flatMap { $0 > 0 ? $0 : nil }
            let eN = num(obj["eval_count"]).flatMap { $0 > 0 ? $0 : nil }
            return EngineMetrics(ttft: pDur, prefillTime: pDur, decodeTime: eDur, queueTime: nil,
                                 prefillTPS: pN.flatMap { n in pDur.map { n / $0 } },
                                 decodeTPS: eN.flatMap { n in eDur.map { n / $0 } },
                                 cachedTokens: nil)
        }

        return nil
    }

    /// Cached prompt tokens at the cache price, the rest of the prompt at the input price.
    static func cost(_ u: Usage, _ r: Recipe) -> Double {
        let cached = min(max(u.cached, 0), u.prompt)
        let raw = (Double(u.prompt - cached) * r.priceIn + Double(cached) * (r.priceCache ?? r.priceIn)
            + Double(u.completion) * r.priceOut) / 1_000_000
        return (raw * 1e10).rounded() / 1e10 // drop float noise like 2.8820000000000002e-05
    }

    /// Reads usage and any engine-native timings from a JSON response and, if asked, adds `usage.cost`.
    /// `data` is nil when the payload wasn't modified.
    static func processResponse(_ json: Data, recipe: Recipe, inject: Bool) -> (data: Data?, usage: Usage?, metrics: EngineMetrics?) {
        guard var obj = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return (nil, nil, nil) }
        var u = usage(obj)
        let m = engineMetrics(obj)
        if let c = m?.cachedTokens, c > 0, let cur = u, cur.cached == 0 {
            u = (cur.prompt, cur.completion, min(c, cur.prompt), cur.reasoning)
        }
        guard let u else { return (nil, nil, m) }
        guard inject, var dict = obj["usage"] as? [String: Any] else { return (nil, u, m) }
        dict["cost"] = cost(u, recipe)
        obj["usage"] = dict
        return (serialize(obj), u, m)
    }

    /// Reads usage from a JSON response and, if asked, adds `usage.cost`. Data is nil when unchanged.
    static func process(_ json: Data, recipe: Recipe, inject: Bool) -> (data: Data?, usage: Usage?) {
        let r = processResponse(json, recipe: recipe, inject: inject)
        return (r.data, r.usage)
    }

    private static let dataPrefix = Data("data:".utf8)
    private static let metadataKeys = [
        Data("\"usage\"".utf8), Data("\"metrics\"".utf8), Data("\"tensorfold\"".utf8),
        Data("\"timings\"".utf8), Data("\"meta_info\"".utf8), Data("\"eval_duration\"".utf8),
    ]

    /// One SSE line (including its newline). Fast-skips normal token lines without JSON parsing;
    /// parses only lines carrying usage or engine-native timing fields.
    static func inspectSSE(_ line: Data, recipe: Recipe, inject: Bool) -> (line: Data, usage: Usage?, metrics: EngineMetrics?) {
        guard line.starts(with: dataPrefix),
              metadataKeys.contains(where: { line.range(of: $0) != nil }) else { return (line, nil, nil) }
        let payload = String(decoding: line.dropFirst(dataPrefix.count), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let (data, u, m) = processResponse(Data(payload.utf8), recipe: recipe, inject: inject)
        guard let data else { return (line, u, m) }
        return (Data("data: ".utf8) + data + Data("\n".utf8), u, m)
    }

    /// One SSE line (including its newline). Only lines carrying a usage object are touched.
    static func sseLine(_ line: Data, recipe: Recipe, inject: Bool) -> (line: Data, usage: Usage?) {
        let r = inspectSSE(line, recipe: recipe, inject: inject)
        return (r.line, r.usage)
    }

    /// Classification of an SSE line for gateway timing without allocating JSON objects on the hot path.
    enum SSEChunkKind: Equatable { case token, finish, other }

    private static let doneMarker = [UInt8]("[DONE]".utf8)
    private static let choicesEmpty = [UInt8]("\"choices\":[]".utf8)
    private static let choicesEmptySpaced = [UInt8]("\"choices\": []".utf8)
    private static let tokenStringKeys: [[UInt8]] = [
        [UInt8]("\"content\"".utf8),
        [UInt8]("\"reasoning_content\"".utf8),
        [UInt8]("\"reasoning\"".utf8),
        [UInt8]("\"thinking\"".utf8),
        [UInt8]("\"partial_json\"".utf8),
    ]
    private static let textKey = [UInt8]("\"text\"".utf8)
    private static let deltaKey = [UInt8]("\"delta\"".utf8)
    private static let toolCallsKey = [UInt8]("\"tool_calls\"".utf8)
    private static let finishReasonKey = [UInt8]("\"finish_reason\"".utf8)
    private static let stopReasonKey = [UInt8]("\"stop_reason\"".utf8)
    private static let responseDoneMarker = [UInt8](".done\"".utf8)
    private static let responseCompletedMarker = [UInt8]("\"response.completed\"".utf8)
    private static let messageStopMarker = [UInt8]("\"message_stop\"".utf8)

    /// Zero-allocation byte scan of an SSE line to classify token chunks vs generation-finish chunks.
    /// Used on the hot streaming path after `firstToken` is locked in so per-chunk timing adds ~nanoseconds.
    static func sseChunkKind(_ line: Data) -> SSEChunkKind {
        guard line.starts(with: dataPrefix) else { return .other }
        return line.withUnsafeBytes { raw -> SSEChunkKind in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return .other }
            let n = raw.count
            var start = 5
            while start < n && (base[start] == 32 || base[start] == 9) { start += 1 }
            guard start < n, base[start] == 123 else { return .other } // must be JSON object '{' (skips [DONE])

            let len = n - start
            let buf = UnsafeBufferPointer(start: base.advanced(by: start), count: len)

            // Usage-only trailing chunk (`"choices":[]`) is never a token or finish step.
            if contains(buf, choicesEmpty) || contains(buf, choicesEmptySpaced) { return .other }

            // Responses API completion / Anthropic message stop.
            if contains(buf, responseCompletedMarker) || contains(buf, messageStopMarker) { return .finish }

            // Responses API `.done` summaries carry full aggregated text after generation ended — not a token delta.
            let isDoneEvent = contains(buf, responseDoneMarker)

            for key in tokenStringKeys where hasNonEmptyJSONString(buf, key: key) { return .token }
            if hasNonEmptyJSONArray(buf, key: toolCallsKey) { return .token }
            // Responses API deltas have `"delta":"..."` as a plain string; Anthropic / Completions have `"text":"..."`.
            if !isDoneEvent {
                if hasNonEmptyJSONString(buf, key: deltaKey) { return .token }
                if hasNonEmptyJSONString(buf, key: textKey) { return .token }
            }
            if hasNonEmptyJSONString(buf, key: finishReasonKey) || hasNonEmptyJSONString(buf, key: stopReasonKey) {
                return .finish
            }
            return .other
        }
    }

    private static func contains(_ hay: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        let m = needle.count
        guard m > 0, hay.count >= m else { return false }
        let limit = hay.count - m
        let first = needle[0]
        var i = 0
        while i <= limit {
            if hay[i] == first {
                var j = 1
                while j < m && hay[i + j] == needle[j] { j += 1 }
                if j == m { return true }
            }
            i += 1
        }
        return false
    }

    /// True if `hay` contains `key` followed by `:` and a non-empty JSON string (`"..."` where first char isn't `"`).
    private static func hasNonEmptyJSONString(_ hay: UnsafeBufferPointer<UInt8>, key: [UInt8]) -> Bool {
        let m = key.count
        guard hay.count > m + 3 else { return false }
        let limit = hay.count - m - 3
        let first = key[0]
        var i = 0
        while i <= limit {
            if hay[i] == first {
                var j = 1
                while j < m && hay[i + j] == key[j] { j += 1 }
                if j == m {
                    var k = i + m
                    while k < hay.count && (hay[k] == 32 || hay[k] == 9) { k += 1 }
                    if k < hay.count && hay[k] == 58 { // ':'
                        k += 1
                        while k < hay.count && (hay[k] == 32 || hay[k] == 9) { k += 1 }
                        if k + 1 < hay.count && hay[k] == 34 && hay[k + 1] != 34 { return true }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// True if `hay` contains `key` followed by `:` and a non-empty JSON array (`[...]` where first non-space isn't `]`).
    private static func hasNonEmptyJSONArray(_ hay: UnsafeBufferPointer<UInt8>, key: [UInt8]) -> Bool {
        let m = key.count
        guard hay.count > m + 3 else { return false }
        let limit = hay.count - m - 3
        let first = key[0]
        var i = 0
        while i <= limit {
            if hay[i] == first {
                var j = 1
                while j < m && hay[i + j] == key[j] { j += 1 }
                if j == m {
                    var k = i + m
                    while k < hay.count && (hay[k] == 32 || hay[k] == 9) { k += 1 }
                    if k < hay.count && hay[k] == 58 { // ':'
                        k += 1
                        while k < hay.count && (hay[k] == 32 || hay[k] == 9) { k += 1 }
                        if k < hay.count && hay[k] == 91 { // '['
                            k += 1
                            while k < hay.count && (hay[k] == 32 || hay[k] == 9) { k += 1 }
                            if k < hay.count && hay[k] != 93 { return true } // not ']'
                        }
                    }
                }
            }
            i += 1
        }
        return false
    }

    /// True for an SSE chunk that carries generated output (text, reasoning, or a tool call)
    /// across OpenAI Chat/Completions, OpenAI Responses API, and Anthropic Messages streams.
    static func isTokenChunk(_ line: Data) -> Bool {
        guard line.starts(with: dataPrefix),
              let obj = (try? JSONSerialization.jsonObject(with: line.dropFirst(dataPrefix.count))) as? [String: Any]
        else { return false }
        // OpenAI Chat / Completions
        if let choice = (obj["choices"] as? [[String: Any]])?.first {
            if let t = choice["text"] as? String, !t.isEmpty { return true }
            if let d = choice["delta"] as? [String: Any] {
                for k in ["content", "reasoning_content", "reasoning"] {
                    if let s = d[k] as? String, !s.isEmpty { return true }
                }
                if (d["tool_calls"] as? [Any])?.isEmpty == false { return true }
            }
            return false
        }
        // OpenAI Responses API (`response.*_delta`)
        if let type = obj["type"] as? String {
            if type.hasPrefix("response."), type.hasSuffix(".delta"),
               let delta = obj["delta"] as? String, !delta.isEmpty { return true }
            // Anthropic Messages (`content_block_delta`)
            if type == "content_block_delta", let d = obj["delta"] as? [String: Any] {
                for k in ["text", "thinking", "partial_json"] {
                    if let s = d[k] as? String, !s.isEmpty { return true }
                }
            }
        }
        return false
    }

    /// `…/manifests/<registry>/<namespace>/<repo>/<tag>` → the name `ollama run` uses.
    static func ollamaName(manifestPath: String) -> String? {
        guard let r = manifestPath.range(of: "/manifests/") else { return nil }
        let p = manifestPath[r.upperBound...].split(separator: "/").map(String.init)
        guard p.count == 4 else { return nil }
        if p[0] == "registry.ollama.ai" {
            return p[1] == "library" ? "\(p[2]):\(p[3])" : "\(p[1])/\(p[2]):\(p[3])"
        }
        return "\(p[0])/\(p[1])/\(p[2]):\(p[3])"
    }

    /// Which app sent a request: the header Spark Control writes into the coding tools it sets up, else the name the
    /// app gives itself in X-Title, else the product in its User-Agent without the version ("OpenAI/Python 1.40" →
    /// "OpenAI/Python", "curl/8.7.1" → "curl").
    static func client(spark: String?, title: String?, userAgent: String?) -> String {
        for v in [spark, title] {
            if let v = v?.trimmingCharacters(in: .whitespaces), !v.isEmpty { return String(v.prefix(60)) }
        }
        guard let first = userAgent?.split(separator: " ").first else { return "Unknown" }
        var parts = first.split(separator: "/")
        if parts.count > 1, let last = parts.last, last.drop(while: { $0 == "v" }).first?.isNumber == true { parts.removeLast() }
        return String(parts.joined(separator: "/").prefix(60))
    }
}
