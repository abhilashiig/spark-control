// Self-check for request/response rewriting. Run: ./Tests/run.sh
import Foundation

func check(_ ok: Bool, _ what: String, line: Int = #line) {
    if !ok { print("FAIL line \(line): \(what)"); exit(1) }
}

let recipe = Recipe(
    name: "Qwen3.8 Flash", startCommand: "qwen-start", stopCommand: "qwen-stop",
    upstreamModel: "Qwen/Qwen3.8-Flash", priceIn: 0.5, priceOut: 2,
    rules: [
        ParamRule(key: "temperature", kind: .default, value: "0.6"),
        ParamRule(key: "max_tokens", kind: .override, value: "8192"),
        ParamRule(key: "seed", kind: .remove),
        ParamRule(key: "chat_template_kwargs", kind: .override, value: #"{"enable_thinking": false}"#),
    ]
)
let plain = Recipe(name: "x", startCommand: "", stopCommand: "", upstreamModel: "x")

// Rules + model rewrite
var body: [String: Any] = ["model": "qwen3.8-flash", "temperature": 0.9, "max_tokens": 100, "seed": 1, "top_k": 20]
check(!Transform.apply(&body, recipe: recipe, path: "/v1/chat/completions", streamUsage: true).isEmpty, "rules report a change")
check(body["model"] as? String == "Qwen/Qwen3.8-Flash", "model renamed to backend ID")
check(body["temperature"] as? Double == 0.9, "default doesn't overwrite a client value")
check(body["max_tokens"] as? Int == 8192, "override replaces")
check(body["seed"] == nil, "remove strips")
check(body["top_k"] as? Int == 20, "unknown params pass through")
check((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false, "JSON values parse")
check(body["stream_options"] == nil, "no stream options for non-streaming")
check(recipe.apiID == "qwen3.8-flash" && recipe.answers(to: "Qwen/Qwen3.8-Flash"), "api id + upstream match")

// Model's own sampling: client sampling stripped, rules still apply after
var own = plain; own.modelSampling = true; own.rules = [ParamRule(key: "presence_penalty", kind: .default, value: "1.5")]
var sampled: [String: Any] = ["model": "x", "temperature": 0.2, "top_p": 1, "presence_penalty": 0, "max_tokens": 9]
Transform.apply(&sampled, recipe: own, path: "/v1/chat/completions", streamUsage: false)
check(sampled["temperature"] == nil && sampled["top_p"] == nil && sampled["max_tokens"] as? Int == 9, "client sampling stripped")
check(sampled["presence_penalty"] as? Double == 1.5, "rules apply after stripping")

// Untouched without rules
var untouched: [String: Any] = ["model": "x", "foo": [1, 2]]
check(Transform.apply(&untouched, recipe: plain, path: "/v1/chat/completions", streamUsage: false).isEmpty, "no rules → unchanged")

// Streaming usage
var stream: [String: Any] = ["model": "x", "stream": true]
check(!Transform.apply(&stream, recipe: plain, path: "/v1/chat/completions", streamUsage: true).isEmpty, "stream usage requested")
check((stream["stream_options"] as? [String: Any])?["include_usage"] as? Bool == true, "include_usage set")
var optedOut: [String: Any] = ["model": "x", "stream": true, "stream_options": ["include_usage": false]]
check(Transform.apply(&optedOut, recipe: plain, path: "/v1/chat/completions", streamUsage: true).isEmpty, "client's choice respected")

// Thinking level → what each model's template accepts
func think(_ r: Recipe, _ b: [String: Any]) -> [String: Any] {
    var b = b; Transform.apply(&b, recipe: r, path: "/v1/chat/completions", streamUsage: false); return b
}
func kw(_ b: [String: Any]) -> Bool? { (b["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool }
let q38 = Recipe(name: "Qwen3.8 Flash", startCommand: "", stopCommand: "")
let q4 = Recipe(name: "Qwen4 35B-A3B", startCommand: "", stopCommand: "")
let onOff36 = Recipe(name: "Qwen3.6 35B", startCommand: "", stopCommand: "")
let oss = Recipe(name: "gpt-oss-120b", startCommand: "", stopCommand: "")
let ink = Recipe(name: "Inkling 2 Mini", startCommand: "", stopCommand: "")
// Qwen3.8: only low/medium/xhigh (anything else raises in its template), off through enable_thinking
let q38Off = think(q38, ["reasoning_effort": "none"])
check(q38Off["reasoning_effort"] == nil && kw(q38Off) == false, "Qwen3.8: off → enable_thinking false, effort dropped")
check(think(q38, ["reasoning_effort": "high"])["reasoning_effort"] as? String == "xhigh"
      && think(q38, ["reasoning_effort": "minimal"])["reasoning_effort"] as? String == "low"
      && think(q38, ["reasoning": ["effort": "medium"]])["reasoning_effort"] as? String == "medium"
      && think(q38, ["reasoning_effort": "max"])["reasoning_effort"] as? String == "xhigh"
      && kw(think(q38, ["reasoning_effort": "low"])) == nil, "Qwen3.8: levels mapped to low/medium/xhigh, kwargs left alone")
let q38Own = think(q38, ["reasoning_effort": "high", "chat_template_kwargs": ["enable_thinking": false]])
check(kw(q38Own) == false && q38Own["reasoning_effort"] as? String == "xhigh", "client's enable_thinking wins, effort still made valid")
// Qwen4: low/high/xhigh, off through enable_thinking
let q4Off = think(q4, ["reasoning_effort": "none"])
var q4Low = q4; q4Low.effort = "low"
let q4ClientOff = think(q4Low, ["chat_template_kwargs": ["enable_thinking": false]])
check(q4.thinkingChoices == ["none", "low", "high", "xhigh"] && q4.hasReasoning && q4.takesImages
      && q4Off["reasoning_effort"] == nil && kw(q4Off) == false
      && q4ClientOff["reasoning_effort"] == nil && kw(q4ClientOff) == false
      && think(q4, ["reasoning_effort": "minimal"])["reasoning_effort"] as? String == "low"
      && think(q4, ["reasoning_effort": "medium"])["reasoning_effort"] as? String == "high"
      && think(q4, ["reasoning_effort": "high"])["reasoning_effort"] as? String == "high"
      && think(q4, ["reasoning_effort": "max"])["reasoning_effort"] as? String == "xhigh",
      "Qwen4: levels mapped to low/high/xhigh, off via enable_thinking without conflicting default effort, reasoning + vision detected")
// On/off models
let q36Off = think(onOff36, ["reasoning_effort": "minimal"]), q36On = think(onOff36, ["reasoning": ["effort": "high"], "chat_template_kwargs": ["foo": 1]])
check(kw(q36Off) == false && q36Off["reasoning_effort"] == nil && kw(q36On) == true
      && (q36On["chat_template_kwargs"] as? [String: Any])?["foo"] as? Int == 1, "on/off models: minimal = off, high = on, other kwargs kept")
// gpt-oss can't stop thinking; Inkling takes every standard name; numbers and unknown names pass untouched
check(think(oss, ["reasoning_effort": "xhigh"])["reasoning_effort"] as? String == "high"
      && think(oss, ["reasoning_effort": "none"])["reasoning_effort"] as? String == "low" && kw(think(oss, ["reasoning_effort": "none"])) == nil,
      "gpt-oss: clamped to low/medium/high, never off")
let chonk = Recipe(name: "Mistral 5 Nano", startCommand: "", stopCommand: "", upstreamModel: "mistralai/NemoChonk-Nano-95B-A7B-Preview")
check(chonk.hasReasoning && chonk.thinkingChoices == ["low", "high", "max"]
      && [("none", "low"), ("minimal", "low"), ("low", "low"), ("medium", "high"), ("high", "high"), ("xhigh", "max"), ("max", "max")]
          .allSatisfy { asked, sent in
              let b = think(chonk, ["reasoning_effort": asked])
              return b["reasoning_effort"] as? String == sent && kw(b) == nil
          }, "NemoChonk: levels mapped to low/high/max, never off")
check(think(ink, ["reasoning_effort": "minimal"])["reasoning_effort"] as? String == "minimal"
      && think(ink, ["reasoning_effort": "max"])["reasoning_effort"] as? String == "xhigh"
      && think(ink, ["reasoning_effort": "none"])["reasoning_effort"] as? String == "none"
      && think(ink, ["reasoning_effort": 0.5])["reasoning_effort"] as? Double == 0.5
      && think(q38, ["reasoning_effort": "auto"])["reasoning_effort"] as? String == "auto", "Inkling: names pass; numbers and unknowns untouched")
// The model's default effort fills in only when the request has none
var q38Low = q38; q38Low.effort = "low"
var q36Off2 = onOff36; q36Off2.effort = "none"
check(think(q38Low, [:])["reasoning_effort"] as? String == "low" && think(q38Low, ["reasoning_effort": "high"])["reasoning_effort"] as? String == "xhigh"
      && kw(think(q36Off2, [:])) == false && think(q38, [:]).isEmpty && think(Recipe(name: "x", startCommand: "", stopCommand: ""), ["reasoning_effort": "high"])["reasoning_effort"] as? String == "high",
      "default effort only when unset; no default or no reasoning → untouched")
check(Transform.thinkingLabel(q38Off) == "Off" && Transform.thinkingLabel(q36On) == "On" && Transform.thinkingLabel(think(q38, ["reasoning_effort": "high"])) == "X-High"
      && Transform.thinkingLabel(["reasoning_effort": 0.5]) == "0.5" && Transform.thinkingLabel(["reasoning_effort": "none"]) == "Off"
      && Transform.thinkingLabel([:]) == nil, "thinking label from the forwarded body")

// Request bodies read as a conversation
let chat = Transform.messages(["system": [["type": "text", "text": "Be brief."]], "messages": [
    ["role": "user", "content": [["type": "text", "text": "Hi"], ["type": "image_url", "image_url": [:]]]],
    ["role": "assistant", "content": NSNull(), "tool_calls": [["function": ["name": "ls", "arguments": "{}"]]]],
    ["role": "tool", "content": "a.txt"],
] as [[String: Any]]])
check(chat.map(\.role) == ["system", "user", "assistant", "tool"], "message roles in order")
check(chat[0].text == "Be brief." && chat[1].text == "Hi\n\n[image_url]" && chat[2].text == "→ ls({})", "message text")
let resp = Transform.messages(["instructions": "x", "input": [["type": "function_call", "name": "ls", "arguments": "{}"],
                                                             ["type": "function_call_output", "output": "a.txt"]]])
check(resp.map(\.role) == ["system", "assistant", "tool"] && resp[1].text == "→ ls({})", "Responses input items")

// Long request bodies split into drawable pieces
let big = String(repeating: "x", count: 9000) + "\n" + String(repeating: "line\n", count: 2000)
let pieces = Transform.chunks(big)
check(pieces.joined() == big && pieces.allSatisfy { $0.count <= 4000 }, "chunks keep every character, none too long")
check(pieces.dropFirst(3).allSatisfy { $0.last == "\n" }, "chunks cut after a newline when there is one")
check(Transform.chunks("") == [""], "empty text is one chunk")

// SSE cost injection
let line = Data(#"data: {"id":"1","choices":[],"usage":{"prompt_tokens":1000000,"completion_tokens":500000}}\#n"#.utf8)
let (out, usage) = Transform.sseLine(line, recipe: recipe, inject: true)
check(usage?.prompt == 1_000_000 && usage?.completion == 500_000, "usage parsed")
let obj = (try? JSONSerialization.jsonObject(with: out.dropFirst(6))) as? [String: Any]
check((obj?["usage"] as? [String: Any])?["cost"] as? Double == 1.5, "cost = 1M×$0.5 + 0.5M×$2")
let chunk = Data(#"data: {"choices":[{"delta":{"content":"hi"}}],"usage":null}\#n"#.utf8)
check(Transform.sseLine(chunk, recipe: recipe, inject: true).line == chunk, "token chunks untouched")

// Cache-read pricing: cached prompt tokens at the cache price, the rest at input
var flash = recipe; flash.priceIn = 0.15; flash.priceOut = 0.47; flash.priceCache = 0.016
let cachedLine = Data(#"data: {"choices":[],"usage":{"prompt_tokens":1000000,"completion_tokens":1000000,"prompt_tokens_details":{"cached_tokens":500000}}}\#n"#.utf8)
let (cachedOut, cachedUsage) = Transform.sseLine(cachedLine, recipe: flash, inject: true)
check(cachedUsage?.cached == 500_000, "cached tokens parsed")
let reasoningUsage = Transform.usage(["usage": ["prompt_tokens": 10, "completion_tokens": 63, "completion_tokens_details": ["reasoning_tokens": 17]]])
check(reasoningUsage?.reasoning == 17 && reasoningUsage?.completion == 63, "reasoning tokens parsed (Kilo: Out 46 + Reason 17)")
let cachedCost = (((try? JSONSerialization.jsonObject(with: cachedOut.dropFirst(6))) as? [String: Any])?["usage"] as? [String: Any])?["cost"] as? Double ?? -1
check(abs(cachedCost - (0.075 + 0.008 + 0.47)) < 1e-9, "cost = 0.5M×$0.15 + 0.5M×$0.016 + 1M×$0.47, got \(cachedCost)")
var noCachePrice = flash; noCachePrice.priceCache = nil
check(abs(Transform.cost((1_000_000, 0, 400_000, 0), noCachePrice) - 0.15) < 1e-9, "no cache price → input price")

// Rebuild keeps untouched fields byte-for-byte (key order inside tools/messages drives the prompt cache)
let original = Data(#"{"model":"qwen3.8-flash", "tools":[{"z":1,"a":{"y":"\"q\"","b":[1,{"k":2}]}}],"messages":[{"role":"user","content":"a, b } ]"}],"seed":3,"temperature":0.7}"#.utf8)
var parsed = (try! JSONSerialization.jsonObject(with: original)) as! [String: Any]
let changed = Transform.apply(&parsed, recipe: recipe, path: "/v1/chat/completions", streamUsage: true)
let rebuilt = String(decoding: Transform.rebuild(original, parsed, changed: changed)!, as: UTF8.self)
check(rebuilt.hasPrefix(#"{"model":"Qwen/Qwen3.8-Flash","tools":[{"z":1,"a":{"y":"\"q\"","b":[1,{"k":2}]}}],"messages":[{"role":"user","content":"a, b } ]"}],"temperature":0.7,"#), "untouched bytes kept in order, got \(rebuilt)")
check(!rebuilt.contains("seed") && rebuilt.contains(#""max_tokens":8192"#), "rule changes applied")
check((try? JSONSerialization.jsonObject(with: Data(rebuilt.utf8))) != nil, "rebuilt body is valid JSON")
check(Transform.topLevelMembers([UInt8](#"{"a":1,}"#.utf8)) == nil && Transform.topLevelMembers([UInt8]("[1]".utf8)) == nil, "malformed rejected")

// Re-serialization keeps float values exact
let floats = try! JSONSerialization.jsonObject(with: Data(#"{"temperature":0.7,"top_p":0.95}"#.utf8))
let reObj = (try! JSONSerialization.jsonObject(with: Transform.serialize(floats)!)) as! [String: Any]
let re = String(decoding: Transform.serialize(floats)!, as: UTF8.self)
check(re.contains("0.7") && !re.contains("0.69") && reObj["top_p"] as? Double == 0.95, "floats round-trip, got \(re)")

check(Transform.norm("qwen35-abl:latest") == "qwen35-abl", ":latest normalized")

// Routes
let d = Device(baseHost: "spark-1a2b.local")
check(d.host(.tailscale) == "spark-1a2b", "tailscale never has .local")
check(d.host(.local) == "spark-1a2b.local", "local adds .local")
check(Probe.isTailscale("100.101.12.3") && !Probe.isTailscale("192.168.1.20"), "tailscale IP range")
check(Probe.Backend(listed: ["qwen3.8-27b"]).serves("qwen3.8-27b") && !Probe.Backend(listed: ["x"]).serves("qwen3.8-27b"), "servers serve what they list")

// First-token detection for TTFT: role-only and empty chunks don't count
func sse(_ json: String) -> Data { Data(("data: " + json + "\n").utf8) }
check(!Transform.isTokenChunk(sse(#"{"choices":[{"delta":{"role":"assistant","content":""}}]}"#)), "role chunk isn't a token")
check(Transform.isTokenChunk(sse(#"{"choices":[{"delta":{"reasoning_content":"Hm"}}]}"#)), "reasoning counts as first token")
check(Transform.isTokenChunk(sse(#"{"choices":[{"delta":{"content":"Hi"}}]}"#)), "content counts")
check(Transform.isTokenChunk(sse(#"{"choices":[{"delta":{"tool_calls":[{"index":0}]}}]}"#)), "tool call counts")
check(!Transform.isTokenChunk(sse(#"{"choices":[],"usage":{"prompt_tokens":1}}"#)) && !Transform.isTokenChunk(Data("data: [DONE]\n".utf8)), "usage/DONE aren't tokens")
// Responses API and Anthropic SSE token detection + zero-allocation sseChunkKind
check(Transform.isTokenChunk(sse(#"{"type":"response.output_text.delta","delta":"Hi"}"#))
      && !Transform.isTokenChunk(sse(#"{"type":"response.output_text.done","text":"Hi"}"#))
      && Transform.isTokenChunk(sse(#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hi"}}"#))
      && Transform.isTokenChunk(sse(#"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"Hmm"}}"#))
      && !Transform.isTokenChunk(sse(#"{"type":"content_block_delta","delta":{"type":"text_delta","text":""}}"#)),
      "Responses and Anthropic SSE token chunks detected accurately")
check(Transform.sseChunkKind(sse(#"{"choices":[{"delta":{"content":"Hi"},"finish_reason":null}]}"#)) == .token
      && Transform.sseChunkKind(sse(#"{"choices":[{"delta":{"role":"assistant","content":""},"finish_reason":null}]}"#)) == .other
      && Transform.sseChunkKind(sse(#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#)) == .finish
      && Transform.sseChunkKind(sse(#"{"choices":[],"usage":{"prompt_tokens":10}}"#)) == .other
      && Transform.sseChunkKind(Data("data: [DONE]\n".utf8)) == .other
      && Transform.sseChunkKind(sse(#"{"type":"response.output_text.delta","delta":"Hi"}"#)) == .token
      && Transform.sseChunkKind(sse(#"{"type":"response.output_text.done","text":"Hi"}"#)) == .other
      && Transform.sseChunkKind(sse(#"{"type":"response.completed","response":{"usage":{"input_tokens":5,"output_tokens":3}}}"#)) == .finish
      && Transform.sseChunkKind(sse(#"{"type":"message_stop"}"#)) == .finish,
      "fast sseChunkKind classifies tokens, finishes, and metadata chunks")

// Split usage (Anthropic) and Responses API usage
let anthStart = Transform.usage(["type": "message_start", "message": ["usage": ["input_tokens": 120, "cache_read_input_tokens": 80]]])
let anthDelta = Transform.usage(["type": "message_delta", "usage": ["output_tokens": 45]])
let anthMerged = Transform.mergeUsage(anthStart, anthDelta!)
check(anthMerged.prompt == 120 && anthMerged.cached == 80 && anthMerged.completion == 45, "Anthropic split usage merges cleanly")
let respUsage = Transform.usage(["type": "response.completed", "response": ["usage": ["input_tokens": 30, "output_tokens": 12, "input_tokens_details": ["cached_tokens": 10]]]])
check(respUsage?.prompt == 30 && respUsage?.completion == 12 && respUsage?.cached == 10, "Responses API nested usage parsed")

// Engine-native timing metrics (vLLM, llama.cpp, SGLang)
let vllmSSE = sse(#"{"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":101,"prompt_tokens_details":{"cached_tokens":200}},"metrics":{"time_to_first_token_ms":200.0,"generation_time_ms":2000.0,"queue_time_ms":15.0,"mean_itl_ms":20.0,"tokens_per_second":45.9}}"#)
let (vllmOut, vllmU, vllmM) = Transform.inspectSSE(vllmSSE, recipe: recipe, inject: true)
check(vllmU?.prompt == 1000 && vllmU?.cached == 200 && vllmU?.completion == 101
      && vllmM?.ttft == 0.2 && vllmM?.decodeTime == 2.0 && vllmM?.queueTime == 0.015 && vllmM?.decodeTPS == nil
      && String(decoding: vllmOut, as: UTF8.self).contains(#""metrics""#),
      "vLLM metrics parsed from final SSE chunk and preserved on cost injection")
let vllmRes = Speed.resolve(usage: vllmU, engine: vllmM, gatewayTTFT: 0.9, gatewayDecodeTime: 2.8, tokenChunks: 100)
check(vllmRes.source == .engine && vllmRes.ttft == 0.2 && vllmRes.decodeTime == 2.0 && vllmRes.queueTime == 0.015
      && abs((vllmRes.prefillTPS ?? 0) - 4000) < 1e-6 && abs((vllmRes.decodeTPS ?? 0) - 50) < 1e-6,
      "vLLM engine timings take precedence over gateway timings and ignore e2e tokens_per_second")

let llamaJSON = Data(#"{"choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":500,"completion_tokens":50},"timings":{"prompt_n":100,"prompt_ms":50.0,"prompt_per_second":2000.0,"predicted_n":50,"predicted_ms":500.0,"predicted_per_second":100.0,"cache_n":400}}"#.utf8)
let (_, llamaU, llamaM) = Transform.processResponse(llamaJSON, recipe: recipe, inject: false)
let llamaRes = Speed.resolve(usage: llamaU, engine: llamaM, gatewayTTFT: nil, gatewayDecodeTime: nil, tokenChunks: 0)
check(llamaU?.cached == 400 && llamaRes.source == .engine && llamaRes.ttft == 0.05 && llamaRes.decodeTime == 0.5
      && llamaRes.prefillTPS == 2000 && llamaRes.decodeTPS == 100,
      "llama.cpp timings work even on non-streaming responses and supply cached tokens + exact engine speeds")

let sgJSON = Data(#"{"choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":200,"completion_tokens":21},"meta_info":{"queue_time":0.05,"prefill_latency":0.1,"e2e_latency":0.55,"cached_tokens":100}}"#.utf8)
let (_, sgU, sgM) = Transform.processResponse(sgJSON, recipe: recipe, inject: false)
let sgRes = Speed.resolve(usage: sgU, engine: sgM, gatewayTTFT: nil, gatewayDecodeTime: nil, tokenChunks: 0)
check(sgU?.cached == 100 && sgRes.source == .engine && sgRes.queueTime == 0.05 && sgRes.ttft == 0.1
      && abs((sgRes.decodeTime ?? 0) - 0.4) < 1e-9 && abs((sgRes.decodeTPS ?? 0) - 50) < 1e-6 && abs((sgRes.prefillTPS ?? 0) - 1000) < 1e-6,
      "SGLang meta_info timings subtract queue and prefill from e2e")

let tfJSON = Data(#"{"choices":[{"message":{"content":"ok"}}],"usage":{"prompt_tokens":1200,"completion_tokens":100,"prompt_tokens_details":{"cached_tokens":200}},"tensorfold":{"time_to_first_token":0.5,"prefill_seconds":0.4,"seconds":2.0,"tokens_per_second":50.0}}"#.utf8)
let (_, tfU, tfM) = Transform.processResponse(tfJSON, recipe: recipe, inject: false)
let tfRes = Speed.resolve(usage: tfU, engine: tfM, gatewayTTFT: nil, gatewayDecodeTime: nil, tokenChunks: 0)
check(tfRes.source == .engine && tfRes.ttft == 0.5 && tfRes.decodeTime == 2.0
      && abs((tfRes.prefillTPS ?? 0) - 2500) < 1e-6 && tfRes.decodeTPS == 50.0,
      "TensorFold runtime block uses prefill_seconds for prefill speed, time_to_first_token for TTFT, and tokens_per_second for decode")

// Gateway fallback rejects sub-20ms coalesced bursts and <3 chunks
let burstRes = Speed.resolve(usage: (100, 5, 0, 0), engine: nil, gatewayTTFT: 0.2, gatewayDecodeTime: 0.002, tokenChunks: 4)
check(burstRes.source == .gateway && burstRes.ttft == 0.2 && burstRes.decodeTime == nil && burstRes.decodeTPS == nil,
      "sub-20ms coalesced gateway bursts don't produce bogus decode spikes")
let toolBurst = Speed.resolve(usage: (100, 40, 0, 0), engine: nil, gatewayTTFT: 1.0, gatewayDecodeTime: 0.5, tokenChunks: 2)
check(toolBurst.source == nil && toolBurst.ttft == nil && toolBurst.decodeTime == nil,
      "1-2 chunk buffered bursts are suppressed on gateway fallback")

// Model page metrics-source indicator: pending until observed on the first request
var mModel = Recipe(name: "V", startCommand: "vllm serve m --enable-per-request-metrics", stopCommand: "")
check(mModel.metricsSource(engine: "vLLM").source == .pending && mModel.metricsSource(engine: "Custom").source == .pending,
      "unobserved models show pending until first request")
mModel.engineMetrics = false
check(mModel.metricsSource(engine: "vLLM").source == .app && mModel.metricsSource(engine: "vLLM").label == "Spark Control",
      "observed absence reports app-measured")
mModel.engineMetrics = true
check(mModel.metricsSource(engine: "Custom").source == .engine && mModel.metricsSource(engine: "Custom").label == "Inference engine",
      "observed engine metrics reports inference engine")

// Speeds
check(Speed.decode(completion: 101, decodeTime: 2) == 50, "decode = (101-1)/2s")
check(Speed.prefill(prompt: 20_000, cached: 19_200, ttft: 0.4) == 2000, "prefill = uncached/ttft")
check(Speed.prefill(prompt: 100, cached: 100, ttft: 0.2) == nil && Speed.decode(completion: 1, decodeTime: 1) == nil, "no speed without work")

// Per-model port
check(d.backendBase(.local) == "http://spark-1a2b.local:18300" && d.backendBase(.tailscale, port: 8000) == "http://spark-1a2b:8000", "per-model port")

// TensorFold catalog and commands
let tfIDs = TensorFold.catalog.map(\.id)
check(Set(tfIDs).count == tfIDs.count, "catalog ids are unique")
check(TensorFold.catalog.allSatisfy { m in ([m.repo] + (m.drafter.map { [$0] } ?? [])).allSatisfy { $0.revision.map { $0.count == 40 } ?? true } },
      "pinned revisions are full commit hashes")
let q27 = TensorFold.model("qwen3.8-27b")!, q36 = TensorFold.model("qwen3.6-35b-a3b")!
let qu = TensorFold.model("qwen3.8-27b-uncensored")!
// Run the download with stub hf and tensorfold that log their arguments, in a scratch home.
let quHome = FileManager.default.temporaryDirectory.appending(path: "tf-skip-\(getpid())")
try! FileManager.default.createDirectory(at: quHome.appending(path: "bin"), withIntermediateDirectories: true)
for tool in ["hf", "tf"] {
    let f = quHome.appending(path: "bin/\(tool)")
    try! Data("#!/bin/sh\necho \"\(tool) $*\" >> \"$HOME/calls\"\n".utf8).write(to: f)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.path)
}
let quDL = TensorFold.downloadScript(qu, binary: quHome.appending(path: "bin/tf").path)
_ = bash(quDL + "\nwait", env: ["HOME": quHome.path, "PATH": quHome.appending(path: "bin").path + ":/usr/bin:/bin"])
Thread.sleep(forTimeInterval: 1)
let quCalls = (try? String(contentsOf: quHome.appending(path: "calls"), encoding: .utf8)) ?? ""
let quRef = (try? String(contentsOf: quHome.appending(path: ".cache/huggingface/hub/models--orcarouter--Qwen3.8-27B-Uncensored-MLX/refs/main"), encoding: .utf8)) ?? ""
let quOK = FileManager.default.fileExists(atPath: quHome.appending(path: ".local/share/spark-control/tensorfold-data/qwen3.8-27b-uncensored.ok").path)
try? FileManager.default.removeItem(at: quHome)
check(quCalls == "hf download orcarouter/Qwen3.8-27B-Uncensored-MLX --revision a92a9d3492320048ca96924262d158f75ab5ce8b --exclude 2-bit/* --exclude 4-bit/* --exclude 6-bit/* --exclude 8-bit/* --exclude mtp/*\ntf pull z-lab/Qwen3.8-27B-DFlash2\n"
      && quRef == "a92a9d3492320048ca96924262d158f75ab5ce8b" && quOK && !TensorFold.downloadScript(q27, binary: "tf").contains("download"),
      "a repo with skipped folders downloads only its weights with hf and points refs/main at the pinned revision, without the newline hf rejects: \(quCalls)")
let q27Start = TensorFold.startCommand(q27, binary: TensorFold.managedBinary, port: 18300)
check(TensorFold.tidyNotes("# TensorFold 1.2.9\n\nFaster decode and\nfixes.\n\n## Speed\n\n- **A**: two streams\n  decode faster.\n  - nested\n") ==
      "Faster decode and fixes.\n\n**Speed**\n\n• **A**: two streams decode faster.\n      • nested",
      "release notes lose the title, unwrap lines and keep bullets")
check(q27Start.contains("--drafter z-lab/Qwen3.8-27B-DFlash2") && q27Start.contains("--port 18300") && q27Start.contains("--api-key-file"),
      "drafter, port and key are always passed")
check(q27.downloads.count == 2 && q36.downloads.count == 1 && TensorFold.startCommand(q36, binary: "tf", port: 1).contains("--drafter TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP"),
      "a separate drafter is downloaded; a self-drafter is only a flag")
check(TensorFold.downloadScript(q27, binary: "tf").contains(#"pull '\''TensorFold/Qwen3.8-27B-MLX-4bit'\'' && "$TF" pull '\''z-lab/Qwen3.8-27B-DFlash2'\'' && touch"#),
      "model and drafter download as one job, marked done only when both finish")

func bash(_ script: String, env: [String: String] = [:], syntaxOnly: Bool = false) -> (Int32, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = (syntaxOnly ? ["-n"] : []) + ["-c", script]
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = out
    // Not the caller's stdin: bash given a socket there reads ~/.bashrc, whose output would land in the result.
    p.standardInput = FileHandle.nullDevice
    try! p.run()
    p.waitUntilExit()
    return (p.terminationStatus, String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}
for (name, s) in [("status", TensorFold.statusScript()), ("install", TensorFold.installScript(TensorFold.minimumVersion)), ("jpeg", TensorFold.jpegScript),
                  ("uninstall", TensorFold.uninstallScript(models: TensorFold.catalog)), ("download", TensorFold.downloadScript(q27, binary: "tf")),
                  ("cancel", TensorFold.cancelScript(q27.id)), ("delete", TensorFold.deleteScript(q27)), ("key", TensorFold.apiKeyScript),
                  ("stop", TensorFold.stopCommand(port: 18300)), ("legacy stop", TensorFold.legacyStopCommand), ("manual", TensorFold.manualSteps(TensorFold.minimumVersion))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
check(TensorFold.installScript(TensorFold.minimumVersion).contains("\nMCowBQYDK2VwAyEA80FFo6a9/NXHNX9zBV3/2tM9AbC//mShbseG74mkkGw=\n-----END PUBLIC KEY-----\nKEY\n"),
      "public key heredoc is unindented")

// Status script against a fake Spark home: done, downloading, failed, absent.
let home = FileManager.default.temporaryDirectory.appending(path: "tf-selfcheck-\(getpid())")
let data = home.appending(path: ".local/share/spark-control/tensorfold-data")
try! FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
try! Data().write(to: data.appending(path: "qwen3.5-2b.ok"))
let q2 = TensorFold.model("qwen3.5-2b")!.repo
try! FileManager.default.createDirectory(at: home.appending(path: ".cache/huggingface/hub/\(q2.cacheName)/snapshots/\(q2.snapshot)"), withIntermediateDirectories: true)
try! Data().write(to: data.appending(path: "lfm2.5-24b-a2b.ok"))  // marker left, files gone
try! Data("› downloading 40%\r› downloading 41%\n".utf8).write(to: data.appending(path: "gemma-4-31b.log"))
try! Data("\(getpid())".utf8).write(to: data.appending(path: "gemma-4-31b.pid"))
try! Data("error: 404\n".utf8).write(to: data.appending(path: "kolibri-1.log"))
// Arete: an old log, its weights gone, only the drafter it shares with other models left
let ar = TensorFold.model("arete-27b")!
try! Data("stored z-lab/Qwen3.8-27B-DFlash2\n".utf8).write(to: data.appending(path: "arete-27b.log"))
let arDrafter = home.appending(path: ".cache/huggingface/hub/\(ar.drafter!.cacheName)/snapshots/x")
try! FileManager.default.createDirectory(at: arDrafter, withIntermediateDirectories: true)
try! Data(count: 4096).write(to: arDrafter.appending(path: "model.safetensors"))
let (code, statusOut) = bash(TensorFold.statusScript(), env: ["HOME": home.path, "PATH": "/usr/bin:/bin"])
try? FileManager.default.removeItem(at: home)
let st = TensorFold.parseStatus(statusOut)
check(code == 0 && st.engine == .none && st.freeBytes != nil, "status reads engine and free space: \(statusOut)")
check(st.models["qwen3.5-2b"]?.download == .done && st.models["kolibri-1"]?.download == .failed
      && st.models["kolibri-1"]?.message == "error: 404" && st.models["qwen3.8-27b"]?.download == TensorFold.Download.none
      && st.models["lfm2.5-24b-a2b"]?.download == TensorFold.Download.none,
      "download states from markers; a marker counts only while every repo is there")
check(st.models["arete-27b"]?.download == TensorFold.Download.none && st.models["arete-27b"]?.bytes == 0,
      "a model with only a shared drafter on disk reads as not downloaded, not failed or partly downloaded")
check(st.models["gemma-4-31b"]?.download == .running && st.models["gemma-4-31b"]?.message == "› downloading 41%", "running download shows its last progress line")
// Updates: only a newer plain X.Y.Z counts; each install keeps the version it replaced, rollback swaps them.
check(TensorFold.isNewer("1.2.10", than: "1.2.9") && TensorFold.isNewer("2.0.0", than: "1.9.9") && !TensorFold.isNewer("1.2.6", than: "1.2.6")
      && !TensorFold.isNewer("1.2.5", than: "1.2.6") && !TensorFold.isNewer("1.3.0-rc1", than: "1.2.6") && TensorFold.semver("1.3") == nil,
      "version comparison")
check(bash(TensorFold.installScript("1.3.0"), syntaxOnly: true).0 == 0 && TensorFold.installScript("1.3.0").contains("V=1.3.0; A=tensorfold-1.3.0-linux-aarch64") && TensorFold.installScript("1.3.0").contains("download/v1.3.0\n"),
      "install script takes a version")
let up = FileManager.default.temporaryDirectory.appending(path: "tf-update-\(getpid())")
func fakeInstall(_ v: String) -> Int32 {
    bash("""
    set -euo pipefail; mkdir -p "$HOME"; cd "$HOME"; E="\(TensorFold.engineDir)"; mkdir -p "$E"; V=\(v); A=pkg-$V
    mkdir -p "$A/bin"; echo $V > "$A/VERSION"; printf '#!/bin/sh\\necho %s\\n' $V > "$A/bin/tensorfold-native"; chmod +x "$A/bin/tensorfold-native"
    \(TensorFold.activateScript)
    """, env: ["HOME": up.path, "PATH": "/usr/bin:/bin"]).0
}
func upStatus() -> TensorFold.Status { TensorFold.parseStatus(bash(TensorFold.statusScript(), env: ["HOME": up.path, "PATH": "/usr/bin:/bin"]).1) }
check(fakeInstall("1.2.6") == 0 && upStatus().engine == .managed(version: "1.2.6") && upStatus().previous == nil, "first install has nothing to switch back to")
check(!upStatus().jpeg && bash(#"mkdir -p "$HOME/.local/share/spark-control/tensorfold/current/lib" && touch "$_/libturbojpeg.so.0""#,
      env: ["HOME": up.path, "PATH": "/usr/bin:/bin"]).0 == 0 && upStatus().jpeg, "status sees libjpeg-turbo beside the engine")
check(TensorFold.installScript(TensorFold.minimumVersion).contains("add_jpeg \"$A\"\n"), "install adds libjpeg-turbo before switching")
check(TensorFold.target(latest: "1.4.6") == "1.4.6" && TensorFold.target(latest: nil) == TensorFold.minimumVersion
      && TensorFold.target(latest: "1.0.0") == TensorFold.minimumVersion
      && TensorFold.manualSteps("1.3.10").contains("V=1.3.10\nA=tensorfold-1.3.10-linux-aarch64\n"),
      "TensorFold installs GitHub's newest release, the minimum only when that's unknown or older")
check(!TensorFold.meetsMinimum("tensorfold-native 1.2.6") && TensorFold.meetsMinimum("1.3.10") && TensorFold.meetsMinimum("tensorfold-native 1.4.6 (abc)")
      && TensorFold.meetsMinimum("dev"),
      "an engine older than the minimum is flagged; one without a version isn't")
let tq4 = TensorFold.model("qwen4-35b-a3b-tfq-ultra")!
check(tq4.downloads.map(\.spec) == ["TensorFold/Qwen4-35B-A3B-TFQ-Ultra-4.50bpw@76b5c11840f0abd833ff81c7cdd431837a848249"]
      && TensorFold.startCommand(tq4, binary: "tf", port: 18300).hasSuffix("--context 262144") && !TensorFold.isNewer("1.3.10", than: TensorFold.minimumVersion),
      "Qwen4 TFQ Ultra pulls the pinned 1.3.10 release pack, starts at 262k, and the minimum engine serves it")
check(fakeInstall("1.2.7") == 0 && fakeInstall("1.3.0") == 0 && upStatus().engine == .managed(version: "1.3.0") && upStatus().previous == "1.2.7",
      "update keeps the version it replaced")
let engineDir = up.appending(path: ".local/share/spark-control/tensorfold").path
check((try? FileManager.default.contentsOfDirectory(atPath: engineDir).sorted()) == ["1.2.7", "1.3.0", "current", "previous"], "older versions are deleted")
check(bash(TensorFold.rollbackScript, env: ["HOME": up.path, "PATH": "/usr/bin:/bin"]).0 == 0 && upStatus().engine == .managed(version: "1.2.7")
      && upStatus().previous == "1.3.0", "switching back swaps current and previous")
check(fakeInstall("1.2.7") == 0 && upStatus().previous == "1.3.0", "reinstalling the current version keeps previous")
try? FileManager.default.removeItem(at: up)

check(TensorFold.parseStatus("ENGINE|user|/opt/tf/bin/tensorfold-native|tensorfold 1.2.6\n").engine == .user(path: "/opt/tf/bin/tensorfold-native", version: "tensorfold 1.2.6"),
      "user install detected")

let q36mlx = TensorFold.model("qwen3.6-35b-a3b")!
check(TensorFold.startCommand(q36mlx, binary: "tf", port: 1).contains("--drafter TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP") && q36mlx.downloads.count == 1,
      "Qwen3.6 MLX names its own checkpoint as drafter, so CUDA drafts with MTP")
check(TensorFold.addingDrafter(to: "tf serve x", model: "qwen3.6-35b-a3b") == "tf serve x --drafter TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP"
      && TensorFold.addingDrafter(to: "tf serve x --drafter y", model: "qwen3.6-35b-a3b") == "tf serve x --drafter y"
      && TensorFold.addingDrafter(to: "qwen-start", model: nil) == "qwen-start", "saved commands gain a missing drafter once, others untouched")

// Context and YaRN
let q36Start = TensorFold.startCommand(q36mlx, binary: "tf", port: 1)
check(q36Start.hasSuffix(" --context 262144") && TensorFold.context(of: q36Start) == .window(262_144), "new models start with their full window")
check(TensorFold.startCommand(TensorFold.model("nemotron-3.5-super-vl")!, binary: "tf", port: 1).hasSuffix(" --context 262144")
      && TensorFold.startCommand(TensorFold.model("lfm2.5-24b-a2b")!, binary: "tf", port: 1).hasSuffix(" --context 131072"),
      "Super VL starts at 262k, LFM at its 131k window")
let yarnCmd = TensorFold.withContext(q36Start, .yarn(4), model: q36mlx)
check(yarnCmd.hasSuffix(" --drafter TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP --rope-yarn 4 --context 1048576") && TensorFold.context(of: yarnCmd) == .yarn(4),
      "YaRN x4 replaces the window flag and serves 4x the trained window")
check(TensorFold.withContext(yarnCmd, .engineDefault, model: q36mlx) == q36Start.replacingOccurrences(of: " --context 262144", with: ""),
      "engine default drops both flags and keeps the rest")
check(TensorFold.context(of: "tf serve x --context=65536 --drafter y") == .window(65536), "--context=N is read too")
check(TensorFold.contextOptions(TensorFold.model("gemma-4-31b")!) == [.engineDefault, .window(262_144)]
      && TensorFold.contextOptions(TensorFold.model("nemotron-3.5-super-vl")!) == [.engineDefault, .window(262_144), .window(1_048_576)]
      && TensorFold.contextOptions(q36mlx).contains(.yarn(4)), "YaRN only where TensorFold supports it")

// Drafts toggle
let off = TensorFold.withDrafts(q36Start, false)
check(TensorFold.draftsOn(q36Start) && !TensorFold.draftsOn(off) && off.contains("--drafter ") && TensorFold.withDrafts(off, true) == q36Start
      && TensorFold.withDrafts(off, false) == off, "drafts off adds --no-drafts once and keeps the drafter; on removes it")
check(q36mlx.drafts == "MTP" && q27.drafts == "DFlash drafter" && TensorFold.model("lfm2.5-24b-a2b")!.drafts == nil
      && TensorFold.model("qwen3.6-35b-a3b-nvfp4") == nil, "draft source per model; the NVFP4 Qwen3.6 is gone (TensorFold can't run it)")

let fnNvfp4 = TensorFold.model("qwen3.8-flash-next-nvfp4")!
check(fnNvfp4.drafts == "MTP" && !fnNvfp4.yarn && fnNvfp4.downloads.map(\.spec) == ["nvidia/Qwen3.8-Flash-Next-NVFP4@fc694b54fb0174e0913e6adf86691ef85a4ead47"],
      "Flash Next NVFP4 with MTP and the pinned revision")

// A repo Hugging Face renamed: the download links the new name to the old folder and leaves that folder alone.
let renHome = FileManager.default.temporaryDirectory.appending(path: "tf-renamed-\(getpid())")
let renHub = renHome.appending(path: ".cache/huggingface/hub")
try! FileManager.default.createDirectory(at: renHub.appending(path: "models--Vontra--Qwen3.8-27B-MLX-4bit/snapshots/abc"), withIntermediateDirectories: true)
_ = bash(TensorFold.downloadScript(q27, binary: "/usr/bin/true") + "\nwait", env: ["HOME": renHome.path, "PATH": "/usr/bin:/bin"])
let renKeep = (try? String(contentsOf: renHome.appending(path: ".local/share/spark-control/tensorfold-data/\(q27.id).keep"), encoding: .utf8)) ?? ""
check(FileManager.default.fileExists(atPath: renHub.appending(path: "models--TensorFold--Qwen3.8-27B-MLX-4bit/snapshots/abc").path)
      && (try? FileManager.default.destinationOfSymbolicLink(atPath: renHub.appending(path: "models--TensorFold--Qwen3.8-27B-MLX-4bit").path)) == "models--Vontra--Qwen3.8-27B-MLX-4bit"
      && (try? FileManager.default.destinationOfSymbolicLink(atPath: renHub.appending(path: "models--Vontra--Qwen3.8-27B-MLX-4bit").path)) == nil
      && renKeep.contains("models--TensorFold--Qwen3.8-27B-MLX-4bit"),
      "a renamed repo's new name links to the untouched old folder, kept on delete: \(renKeep)")
try? FileManager.default.removeItem(at: renHome)

// Unique names next to another setup of the same model
let taken: Set<String> = ["qwen3.8-27b", "qwen3.8-27b-tensorfold"]
check(TensorFold.uniqueName(q27) { taken.contains($0) } == ("Qwen3.8 27B (TensorFold 2)", "qwen3.8-27b-tensorfold-2")
      && TensorFold.uniqueName(q27) { $0 == "qwen3.8-27b" } == ("Qwen3.8 27B (TensorFold)", "qwen3.8-27b-tensorfold")
      && TensorFold.uniqueName(q27) { _ in false } == ("Qwen3.8 27B", "qwen3.8-27b"), "taken ids get a TensorFold suffix")
check(TensorFold.startCommand(q27, binary: "tf", port: 1, name: "qwen3.8-27b-tensorfold").contains("--name qwen3.8-27b-tensorfold "), "served name in the command")

// Delete keeps folders that were on the Spark before the first download (fake Spark home)
let fake = FileManager.default.temporaryDirectory.appending(path: "tf-keep-\(getpid())")
let hub = fake.appending(path: ".cache/huggingface/hub")
let fm = FileManager.default
try! fm.createDirectory(at: hub.appending(path: "models--z-lab--Qwen3.8-27B-DFlash2"), withIntermediateDirectories: true)
let env = ["HOME": fake.path, "PATH": "/usr/bin:/bin"]
check(bash(TensorFold.downloadScript(q27, binary: "/usr/bin/true") + "\nwait", env: env).0 == 0, "download script runs")
try! fm.createDirectory(at: hub.appending(path: "models--TensorFold--Qwen3.8-27B-MLX-4bit"), withIntermediateDirectories: true)
let del = bash(TensorFold.deleteScript(q27), env: env)
check(fm.fileExists(atPath: hub.appending(path: "models--z-lab--Qwen3.8-27B-DFlash2").path)
      && !fm.fileExists(atPath: hub.appending(path: "models--TensorFold--Qwen3.8-27B-MLX-4bit").path)
      && del.1.contains("Kept models--z-lab--Qwen3.8-27B-DFlash2"),
      "pre-existing drafter kept, app-downloaded model deleted: \(del.1)")
let retry = bash(TensorFold.downloadScript(q27, binary: "/usr/bin/true") + "\nwait", env: env)
check(retry.0 == 0 && fm.fileExists(atPath: fake.appending(path: ".local/share/spark-control/tensorfold-data/qwen3.8-27b.keep").path),
      "a fresh download after delete records again")
try? fm.removeItem(at: fake)

// Benchmark: result parsing, launch script and the Python script itself
let benchLine = Benchmark.marker + #"{"model": "m", "started": "2026-11-11T17:00:00", "exact_sizing": true, "context": 131072, "skipped": [200000], "batch_pp": 1024, "single": [{"pp": 32768, "tg": 128, "ttft_ms": 9000.5, "tpot_ms": 10.0, "pp_tps": 3640.0, "tg_tps": 100.0, "e2e_s": 10.3, "throughput": 3200.0, "peak_mem_gb": null}, {"pp": 65536, "error": "HTTP 400: too long"}], "batch": [{"batch": 1, "tg_tps": 100.0, "speedup": 1.0, "pp_tps": 3000.0, "pp_tps_per_req": 3000.0, "ttft_ms": 300.0, "e2e_s": 2.0}]}"#
let bench = Benchmark.parse(benchLine)
check(bench?.single.count == 2 && bench?.single[0].ppTps == 3640 && bench?.single[1].error == "HTTP 400: too long"
      && bench?.batch.first?.speedup == 1 && bench?.skipped == [200000] && bench?.context == 131072, "benchmark result parses")
check(Benchmark.parse("pp32768/tg128 …") == nil, "ordinary output lines aren't results")
check(Benchmark.weightsDescription(for: Recipe(name: "Qwen3.8 27B", startCommand: "", stopCommand: "", vllm: "qwen3.8-27b")) == "nvidia/Qwen3.8-27B-NVFP4"
      && Benchmark.weightsDescription(for: Recipe(name: "Qwen3.8 27B", startCommand: "", stopCommand: "", tensorfold: "qwen3.8-27b")) == "TensorFold/Qwen3.8-27B-MLX-4bit"
      && Benchmark.weightsDescription(for: Recipe(name: "Laguna", startCommand: "", stopCommand: "", upstreamModel: "hf.co/mradermacher/Laguna-S-2.1-Uncensored-i1-GGUF:i1-Q4_K_M")) == "hf.co/mradermacher/Laguna-S-2.1-Uncensored-i1-GGUF:i1-Q4_K_M"
      && Benchmark.weightsDescription(for: Recipe(name: "Custom", startCommand: "", stopCommand: "")) == nil,
      "benchmark weights name the catalog checkpoint, else the backend model id")
let runJSONWithWeights = #"{"model":"m","started":"2026-12-05T00:00:00","exactSizing":true,"single":[],"batch":[],"weights":"nvidia/Qwen3.8-27B-NVFP4"}"#
check((try? JSONDecoder().decode(Benchmark.Result.self, from: Data(runJSONWithWeights.utf8)))?.weights == "nvidia/Qwen3.8-27B-NVFP4",
      "benchmark runs load with their recorded weights")
let launch = Benchmark.launchScript(port: 18300, model: "qwen3.6-35b-a3b", keyExpr: "\"$(cat \"$HOME/k\")\"")
check(bash(launch, syntaxOnly: true).0 == 0 && launch.contains("--model 'qwen3.6-35b-a3b'") && launch.contains("\nSPARK_BENCH_PY\n"), "benchmark launch script parses")
check(!Benchmark.launchScript(port: 1, model: "", keyExpr: nil).contains(":1 --model"), "no --model when the backend id is unknown")
let py = FileManager.default.temporaryDirectory.appending(path: "bench-\(getpid()).py")
try! Data(Benchmark.script.utf8).write(to: py)
let pyCheck = bash("python3 -c 'import ast,sys; ast.parse(open(sys.argv[1]).read())' \(py.path)", env: ["PATH": "/usr/bin:/bin:/opt/homebrew/bin"])
try? FileManager.default.removeItem(at: py)
check(pyCheck.0 == 0, "benchmark script is valid Python: \(pyCheck.1)")

for (cmd, code) in [("echo hi; exec false", "1"), ("true # comment", "0")] {
    check(bash(SSH.withExitLine(cmd)).1.contains("__SPARK_EXIT__" + code), "start commands report their exit code, even through exec: \(cmd)")
}
// vLLM catalog and commands
let vq = VLLM.model("qwen3.6-35b-a3b")!, vg = VLLM.model("gemma-4-26b-a4b")!
let vqStart = VLLM.startCommand(vq, port: 18300, name: "qwen3.6-35b-a3b")
check(VLLM.drafts(of: vqStart) == 3 && VLLM.context(of: vqStart) == 262_144 && vqStart.contains("-p 18300:8000")
      && vqStart.contains("--revision 1355db6a052410cfd62085d94b58866fd0f2c3c5"), "vLLM start command has port, revision, context and suggested drafts")
let vqOld = vqStart
    .replacingOccurrences(of: " --enable-prompt-tokens-details", with: "")
    .replacingOccurrences(of: " --enable-per-request-metrics", with: "")
check(vqStart.contains("--enable-per-request-metrics")
      && VLLM.synced(vqOld, model: vq.id).components(separatedBy: "--enable-prompt-tokens-details").count == 2
      && VLLM.synced(vqOld, model: vq.id).components(separatedBy: "--enable-per-request-metrics").count == 2
      && VLLM.synced(vqStart, model: vq.id).components(separatedBy: "--enable-prompt-tokens-details").count == 2
      && VLLM.synced(vqStart, model: vq.id).components(separatedBy: "--enable-per-request-metrics").count == 2
      && !VLLM.synced(vqOld + " --disable-per-request-metrics", model: vq.id).contains("--enable-per-request-metrics"),
      "vLLM commands report cached tokens and per-request metrics, saved ones gain both once, and explicit disable is kept")
// The gateway routes by model ID only
let byBackend = Recipe(name: "Qwen3.8-27B(MiaAI-Lab)", startCommand: "x", stopCommand: "", upstreamModel: "qwen3.8-27b")
let byOwnID = Recipe(name: "Qwen3.8 27B", startCommand: "x", stopCommand: "", upstreamModel: "qwen3.8-27b-super")
check([byBackend, byOwnID].serving("qwen3.8-27b")?.name == "Qwen3.8 27B"
      && [byBackend].serving("qwen3.8-27b") == nil && [byOwnID].serving("Qwen3.8 27B") == nil
      && [byBackend, byOwnID].serving("QWEN3.8-27B-MIAAI-LAB")?.name == byBackend.name,
      "the gateway routes by model ID only, never by a backend ID or display name")
// vLLM: the 27B's coding-agent adapter toggles on and off, and the backend model ID follows it
let v27 = VLLM.model("qwen3.8-27b")!
let v27Start = VLLM.startCommand(v27, port: 18302, name: "qwen3-8-27b")
let v27On = VLLM.withAdapter(v27Start, true, model: v27)
var v27Recipe = Recipe(name: "Qwen3.8 27B", startCommand: v27On, stopCommand: ""); v27Recipe.vllm = v27.id
check(!VLLM.adapterOn(v27Start) && VLLM.adapterOn(v27On) && !VLLM.adapterOn(VLLM.withAdapter(v27On, false, model: v27))
      && VLLM.withAdapter(v27On, true, model: v27) == v27On && v27.downloads.count == 2
      && v27On.contains("--max-lora-rank 128 --lora-modules qwen3-8-27b-super=/root/.cache/huggingface/hub/models--harness-hub--Qwen3.8-27B-super-adapter/snapshots/3358a71529ce56aba0095addd6a60a66d7c4228b")
      && v27Recipe.servedName == "qwen3-8-27b-super" && VLLM.drafts(of: v27On) == 2
      && VLLM.memoryFraction(of: v27On)! > VLLM.memoryFraction(of: v27Start)! + 0.02
      // A command saved with the adapter on but the model's own memory (an earlier build) is raised on load
      && VLLM.memoryFraction(of: VLLM.synced(VLLM.withMemory(v27On, 50), model: v27.id)) == VLLM.memoryFraction(of: v27On)
      && VLLM.memoryFraction(of: VLLM.synced(VLLM.withMemory(v27On, 70), model: v27.id)) == VLLM.memoryFraction(of: VLLM.withMemory(v27On, 70))
      && VLLM.withAdapter(vqStart, true, model: vq) == vqStart,
      "the 27B's adapter switches on and off once, is served as <name>-super, and models without one ignore it")
// vLLM: request limit, fixed KV cache (skips the memory profiling that fails on the GB10), and saved commands kept in step
let vu = VLLM.model("qwen3.8-27b-uncensored")!
let vuStart = VLLM.startCommand(vu, port: 18301, name: "u")
check(vuStart.contains("--max-num-seqs 8") && vuStart.contains("--kv-cache-memory-bytes 17500000000")
      && vuStart.contains(#"'{"method":"mtp","num_speculative_tokens":2}'"#) && !vqStart.contains("--kv-cache-memory-bytes"),
      "uncensored 27B starts with 8 requests and a fixed KV cache; models without a measured footprint keep profiling")
let vu60 = VLLM.withMemory(vuStart, 60, footprint: vu.footprintGB)
check(vu60.contains("--kv-cache-memory-bytes 27500000000") && vu60.components(separatedBy: "--kv-cache-memory-bytes").count == 2
      && vu60.components(separatedBy: "--gpu-memory-utilization").count == 2, "changing memory resizes the KV cache once")
let vuSaved = vuStart.replacingOccurrences(of: "--max-num-seqs 8", with: "--max-num-seqs 4")
    .replacingOccurrences(of: " --kv-cache-memory-bytes 17500000000", with: "")
    + #" --max-num-batched-tokens 8192 --async-scheduling --compilation-config '{"pass_config":{"fuse_act_quant":true},"max_cudagraph_capture_size":64}' --kernel-config '{"enable_flashinfer_autotune":true}'"#
let vuSynced = VLLM.synced(vuSaved, model: vu.id)
check(vuSynced.contains("--max-num-seqs 8") && vuSynced.contains("--kv-cache-memory-bytes") && !vuSynced.contains("async")
      && !vuSynced.contains("kernel-config") && !vuSynced.contains("batched") && VLLM.synced(vuSynced, model: vu.id) == vuSynced
      && VLLM.synced(vqStart, model: vq.id) == vqStart
      && VLLM.synced(vqStart.replacingOccurrences(of: "--max-num-seqs 4", with: "--max-num-seqs 16"), model: vq.id).contains("--max-num-seqs 16")
      && VLLM.synced(vuSynced.replacingOccurrences(of: "--max-num-seqs 8", with: "--max-num-seqs 12"), model: vu.id).contains("--max-num-seqs 12"),
      "saved commands get the limit and KV size once, lose unmeasured flags, and keep later edits; other models are untouched")
check(bash(vuSynced, syntaxOnly: true).0 == 0, "the synced start command parses")
check(VLLM.drafts(of: VLLM.withDrafts(vqStart, 0, model: vq)) == 0 && VLLM.drafts(of: VLLM.withDrafts(vqStart, 1, model: vq)) == 1
      && VLLM.context(of: VLLM.withContext(vqStart, 65_536)) == 65_536, "vLLM drafts and context flags round-trip")
check(VLLM.startCommand(vg, port: 1, name: "g").contains(#"'{"method":"mtp","model":"google/gemma-4-26B-A4B-it-assistant","num_speculative_tokens":2}'"#),
      "Gemma drafts from its assistant checkpoint")
check(VLLM.catalog.allSatisfy { $0.repo.revision?.count == 40 } && Set(VLLM.catalog.map(\.key)).isDisjoint(with: tfIDs),
      "vLLM models are pinned and their records don't clash with TensorFold's")
// Inkling runs on the shared image and drafts its own way
let vi = VLLM.model("inkling-2-mini")!, viStart = VLLM.startCommand(vi, port: 1, name: "i")
check(viStart.contains(VLLM.image + " thinkingmachines/Inkling-2-Mini")
      && viStart.contains(#"'{"method":"dspark","draft_sample_method":"probabilistic","num_speculative_tokens":7}'"#) && VLLM.drafts(of: viStart) == 7,
      "Inkling runs on the shared image with DSpark x7")
// A model on its own vLLM image: started, downloaded, deleted and checked with that image
var vx = vi; vx.image = "vllm/vllm-openai@sha256:" + String(repeating: "e", count: 64)
check(VLLM.startCommand(vx, port: 1, name: "x").contains(vx.image! + " thinkingmachines/Inkling-2-Mini")
      && VLLM.downloadScript(vx).contains("docker pull " + vx.image!) && VLLM.deleteScript(vx).contains("docker rmi " + vx.image!)
      && !VLLM.downloadScript(vg).contains("docker pull") && VLLM.catalog.allSatisfy { $0.image == nil },
      "a model with its own image runs, downloads and deletes with it; every catalog model uses the shared one")
// Saved commands on an older image move to this one; an older image alone reads as an update
check(VLLM.retiredImages.allSatisfy { old in VLLM.synced(viStart.replacingOccurrences(of: VLLM.image, with: old), model: vi.id) == VLLM.synced(viStart, model: vi.id) }
      && !VLLM.retiredImages.contains(VLLM.image) && VLLM.statusLines.contains("then echo 'VLLM|old'")
      && VLLM.removeScript(keeping: []).contains(VLLM.retiredImages[0]) && VLLM.retiredScript(keeping: []).contains(VLLM.retiredImages[2])
      && !VLLM.retiredScript(keeping: ["docker run " + VLLM.retiredImages[1] + " x"]).contains(VLLM.retiredImages[1])
      && !VLLM.removeScript(keeping: ["docker run " + VLLM.retiredImages[1] + " x"]).contains(VLLM.retiredImages[1])
      && VLLM.synced(viStart.replacingOccurrences(of: VLLM.image, with: vx.image!), model: vi.id).contains(vx.image!),
      "saved commands on an older vLLM image move to this one; Update and Remove clear older images no saved model runs; other images stay")
func words(_ s: String) -> [String] { s.split(separator: " ").map(String.init).sorted() }
// Saved Muse Glimmer commands from when it needed a patched model file lose that mount with the image it was for
let vm = VLLM.model("muse-glimmer-1.5-30b")!, vmStart = VLLM.startCommand(vm, port: 1, name: "m")
let vmPatched = { (image: String, key: String) in
    vmStart.replacingOccurrences(of: " " + VLLM.image, with: " -v \"$HOME/.local/share/spark-control/tensorfold-data/\(key).py:/usr/local/lib/python3.14/dist-packages/vllm/model_executor/models/muse_glimmer.py:ro\" " + image)
}
check(["vllm-muse-glimmer-1.5-30b", "vllm-muse-glimmer-1.5-30b-derisked"].allSatisfy { VLLM.synced(vmPatched(VLLM.retiredImages.last!, $0), model: vm.id) == vmStart }
      && VLLM.synced(vmPatched("me/vllm:1", vm.key), model: vm.id) == vmPatched("me/vllm:1", vm.key)
      && VLLM.synced(vmPatched(VLLM.retiredImages.last!, vm.key), model: nil) == vmPatched(VLLM.retiredImages.last!, vm.key)
      && !vmStart.contains(".py:") && VLLM.deleteScript(vm).contains("vllm-muse-glimmer-1.5-30b\".py"),
      "a saved Muse Glimmer drops its patched model file on the new image; other images and custom models keep theirs")
let vmd = VLLM.model("muse-glimmer-1.5-30b-derisked")!, vmdStart = VLLM.startCommand(vmd, port: 1, name: "md")
let vmdOG = VLLM.startCommand(vmd.tuned(.og), port: 1, name: "md")
check(vmdStart.contains("Blackfrost-Research/Muse-Glimmer-1.5-30B-DERISKED-NVFP4 --revision " + vmd.repo.revision!)
      && vmdStart.contains(#""model":"meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant","num_speculative_tokens":15"#)
      && vmd.modeChoices == [.yap, .og]
      && words(VLLM.withMode(VLLM.withMode(vmdOG, from: .og, to: .yap, model: vmd), from: .yap, to: .og, model: vmd)) == words(vmdOG)
      && bash(vmdStart, syntaxOnly: true).0 == 0 && bash(vmdOG, syntaxOnly: true).0 == 0,
      "Muse Glimmer Derisked serves Blackfrost's NVFP4 checkpoint with the DFlash-2 drafter, and Yap/OG modes")
let vmOG = VLLM.startCommand(vm.tuned(.og), port: 1, name: "m")
let vmLoreSaved = vmStart.replacingOccurrences(of: " --kv-cache-dtype fp8", with: "") + " --attention-backend FLASHINFER"
var vmLore = Recipe(name: "m", startCommand: vmLoreSaved, stopCommand: ""); vmLore.vllm = vm.id; vmLore.mode = .lore
let vmLoreNow = vmLore.migrated(defaultPort: 1)
check(vm.modeChoices == [.yap, .og] && VLLM.legacyMode(vm.id) == .og
      && vmStart.contains(#"--kernel-config '{"linear_backend_per_quant""#) && vmStart.contains(#""attention_backend":"TRITON_ATTN","model""#)
      && vmStart.contains("--kv-cache-dtype fp8") && vmOG.contains("--max-num-batched-tokens 8192") && !vmOG.contains("TRITON_ATTN") && !vmOG.contains("--limit-mm")
      && words(VLLM.withMode(VLLM.withMode(vmOG, from: .og, to: .yap, model: vm), from: .yap, to: .og, model: vm)) == words(vmOG)
      && vmLoreNow.mode == .yap && !vmLoreNow.startCommand.contains("FLASHINFER") && vmLoreNow.startCommand.contains(" --kv-cache-dtype fp8"),
      "Muse Glimmer: Yap adds the faster kernels without video, OG is the recipe; saved ones are OG, a saved Lore becomes Yap")
let vq4 = VLLM.model("qwen4-35b-a3b")!, vq4Start = VLLM.startCommand(vq4.tuned(.og), port: 18305, name: "qwen4-35b-a3b")
check(vq4Start.contains(VLLM.image + " Qwen/Qwen4-35B-A3B-FP8 --revision aeea6b313e3ce2b4df043194bcb0aa3a5a25ec9c")
      && vq4Start.contains("--reasoning-parser qwen4 --enable-auto-tool-choice --tool-call-parser qwen4")
      && vq4Start.contains("--trust-remote-code --disable-flashinfer-autotune --kv-cache-dtype fp8 --attention-config.indexer_kv_dtype fp8 --max-model-len 262144 --gpu-memory-utilization 0.75")
      && vq4Start.hasSuffix(#" --speculative-config '{"method":"mtp","index_share_for_mtp_iteration":true,"num_speculative_tokens":3}'"#)
      && VLLM.drafts(of: vq4Start) == 3 && VLLM.contextOptions(vq4) == [32_768, 65_536, 131_072, 262_144, 524_288, 1_048_576],
      "Qwen4 35B-A3B OG is vLLM's recipe: qwen4 parsers, FP8 KV cache, MTP x3, 262k in 98 GB")
check(VLLM.synced(vq4Start.replacingOccurrences(of: vq4.repo.revision!, with: "4d35041fcd017a5608bd83bb65388757919d029c"), model: vq4.id, mode: .og)
        .contains("Qwen/Qwen4-35B-A3B-FP8 --revision " + vq4.repo.revision!)
      && VLLM.downloadScript(vq4).contains(#"hfprune '\''models--Qwen--Qwen4-35B-A3B-FP8'\'' '\''"# + vq4.repo.revision! + #"'\''"#),
      "a saved command follows a moved pin, and its download removes the old revision")
// hfprune on a fake hf 2.x cache: snapshot -> repo blob link -> shared store file.
let pruneHub = FileManager.default.temporaryDirectory.appending(path: "hfprune-\(getpid())")
let pruneScript = """
set -e; H=\(SSH.quote(pruneHub.path)); R="$H/models--a--b"
mkdir -p "$R/snapshots/old" "$R/snapshots/new" "$R/snapshots/ref" "$R/refs" "$R/blobs" "$H/models--c--d/blobs" "$H/blobs/x"
for h in same oldonly shared newonly refonly; do echo $h > "$H/blobs/x/$h"; ln -s ../../blobs/x/$h "$R/blobs/s$h"; done
ln -s ../../blobs/x/shared "$H/models--c--d/blobs/sshared"
for f in same oldonly shared; do ln -s ../../blobs/s$f "$R/snapshots/old/$f"; done
for f in same newonly; do ln -s ../../blobs/s$f "$R/snapshots/new/$f"; done
ln -s ../../blobs/srefonly "$R/snapshots/ref/f"; echo -n ref > "$R/refs/main"; echo part > "$R/blobs/sx.incomplete"
\(HF.pruneFunction)
hfprune models--a--b new
cd "$H"; find . \\( -type f -o -type l \\) | sort | tr '\\n' ' '
"""
let (pruneCode, pruneOut) = bash(pruneScript)
try? FileManager.default.removeItem(at: pruneHub)
check(pruneCode == 0 && pruneOut == "./blobs/x/newonly ./blobs/x/refonly ./blobs/x/same ./blobs/x/shared ./models--a--b/blobs/snewonly ./models--a--b/blobs/srefonly ./models--a--b/blobs/ssame ./models--a--b/blobs/sx.incomplete ./models--a--b/refs/main ./models--a--b/snapshots/new/newonly ./models--a--b/snapshots/new/same ./models--a--b/snapshots/ref/f ./models--c--d/blobs/sshared ",
      "hfprune drops an unpinned revision and the files only it used, keeping refs, other repos' files and unfinished downloads: \(pruneOut)")
let vq4Lore = VLLM.startCommand(vq4.tuned(.lore), port: 18305, name: "qwen4-35b-a3b")
check(vq4Lore == vq4Start.replacingOccurrences(of: " --max-model-len", with: " --max-num-batched-tokens 16384 --max-model-len")
        .replacingOccurrences(of: #"true,"num_speculative_tokens""#, with: #"true,"draft_lm_head_quantization":"nvfp4","num_speculative_tokens""#),
      "Qwen4 Lore is the former Fast entry: OG plus the NVFP4 drafter head and 16k batched tokens")
let vq4Yap = VLLM.startCommand(vq4, port: 18305, name: "qwen4-35b-a3b")
check(vq4Yap == vq4Lore.replacingOccurrences(of: " --max-model-len 262144 --gpu-memory-utilization 0.75",
                                             with: " --moe-backend triton " + VLLM.qwen4Yap.joined(separator: " ") + " --max-model-len 1048576 --gpu-memory-utilization 0.54")
      && vq4Yap.contains(#" --quantization-config '{"targets":{"re:.*\\.linear_attn\\.(in_proj_qkvz|out_proj)$":"fp8_per_channel","#)
      && vq4.tuned(.yap) == vq4 && vq4.modeChoices == [.yap, .lore, .og] && VLLM.model("qwen4-35b-a3b-fast") == nil,
      "Qwen4 Yap, the default, is Lore plus triton, an FP8 trunk and the N-gram table on disk, at 1M in 70 GB; the Fast entry is gone")
let vq4n = VLLM.model("qwen4-35b-a3b-nvfp4")!, vq4nStart = VLLM.startCommand(vq4n.tuned(.og), port: 18306, name: "qwen4-35b-a3b-nvfp4")
check(vq4nStart.contains(VLLM.image + " RadixArk/Qwen4-35B-A3B-NVFP4 --revision b5e5f103d0413640b83981af5b9cb932fd0e6d53")
      && vq4nStart.contains("--quantization modelopt_mixed --trust-remote-code")
      && VLLM.drafts(of: vq4nStart) == 3 && VLLM.context(of: vq4nStart) == 262_144 && VLLM.memoryFraction(of: vq4nStart) == 0.62,
      "RadixArk Qwen4 NVFP4 OG runs on the Qwen4 preview image with --quantization modelopt_mixed and MTP x3")
let vq4nLore = VLLM.startCommand(vq4n.tuned(.lore), port: 18306, name: "qwen4-35b-a3b-nvfp4"), vq4nYap = VLLM.startCommand(vq4n, port: 18306, name: "qwen4-35b-a3b-nvfp4")
check(vq4nLore == vq4nStart.replacingOccurrences(of: " --max-model-len", with: " --max-num-batched-tokens 16384 --max-model-len")
        .replacingOccurrences(of: #"true,"num_speculative_tokens""#, with: #"true,"draft_lm_head_quantization":"nvfp4","num_speculative_tokens""#)
      && vq4nYap == vq4nLore.replacingOccurrences(of: " --max-model-len 262144 --gpu-memory-utilization 0.62",
                                                 with: " " + VLLM.qwen4Yap.joined(separator: " ") + " --max-model-len 1048576 --gpu-memory-utilization 0.41")
      && VLLM.model("qwen4-35b-a3b-nvfp4-fast") == nil,
      "Qwen4 NVFP4 Lore is the former NVFP4 Fast; Yap adds the FP8 trunk and disk N-gram table (no triton) at 1M in 54 GB")
let vq4nOld = vq4nStart.replacingOccurrences(of: "--kv-cache-dtype fp8 --attention", with: "--kv-cache-dtype nvfp4 --attention")
    .replacingOccurrences(of: "--gpu-memory-utilization 0.62", with: "--gpu-memory-utilization 0.38"), vq4nSynced = VLLM.synced(vq4nOld, model: vq4n.id, mode: .og)
check(vq4nOld.contains("nvfp4 --attention") && vq4nSynced.contains("--kv-cache-dtype fp8 --attention") && VLLM.memoryFraction(of: vq4nSynced) == 0.62
      && VLLM.synced(vq4nStart, model: vq4n.id, mode: .og) == vq4nStart && VLLM.synced(vq4Yap, model: vq4.id, mode: .yap) == vq4Yap
      && VLLM.synced(vq4Lore, model: vq4.id, mode: .lore) == vq4Lore,
      "saved Qwen4 commands move off the NVFP4 KV cache (no CAKE kernels on GB10) to FP8 at the mode's memory; current ones stay")
// Switching modes swaps only the flags that differ, keeps the context and drafts, and resets memory to the mode's
let loreToYap = VLLM.withMode(vq4Lore, from: .lore, to: .yap, model: vq4), yapToLore = VLLM.withMode(loreToYap, from: .yap, to: .lore, model: vq4)
let yapToOG = VLLM.withMode(vq4Yap, from: .yap, to: .og, model: vq4)
check(words(loreToYap) == words(VLLM.withContext(vq4Yap, 262_144)) && words(yapToLore) == words(vq4Lore)
      && words(yapToOG) == words(VLLM.withContext(vq4Start, 1_048_576)) && VLLM.memoryFraction(of: yapToOG) == 0.75
      && VLLM.drafts(of: VLLM.withMode(VLLM.withDrafts(vq4Lore, 2, model: vq4.tuned(.lore)), from: .lore, to: .yap, model: vq4)) == 2
      && VLLM.items(["--a", "1", "--b", "--c", "x", "y"]) == ["--a 1", "--b", "--c x y"],
      "switching modes swaps the differing flags and back again, keeping context and drafts")
var picked = Recipe(name: "q", startCommand: vq4Lore, stopCommand: ""); picked.vllm = vq4.id; picked.mode = .lore; picked.memoryMeasured = true
picked.switchMode(to: .yap)
check(picked.mode == .yap && picked.startCommand == loreToYap && picked.memoryGB != nil && !picked.memoryMeasured,
      "picking a mode on the model page saves the mode, its command and its memory")
// Saved before modes: Fast models join the merged entry as Lore with their command untouched, plain ones become OG,
// ones that already gained Yap's flags are Yap, and models without modes get none
func saved(_ id: String, _ cmd: String) -> Recipe { var r = Recipe(name: id, startCommand: cmd, stopCommand: ""); r.vllm = id; return r.migrated(defaultPort: 18300) }
let mLore = saved("qwen4-35b-a3b-fast", vq4Lore), mYap = saved("qwen4-35b-a3b-fast", vq4Yap), mOG = saved("qwen4-35b-a3b", vq4Start)
let mN = saved("qwen4-35b-a3b-nvfp4-fast", vq4nLore), mG = saved(vg.id, VLLM.startCommand(vg, port: 1, name: "g"))
check(mLore.vllm == vq4.id && mLore.mode == .lore && mLore.startCommand == vq4Lore && mYap.mode == .yap && mYap.startCommand == vq4Yap
      && mOG.vllm == vq4.id && mOG.mode == .og && mOG.startCommand == vq4Start && mN.vllm == vq4n.id && mN.mode == .lore
      && mN.startCommand == vq4nLore && mG.mode == nil && VLLM.legacyMode(vg.id) == nil && mLore.migrated(defaultPort: 18300) == mLore,
      "saved Qwen4 models move into the merged entries in the mode they ran, with their commands kept")
let runJSON = #"{"model":"m","started":"2026-12-05T00:00:00","exactSizing":true,"single":[],"batch":[]}"#
let oldRun = try? JSONDecoder().decode(Benchmark.Result.self, from: Data(runJSON.utf8))
let loreRun = try? JSONDecoder().decode(Benchmark.Result.self, from: Data(runJSON.replacingOccurrences(of: "}", with: #","mode":"lore"}"#).utf8))
check(oldRun != nil && oldRun?.mode == nil && loreRun?.mode == .lore, "benchmark runs load with or without a mode")
var viRecipe = Recipe(name: "Inkling 2 Mini", startCommand: viStart, stopCommand: "", upstreamModel: "inkling-2-mini")
check(VLLM.contextOptions(vi) == [32_768, 65_536, 131_072, 262_144, 524_288, 1_048_576] && !VLLM.contextOptions(vq).contains(524_288),
      "1M-window models offer 512k; 262k models don't")
// Inkling's memory follows its context: 262k fits the default 50 GB, 512k and 1M raise it; saved commands are fixed on load
let vi512 = VLLM.withContext(viStart, 524_288), viRaised = VLLM.synced(vi512, model: vi.id)
check(VLLM.memoryFraction(of: viStart) == 0.38 && VLLM.memoryFraction(of: VLLM.fitted(vi512, vi))! * VLLM.gb10Memory / 1e9 >= 53
      && VLLM.memoryFraction(of: VLLM.fitted(VLLM.withContext(viStart, 1_048_576), vi))! * VLLM.gb10Memory / 1e9 >= 77
      && viRaised == VLLM.fitted(vi512, vi) && VLLM.synced(viRaised, model: vi.id) == viRaised
      && VLLM.fitted(VLLM.withMemory(vi512, 90), vi) == VLLM.withMemory(vi512, 90) && VLLM.fitted(vqStart, vq) == vqStart,
      "a larger context raises memory to fit one full request, never lowers it, and leaves unmeasured models alone")
check(viRecipe.hasReasoning && viRecipe.takesImages, "Inkling counts as reasoning (its --reasoning-parser) and takes images")
viRecipe.reasoning = false
check(!viRecipe.hasReasoning, "the reasoning toggle still overrides the guess")
for (name, s) in [("vllm start", vqStart), ("qwen4 start", vq4Start), ("qwen4 download", VLLM.downloadScript(vq4)), ("qwen4 delete", VLLM.deleteScript(vq4)), ("qwen4 nvfp4 start", vq4nStart), ("inkling download", VLLM.downloadScript(vi)), ("inkling delete", VLLM.deleteScript(vi)), ("status", TensorFold.statusScript()), ("vllm stop", VLLM.stopCommand("q")), ("tf stop", TensorFold.stopCommand(port: 18301)), ("vllm pull", VLLM.pullScript), ("vllm remove", VLLM.removeScript(keeping: [])), ("vllm retired", VLLM.retiredScript(keeping: [])),
                  ("vllm download", VLLM.downloadScript(vg)), ("vllm delete", VLLM.deleteScript(vg))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
check(VLLM.downloadScript(vg).contains("HF_TOKEN_PATH=/tmp/hf-token"), "vLLM downloads see the hf auth login token, so gated repos download")
// vLLM download uses local hf when installed (with HF_HUB_CACHE exported for every repo), falling back to docker run when absent
let vdlHome = FileManager.default.temporaryDirectory.appending(path: "vllm-dl-\(getpid())")
try! FileManager.default.createDirectory(at: vdlHome.appending(path: ".local/bin"), withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: vdlHome.appending(path: "bin"), withIntermediateDirectories: true)
let vdlHF = vdlHome.appending(path: ".local/bin/hf")
let vdlDocker = vdlHome.appending(path: "bin/docker")
try! Data("#!/bin/sh\necho \"hf[$HF_HUB_CACHE] $*\" >> \"$HOME/calls\"\n".utf8).write(to: vdlHF)
try! Data("#!/bin/sh\necho \"docker $*\" >> \"$HOME/calls\"\n".utf8).write(to: vdlDocker)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vdlHF.path)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: vdlDocker.path)
let vdlEnv = ["HOME": vdlHome.path, "PATH": vdlHome.appending(path: "bin").path + ":/usr/bin:/bin"]
_ = bash(VLLM.downloadScript(vg) + "\nwait", env: vdlEnv)
Thread.sleep(forTimeInterval: 1)
let vdlLocalCalls = (try? String(contentsOf: vdlHome.appending(path: "calls"), encoding: .utf8)) ?? ""
let vdlLocalOK = FileManager.default.fileExists(atPath: vdlHome.appending(path: ".local/share/spark-control/tensorfold-data/\(vg.key).ok").path)
try? FileManager.default.removeItem(at: vdlHF)
try? FileManager.default.removeItem(at: vdlHome.appending(path: "calls"))
_ = bash(VLLM.downloadScript(vg) + "\nwait", env: vdlEnv)
Thread.sleep(forTimeInterval: 1)
let vdlFallbackCalls = (try? String(contentsOf: vdlHome.appending(path: "calls"), encoding: .utf8)) ?? ""
let vdlFallbackOK = FileManager.default.fileExists(atPath: vdlHome.appending(path: ".local/share/spark-control/tensorfold-data/\(vg.key).ok").path)
try? FileManager.default.removeItem(at: vdlHome)
let vdlHub = vdlHome.appending(path: ".cache/huggingface/hub").path
check(vdlLocalCalls == "hf[\(vdlHub)] download \(vg.repo.id) --revision \(vg.repo.revision!)\nhf[\(vdlHub)] download \(vg.drafter!.id)\n"
      && vdlLocalOK && !vdlLocalCalls.contains("docker")
      && vdlFallbackCalls.hasPrefix("docker run ") && vdlFallbackOK,
      "vLLM downloads prefer the Spark's local hf CLI when installed and fall back to docker run otherwise: local=\(vdlLocalCalls) fallback=\(vdlFallbackCalls)")
check(TensorFold.parseStatus("VLLM|ready\nMODEL|vllm-qwen3.6-35b-a3b|running|7|x").vllm == "ready", "vLLM status parses")
check(!TensorFold.uninstallScript(models: TensorFold.catalog).contains(#"rm -rf "$D""#), "removing TensorFold keeps the shared data folder")

// ComfyUI
for (name, s) in [("comfy install", ComfyUI.installScript), ("comfy remove", ComfyUI.removeScript), ("comfy start", ComfyUI.startScript),
                  ("comfy stop", ComfyUI.stopCommand), ("comfy download", ComfyUI.downloadScript(ComfyUI.catalog[0])),
                  ("comfy delete", ComfyUI.deleteScript(ComfyUI.catalog[0]))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
let cst = TensorFold.parseStatus("COMFY|v0.45.0|running\nMODEL|comfy-z-image-turbo|running|42|› x")
check(cst.comfyVersion == "v0.45.0" && cst.comfyRunning && cst.models["comfy-z-image-turbo"]?.bytes == 42
      && TensorFold.parseStatus("COMFY||").comfyVersion == nil, "ComfyUI status parses")
check(ComfyUI.catalog.allSatisfy { m in m.files.allSatisfy { f in f.url.contains(try! Regex("/resolve/[0-9a-f]{40}/")) && f.url.hasSuffix("/" + (f.path as NSString).lastPathComponent) } }
      && ComfyUI.startScript.contains("--listen 127.0.0.1") && ComfyUI.startScript.contains("TORCH_DISABLE_NATIVE_JIT=1 nohup") && !ComfyUI.catalog.contains { $0.template.isEmpty }, "ComfyUI models are pinned and the server stays on the Spark's loopback")

// Unsloth Studio
for (name, s) in [("unsloth install", Unsloth.installScript), ("unsloth remove", Unsloth.removeScript),
                  ("unsloth start", Unsloth.startScript), ("unsloth stop", Unsloth.stopCommand), ("unsloth status", Unsloth.statusLines)] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
let ust = TensorFold.parseStatus("UNSLOTH|2026.12.12|running")
check(ust.unslothVersion == "2026.12.12" && ust.unslothRunning && TensorFold.parseStatus("UNSLOTH||").unslothVersion == nil,
      "Unsloth status parses")
check(Unsloth.startScript.contains("studio -H 127.0.0.1 -p \(Unsloth.port)") && Unsloth.installer.contains(try! Regex("/[0-9a-f]{40}/install\\.sh$")),
      "Unsloth Studio stays on the Spark's loopback and its installer is pinned")
// The pattern finds Studio however it was launched, and not the scripts that look for it.
let usPattern = Unsloth.serverPattern.replacingOccurrences(of: "'", with: "'\\''")
let usMatch = bash("""
for a in '/home/a/.local/share/spark-control/unsloth/unsloth_studio/bin/python /home/a/.local/share/spark-control/unsloth/unsloth_studio/bin/unsloth studio -H 127.0.0.1 -p 8890' \\
         '/home/a/.local/share/spark-control/unsloth/unsloth_studio/bin/python /home/a/.local/share/spark-control/unsloth/unsloth_studio/lib/python3.12/site-packages/studio/backend/run.py --host 127.0.0.1' \\
         'bash -c sh /home/a/.local/share/spark-control/unsloth/install.sh' \\
         \(SSH.quote("bash -c " + Unsloth.startScript)); do
  echo "$a" | grep -Eq '\(usPattern)' && echo y || echo n
done
""").1.trimmingCharacters(in: .whitespacesAndNewlines)
check(usMatch == "y\ny\nn\nn", "Unsloth's server pattern matches only Studio: \(usMatch)")

// Spark monitor, from a GB10's real output
let mon1 = SparkMonitor.parse("""
MEM|127533224 91119260 16777212 16776892 
CPU|cpu  98941 629 120915 22947236 19078 0 5465 0 0 0
CPU|cpu0 5000 0 6000 1140000 900 0 200 0 0 0
LOAD|0.98 0.59 0.38
GPU|96, 80, 89.05, 2340
PROC|29441|/home/abhi/.local/share/spark-control/comfyui/venv/bin/python /home/abhi/.local/share/spark-control/comfyui/ComfyUI/main.py --listen 127.0.0.1
PROC|1000|python3 -m vllm.entrypoints.openai.api_server
PROC|2000|VLLM::EngineCore vllm
TZ|87600
TZ|71100
NVME|54850
DISK|3936289308672 617997856768 3118262317056
""")
check(mon1.memTotal == 127533224 * 1024 && mon1.memUsed == (127533224 - 91119260) * 1024 && mon1.gpuTemp == 80 && mon1.power == 89.05
      && mon1.zones == [87.6, 71.1] && mon1.nvmeTemp == 54.85 && mon1.diskFree == 3118262317056 && mon1.coreCount == 1,
      "Spark monitor sample parses")
check(mon1.processes.map(\.name) == ["ComfyUI", "vLLM"] && mon1.processes[1].bytes == 3000 * 1_048_576,
      "GPU processes are named and an engine's processes are summed")
var mon2 = mon1
mon2.cpuTimes["cpu0"] = [5300, 0, 6100, 1140600, 900, 0, 0, 0, 0, 0].map { Int64($0) }
mon2.cpuTimes["cpu0"]![6] = 200
check(SparkMonitor.cpuPercent("cpu0", from: mon1, to: mon2) == 40, "CPU busy share comes from jiffy deltas")
check(SparkMonitor.parse("GPU|[N/A], [N/A], [N/A], [N/A]").gpuUtil == nil, "missing GPU readings stay empty")
let store = SparkMonitor.parseStorage("DU|Hugging Face cache|285788099522\nDU|ComfyUI|58777820794\nDOCKER|96.61GB")
check(store.folders.count == 2 && store.folders[0].1 == 285788099522 && store.docker == "96.61 GB", "storage parses")
check(bash(SparkMonitor.script, syntaxOnly: true).0 == 0 && bash(SparkMonitor.storageScript, syntaxOnly: true).0 == 0, "monitor scripts parse")
let shut = SparkMonitor.parseShutdowns("""
reboot   system boot  2026-11-27T22:59:37+05:30   still running
shutdown system down  2026-11-27T22:57:23+05:30 - 2026-11-27T22:59:37+05:30  (00:02)
reboot   system boot  2026-11-27T22:55:10+05:30 - 2026-11-27T22:57:23+05:30  (00:02)
reboot   system boot  2026-11-27T01:06:43+05:30 - 2026-11-27T22:47:35+05:30  (21:40)

wtmp begins 2026-11-27T01:06:43+05:30
JOURNAL|[{"index":-1,"first_entry":1795721804000000,"last_entry":1795770000000000}]
""")
check(shut.sessions.count == 2 && !shut.sessions[0].forced && shut.sessions[1].forced, "a boot followed by another boot was forced; the running one is skipped")
check(shut.sessions[1].end == Date(timeIntervalSince1970: 1795770000), "a forced shutdown's time comes from the journal's matching boot")
check(shut.since == ISO8601DateFormatter().date(from: "2026-11-27T01:06:43+05:30"), "history starts at the first record")
check(bash(SparkMonitor.shutdownsScript, syntaxOnly: true).0 == 0, "shutdowns script parses")

// Running side by side
check(VLLM.memoryFraction(of: vqStart) == 0.38 && VLLM.memoryFraction(of: VLLM.withMemory(vqStart, 65)) == 0.5
      && vqStart.contains("--name spark-vllm-qwen3.6-35b-a3b "), "vLLM takes its model's memory share and its own container")
check(TensorFold.stopCommand(port: 18301).contains("--port 18301( |$)") && !TensorFold.stopCommand(port: 18301).contains("--port 18300"),
      "TensorFold stops only the server on its port")
check(bash("p='[t]ensorfold-native serve .*--port 18301( |$)'; echo 'tensorfold-native serve m --host 0.0.0.0 --port 18301 --name x' | grep -Eq \"$p\" && ! echo 'tensorfold-native serve m --port 183010 --name x' | grep -Eq \"$p\"").0 == 0,
      "the port pattern matches its port and not a longer one")
var legacy = Recipe(name: "Q", startCommand: "docker rm -f spark-vllm >/dev/null 2>&1; exec docker run --rm --name spark-vllm --gpus all", stopCommand: "x", upstreamModel: "q")
legacy.vllm = "qwen3.6-35b-a3b"
var legacyTF = Recipe(name: "T", startCommand: "tf serve", stopCommand: TensorFold.legacyStopCommand)
legacyTF.tensorfold = "qwen3.8-27b"
check(legacy.migrated(defaultPort: 18300).startCommand.contains("--name spark-vllm-q ")
      && legacy.migrated(defaultPort: 18300).stopCommand == VLLM.stopCommand("q")
      && legacyTF.migrated(defaultPort: 18300).stopCommand == TensorFold.stopCommand(port: 18300),
      "models added earlier are migrated to stop only themselves")
var switched = Recipe(name: "U", startCommand: "\"$HOME/tf\" serve org/M --port 18304 --name m-tensorfold --api-key-file k", stopCommand: "x", upstreamModel: "m")
switched.tensorfold = "m"
var vlServed = Recipe(name: "V", startCommand: "exec docker run --rm --name spark-vllm-m img org/M --served-model-name m --api-key k", stopCommand: "x", upstreamModel: "old")
vlServed.vllm = "m"
check(switched.migrated(defaultPort: 18300).upstreamModel == "m-tensorfold" && vlServed.servedName == "m"
      && Recipe(name: "P", startCommand: "some-server run --name x", stopCommand: "").servedName == nil,
      "the backend model ID follows the name the start command serves")
var renamed = Recipe(name: "Qwen3.8 27B (TensorFold)", startCommand: "x", stopCommand: "").migrated(defaultPort: 18300)
renamed.name = "Qwen Uncensored"
var unset = Recipe(name: "New", startCommand: "", stopCommand: "")
unset.freezeAPI()
check(renamed.apiID == "qwen3.8-27b-tensorfold" && renamed.answers(to: "qwen3.8-27b-tensorfold") && unset.api == nil,
      "renaming a model keeps its API model name; a blank model's isn't fixed yet")

// Configs saved by older versions still load: missing keys take their defaults.
let oldConfig = #"{"recipes":[{"id":"6F9A4C3E-1B2D-4E5F-8A7B-9C0D1E2F3A4B","name":"Old","startCommand":"s","stopCommand":"t","enabled":false,"rules":[]}],"gateway":{"port":18081}}"#
let old = try? JSONDecoder().decode(Config.self, from: Data(oldConfig.utf8))
check(old?.recipes.first?.name == "Old" && old?.recipes.first?.enabled == false && old?.recipes.first?.memoryMeasured == false
      && old?.recipes.first?.timeout == 600 && old?.gateway.port == 18081 && old?.gateway.autoSwap == true,
      "a config from an older version loads, with defaults for newer fields")
var full = Config.seed
full.recipes[0].memoryGB = 42
full.recipes[0].memoryMeasured = true
check((try? JSONDecoder().decode(Config.self, from: JSONEncoder().encode(full))) == full, "a saved config reads back unchanged")

// Model list shared through the Spark
let mine = Recipe(name: "Mine", startCommand: "m", stopCommand: "")
let theirs = Recipe(name: "Theirs", startCommand: "t --context 65536", stopCommand: "")
let shared = SharedModels(updated: Date(timeIntervalSince1970: 100), recipes: [theirs])
check(shared.merged(into: [mine], local: Date(timeIntervalSince1970: 200)) == nil
      && shared.merged(into: [mine], local: Date(timeIntervalSince1970: 50)) == [theirs]
      && shared.merged(into: Config.seed.recipes + [mine, theirs, Recipe(name: "New Model", startCommand: " ", stopCommand: "")], local: nil) == [theirs, mine]
      && SharedModels(updated: .now, recipes: [theirs, Recipe(name: "New Model", startCommand: "", stopCommand: "")]).merged(into: [], local: nil) == [theirs],
      "the newer list wins; a Mac's first sync keeps its own models but not the starter ones or blank ones")
check((try? JSONDecoder().decode(SharedModels.self, from: JSONEncoder().encode(shared)))?.recipes == [theirs], "the shared list reads back")
check((try? JSONDecoder().decode(SharedModels.self, from: JSONEncoder().encode(SharedModels(updated: .now, recipes: [], autoSwap: false))))?.autoSwap == false
      && (try? JSONDecoder().decode(SharedModels.self, from: JSONEncoder().encode(shared)))?.autoSwap == nil, "auto-switch is shared")

// Coding tool configs
let gw = ClientTool.Gateway(baseURL: "http://localhost:18080/v1", apiKey: "sk-local")
var vl = Recipe(name: "Qwen3.8 27B", startCommand: "x", stopCommand: "", priceIn: 0.2, priceOut: 0.8)
let textOnly = Recipe(name: "Nemotron Lightning", startCommand: "x", stopCommand: "")
check(Recipe(name: "Arete 27B", startCommand: "tensorfold serve", stopCommand: "", tensorfold: "arete-27b").hasReasoning, "a model with known effort levels reasons")
check(vl.hasReasoning && vl.takesImages && textOnly.hasReasoning && !textOnly.takesImages, "capabilities guessed from the name")
check(Recipe(name: "Mistral Nemochonk Nano", startCommand: "x", stopCommand: "").takesImages, "Mistral 5 Nano (NemoChonk) takes images")
check(!Recipe(name: "Qwen3.6", startCommand: "tensorfold serve", stopCommand: "", tensorfold: "q").takesImages
      && Recipe(name: "Gemma", startCommand: "tensorfold serve --vision", stopCommand: "", tensorfold: "g").takesImages,
      "TensorFold models take images only with --vision")
let tfq = Recipe(name: "Qwen3.8 27B", startCommand: "tensorfold serve q --drafter d", stopCommand: "", tensorfold: "qwen3.8-27b")
var tfOff = tfq; tfOff.images = false
check(tfq.migrated(defaultPort: 8000).takesImages && !tfOff.migrated(defaultPort: 8000).takesImages
      && TensorFold.withVision(TensorFold.withVision(tfq.startCommand, true), false) == tfq.startCommand
      && TensorFold.withVision(TensorFold.withVision(tfq.startCommand, true), true) == TensorFold.withVision(tfq.startCommand, true),
      "saved Qwen3.8 27B gains --vision unless turned off; the flag toggles cleanly")
var tfOld = tfq; tfOld.startCommand += " --vision"
var tfHand = tfq; tfHand.startCommand += " --vision --vision-max-images 8"
check(tfOld.migrated(defaultPort: 8000).startCommand.hasSuffix(" --vision --vision-max-images 64 --vision-image-tokens 65536")
      && tfHand.migrated(defaultPort: 8000).startCommand.hasSuffix(" --vision --vision-max-images 8 --vision-image-tokens 65536")
      && TensorFold.withVision(tfHand.startCommand, false) == tfq.startCommand
      && TensorFold.startCommand(TensorFold.model("gemma-4-31b")!, binary: "tf", port: 1).contains(" --vision --vision-max-images 64 --vision-image-tokens 65536"),
      "image limits: new and saved models get 64 images in 65,536 tokens, a hand-set limit stays, Images off drops them all")
vl.images = false
check(!vl.takesImages, "the toggle overrides the guess")
vl.images = nil

let kiloIn = """
{
  "$schema": "https://app.kilo.ai/config.json",
  // a comment
  "provider": { "other": { "name": "Other" }, "spark-control": { "name": "Old" } },
  "model": "openrouter/x",
}
"""
let kiloOut = try! ClientTool.kilo.apply(to: kiloIn, models: [vl, textOnly], gateway: gw)
let kj = try! JSONSerialization.jsonObject(with: Data(kiloOut.utf8)) as! [String: Any]
let kp = (kj["provider"] as! [String: Any])
let sc = kp["spark-control"] as! [String: Any]
let kvl = (sc["models"] as! [String: Any])["qwen3.8-27b"] as! [String: Any]
check(kp["other"] != nil && kj["model"] as? String == "openrouter/x" && sc["npm"] as? String == "@openrouter/ai-sdk-provider"
      && (sc["options"] as! [String: Any])["apiKey"] as? String == "sk-local"
      && kvl["attachment"] as? Bool == true && kvl["reasoning"] as? Bool == true
      && (kvl["cost"] as! [String: Any])["output"] as? Double == 0.8
      && ((sc["models"] as! [String: Any])["nemotron-lightning"] as! [String: Any])["attachment"] as? Bool == false,
      "Kilo: provider replaced via the OpenRouter SDK, the rest kept")
let kv = kvl["variants"] as! [String: [String: Any]]
func effort(_ v: [String: Any]?) -> String? { (v?["reasoning"] as? [String: Any])?["effort"] as? String }
check(Set(kv.filter { $0.value["disabled"] == nil }.keys) == ["off", "low", "medium", "xhigh"]
      && effort(kv["off"]) == "none" && effort(kv["xhigh"]) == "xhigh"
      && ["none", "minimal", "high", "max"].allSatisfy { kv[$0]?["disabled"] as? Bool == true },
      "Kilo: Qwen3.8 variants off, low, medium, xhigh; Kilo's other effort names disabled")
let onOff = ClientTool.kilo.apply
let q36Kilo = ((try! JSONSerialization.jsonObject(with: Data(try! onOff("", [Recipe(name: "Qwen3.6 35B", startCommand: "x", stopCommand: "")], gw).utf8)) as! [String: Any])["provider"] as! [String: Any])
let q36v = (((q36Kilo["spark-control"] as! [String: Any])["models"] as! [String: Any])["qwen3.6-35b"] as! [String: Any])["variants"] as! [String: [String: Any]]
check(Set(q36v.filter { $0.value["disabled"] == nil }.keys) == ["off", "on"] && effort(q36v["on"]) == "high", "Kilo: on/off models get Off and On")
check(try! ClientTool.kilo.apply(to: kiloOut, models: [vl, textOnly], gateway: gw) == kiloOut && ClientTool.kilo.isAdded(kiloOut),
      "Kilo: applying twice changes nothing")

let ixIn = #"{"indexing": {"provider": "openrouter", "model": "openai/text-embedding-3-small", "dimension": 1536, "vectorStore": "lancedb", "openrouter": {"apiKey": "k"}}, "model": "x"}"#
let ix = ClientTool.kiloIndexing(in: try! ClientTool.kiloIndexing(ixIn, model: "qwen3-embedding-0.6b", dimension: 1024, gateway: gw))!
check(ix["enabled"] as? Bool == true && ix["provider"] as? String == "openai-compatible" && ix["model"] as? String == "qwen3-embedding-0.6b"
      && ix["dimension"] as? Int == 1024 && (ix["openai-compatible"] as? [String: Any])?["baseUrl"] as? String == "http://localhost:18080/v1"
      && ix["vectorStore"] as? String == "lancedb" && (ix["openrouter"] as? [String: Any])?["apiKey"] as? String == "k"
      && ClientTool.kiloIndexing(in: "") == nil,
      "Kilo indexing: provider, model and dimension replaced; other providers' keys and the vector store kept")
check(Recipe(name: "qwen3-embedding", startCommand: "x", stopCommand: "").isEmbedding
      && Recipe(name: "nomic-embed-text", startCommand: "x", stopCommand: "").isEmbedding && !vl.isEmbedding,
      "embedding models are told apart from chat models")
let piOut = try! ClientTool.pi.apply(to: #"{"providers": {"homelab": {"baseUrl": "http://x"}}}"#, models: [vl], gateway: gw)
let pp = (try! JSONSerialization.jsonObject(with: Data(piOut.utf8)) as! [String: Any])["providers"] as! [String: Any]
let pm = ((pp["spark-control"] as! [String: Any])["models"] as! [[String: Any]])[0]
check(pp["homelab"] != nil && pm["id"] as? String == "qwen3.8-27b" && pm["input"] as? [String] == ["text", "image"]
      && (pm["cost"] as! [String: Any]).count == 4, "Pi: model with images, reasoning and all four cost rates")
let lm = pm["thinkingLevelMap"] as! [String: Any]
check(lm["off"] as? String == "none" && lm["low"] as? String == "low" && lm["medium"] as? String == "medium" && lm["xhigh"] as? String == "xhigh"
      && lm["minimal"] is NSNull && lm["high"] is NSNull && lm["max"] is NSNull
      && ((pp["spark-control"] as! [String: Any])["compat"] as! [String: Any])["supportsReasoningEffort"] == nil,
      "Pi: Qwen3.8 offers off, low, medium and xhigh once each")
check(Recipe(name: "gpt-oss-120b", startCommand: "", stopCommand: "").thinkingChoices == ["low", "medium", "high"]
      && Recipe(name: "Inkling 2 Mini", startCommand: "", stopCommand: "").thinkingChoices == ["none", "minimal", "low", "medium", "high", "xhigh"]
      && Recipe(name: "Qwen3.6 35B", startCommand: "", stopCommand: "").thinkingChoices == ["none", "high"],
      "thinking choices: gpt-oss can't turn off, Inkling has every distinct level, on/off models get off and on")
check(ClientTool.pi.isAdded(try! ClientTool.pi.apply(to: "", models: [], gateway: gw)), "Pi: a missing file gets created")
var long = vl; long.startCommand = "vllm serve q --max-model-len 131072"
let ctxPi = ((try! JSONSerialization.jsonObject(with: Data(try! ClientTool.pi.apply(to: "", models: [long, vl], gateway: gw).utf8)) as! [String: Any])["providers"] as! [String: Any])["spark-control"] as! [String: Any]
check((ctxPi["models"] as! [[String: Any]]).map { $0["contextWindow"] as? Int } == [131_072, 250_000]
      && (kvl["limit"] as? [String: Int])?["context"] == 250_000
      && (try! ClientTool.hermes.apply(to: "", models: [long], gateway: gw)).contains("      context_length: 131072"),
      "context from the start command, 250K when it can't be read, in all three tools")
var setCtx = vl; setCtx.context = 64_000
var saved = setCtx; saved.effort = "low"
let reloaded = try! JSONDecoder().decode(Recipe.self, from: try! JSONEncoder().encode(saved))
check(reloaded.context == 64_000 && reloaded.effort == "low", "context window and thinking effort survive a save and reload")
check(setCtx.contextWindow == 64_000 && { var l = long; l.context = 64_000; return l.contextWindow == 131_072 }(),
      "a hand-set context fills in only where the start command doesn't say")

let yaml = """
# Hermes
model:
  default: "qwen"
providers:
  homelab:
    name: Homelab
    models:
      qwen: {}
onboarding:
  seen: true
"""
let y1 = try! ClientTool.hermes.apply(to: yaml, models: [vl], gateway: gw)
check(y1.hasPrefix("# Hermes\nmodel:\n  default: \"qwen\"\nproviders:\n  spark-control:\n") && y1.contains("    homelab:") == false
      && y1.contains("  homelab:\n    name: Homelab") && y1.contains("      supports_vision: true") && y1.hasSuffix("onboarding:\n  seen: true"),
      "Hermes: provider added under providers, everything else untouched")
let y2 = try! ClientTool.hermes.apply(to: y1, models: [textOnly], gateway: gw)
check(!y2.contains("qwen3.8-27b") && y2.contains("\"nemotron-lightning\":\n        supports_vision: false")
      && y2.contains("  homelab:\n    name: Homelab") && y2.hasSuffix("onboarding:\n  seen: true")
      && y2.components(separatedBy: "spark-control:").count == 2, "Hermes: updating replaces only its own block")
check(try! ClientTool.hermes.apply(to: y2, models: [textOnly], gateway: gw) == y2, "Hermes: applying twice changes nothing")
check(try! ClientTool.hermes.apply(to: "model: x\n", models: [], gateway: gw) == "model: x\nproviders:\n  spark-control:\n    name: Spark Control\n    base_url: \"http://localhost:18080/v1\"\n    api_key: \"sk-local\"\n    api_mode: chat_completions\n    extra_headers:\n      X-Spark-Client: \"Hermes\"\n    models: {}\n",
      "Hermes: providers section created when missing")
check((try? ClientTool.hermes.apply(to: "providers: {a: 1}\n", models: [], gateway: gw)) == nil, "Hermes: inline YAML is left alone")

// Client names
check(Transform.client(spark: "Kilo Code", title: "Other", userAgent: "ai-sdk/openrouter/1.2.3") == "Kilo Code", "our header wins")
check(Transform.client(spark: nil, title: "Hermes Agent", userAgent: "OpenAI/Python 1.40.0") == "Hermes Agent", "then X-Title")
check(Transform.client(spark: nil, title: " ", userAgent: "OpenAI/Python 1.40.0") == "OpenAI/Python"
      && Transform.client(spark: nil, title: nil, userAgent: "curl/8.7.1") == "curl"
      && Transform.client(spark: nil, title: nil, userAgent: "ai-sdk/openrouter/v2.0.1 runtime/bun") == "ai-sdk/openrouter"
      && Transform.client(spark: nil, title: nil, userAgent: "MyTool") == "MyTool"
      && Transform.client(spark: nil, title: nil, userAgent: nil) == "Unknown", "else the User-Agent product without its version")
check(y2.contains("    extra_headers:\n      X-Spark-Client: \"Hermes\"") && kiloOut.contains("\"X-Spark-Client\" : \"Kilo Code\"")
      && piOut.contains("\"X-Spark-Client\" : \"Pi\""), "tool configs name themselves")

// Chat profiles shared through the Spark
let casual = ChatProfile.defaults[0], mineP = ChatProfile(name: "Mine", system: "x")
var edited = casual; edited.system = "changed"
let withProfiles = SharedModels(updated: Date(timeIntervalSince1970: 100), recipes: [], profiles: [edited])
check(withProfiles.mergedProfiles(into: [casual], local: Date(timeIntervalSince1970: 200)) == nil
      && withProfiles.mergedProfiles(into: [casual], local: Date(timeIntervalSince1970: 50)) == [edited]
      && withProfiles.mergedProfiles(into: [casual, mineP], local: nil) == [edited, mineP]
      && shared.mergedProfiles(into: [casual], local: nil) == nil,
      "newer profiles win; a first sync keeps this Mac's extra ones; a file without profiles keeps this Mac's")
check(Set(ChatProfile.defaults.map(\.id)).count == 5,
      "default profiles have fixed, distinct ids")
check((try? JSONDecoder().decode(Config.self, from: Data(#"{"recipes": []}"#.utf8)))?.profiles.count ?? 0 >= 5, "an old config gets profiles")
check((try? JSONDecoder().decode(SharedModels.self, from: JSONEncoder().encode(withProfiles)))?.profiles == [edited], "shared profiles read back")

check(Transform.chatTitle("<think>hmm</think>\n\n**Title: \"Fixing SSH timeouts.\"**\nmore") == "Fixing SSH timeouts", "title cleaned")
check(Transform.chatTitle("  \n") == nil, "empty title rejected")

// SSH keys page: parsing authorized_keys + sshd's last logins, and removing one key
let edKey = "AAAAC3NzaC1lZDI1NTE5AAAAINIt8RdpF0lXvUca/Wm7vx/katw7wF2bKmnQnlozIIDc"
let keysOut = """
# comment line
ssh-ed25519 \(edKey) test@box

from="10.0.0.0/8",no-pty ssh-ed25519 \(edKey.replacingOccurrences(of: "Dc", with: "Dd"))
"""
let parsedKeys = (keys: SSHKeys.keys(keysOut), logins: SSHKeys.logins("SHA256:imyUCfBXgOBOe/eaKRCXC94Z3QtVnWEjNYyhUGSdWio 1763038479.5 192.168.1.5\n"))
check(parsedKeys.keys.count == 2, "two keys, comments and blanks skipped")
check(parsedKeys.keys[0].comment == "test@box" && parsedKeys.keys[0].options.isEmpty, "comment parsed")
check(parsedKeys.keys[1].options == #"from="10.0.0.0/8",no-pty"# && parsedKeys.keys[1].comment.isEmpty, "options parsed")
check(parsedKeys.keys[0].fingerprint == "SHA256:imyUCfBXgOBOe/eaKRCXC94Z3QtVnWEjNYyhUGSdWio", "fingerprint matches ssh-keygen -l")
check(parsedKeys.logins[parsedKeys.keys[0].fingerprint]?.from == "192.168.1.5", "last login matched to key")

let keysHome = FileManager.default.temporaryDirectory.appending(path: "selfcheck-\(getpid())")
try! FileManager.default.createDirectory(at: keysHome.appending(path: ".ssh"), withIntermediateDirectories: true)
let akURL = keysHome.appending(path: ".ssh/authorized_keys")
try! keysOut.write(to: akURL, atomically: true, encoding: .utf8)
func removeKey(_ blob: String) -> Int32 { bash(SSHKeys.removeScript(blob), env: ["HOME": keysHome.path, "PATH": "/usr/bin:/bin"]).0 }
check(removeKey(edKey) == 0, "remove script succeeds")
let left = SSHKeys.keys(try! String(contentsOf: akURL, encoding: .utf8))
check(left.count == 1 && left[0].options.hasPrefix("from="), "only the chosen key is removed")
check(removeKey(left[0].blob) == 0 && SSHKeys.keys(try! String(contentsOf: akURL, encoding: .utf8)).isEmpty, "removing the last key works")
check(FileManager.default.fileExists(atPath: akURL.path + ".spark-control.bak"), "backup kept")
try? FileManager.default.removeItem(at: keysHome)

// Wi-Fi
let wifi = WiFi.parse("""
dev:wlP9s9
saved:Home\\:5G
saved:Office
wifi:*:72:WPA2:Office
wifi: :80:WPA2 WPA3:Home\\:5G
wifi: :40:WPA2:Home\\:5G
wifi: :65::Cafe
wifi: :30:WPA2:
wifi: :55:WPA2:Office
ssh:wlP9s9
up:wlP9s9
ts:1
last:Joined Office.
""")
check(wifi.device == "wlP9s9" && wifi.tailscale && wifi.last == "Joined Office.", "wifi status lines parse")
check(wifi.networks.map(\.ssid) == ["Office", "Home:5G", "Cafe"], "one row per network, hidden skipped, connected first then signal")
check(wifi.networks[0].inUse && wifi.networks[0].signal == 72 && wifi.networks[0].saved, "connected network keeps its best signal")
check(wifi.networks[1].saved && wifi.networks[1].signal == 80 && wifi.networks[1].security == "WPA2 WPA3", "escaped colon in SSID and saved match")
check(!wifi.networks[2].secured && !wifi.networks[2].saved, "open network")
check(wifi.reachedOverWiFi && !wifi.viaTailscale, "SSH over the Wi-Fi")
check(WiFi.parse("dev:wlan0\nssh:tailscale0\nup:wlan0\n").reachedOverWiFi, "Tailscale riding the Wi-Fi counts")
check(!WiFi.parse("dev:wlan0\nssh:tailscale0\nup:enP7s7\n").reachedOverWiFi && !WiFi.parse("dev:wlan0\nssh:enP7s7\n").reachedOverWiFi, "wired links don't")
check(WiFi.parse("ssh:enP7s7\n").device == nil && !WiFi.parse("ssh:enP7s7\n").reachedOverWiFi, "no Wi-Fi adapter")
check(WiFi.parse("noscan:1\n").scanBlocked && !wifi.scanBlocked, "refused scan noted")
for (name, s) in [("wifi list", WiFi.listScript), ("wifi switch", WiFi.switchScript("it's: \"odd\" $net"))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}

// Hugging Face cache
let hfStatus0 = HF.Repo(type: "model", repo: "a/b", bytes: 0, partial: 0, state: .idle, user: "")
for (name, s) in [("hf status", HF.statusScript), ("hf delete", HF.deleteScript(HF.Repo(type: "model", repo: "a/b", bytes: 0, partial: 0, state: .idle, user: ""), records: ["x"])),
                  ("hf install", HF.installScript), ("hf clean", HF.cleanScript(hfStatus0)), ("hf login", HF.loginScript), ("hf logout", HF.logoutScript), ("hf whoami", HF.whoamiScript),
                  ("vllm delete", VLLM.deleteScript(VLLM.catalog[0]))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
let hfStatus = HF.parseStatus("""
HF|2.1.1|1
REPO|model|z-lab/Qwen3.8-27B-DFlash2|3800000000|0||
REPO|model|TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP|20900000000|0|serve|/x/tensorfold-native serve TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP --port 18302
REPO|dataset|org/data|10|5|download|hf download org/data --repo-type dataset
""")
check(hfStatus.version == "2.1.1" && hfStatus.signedIn && hfStatus.repos.count == 3, "hf status parses")
check(hfStatus.repos[0].repo == "TensorFold/Qwen3.6-35B-A3B-MLX-4bit-MTP" && hfStatus.repos[0].state == .inUse
      && SparkMonitor.processName(hfStatus.repos[0].user) == "TensorFold", "repos sort by size and name their user")
check(hfStatus.repos[2].cacheName == "datasets--org--data" && hfStatus.repos[2].state == .downloading, "dataset cache name and download state")
check(HF.parseStatus("HF||\n").version == nil && !HF.parseStatus("HF||\n").signedIn, "no hf, no token")
check(HF.accountName(#"{"type":"user","name":"someone","orgs":[{"name":"org"}]}"#) == "someone", "whoami gives the user, not an org")

// hfrm: tidies a ref hf would skip, asks hf to remove the repo, then removes what's left.
let hfHub = FileManager.default.temporaryDirectory.appending(path: "selfcheck-hub-\(getpid())")
try! FileManager.default.createDirectory(at: hfHub.appending(path: "models--a--b/refs"), withIntermediateDirectories: true)
try! FileManager.default.createDirectory(at: hfHub.appending(path: "bin"), withIntermediateDirectories: true)
try! "abc123\n".write(to: hfHub.appending(path: "models--a--b/refs/main"), atomically: true, encoding: .utf8)
let fakeHF = hfHub.appending(path: "bin/hf")
try! "#!/bin/bash\nprintf '%s|' \"$@\" > \"$H/hf-args\"; cat \"$H/models--a--b/refs/main\" > \"$H/ref-seen\"\n".write(to: fakeHF, atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHF.path)
let rm = bash("H=\(hfHub.path); export H\n" + HF.removeFunction + "hfrm models--a--b", env: ["PATH": hfHub.path + "/bin:/usr/bin:/bin", "HOME": hfHub.path])
check(rm.0 == 0, "hfrm runs: \(rm.1)")
check((try? String(contentsOf: hfHub.appending(path: "hf-args"), encoding: .utf8)) == "cache|rm|model/a/b|-y|", "hfrm asks hf to remove model/a/b")
check((try? String(contentsOf: hfHub.appending(path: "ref-seen"), encoding: .utf8)) == "abc123", "the ref lost its newline before hf saw it")
check(!FileManager.default.fileExists(atPath: hfHub.appending(path: "models--a--b").path), "the repo folder is gone")
try? FileManager.default.removeItem(at: hfHub)
check(TensorFold.deleteScript(q27).contains("hfrm 'models--z-lab--Qwen3.8-27B-DFlash2'") && !TensorFold.deleteScript(q27).contains("rm -rf \"$H/\"'"),
      "catalog deletes go through hfrm")

// Backup: USB drives, folder list, and backup/restore jobs (fake Spark home with stub rsync, du, df and hostname)
let lsblkJSON = #"{"blockdevices":[{"name":"/dev/nvme0n1","type":"disk","tran":"nvme","fstype":null,"label":null,"size":4000000000000,"fsavail":null,"mountpoint":null,"model":"Internal","children":[{"name":"/dev/nvme0n1p2","type":"part","tran":null,"fstype":"ext4","label":null,"size":3990000000000,"fsavail":"100","mountpoint":"/","model":null}]},{"name":"/dev/sda","type":"disk","tran":"usb","fstype":null,"label":null,"size":2000000000000,"fsavail":null,"mountpoint":null,"model":"Samsung T9  ","serial":"S6X1","children":[{"name":"/dev/sda1","type":"part","tran":null,"fstype":"ext4","label":"Models","uuid":"1b2c-3d","size":"1999000000000","fsavail":"1500000000000","mountpoint":"/media/me/Models","model":null},{"name":"/dev/sda2","type":"part","tran":null,"fstype":"exfat","label":"","size":1000,"fsavail":null,"mountpoint":null,"model":null}]},{"name":"/dev/sdb","type":"disk","tran":"usb","fstype":"btrfs","label":null,"size":5,"fsavail":null,"mountpoint":null,"model":"Stick"},{"name":"/dev/sdc","type":"disk","tran":"usb","fstype":null,"label":null,"size":2000000000,"fsavail":null,"mountpoint":null,"model":"Blank"},{"name":"/dev/sdd","type":"disk","tran":"usb","fstype":null,"size":0,"model":"SD/MMC"},{"name":"/dev/sde","type":"disk","tran":"usb","model":"Win","children":[{"name":"/dev/sde1","fstype":null,"size":16777216},{"name":"/dev/sde2","fstype":"ntfs","size":3000000000}]}]}"#
let bkStatus = Backup.parse("HOST|spark1|1\nLSBLK|\(lsblkJSON)\nSTEP|backup-sda1|2/3|proj\nFOLDER|123|hf\nFOLDER||~/gone\nFOLDER|7|~/a|b\n"
    + "SAVED|/media/me/Models|spark1|huggingface-hub|1700000000|99|1|hf\nSAVED|/media/me/Models|old|proj||5||~/proj\nJOB|backup|sda1|running|  1,234  45%  110.25MB/s    0:01:23 (xfr#1, to-chk=1/3)\n")
check(bkStatus.host == "spark1" && bkStatus.rsync && bkStatus.running, "backup status: host, rsync and a running job")
check(bkStatus.drives.map(\.device) == ["/dev/sda1", "/dev/sda2", "/dev/sdb", "/dev/sdc", "/dev/sde2"],
      "only USB disks are drives; an unpartitioned disk counts; empty card slots and small helper partitions don't: \(bkStatus.drives)")
check(!bkStatus.drives[3].linux && bkStatus.drives[3].formatName == "Not formatted" && bkStatus.drives[0].serial == "S6X1",
      "a blank disk is listed so it can be formatted; partitions carry their disk's serial")
check(bkStatus.drives[0].linux && bkStatus.drives[0].name == "Models" && bkStatus.drives[0].size == 1_999_000_000_000 && bkStatus.drives[0].free == 1_500_000_000_000
      && bkStatus.drives[0].mount == "/media/me/Models", "a mounted ext4 partition, sizes given as strings")
check(!bkStatus.drives[1].linux && bkStatus.drives[1].formatName == "exFAT" && bkStatus.drives[1].name == "Samsung T9" && bkStatus.drives[1].free == nil,
      "exFAT isn't offered; an unlabelled partition takes the disk's model")
check(bkStatus.folders == [Backup.Folder(source: "hf", bytes: 123), Backup.Folder(source: "~/gone", bytes: nil), Backup.Folder(source: "~/a|b", bytes: 7)],
      "folders parse, a missing one without a size, a | in a path kept")
check(bkStatus.saved.count == 2 && bkStatus.saved[0].time == Date(timeIntervalSince1970: 1_700_000_000) && bkStatus.saved[0].exists
      && bkStatus.saved[1].time == nil && !bkStatus.saved[1].exists && bkStatus.saved[1].host == "old", "saved backups parse")
check(bkStatus.steps["backup-sda1"] == "2/3|proj" && Backup.progress(bkStatus.backups[0].last) == "45% · 110.25MB/s · 0:01:23 left"
      && bkStatus.backups[0].percent == 0.45, "transfer step and rsync progress")
let bkDrive = bkStatus.drives[0]
let bkSaved = Backup.Saved(mount: "/m", host: "h", name: "proj", source: "~/proj", time: nil, bytes: 0, exists: true)
for (name, s) in [("backup status", Backup.statusScript), ("backup prepare", Backup.prepareScripts("/dev/sda1").user), ("backup prepare root", Backup.prepareScripts("/dev/sda1").root),
                  ("backup eject", Backup.ejectScripts("/dev/sda1").user), ("backup eject root", Backup.ejectScripts("/dev/sda1").root),
                  ("backup format", Backup.formatScript(bkDrive)), ("backup add", Backup.addScript("~/it's $x")), ("backup remove", Backup.removeScript("~/x")),
                  ("backup run", Backup.backupScript(bkDrive, sources: ["hf", "~/a b"])), ("restore", Backup.restoreScript(bkSaved, merge: .replace)),
                  ("backup list", Backup.listScript(mount: "/media/me/Models", path: ["spark1", "a'b $x"])),
                  ("backup own", Backup.ownScript(#"/home/me/a\ b\'c"#))] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
check(Backup.ownerFix("✗ 1 file in hub couldn't be copied (permission denied): x/y.json, owned by root. Fix with: sudo chown -R abhi: /home/abhi/.cache/hub/models--a\\ b")
      == #"/home/abhi/.cache/hub/models--a\ b"# && Backup.ownerFix("✗ Copying hub failed: x") == nil, "copy error yields the folder to chown")
check(Backup.formatScript(bkDrive).contains("grep -qw usb || {") && Backup.formatScript(bkDrive).contains("-L 'Models' \"$DEV\""),
      "format refuses non-USB devices and keeps the drive's name")
// Format refuses a device that isn't the confirmed drive any more (stub lsblk: USB, the UUID and size from $LS).
let fmtBin = FileManager.default.temporaryDirectory.appending(path: "selfcheck-format-\(getpid())")
try! FileManager.default.createDirectory(at: fmtBin, withIntermediateDirectories: true)
for (n, body) in [("lsblk", #"case "$*" in *TRAN*) echo usb;; *UUID*) echo "${LS%% *}";; *SIZE*) echo " ${LS#* }";; *PKNAME*) echo /dev/sda;; *SERIAL*) echo "$SERIAL";; esac"#),
                  ("mkfs.ext4", #"echo erased > "$OUT""#), ("sync", "true"), ("umount", "true")] {
    try! "#!/bin/bash\n\(body)\n".write(to: fmtBin.appending(path: n), atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fmtBin.appending(path: n).path)
}
let fmtOut = fmtBin.appending(path: "out").path
let swapped = bash(Backup.formatScript(bkDrive), env: ["PATH": fmtBin.path + ":/usr/bin:/bin", "LS": "9999-new 1999000000000", "SERIAL": "S6X1", "OUT": fmtOut])
let otherDisk = bash(Backup.formatScript(bkDrive), env: ["PATH": fmtBin.path + ":/usr/bin:/bin", "LS": "1b2c-3d 1999000000000", "SERIAL": "OTHER", "OUT": fmtOut])
check(otherDisk.0 != 0 && !FileManager.default.fileExists(atPath: fmtOut), "the same UUID and size on another disk isn't erased")
check(swapped.0 != 0 && swapped.1.contains("no longer the drive you chose") && !FileManager.default.fileExists(atPath: fmtOut),
      "a different drive under the same name isn't erased: \(swapped.1)")
_ = bash(Backup.formatScript(bkDrive) + "\nexit 0", env: ["PATH": fmtBin.path + ":/usr/bin:/bin", "LS": "1b2c-3d 1999000000000", "SERIAL": "S6X1", "OUT": fmtOut])
check(FileManager.default.fileExists(atPath: fmtOut), "the confirmed drive is formatted")
try? FileManager.default.removeItem(at: fmtBin)
// The real path: the job resolves links, and macOS's temporary folder is under one (/var → /private/var).
let bkHome = URL(fileURLWithPath: String(cString: realpath(FileManager.default.temporaryDirectory.path, nil))).appending(path: "selfcheck-backup-\(getpid())")
let bkBin = bkHome.appending(path: "bin")
for d in ["bin", "drive/SparkBackups/spark1/notes", ".cache/huggingface/hub", "proj", "notes"] {
    try! FileManager.default.createDirectory(at: bkHome.appending(path: d), withIntermediateDirectories: true)
}
for (n, body) in [("rsync", #"[ "$1" = -aHn ] && { echo "Total transferred file size: ${BK_SIZE:-1,000} bytes"; exit; }; echo "$*" >> "$HOME/rsync-args"; for a; do d=$a; done; mkdir -p "$d"; [ -z "$BK_ERR" ] || { printf '%s\nrsync error: some files/attrs were not transferred (code 23)\n' "$BK_ERR" >&2; }; exit ${BK_RC:-0}"#),
                  ("du", #"printf '100\t%s\n' "$2""#), ("stat", #"echo "${STAT_OWNER:-root}""#), ("df", #"printf 'h\nx 1 1 1000 1%% /\n'"#), ("hostname", "echo spark1")] {
    try! "#!/bin/bash\n\(body)\n".write(to: bkBin.appending(path: n), atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bkBin.appending(path: n).path)
}
let bkEnv = ["HOME": bkHome.path, "PATH": bkBin.path + ":/usr/bin:/bin"]
var bkMounted = bkDrive
bkMounted.mount = bkHome.appending(path: "drive").path
let manifest = bkHome.appending(path: "drive/SparkBackups/spark1/.spark-control")
_ = bash(Backup.backupScript(bkMounted, sources: ["hf", "~/proj", "~/notes"]) + "\nwait", env: bkEnv)
_ = bash(Backup.backupScript(bkMounted, sources: ["~/proj"]) + "\nwait", env: bkEnv)
let rows = ((try? String(contentsOf: manifest, encoding: .utf8)) ?? "").split(separator: "\n").map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
check(rows.map { $0[0] } == ["huggingface-hub", "proj", "notes-2"] && rows.map { $0[1] } == ["hf", "~/proj", "~/notes"] && rows.allSatisfy { Double($0[2]) != nil },
      "each folder gets one name, kept across backups, never taking a folder already on the drive: \(rows)")
let rsyncArgs = (try? String(contentsOf: bkHome.appending(path: "rsync-args"), encoding: .utf8)) ?? ""
check(rsyncArgs.split(separator: "\n").count == 4 && !rsyncArgs.contains("--delete")
      && rsyncArgs.contains("--exclude=*.incomplete --exclude=.locks/ \(bkHome.path)/.cache/huggingface/hub/ \(bkMounted.mount!)/SparkBackups/spark1/huggingface-hub/")
      && rsyncArgs.contains("\(bkHome.path)/proj/ \(bkMounted.mount!)/SparkBackups/spark1/proj/"), "backups copy without deleting: \(rsyncArgs)")

// A download first copies what a mounted backup drive holds at the pinned revision (any Spark's cache backup), adding only.
let fbHome = bkHome.appending(path: "frombackup"), fbHub = fbHome.appending(path: "hub").path
let fbCache = fbHome.appending(path: "My Drive/SparkBackups/other/models")
for d in ["bin", "My Drive/SparkBackups/other/models/models--Org--A/snapshots/rev1"] {
    try! FileManager.default.createDirectory(at: fbHome.appending(path: d), withIntermediateDirectories: true)
}
try! "models\thf\t1\n".write(to: fbCache.deletingLastPathComponent().appending(path: ".spark-control"), atomically: true, encoding: .utf8)
for (n, body) in [("lsblk", #"printf '\n%s\n' "$(printf %s "$FB" | sed 's/ /\\x20/g')""#), ("rsync", #"echo "$*" >> "$FB/rsync-args""#)] {
    try! "#!/bin/bash\n\(body)\n".write(to: fbHome.appending(path: "bin/\(n)"), atomically: true, encoding: .utf8)
    try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fbHome.appending(path: "bin/\(n)").path)
}
let fbRun = bash("H=\(SSH.quote(fbHub))\n" + Backup.copyModels([.init(id: "Org/A", revision: "rev1"), .init(id: "Org/B", revision: "rev1"), .init(id: "Org/A", revision: "rev9")]),
                 env: ["PATH": fbHome.path + "/bin:/usr/bin:/bin", "FB": fbHome.path + "/My Drive"])
let fbArgs = (try? String(contentsOfFile: fbHome.path + "/My Drive/rsync-args", encoding: .utf8)) ?? ""
let fbA = fbCache.appending(path: "models--Org--A").path
check(fbRun.0 == 0 && fbRun.1 == "› Copying Org/A from the backup drive\n"
      && fbArgs == "-aH --ignore-existing \(fbA)/snapshots \(fbHub)/models--Org--A/\n-aH --ignore-existing --exclude=*.incomplete --exclude=.locks/ \(fbA)/ \(fbHub)/models--Org--A/\n"
      && TensorFold.downloadScript(TensorFold.catalog[0], binary: "tf").contains("frombackup ") && VLLM.downloadScript(VLLM.catalog[0]).contains("frombackup "),
      "downloads copy a backed-up model first, only at its revision: \(fbRun.1) \(fbArgs)")
check(Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first?.state == .done, "the backup finished")
var bkFull = bkEnv
bkFull["BK_SIZE"] = "1,001"
_ = bash(Backup.backupScript(bkMounted, sources: ["~/proj"]) + "\nwait", env: bkFull)
let bkFailed = Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first
check(bkFailed?.state == .failed && bkFailed?.last.contains("Not enough space for proj") == true, "a backup bigger than the free space stops before copying: \(String(describing: bkFailed))")
_ = bash(Backup.dismissScript(Backup.backupKey(bkMounted)), env: bkEnv)
// A file rsync can't read fails the backup with what to do; files that vanished mid-copy (24) don't.
var bkDenied = bkEnv
(bkDenied["BK_RC"], bkDenied["BK_ERR"]) = ("23", "rsync: [sender] send_files failed to open \"\(bkHome.path)/proj/sub/t.json\": Permission denied (13)")
_ = bash(Backup.backupScript(bkMounted, sources: ["~/proj"]) + "\nwait", env: bkDenied)
let denied = Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first
check(denied?.state == .failed && denied?.last == "✗ 1 file in proj couldn't be copied (permission denied): sub/t.json, owned by root. Fix with: sudo chown -R \(NSUserName()): \(bkHome.path)/proj/sub",
      "an unreadable file is named with the chown that fixes it: \(String(describing: denied))")
check(bash(Backup.quickScript, env: bkEnv).1.contains("STEP|backup-sda1|1/1|proj"), "a failed backup keeps which folder it was on")
_ = bash(Backup.dismissScript(Backup.backupKey(bkMounted)), env: bkEnv)
check(!bash(Backup.quickScript, env: bkEnv).1.contains("STEP|"), "dismissing clears it")
// The chown is quoted for the shell, whatever the folder is called.
try! FileManager.default.createDirectory(at: bkHome.appending(path: "Mike's notes"), withIntermediateDirectories: true)
var bkQuote = bkEnv
(bkQuote["BK_RC"], bkQuote["BK_ERR"]) = ("23", "rsync: [sender] send_files failed to open \"\(bkHome.path)/Mike's notes/a b/x\": Permission denied (13)")
_ = bash(Backup.backupScript(bkMounted, sources: ["~/Mike's notes"]) + "\nwait", env: bkQuote)
let quoted = Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first?.last ?? ""
check(quoted.hasSuffix(#"/Mike\'s\ notes/a\ b"#), "the chown path is shell-quoted: \(quoted)")
_ = bash(Backup.dismissScript(Backup.backupKey(bkMounted)), env: bkEnv)
// No chown advice outside the home folder, when rsync names no file, for files not root's, or when rsync failed for
// another reason (here the drive gone) even though a file was also denied.
for (err, code, owner) in [("rsync: [sender] change_dir \"/etc/x\" failed: Permission denied (13)", "23", "root"), ("rsync: opendir failed: Permission denied (13)", "23", "root"),
                           ("rsync: [sender] send_files failed to open \"\(bkHome.path)/proj/db/x\": Permission denied (13)", "23", "postgres"),
                           ("rsync: [sender] send_files failed to open \"\(bkHome.path)/proj/db/x\": Permission denied (13)\nrsync: write failed: Input/output error (5)", "11", "root")] {
    var e = bkEnv
    (e["BK_RC"], e["BK_ERR"], e["STAT_OWNER"]) = (code, err, owner)
    _ = bash(Backup.backupScript(bkMounted, sources: ["~/proj"]) + "\nwait", env: e)
    let j = Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first
    check(j?.state == .failed && j?.last.contains(code == "23" ? "permission denied" : "Input/output error") == true && j?.last.contains("chown") == false,
          "no chown offered for \(err) (\(code), \(owner)): \(String(describing: j))")
    _ = bash(Backup.dismissScript(Backup.backupKey(bkMounted)), env: bkEnv)
}
// A folder that's gone fails the backup under its own name, not the one copied before it.
_ = bash(Backup.backupScript(bkMounted, sources: ["~/proj", "~/gone"]) + "\nwait", env: bkEnv)
check(bash(Backup.quickScript, env: bkEnv).1.contains("STEP|backup-sda1|2/2|gone"), "the failed row names the missing folder")
_ = bash(Backup.dismissScript(Backup.backupKey(bkMounted)), env: bkEnv)
var bkVanished = bkEnv
bkVanished["BK_RC"] = "24"
_ = bash(Backup.backupScript(bkMounted, sources: ["~/proj"]) + "\nwait", env: bkVanished)
check(Jobs.parse(bash(Jobs.lines("backup"), env: bkEnv).1, "backup").first?.state == .done, "files vanishing mid-copy don't fail a backup")
_ = bash(Backup.backupScript(bkMounted, sources: ["~"]) + "\nwait", env: bkEnv)
let homeArgs = (try? String(contentsOf: bkHome.appending(path: "rsync-args"), encoding: .utf8))?.split(separator: "\n").last ?? ""
check(homeArgs.contains("--exclude=/.cache/huggingface/hub/ --exclude=/drive/ "), "backing up the home folder leaves out the cache and the drive: \(homeArgs)")
try? FileManager.default.removeItem(at: bkHome.appending(path: "rsync-args"))
var bkRestore = bkSaved
(bkRestore.mount, bkRestore.host) = (bkMounted.mount!, "spark1")
_ = bash(Backup.restoreScript(bkRestore, merge: .addMissing) + "\nwait", env: bkEnv)
check(((try? String(contentsOf: bkHome.appending(path: "rsync-args"), encoding: .utf8)) ?? "")
      == "-aH --no-inc-recursive --info=progress2 --ignore-existing \(bkMounted.mount!)/SparkBackups/spark1/proj/ \(bkHome.path)/proj/\n", "restore merges into the folder's place")
let folderList = bkHome.appending(path: ".local/share/spark-control/backup-folders")
try! "~/a\n~/b\n".write(to: folderList, atomically: true, encoding: .utf8)
_ = bash(Backup.removeScript("~/a"), env: bkEnv)
check((try? String(contentsOf: folderList, encoding: .utf8)) == "~/b\n", "remove takes only that folder off the list")

// Backup folder browser: path helpers, real listing, symlinks, weird names, and traversal blocks.
check(Backup.backupPath(mount: "/mnt/ssd", path: ["spark1", "proj"]) == "/mnt/ssd/SparkBackups/spark1/proj"
      && Backup.backupPath(mount: "/mnt/ssd/") == "/mnt/ssd/SparkBackups"
      && Backup.backupPath(mount: "/") == "/SparkBackups", "backup paths join cleanly")
check(Backup.hfRepoLabel("models--Qwen--Qwen4-35B-A3B-FP8") == "Model: Qwen/Qwen4-35B-A3B-FP8"
      && Backup.hfRepoLabel("datasets--org--data") == "Dataset: org/data"
      && Backup.hfRepoLabel("spaces--org--app") == "Space: org/app"
      && Backup.hfRepoLabel("blobs") == nil && Backup.hfRepoLabel("models--") == nil, "HF repo labels decode cache folders")

// Fresh drive with no SparkBackups yet reports missing = true rather than an error.
let emptyDrive = bkHome.appending(path: "empty-drive")
try! FileManager.default.createDirectory(at: emptyDrive, withIntermediateDirectories: true)
let missingRes = bash(Backup.listScript(mount: emptyDrive.path), env: bkEnv)
let missingList = Backup.parseListing(missingRes.1, fallbackPath: Backup.backupPath(mount: emptyDrive.path), exitCode: missingRes.0)
check(missingList.error == nil && missingList.missing && missingList.entries.isEmpty, "missing SparkBackups folder is reported cleanly: \(missingList)")

// SparkBackups being a symlink is refused.
let linkDrive = bkHome.appending(path: "link-drive")
try! FileManager.default.createDirectory(at: linkDrive, withIntermediateDirectories: true)
try! FileManager.default.createSymbolicLink(atPath: linkDrive.appending(path: "SparkBackups").path, withDestinationPath: "/tmp")
let linkRootRes = bash(Backup.listScript(mount: linkDrive.path), env: bkEnv)
check(Backup.parseListing(linkRootRes.1, fallbackPath: "", exitCode: linkRootRes.0).error?.contains("is a link") == true,
      "SparkBackups as a symlink is refused: \(linkRootRes.1)")

// Populated backup tree with HF model structure, weird filenames, internal symlinks, broken symlink, and escaping symlink.
let hubDir = bkHome.appending(path: "drive/SparkBackups/spark1/huggingface-hub")
let modelDir = hubDir.appending(path: "models--Qwen--Qwen4-35B-A3B-FP8")
for d in ["blobs", "snapshots/rev1", "refs"] {
    try! FileManager.default.createDirectory(at: modelDir.appending(path: d), withIntermediateDirectories: true)
}
try! Data(repeating: 65, count: 42).write(to: modelDir.appending(path: "blobs/abc123"))
try! FileManager.default.createSymbolicLink(atPath: modelDir.appending(path: "snapshots/rev1/config.json").path, withDestinationPath: "../../blobs/abc123")
try! FileManager.default.createSymbolicLink(atPath: modelDir.appending(path: "snapshots/rev1/missing.bin").path, withDestinationPath: "../../blobs/nope")
try! FileManager.default.createSymbolicLink(atPath: modelDir.appending(path: "snapshots/rev1/escape.txt").path, withDestinationPath: "/etc/hosts")
try! FileManager.default.createSymbolicLink(atPath: hubDir.appending(path: "models--Old--Alias").path, withDestinationPath: "models--Qwen--Qwen4-35B-A3B-FP8")
try! FileManager.default.createSymbolicLink(atPath: hubDir.appending(path: "escape-dir").path, withDestinationPath: "/tmp")
try! Data(repeating: 66, count: 7).write(to: hubDir.appending(path: "-weird 'name' | $x.txt"))

let hostRes = bash(Backup.listScript(mount: bkMounted.mount!, path: ["spark1"]), env: bkEnv)
let hostList = Backup.parseListing(hostRes.1, fallbackPath: "", exitCode: hostRes.0)
check(hostList.error == nil && !hostList.missing
      && hostList.entries.contains { $0.name == ".spark-control" && $0.isHidden && $0.kind == .file }
      && hostList.entries.contains { $0.name == "huggingface-hub" && $0.kind == .dir && $0.navigable },
      "host folder lists backups and manifest: \(hostList)")

let hubRes = bash(Backup.listScript(mount: bkMounted.mount!, path: ["spark1", "huggingface-hub"]), env: bkEnv)
let hubList = Backup.parseListing(hubRes.1, fallbackPath: "", exitCode: hubRes.0)
let byName = Dictionary(uniqueKeysWithValues: hubList.entries.map { ($0.name, $0) })
check(byName["models--Qwen--Qwen4-35B-A3B-FP8"]?.kind == .dir && byName["models--Qwen--Qwen4-35B-A3B-FP8"]?.items == 3
      && byName["models--Old--Alias"]?.kind == .link && byName["models--Old--Alias"]?.navigable == true
      && byName["escape-dir"]?.kind == .link && byName["escape-dir"]?.outside == true && byName["escape-dir"]?.navigable == false
      && byName["-weird 'name' | $x.txt"]?.bytes == 7,
      "hub listing classifies dirs, internal dir symlinks, external symlinks and weird filenames: \(hubList)")

let snapRes = bash(Backup.listScript(mount: bkMounted.mount!, path: ["spark1", "huggingface-hub", "models--Qwen--Qwen4-35B-A3B-FP8", "snapshots", "rev1"]), env: bkEnv)
let snapList = Backup.parseListing(snapRes.1, fallbackPath: "", exitCode: snapRes.0)
let snapByName = Dictionary(uniqueKeysWithValues: snapList.entries.map { ($0.name, $0) })
check(snapByName["config.json"]?.kind == .link && snapByName["config.json"]?.bytes == 42 && snapByName["config.json"]?.target == "../../blobs/abc123"
      && snapByName["missing.bin"]?.broken == true && snapByName["missing.bin"]?.bytes == nil
      && snapByName["escape.txt"]?.outside == true && snapByName["escape.txt"]?.bytes == nil,
      "snapshot symlinks show resolved size inside SparkBackups, flag broken links, and refuse external stats: \(snapList)")

// Path traversal and escaping directory symlinks cannot be opened.
for badPath in [[".."], ["spark1", "../.."], ["spark1", "huggingface-hub", "escape-dir"], ["spark1/proj"]] {
    let r = bash(Backup.listScript(mount: bkMounted.mount!, path: badPath), env: bkEnv)
    let l = Backup.parseListing(r.1, fallbackPath: "", exitCode: r.0)
    check(l.error != nil && l.entries.isEmpty, "blocked path \(badPath): \(l)")
}

try? FileManager.default.removeItem(at: bkHome)

check(HF.fits(105_000_000_000, memory: 130_594_021_376, reserve: 12_000_000_000)
      && !HF.fits(120_000_000_000, memory: 130_594_021_376, reserve: 12_000_000_000), "fits leaves the system reserve")

// Hugging Face search and download, and the shared job records (fake Spark home with a stub hf)
let hfFound = HF.parseSearch(Data(#"[{"id":"Qwen/Qwen3.8-27B","downloads":6547772,"likes":20065,"gated":false,"library_name":"transformers"},{"id":"meta-llama/Llama-4","downloads":5,"likes":1,"gated":"manual"},{"x":1}]"#.utf8))
check(hfFound.count == 2 && hfFound[0].id == "Qwen/Qwen3.8-27B" && !hfFound[0].gated && hfFound[0].library == "transformers"
      && hfFound[1].gated && hfFound[1].library == nil, "hf search results parse; gated is false or a string")
check(HF.searchURL("qwen 27b", sort: .downloads).absoluteString.contains("search=qwen%2027b&sort=downloads&direction=-1&limit=30"), "hf search asks for the most downloaded")
check(HF.searchURL("").absoluteString.contains("sort=trendingScore"), "hf browse defaults to trending")
let hfDated = HF.parseSearch(Data(#"[{"id":"a/b","pipeline_tag":"text-generation","lastModified":"2026-12-08T06:25:25.000Z"}]"#.utf8))
check(hfDated.first?.task == "text-generation" && hfDated.first?.updated == Date(timeIntervalSince1970: 1_796_711_125), "hf search parses task and update time")
let ggufFiles = [("M-IQ2_XXS.gguf", 8), ("M-Q4_K_M.gguf", 17), ("mmproj-M-F16.gguf", 4), ("M-LoRA.gguf", 1), ("imatrix.gguf", 1),
                 ("BF16/M-BF16-00001-of-00002.gguf", 30), ("BF16/M-BF16-00002-of-00002.gguf", 30), ("MTP/mtp-M-Q8_0.gguf", 2),
                 ("a/M-Q8_0.gguf", 29), ("b/M-v2-Q8_0.gguf", 29), ("M.Q6_K.gguf", 22), ("M-UD-Q4_K_XL.gguf", 18), ("README.md", 0)]
    .map { HF.File(path: $0.0, size: Int64($0.1)) }
let quants = HF.quants(ggufFiles)
check(quants.map(\.tag) == ["IQ2_XXS", "Q4_K_M", "UD-Q4_K_XL", "Q6_K", "M-Q8_0", "M-v2-Q8_0", "BF16"], "gguf quants: model files only, smallest first: \(quants.map(\.tag))")
check(quants.first { $0.tag == "BF16" }.map { $0.files == ["BF16/M-BF16-00001-of-00002.gguf", "BF16/M-BF16-00002-of-00002.gguf"] && $0.bytes == 60 } == true,
      "a split quant is one entry: its parts, first first, and their total")
check(HF.projector(ggufFiles)?.path == "mmproj-M-F16.gguf"
      && HF.projector([HF.File(path: "mmproj-BF16.gguf", size: 1), HF.File(path: "mmproj-F16.gguf", size: 1), HF.File(path: "mmproj-F32.gguf", size: 2)])?.path == "mmproj-F16.gguf",
      "the F16 vision projector is picked")
var dupA = Recipe(name: "Muse Q4", startCommand: "x", stopCommand: ""), dupB = Recipe(name: "Muse Q4", startCommand: "y", stopCommand: "")
dupA.freezeAPI(among: [])
dupB.freezeAPI(among: [dupA, dupB])
var dupC = Recipe(name: "Muse Q4", startCommand: "z", stopCommand: "")
dupC.freezeAPI(among: [dupA, dupB])
check(dupA.api == "muse-q4" && dupB.api == "muse-q4-2" && dupC.api == "muse-q4-3", "a model never gets an API name another model has")
var dupOld = Recipe(name: "Muse Q4", startCommand: "y", stopCommand: ""); dupOld.api = "muse-q4"
let deduped = [dupA, dupOld, Recipe(name: "Other", startCommand: "o", stopCommand: "")].withUniqueAPIs
check(deduped.map(\.apiID) == ["muse-q4", "muse-q4-2", "other"], "saved models that share an API name are told apart on load")
let lc = LlamaCpp.startCommand(repo: "Org/M-GGUF", model: "BF16/M-BF16-00001-of-00002.gguf", projector: "mmproj-M-F16.gguf", alias: "m-bf16", port: 18301)
check(lc.contains(#"/models--Org--M-GGUF"; S="$H/snapshots/$(cat "$H/refs/main")"; exec "$HOME/.local/share/spark-control/llama.cpp/llama-server" -m "$S/"'BF16/M-BF16-00001-of-00002.gguf' --mmproj "$S/"'mmproj-M-F16.gguf' --alias 'm-bf16' --host 0.0.0.0 --port 18301"#)
      && lc.contains(" --jinja") && !LlamaCpp.startCommand(repo: "a/b", model: "x.gguf", projector: nil, alias: "x", port: 1).contains("--mmproj"),
      "llama.cpp serves the quant from the cache snapshot, with its projector and the GGUF's own chat template")
let lstop = try! Regex(String(LlamaCpp.stopCommand(port: 18301).split(separator: "'")[1]))
check(lc.replacingOccurrences(of: "$HOME", with: "/home/u").firstMatch(of: lstop) == nil
      && "/home/u/.local/share/spark-control/llama.cpp/llama-server -m x --port 18301 -c 1".firstMatch(of: lstop) != nil
      && "/home/u/.local/share/spark-control/llama.cpp/llama-server -m x --port 183011".firstMatch(of: lstop) == nil
      && "/home/u/.local/share/spark-control/unsloth/llama.cpp/build/bin/llama-server --port 18301".firstMatch(of: lstop) == nil,
      "llama.cpp stop matches only its own server on that port, not Unsloth Studio's")
check(HF.parseStatus("LLAMA|b13171-mix-036ab38\nLLAMA|").llama == "b13171-mix-036ab38" && HF.parseStatus("LLAMA|").llama == nil,
      "llama.cpp release is read from the status")
check(HF.quants([HF.File(path: "model-00001-of-00002.safetensors", size: 5)]).isEmpty, "no gguf, no quants")

// Names: a bits-per-weight label is a quant, and a file name used as one doesn't repeat the repo's
func ggufName(_ repo: String, _ file: String) -> String { HF.modelName(repo, HF.quants([HF.File(path: file, size: 1)])[0]) }
let oraName = ggufName("oracomputing/Muse-Glimmer-1.5-30B-Ora-GGUF", "Muse-Glimmer-1.5-30B-Ora-3.1bpw.gguf")
check(oraName == "Muse-Glimmer-1.5-30B-Ora 3.1bpw" && Recipe(name: oraName, startCommand: "", stopCommand: "").apiID == "muse-glimmer-1.5-30b-ora-3.1bpw"
      && ggufName("a/M-GGUF", "M-4bpw.gguf") == "M 4bpw" && ggufName("a/M-GGUF", "M-ud-q4_k_xl.gguf") == "M UD-Q4_K_XL"
      && ggufName("a/M-7B-GGUF", "m-7b-special.gguf") == "m-7b-special" && ggufName("a/M-GGUF", "other.gguf") == "M other",
      "a GGUF model is named after its repo and quant, once each")

// GGUF models on vLLM (the ora-vllm plugin)
let oraInfo = HF.parseGGUF(Data(#"{"id":"o/M-GGUF","gguf":{"total":27854794240,"architecture":"muse-glimmer","context_length":1048576},"cardData":{"base_model":["meta/M"]}}"#.utf8))
check(oraInfo.gguf.arch == "muse-glimmer" && oraInfo.gguf.context == 1_048_576 && oraInfo.gguf.parameters == 27_854_794_240 && oraInfo.bases == ["meta/M"]
      && HF.parseGGUF(Data(#"{"cardData":{"base_model":"a/b"}}"#.utf8)).bases == ["a/b"] && HF.parseGGUF(Data("[]".utf8)).gguf.arch.isEmpty,
      "a GGUF repo's architecture, context, size and base model are read")
check(HF.modelType(Data(#"{"config":{"model_type":"llama"}}"#.utf8)) == "llama" && HF.modelType(Data(#"{"id":"x"}"#.utf8)) == nil, "a base model's type is read")
func oraRuns(_ arch: String, _ type: String?, _ tag: String, base: String? = "a/b") -> Bool {
    OraVLLM.supports(HF.GGUF(arch: arch, context: 1, parameters: 1, base: base, baseType: type), quant: HF.Quant(tag: tag, files: ["x.gguf"], bytes: 1))
}
check(oraRuns("muse-glimmer", "muse_glimmer", "Muse-Glimmer-1.5-30B-Ora-3.1bpw") && oraRuns("qwen3", "qwen3", "UD-Q4_K_XL") && oraRuns("qwen3", "qwen3", "Q8_0")
      && oraRuns("llama", "mistral", "Q4_K_M") && oraRuns("qwen3moe", "qwen3_moe", "IQ4_XS"), "vLLM is offered for the quants the plugin runs")
check(!oraRuns("qwen4exp", "qwen4", "Q4_K_M") && !oraRuns("qwen3", "qwen3_moe", "Q4_K_M") && !oraRuns("qwen3", nil, "Q4_K_M") && !oraRuns("qwen3", "qwen3", "Q4_K_M", base: nil)
      && !OraVLLM.supports(nil, quant: HF.Quant(tag: "Q4_K_M", files: ["x"], bytes: 1)), "not for another architecture, a mismatched base model or none")
let oraQwen = HF.GGUF(arch: "qwen3", context: 40960, parameters: 1, base: "q/q", baseType: "qwen3")
var oraNoContext = oraQwen; oraNoContext.context = 0
check(OraVLLM.supports(oraQwen, quant: HF.Quant(tag: "Q4_K_M", files: ["x.gguf"], bytes: 1))
      && !OraVLLM.supports(oraQwen, quant: HF.Quant(tag: "Q4_K_M", files: ["x-00001-of-00002.gguf", "x-00002-of-00002.gguf"], bytes: 1))
      && !OraVLLM.supports(oraNoContext, quant: HF.Quant(tag: "Q4_K_M", files: ["x.gguf"], bytes: 1)), "not for a split quant or an unknown context")
check(["Q4_0", "Q5_1", "BF16", "F16", "M-F32", "TQ1_0"].allSatisfy { !oraRuns("qwen3", "qwen3", $0) } && !oraRuns("qwen3moe", "qwen3_moe", "Q8_0"),
      "not for unquantized or legacy quants, or Q8_0 experts")
let oraGGUF = HF.GGUF(arch: "muse-glimmer", context: 1_048_576, parameters: 27_854_794_240, base: "meta/M", baseType: "muse_glimmer")
let ora = OraVLLM.startCommand(repo: "Org/M-GGUF", model: "a b/M-Q4_K_M.gguf", gguf: oraGGUF, name: "m-q4", port: 18301, memoryGB: 40, drafter: true)
let oraPlain = OraVLLM.startCommand(repo: "Org/M-GGUF", model: "a b/M-Q4_K_M.gguf", gguf: oraGGUF, name: "m-q4", port: 18301, memoryGB: 40, drafter: false)
var oraRecipe = Recipe(name: "M Q4", startCommand: ora, stopCommand: OraVLLM.stopCommand("m-q4"))
oraRecipe.vllm = OraVLLM.id
check(ora.contains(#"S="$H/models--Org--M-GGUF";"#) && ora.contains(#"/models--Org--M-GGUF/snapshots/$(cat "$S/refs/main")/"'a b/M-Q4_K_M.gguf' --base-model 'meta/M' --served-model-name m-q4"#)
      && ora.contains("--language-model-only --reasoning-parser muse_glimmer") && ora.contains("docker run --pull never ") && ora.contains("--name spark-gguf-m-q4 ") && oraRecipe.stopCommand.contains("spark-gguf-m-q4 "),
      "the plugin serves the quant from the cache with its base model's config")
check(ora.contains(#"NVFP4-assistant"; [ -e "$D/snapshots/$(cat "$D/refs/main" 2>/dev/null)/model.safetensors" ] || "$HF" download 'meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant' || { echo "✗ Couldn't download the drafter"; exit 1; };"#)
      && ora.contains(#""model":"meta-models/Muse-Glimmer-1.5-30B-NVFP4-assistant","num_speculative_tokens":15"#) && !oraPlain.contains("NVFP4-assistant") && !oraPlain.contains("--speculative-config"),
      "the drafter's weights are fetched only when it was chosen and isn't on the Spark")
var oraImages = oraRecipe; oraImages.images = true
check(!oraImages.takesImages && oraImages.isTextOnly && !Recipe(name: "x", startCommand: lc, stopCommand: "").isTextOnly, "a GGUF model on vLLM never takes images")
check(Benchmark.weightsDescription(for: oraRecipe) == "Org/M-GGUF, Q4_K_M" && Benchmark.weightsDescription(for: Recipe(name: "x", startCommand: lc, stopCommand: "", upstreamModel: "x")) == "Org/M-GGUF, BF16",
      "a benchmark names the GGUF repo and quant it measured")
check(oraRecipe.servedName == "m-q4" && oraRecipe.contextWindow == 65536 && VLLM.memoryFraction(of: ora) == 0.31 && oraRecipe.migrated(defaultPort: 1).startCommand == ora,
      "a plugin model has vLLM's served name, context and memory, and a load leaves its command alone")
check(OraVLLM.startCommand(repo: "a/b", model: "x", gguf: oraQwen, name: "x", port: 1, memoryGB: 20, drafter: true)
        .contains("--max-model-len 40960"), "a shorter context than the default is kept")
check([ora, oraPlain, OraVLLM.installScript, OraVLLM.removeScript, OraVLLM.statusLine].allSatisfy { bash($0, syntaxOnly: true).0 == 0 }, "the plugin's scripts parse")
check(OraVLLM.installScript.contains("docker pull " + VLLM.image) && OraVLLM.installScript.contains("\nFROM " + VLLM.image + "\n") && !OraVLLM.removeScript.contains(VLLM.image),
      "the plugin is built on the app's vLLM image, and removing it leaves that image")
check(HF.parseStatus("ORA|" + OraVLLM.release).ora == OraVLLM.release && HF.parseStatus("ORA|").ora == nil, "the plugin's version is read from the status")
let muse = ["IQ2_M", "IQ2_S", "IQ2_XS", "IQ2_XXS", "IQ3_S", "IQ3_XXS", "IQ4_XS", "LoRA", "Q2_K", "Q3_K_M", "Q4_K_M", "Q5_K_M", "Q6_K", "Q8_0"]
    .map { HF.File(path: "Muse-Glimmer-1.5-30B-Uncensored-\($0).gguf", size: 1) }
    + ["mmproj-Muse-Glimmer-1.5-30B-Uncensored-BF16.gguf", "imatrix.gguf"].map { HF.File(path: $0, size: 1) }
check(HF.quants(muse).count == 13 && HF.quants(muse).first?.tag == "IQ2_M", "a real GGUF repo lists every quant")
let jobHome = FileManager.default.temporaryDirectory.appending(path: "selfcheck-jobs-\(getpid())")
let jobBin = jobHome.appending(path: ".local/bin")
try! FileManager.default.createDirectory(at: jobBin, withIntermediateDirectories: true)
try! "#!/bin/sh\nprintf 'Fetching 3 files:  33%%\\r'; echo \"$*\" > \"$HOME/hf-args\"; [ \"$2\" = ok/repo ]\n".write(to: jobBin.appending(path: "hf"), atomically: true, encoding: .utf8)
try! FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: jobBin.appending(path: "hf").path)
let jobEnv = ["HOME": jobHome.path, "PATH": "/usr/bin:/bin"]
_ = bash(HF.downloadScript("ok/repo") + "\nwait", env: jobEnv)
_ = bash(HF.downloadScript("bad/repo") + "\nwait", env: jobEnv)
Thread.sleep(forTimeInterval: 0.5)
let jobOut = bash(Jobs.lines("hf"), env: jobEnv).1
let hfJobs = Jobs.parse(jobOut, "hf")
check((try? String(contentsOf: jobHome.appending(path: "hf-args"), encoding: .utf8)).map { $0.hasPrefix("download ") } == true, "the download runs hf download")
check(hfJobs.count == 2 && hfJobs.contains { $0.id == "ok/repo" && $0.state == .done }
      && hfJobs.contains { $0.id == "bad/repo" && $0.state == .failed && $0.last.contains("33%") }, "jobs report done and failed with the last progress line: \(jobOut)")
let jobAgain = bash(Jobs.lines("hf"), env: jobEnv)
check(Jobs.parse(jobAgain.1, "hf").map(\.id) == ["bad/repo"], "a finished job's records are removed once reported")
check(jobAgain.0 == 0, "the job report exits 0 when the last job isn't done, or the refresh drops it")
check(bash(Jobs.dismiss(HF.key("bad/repo")), env: jobEnv).0 == 0 && Jobs.parse(bash(Jobs.lines("hf"), env: jobEnv).1, "hf").isEmpty, "dismiss clears a failed job")
try? FileManager.default.removeItem(at: jobHome)

// GPU cap: does nothing (and asks for no sudo) when the Mac-side test box has no unit and no nvidia-smi.
check(bash(GPUCap.script, syntaxOnly: true).0 == 0, "GPU cap script parses")
check(bash("exec </dev/null; set -- off\n" + GPUCap.script).1.contains("__OK__"), "uncapping with no unit is a no-op")
check(!bash("exec </dev/null; set -- on\n" + GPUCap.script).1.contains("__NEEDS_SUDO__"), "capping checks nvidia-smi before sudo")
check(GPUCap.unit.contains("-lgc 0,\(GPUCap.mhz)") && GPUCap.unit.contains("-rgc"), "unit caps on start, resets on stop")

// Tapo TPAP (SPAKE2+) crypto primitives & Config persistence
check(TapoP256.isOnCurve(TapoP256.G) && TapoP256.isOnCurve(TapoP256.M) && TapoP256.isOnCurve(TapoP256.N), "P-256 generator points on curve")
check(TapoP256.mul(TapoP256.n, TapoP256.G) == nil, "n * G == identity")
check(TapoP256.add(TapoP256.mul(U256(12345, 0, 0, 0), TapoP256.M), TapoP256.mul(U256(67890, 0, 0, 0), TapoP256.M))
      == TapoP256.mul(U256(12345 + 67890, 0, 0, 0), TapoP256.M), "P-256 scalar multiplication linearity")
let tapoKey = Data([0x2b,0x7e,0x15,0x16,0x28,0xae,0xd2,0xa6,0xab,0xf7,0x15,0x88,0x09,0xcf,0x4f,0x3c])
let tapoNonce = Data([0x10,0x11,0x12,0x13,0x14,0x15,0x16,0x17,0x18,0x19,0x1a,0x1b])
let tapoMsg = Data(#"{"method":"set_device_info","params":{"device_on":true}}"#.utf8)
let tapoCT = try! TapoCrypto.aesCCMEncrypt(key: tapoKey, nonce: tapoNonce, plaintext: tapoMsg, tagLength: 16)
check((try? TapoCrypto.aesCCMDecrypt(key: tapoKey, nonce: tapoNonce, ciphertextAndTag: tapoCT, tagLength: 16)) == tapoMsg, "AES-128-CCM round-trip")
// Regression test: Data slice with non-zero startIndex (like raw.dropFirst(4) from /ds responses) must not crash.
let tapoFramed = Data([0, 0, 0, 1]) + tapoCT
check((try? TapoCrypto.aesCCMDecrypt(key: tapoKey, nonce: tapoNonce, ciphertextAndTag: tapoFramed.dropFirst(4), tagLength: 16)) == tapoMsg, "AES-128-CCM decrypts non-zero-based Data slices")
let tapoCMAC = try! TapoCrypto.aesCMAC(key: tapoKey, message: Data())
check(tapoCMAC.map { String(format: "%02x", $0) }.joined() == "bb1d6929e95937287fa37d129b756746", "AES-CMAC RFC 4493 empty vector")
let tapoCfg = try! JSONDecoder().decode(Config.self, from: Data(#"{"recipes":[]}"#.utf8))
check(!tapoCfg.tapo.enabled && tapoCfg.tapo.powerCycleDelaySeconds == 10, "old configs default TapoPlugConfig cleanly")

// MARK: SQLite storage
// Point the app's data folder at a temp dir and reopen the database there, so this never reads
// or migrates the developer's real Application Support files.
Store.dir = FileManager.default.temporaryDirectory.appending(path: "spark-selfcheck-\(getpid())")
try? FileManager.default.removeItem(at: Store.dir)
try! FileManager.default.createDirectory(at: Store.dir, withIntermediateDirectories: true)

// The one-time migration finds whatever the old JSON files left behind…
let migratedConfig = #"{"recipes":[{"name":"Migrated","startCommand":"s","stopCommand":"t"}],"gateway":{"port":18099}}"#
try! migratedConfig.write(to: Store.configURL, atomically: true, encoding: .utf8)
let benchID = UUID()
try! JSONEncoder().encode([benchID: [Benchmark.Result]()] as [UUID: [Benchmark.Result]]).write(to: Store.dir.appending(path: "benchmarks.json"))
let oldUsage = [UsageRecord(date: .now.addingTimeInterval(-3600), model: "old-m", client: "Kilo", prompt: 10, completion: 5,
                            cached: nil, reasoning: nil, cost: 0.01, ttft: nil, decodeTime: nil),
                UsageRecord(date: .now, model: "old-m", client: nil, prompt: 20, completion: 7,
                            cached: 4, reasoning: 2, cost: 0.02, ttft: 1.5, decodeTime: 0.5)]
try! oldUsage.map { String(decoding: try! JSONEncoder().encode($0), as: UTF8.self) + "\n" }
    .joined().write(to: Store.dir.appending(path: "usage.jsonl"), atomically: true, encoding: .utf8)
let migratedChatID = UUID(), migratedMsgID = UUID()
try! #"[{"id":"\#(migratedChatID.uuidString)","title":"Old chat","model":"m","messages":[{"id":"\#(migratedMsgID.uuidString)","role":"user","content":"from json"}],"updated":700000000.0},{"title":5}]"#
    .write(to: Store.dir.appending(path: "chats.json"), atomically: true, encoding: .utf8)
// Opening the database is what imports them; reopen() makes that (and the temp dir) structural.
Database.reopen()

check(Store.loadConfig().gateway.port == 18099, "config.json migrates into the database")
check(!FileManager.default.fileExists(atPath: Store.configURL.path)
      && FileManager.default.fileExists(atPath: Store.dir.appending(path: "config.json.migrated").path),
      "the old config.json is kept as a backup, not in use")
check(Store.loadBenchmarks()[benchID] != nil, "benchmarks.json migrates into the database")
check(Store.loadUsage(since: .distantPast).count == 2, "usage.jsonl history migrates into the database")
check(Store.loadRequests().isEmpty, "migrated usage rows stay out of the Requests list")
check(Store.chatMetadatas().map(\.id) == [migratedChatID],
      "chats.json imports chat by chat: the unreadable one is skipped, not fatal")
check(Store.chatMessages(migratedChatID).map(\.content) == ["from json"], "imported chats keep their messages")
check(FileManager.default.fileExists(atPath: Store.dir.appending(path: "chats.json.migrated").path),
      "the imported chats.json is kept as a backup")

// …and from then on the database is the only store: saves round-trip, files never reappear.
var cfg = Store.loadConfig()
cfg.gateway.port = 19000
Store.save(cfg)
Database.shared.flush()
check(Store.loadConfig().gateway.port == 19000, "config saves and loads through the database")
check(!FileManager.default.fileExists(atPath: Store.configURL.path), "saving config creates no config.json")

// Requests: one row per call, stats later, body only on demand, and it feeds the Usage totals.
let entry = RequestEntry(method: "POST", path: "/v1/chat/completions", model: "m", client: "Kilo", userAgent: "ua", thinking: "Off")
Store.insertRequest(entry, body: Data(#"{"model":"m"}"#.utf8))
var finished = entry
finished.status = 200; finished.duration = 2; finished.prompt = 7; finished.completion = 3; finished.cost = 0.5
finished.cached = 2; finished.reasoning = 1; finished.ttft = 0.4; finished.decodeTime = 1.2
finished.queueTime = 0.05; finished.prefillTPS = 12.5; finished.decodeTPS = 2.5; finished.timingSource = .engine
Store.finishRequest(finished)
Database.shared.flush()
let listed = Store.loadRequests()
check(listed.count == 1 && listed[0].id == entry.id && listed[0].status == 200 && listed[0].prompt == 7
      && listed[0].thinking == "Off" && listed[0].queueTime == 0.05 && listed[0].prefillTPS == 12.5
      && listed[0].decodeTPS == 2.5 && listed[0].timingSource == .engine, "requests persist across (re)loads with engine metrics")
check(Store.requestBody(entry.id) == #"{"model":"m"}"#, "a request body loads when inspected")
check(Store.loadUsage(since: .distantPast).contains {
    $0.model == "m" && $0.prompt == 7 && $0.client == "Kilo" && $0.decodeTPS == 2.5 && $0.timingSource == .engine
}, "usage totals read engine speeds from the request table")
check(Store.dayUsage(model: "m").requests == 1, "a model's 24h stats read from the request table")
Store.resetUsage()
check(Store.loadRequests().isEmpty && Store.loadUsage(since: .distantPast).isEmpty, "resetting usage clears the history")

// A request that finishes after a newer one already landed must still show up: the read is by date
// and completion, not by an insert-time cursor that could have walked past it. (This is the normal
// shape of parallel streaming — the chat title request finishes before the reply it sits beside.)
do {
    let older = RequestEntry(method: "POST", path: "/v1/chat/completions", model: "older", client: "Kilo", userAgent: "ua", thinking: nil)
    Store.insertRequest(older, body: Data("{}".utf8)) // lower rowid, no tokens yet
    let newer = RequestEntry(method: "POST", path: "/v1/chat/completions", model: "newer", client: "Kilo", userAgent: "ua", thinking: nil)
    Store.insertRequest(newer, body: Data("{}".utf8))
    var n = newer; n.status = 200; n.prompt = 5; n.completion = 2
    Store.finishRequest(n) // newer finishes first
    Database.shared.flush()
    var o = older; o.status = 200; o.prompt = 9; o.completion = 4
    Store.finishRequest(o) // older finishes after, with a lower rowid
    Database.shared.flush()
    let models = Set(Store.loadUsage(since: .distantPast).map(\.model))
    check(models == ["older", "newer"], "a late-finishing request is not lost from usage")
}

// Retention: bodies past the 128 MB budget are dropped (stats stay), judged by the stored body_size
// alone, so fake 60 MB sizes on tiny bodies exercise the cap without writing 180 MB.
do {
    Store.resetUsage()
    let big = (0..<3).map { _ in UUID() } // newest first
    Database.shared.transaction { tx in
        for (i, id) in big.enumerated() {
            tx.writeNow("INSERT INTO requests(id, date, body_size, body) VALUES(?, ?, ?, 'x')",
                        [id.uuidString, Date.now.timeIntervalSince1970 - Double(100 * (i + 1)), 60 << 20])
        }
    }
    Store.insertRequest(RequestEntry(method: "POST", path: "/", model: "m", client: "", userAgent: "", thinking: nil),
                        body: Data("{}".utf8))
    Database.shared.pruneRequests() // directly: the every-64-writes timer depends on what earlier sections inserted
    Database.shared.flush()
    check(Store.requestBody(big[0]) == "x" && Store.requestBody(big[1]) == "x" && Store.requestBody(big[2]) == nil,
          "retention drops the bodies past the byte budget")
    check(Database.shared.scalar("SELECT COUNT(*) FROM requests") as? Int == 4, "retention keeps the stats of pruned bodies")
    check(Database.shared.scalar("SELECT body_size FROM requests WHERE body = '{}'") as? Int == 2,
          "a request's body size is stored in bytes on insert")

    // Text is bound and read by byte count, so an embedded NUL can't truncate it.
    Database.shared.kvSetLater("nul-check", "a\u{0}b")
    check(Database.shared.kvGet("nul-check") == "a\u{0}b", "text with an embedded NUL round-trips intact")
    Store.resetUsage()
}

// Chats: metadata and messages/attachments in the database, images as raw blobs, cascade deletes.
Store.deleteChats([migratedChatID]) // keep the list for just this section's chat
let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3, 0xFF, 0xD9])
let chatID = UUID(), msgID = UUID(), imageID = UUID(), textID = UUID(), emptyID = UUID()
var savedChat = Chat(id: chatID, title: "Screens", model: "m")
savedChat.messages = [ChatMessage(id: msgID, role: "user", content: "look",
    attachments: [
        ChatAttachment(id: imageID, name: "shot.jpg", kind: .image, mime: "image/jpeg", payload: jpeg.base64EncodedString()),
        ChatAttachment(id: textID, name: "note.txt", kind: .text, payload: "hello there"),
        ChatAttachment(id: emptyID, name: "empty.txt", kind: .text, payload: ""),
    ])]
Store.writeChat(savedChat, pos: 0)
Store.writeChatMessages(savedChat)
check(Store.chatMetadatas().map(\.id) == [chatID], "a chat's metadata round-trips")
var back = Store.chatMessages(chatID)
check(back.count == 1 && back[0].id == msgID && back[0].content == "look"
      && back[0].attachments.count == 3, "messages round-trip with all three attachments")
check(back[0].attachments.first { $0.id == emptyID }?.payload == "",
      "a zero-byte attachment survives (an empty blob must not bind as NULL)")
let image = back[0].attachments.first { $0.kind == .image }
check(image?.payload == jpeg.base64EncodedString(), "an image attachment survives the raw-blob round trip")
check(back[0].attachments.first { $0.id == textID }?.payload == "hello there", "a text attachment round-trips")
// Images are stored as bytes, not base64: the blob is the image, ~25% smaller than the payload string.
let storedBytes = Database.shared.scalar("SELECT data FROM attachments WHERE id = ?", [imageID.uuidString]) as? Data
check(storedBytes == jpeg, "attachments are stored as raw bytes, not base64")
// Editing (here: dropping the message) rewrites only that chat, and deleted messages lose their uploads.
savedChat.messages = []
Store.writeChatMessages(savedChat)
check(Store.chatMessages(chatID).isEmpty, "deleted messages are dropped from the database")
check(Database.shared.scalar("SELECT COUNT(*) FROM attachments") as? Int == 0, "a deleted message takes its attachments with it")
Store.deleteChats([chatID])
check(Store.chatMetadatas().isEmpty
      && Database.shared.scalar("SELECT COUNT(*) FROM messages") as? Int == 0, "deleting a chat cascades to its history")

// Files page: listing, rsync arguments and progress.
for (name, s) in [("files list", Transfer.listScript), ("files size", Transfer.remoteBytesScript)] {
    let (code, out) = bash(s, syntaxOnly: true)
    check(code == 0, "\(name) script parses: \(out)")
}
let fl = Transfer.parseListing("/home/me\0f\t5\t1700000000.5\tb.txt\0d\t4096\t1\t.cache\0d\t4096\t1\tZoo\0f\t1\t1\ta\tb\0f\t2\t1\t.env\0d\t9\t1\tapps\0")
check(fl?.path == "/home/me" && fl?.entries.map(\.name) == ["apps", "Zoo", "a\tb", "b.txt", ".cache", ".env"],
      "listing sorts folders first, hidden last, and keeps tabs in names")
check(fl?.entries.first { $0.name == "b.txt" }?.bytes == 5 && fl?.entries.first { $0.name == "Zoo" }?.isDir == true, "listing reads size and type")
check(Transfer.parseListing("There's no folder ~/x on the Spark") == nil && Transfer.parseListing("/\0")?.entries == [], "listing rejects errors, accepts empty folders")
check(Transfer.parent("/home/me") == "/home" && Transfer.parent("/home") == "/" && Transfer.parent("/") == nil, "parent folder")
check(Transfer.remote("me@spark", "/home/me/it's here") == "me@spark:'/home/me/it'\\''s here'", "remote paths are shell-quoted for the Spark")
let ta = Transfer.arguments(sources: ["/Users/me/a b"], destination: "me@spark:'/tmp'/")
check(ta.contains("--partial") && ta.last == "me@spark:'/tmp'/" && ta[ta.firstIndex(of: "-e")! + 1].contains("ControlPath="),
      "rsync resumes partial files and shares the SSH connection")
check(ta.first == "-aL" && Transfer.listScript.contains("find -L ") && Transfer.remoteBytesScript.contains("du -sbL"),
      "links are copied, listed and sized as what they point to, so a Hugging Face snapshot arrives as files")
let dlTaken: Set = ["notes.txt", "notes 2.txt", "models", "archive.tar.gz"]
check(Transfer.freeName("notes.txt", taken: dlTaken.contains) == "notes 3.txt" && Transfer.freeName("models", taken: dlTaken.contains) == "models 2"
      && Transfer.freeName("new.bin", taken: dlTaken.contains) == "new.bin" && Transfer.freeName("archive.tar.gz", taken: dlTaken.contains) == "archive.tar 2.gz"
      && Transfer.freeName("Qwen3.5-35B", isDir: true, taken: { $0 == "Qwen3.5-35B" }) == "Qwen3.5-35B 2",
      "a download never overwrites: a taken name becomes name 2, 3…")
var tp = Transfer.Progress()
for l in ["src/", "src/a.bin", "     1000  10%  1.00MB/s   00:00:09", "    10000 100%  1.00MB/s   00:00:00 (xfer#1, to-check=1/3)",
          "src/sub/b.bin", "      500  50%  1.00MB/s   00:00:01"] { tp.feed(l) }
check(tp.done == 10500 && tp.file == "b.bin", "progress adds finished files to the file in flight")
check(Transfer.failure(["bash: line 1: rsync: command not found", "rsync error: remote command not found (code 127)"], code: 127).contains("apt install rsync")
      && Transfer.failure(["rsync: [sender] link_stat \"/x\" failed: No such file", "rsync error: some files could not be transferred (code 23)"], code: 23).contains("link_stat")
      && Transfer.failure([], code: 12) == "rsync stopped with code 12.", "rsync failures say what went wrong")

// Favourites list first, the latest first; the rest keep their order, and the mark survives a save
func fav(_ n: String, _ t: TimeInterval?) -> Recipe { var r = Recipe(name: n, startCommand: "", stopCommand: ""); r.favorite = t.map { Date(timeIntervalSince1970: $0) }; return r }
let favs = [fav("a", nil), fav("b", 1), fav("c", nil), fav("d", 2)]
let favRound = try! JSONDecoder().decode(Recipe.self, from: JSONEncoder().encode(favs[3]))
check(favs.favoritesFirst.map(\.name) == ["d", "b", "a", "c"] && favRound.favorite == favs[3].favorite,
      "favourites list first, the latest first, and are saved")

// The gateway resends only requests lost right away
let lost = NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)
check(Transform.lostUnread(lost, after: 0.8) && !Transform.lostUnread(lost, after: 2)
      && !Transform.lostUnread(URLError(.timedOut), after: 0.1) && !Transform.lostUnread(CancellationError(), after: 0.1),
      "only a quickly lost connection is retried")

print("All checks passed")
