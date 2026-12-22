import Foundation
import Network
import os

struct HTTPRequest {
    var method: String
    var target: String
    var headers: [(String, String)]
    var body: Data

    var path: String { String(target.split(separator: "?", maxSplits: 1).first ?? "") }
    func header(_ name: String) -> String? {
        headers.first { $0.0.caseInsensitiveCompare(name) == .orderedSame }?.1
    }
}

enum HTTPError: Error { case closed, malformed, tooLarge, chunked }

/// Minimal HTTP/1.1 over Network.framework: one request per connection, then close.
final class HTTPConnection: @unchecked Sendable {
    let nw: NWConnection
    init(_ nw: NWConnection) { self.nw = nw }

    private func receive() async throws -> Data? {
        try await withCheckedThrowingContinuation { cont in receive(cont) }
    }

    /// An empty, unfinished read asks again here rather than handing the read loops nothing to spin on.
    private func receive(_ cont: CheckedContinuation<Data?, Error>) {
        nw.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [self] data, _, done, error in
            if let error { cont.resume(throwing: error) }
            else if let data, !data.isEmpty { cont.resume(returning: data) }
            else if done { cont.resume(returning: nil) }
            else { receive(cont) }
        }
    }

    func readRequest() async throws -> HTTPRequest {
        var buf = Data()
        let separator = Data("\r\n\r\n".utf8)
        var end: Range<Data.Index>?
        while end == nil {
            guard let chunk = try await receive() else { throw HTTPError.closed }
            buf.append(chunk)
            end = buf.range(of: separator)
            if end == nil, buf.count > 64 << 10 { throw HTTPError.tooLarge }
        }
        let lines = String(decoding: buf[..<end!.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { throw HTTPError.malformed }
        let headers = lines.dropFirst().compactMap { line -> (String, String)? in
            guard let i = line.firstIndex(of: ":") else { return nil }
            return (String(line[..<i]), line[line.index(after: i)...].trimmingCharacters(in: .whitespaces))
        }
        var req = HTTPRequest(method: String(start[0]), target: String(start[1]), headers: headers,
                              body: Data(buf[end!.upperBound...]))
        // ponytail: no chunked request bodies; every mainstream OpenAI client sends Content-Length.
        if req.header("transfer-encoding")?.lowercased().contains("chunked") == true { throw HTTPError.chunked }
        let length = Int(req.header("content-length") ?? "") ?? 0
        guard length <= 256 << 20 else { throw HTTPError.tooLarge }
        if length > req.body.count, req.header("expect")?.lowercased() == "100-continue" {
            try await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
        }
        while req.body.count < length {
            guard let chunk = try await receive() else { throw HTTPError.closed }
            req.body.append(chunk)
        }
        return req
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            nw.send(content: data, completion: .contentProcessed { error in
                if let error { cont.resume(throwing: error) } else { cont.resume() }
            })
        }
    }

    func close() {
        nw.send(content: nil, contentContext: .finalMessage, isComplete: true,
                completion: .contentProcessed { [nw] _ in nw.cancel() })
    }
}

struct GatewaySnapshot {
    var settings: GatewaySettings
    var recipes: [Recipe]
    var active: Recipe?
    var running: Set<UUID>
}

/// Chunked URLSession streaming delegate: delivers raw TCP chunks with the exact monotonic
/// `ContinuousClock.Instant` they arrived from the Spark — eliminating per-byte `AsyncBytes`
/// overhead and decoupling arrival timestamps from downstream client `send()` backpressure.
private final class UpstreamStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let highWater = 4 << 20 // suspend upstream reads if client falls 4 MiB behind
    private static let lowWater  = 1 << 20 // resume once drained below 1 MiB

    private final class Entry {
        let task: URLSessionDataTask
        var responseCont: CheckedContinuation<URLResponse, Error>?
        var streamCont: AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.Continuation?
        var buffered = 0
        var suspended = false
        var ended = false
        init(task: URLSessionDataTask) { self.task = task }
    }

    private let lock = OSAllocatedUnfairLock(initialState: [Int: Entry]())

    func stream(for request: URLRequest, on session: URLSession) async throws -> (
        response: URLResponse,
        chunks: AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>,
        onConsumed: @Sendable (Int) -> Void
    ) {
        let task = session.dataTask(with: request)
        let id = task.taskIdentifier
        let (chunks, streamCont) = AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.makeStream()
        let entry = Entry(task: task)
        entry.streamCont = streamCont

        lock.withLock { $0[id] = entry }

        streamCont.onTermination = { [weak self] _ in
            guard let self else { return }
            let cancelTask = self.lock.withLock { map -> URLSessionDataTask? in
                guard let e = map.removeValue(forKey: id) else { return nil }
                e.ended = true
                e.streamCont = nil
                return e.task
            }
            cancelTask?.cancel()
        }

        let onConsumed: @Sendable (Int) -> Void = { [weak self] byteCount in
            guard let self else { return }
            let toResume = self.lock.withLock { map -> URLSessionDataTask? in
                guard let e = map[id] else { return nil }
                e.buffered = max(0, e.buffered - byteCount)
                if e.suspended && e.buffered < Self.lowWater {
                    e.suspended = false
                    return e.task
                }
                return nil
            }
            toResume?.resume()
        }

        let response: URLResponse = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { rCont in
                let shouldStart = self.lock.withLock { map -> Bool in
                    guard let e = map[id], !e.ended else { return false }
                    e.responseCont = rCont
                    return true
                }
                if shouldStart { task.resume() } else { rCont.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let pending = self.lock.withLock { map -> (CheckedContinuation<URLResponse, Error>?, AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.Continuation?, URLSessionDataTask)? in
                guard let e = map.removeValue(forKey: id) else { return nil }
                e.ended = true
                let r = e.responseCont; e.responseCont = nil
                let s = e.streamCont; e.streamCont = nil
                return (r, s, e.task)
            }
            pending?.0?.resume(throwing: CancellationError())
            pending?.1?.finish(throwing: CancellationError())
            pending?.2.cancel()
        }

        return (response, chunks, onConsumed)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let rCont = lock.withLock { map -> CheckedContinuation<URLResponse, Error>? in
            guard let e = map[dataTask.taskIdentifier], !e.ended else { return nil }
            let c = e.responseCont; e.responseCont = nil
            return c
        }
        rCont?.resume(returning: response)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let arrival = ContinuousClock.now
        let (sCont, shouldSuspend) = lock.withLock { map -> (AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.Continuation?, Bool) in
            guard let e = map[dataTask.taskIdentifier], !e.ended else { return (nil, false) }
            e.buffered += data.count
            var suspend = false
            if !e.suspended && e.buffered > Self.highWater {
                e.suspended = true
                suspend = true
            }
            return (e.streamCont, suspend)
        }
        sCont?.yield((data, arrival))
        if shouldSuspend { dataTask.suspend() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let pending = lock.withLock { map -> (CheckedContinuation<URLResponse, Error>?, AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.Continuation?)? in
            guard let e = map.removeValue(forKey: task.taskIdentifier) else { return nil }
            e.ended = true
            let r = e.responseCont; e.responseCont = nil
            let s = e.streamCont; e.streamCont = nil
            return (r, s)
        }
        if let r = pending?.0 {
            r.resume(throwing: error ?? URLError(.badServerResponse))
        }
        if let error {
            pending?.1?.finish(throwing: error)
        } else {
            pending?.1?.finish()
        }
    }
}

/// The OpenAI-compatible server clients talk to. Lives in the app; forwards to the Spark.
final class Gateway: @unchecked Sendable {
    private let state: AppState
    private let streamDelegate = UpstreamStreamDelegate()
    private let session: URLSession
    private var listener: NWListener?
    private let open = OSAllocatedUnfairLock(initialState: 0)

    private static let skipRequest: Set<String> = [
        "host", "content-length", "connection", "keep-alive", "transfer-encoding",
        "accept-encoding", "expect", "proxy-connection", "upgrade", "te",
        "authorization", // the gateway's own key; a recipe's backendKey is set afresh below
    ]
    private static let skipResponse: Set<String> = [
        "content-length", "content-encoding", "transfer-encoding", "connection", "keep-alive",
    ]
    private static let cors = [
        ("Access-Control-Allow-Origin", "*"),
        ("Access-Control-Allow-Headers", "*"),
        ("Access-Control-Allow-Methods", "GET, POST, PUT, DELETE, OPTIONS"),
    ]

    init(state: AppState) {
        self.state = state
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 900 // gap between bytes: long prompts can prefill for minutes
        c.timeoutIntervalForResource = 7200
        c.httpMaximumConnectionsPerHost = 16
        session = URLSession(configuration: c, delegate: streamDelegate, delegateQueue: nil)
    }

    func start(port: Int, lan: Bool) {
        listener?.stateUpdateHandler = nil // its .cancelled would clear the error set below
        listener?.cancel()
        listener = nil
        let state = state
        guard let p = UInt16(exactly: port).flatMap(NWEndpoint.Port.init(rawValue:)), port > 0 else {
            Task { @MainActor in state.gatewayError = "Port \(port) is out of range (1–65535)." }
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        do {
            let l: NWListener
            if lan {
                l = try NWListener(using: params, on: p)
            } else {
                params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: p)
                l = try NWListener(using: params)
            }
            l.stateUpdateHandler = { s in
                let message: String? = switch s {
                case .failed(let e), .waiting(let e): "Port \(port): \(e.localizedDescription)"
                default: nil
                }
                Task { @MainActor in state.gatewayError = message }
            }
            l.newConnectionHandler = { [weak self] nw in
                // ponytail: a fixed cap; idle clients are cut off by the read deadline in serve().
                guard let self, self.open.withLock({ n in guard n < 256 else { return false }; n += 1; return true }) else { return nw.cancel() }
                nw.start(queue: .global(qos: .userInitiated))
                Task { await self.serve(HTTPConnection(nw)) }
            }
            l.start(queue: .global(qos: .userInitiated))
            listener = l
        } catch {
            Task { @MainActor in state.gatewayError = error.localizedDescription }
        }
    }

    private func serve(_ c: HTTPConnection) async {
        defer { c.close(); open.withLock { $0 -= 1 } }
        let deadline = Task { try await Task.sleep(for: .seconds(120)); c.nw.cancel() }
        defer { deadline.cancel() }
        let req: HTTPRequest
        do { req = try await c.readRequest(); deadline.cancel() }
        catch HTTPError.chunked { return await sendError(c, 411, "Chunked request bodies aren't supported. Send Content-Length.") }
        catch HTTPError.tooLarge { return await sendError(c, 413, "Request too large.") }
        catch { return }
        // A client that stops reading stalls send() forever; cut it off when the backend side would give up too.
        let responseDeadline = Task { try await Task.sleep(for: .seconds(7200)); c.nw.cancel() }
        defer { responseDeadline.cancel() }
        await handle(req, c)
    }

    /// The scheme is case-insensitive (RFC 9110); the key is not.
    static func bearer(_ header: String?, is key: String) -> Bool {
        guard let header, header.count > 7, header.prefix(7).lowercased() == "bearer " else { return false }
        return header.dropFirst(7) == key
    }

    private func handle(_ req: HTTPRequest, _ c: HTTPConnection) async {
        let s = await state.gatewaySnapshot()
        if req.method == "OPTIONS" {
            try? await c.send(Self.head(204, Self.cors))
            return
        }
        // Without a key, a web page could drive the Spark through the user's browser; browsers always send Origin.
        if s.settings.apiKey.isEmpty, req.header("origin") != nil {
            return await sendError(c, 403, "Set an API key in Settings to use the gateway from a browser.", type: "authentication_error")
        }
        if !s.settings.apiKey.isEmpty, !Self.bearer(req.header("authorization"), is: s.settings.apiKey) {
            return await sendError(c, 401, "Invalid API key.", type: "authentication_error")
        }

        let path = req.path
        if req.method == "GET", path == "/v1/models" || path == "/v1/models/" {
            return await sendJSON(c, 200, ["object": "list", "data": s.recipes.map { modelObject($0, s) }])
        }
        if req.method == "GET", path.hasPrefix("/v1/models/") {
            let id = String(path.dropFirst("/v1/models/".count)).removingPercentEncoding ?? ""
            guard let r = s.recipes.serving(id) else {
                return await sendError(c, 404, "Model '\(id)' not found.", code: "model_not_found")
            }
            return await sendJSON(c, 200, modelObject(r, s))
        }
        guard path.hasPrefix("/v1/"), let decoded = path.removingPercentEncoding?.replacingOccurrences(of: "\\", with: "/"),
              !decoded.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return await sendError(c, 404, "Not found.") }

        var body = req.body.isEmpty ? nil : (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any]
        let recipe: Recipe
        if let model = body?["model"] as? String {
            guard let r = s.recipes.serving(model) else {
                return await sendError(c, 404, "Model '\(model)' isn't enabled in Spark Control.", code: "model_not_found")
            }
            recipe = r
        } else if let r = s.active {
            recipe = r
        } else {
            return await sendError(c, 503, "No model is running on the Spark.", type: "server_error")
        }

        do { try await state.ensureRunning(recipe) } catch {
            return await sendError(c, 503, error.localizedDescription, type: "server_error")
        }
        guard let base = await state.backendBase(for: recipe), let url = URL(string: base + req.target) else {
            return await sendError(c, 503, "The Spark is unreachable.", type: "server_error")
        }

        var forwarded = req.body
        if var b = body {
            let changed = Transform.apply(&b, recipe: recipe, path: path, streamUsage: s.settings.streamUsage)
            if !changed.isEmpty, let d = Transform.rebuild(req.body, b, changed: changed) ?? Transform.serialize(b) {
                forwarded = d
                body = b
            }
        }
        let streaming = body?["stream"] as? Bool == true
        let client = Transform.client(spark: req.header(ClientTool.header), title: req.header("x-title"), userAgent: req.header("user-agent"))
        let entry = await state.beginRequest(method: req.method, path: path, model: recipe.apiID, client: client,
                                             userAgent: req.header("user-agent") ?? "", body: forwarded,
                                             thinking: Transform.thinkingLabel(body))
        let started = ContinuousClock.now

        var up = URLRequest(url: url)
        up.httpMethod = req.method
        if !forwarded.isEmpty { up.httpBody = forwarded }
        for (k, v) in req.headers where !Self.skipRequest.contains(k.lowercased()) {
            up.addValue(v, forHTTPHeaderField: k)
        }
        if let k = recipe.backendKey { up.setValue("Bearer \(k)", forHTTPHeaderField: "Authorization") }

        var usage: Transform.Usage?
        var engineMetrics: Transform.EngineMetrics?
        var status = 0
        var firstToken: ContinuousClock.Instant?
        var lastGen: ContinuousClock.Instant?
        var tokenChunks = 0
        do {
            if streaming {
                let (resp, chunks, onConsumed) = try await sendRetryingLost { try await $1.stream(for: up, on: $0) }
                let http = resp as? HTTPURLResponse
                status = http?.statusCode ?? 502
                try await c.send(Self.head(status, Self.forwardHeaders(http)))
                var lineBuf = Data(), out = Data()
                for try await (chunk, arrival) in chunks {
                    defer { onConsumed(chunk.count) }
                    var pos = chunk.startIndex
                    while pos < chunk.endIndex {
                        if let nl = chunk[pos...].firstIndex(of: 10) {
                            let next = chunk.index(after: nl)
                            let line: Data
                            if lineBuf.isEmpty {
                                line = Data(chunk[pos..<next])
                            } else {
                                lineBuf.append(chunk[pos..<next])
                                line = lineBuf
                                lineBuf.removeAll(keepingCapacity: true)
                            }
                            pos = next

                            if tokenChunks < 3 {
                                if Transform.isTokenChunk(line) {
                                    tokenChunks += 1
                                    if firstToken == nil { firstToken = arrival }
                                    lastGen = arrival
                                }
                            } else {
                                switch Transform.sseChunkKind(line) {
                                case .token:
                                    tokenChunks += 1
                                    lastGen = arrival
                                case .finish:
                                    lastGen = arrival
                                case .other:
                                    break
                                }
                            }

                            let (l, u, m) = Transform.inspectSSE(line, recipe: recipe, inject: s.settings.injectCost)
                            if let u { usage = Transform.mergeUsage(usage, u) }
                            if let m { engineMetrics = Transform.mergeMetrics(engineMetrics, m) }
                            out.append(l)

                            // Flush at each event boundary (blank line) so tokens arrive immediately.
                            if line.count <= 2 || out.count > 16_384 {
                                try await c.send(out)
                                out.removeAll(keepingCapacity: true)
                            }
                        } else {
                            lineBuf.append(chunk[pos...])
                            pos = chunk.endIndex
                        }
                    }
                }
                if !lineBuf.isEmpty {
                    let (l, u, m) = Transform.inspectSSE(lineBuf, recipe: recipe, inject: s.settings.injectCost)
                    if let u { usage = Transform.mergeUsage(usage, u) }
                    if let m { engineMetrics = Transform.mergeMetrics(engineMetrics, m) }
                    out.append(l)
                }
                if !out.isEmpty { try await c.send(out) }
            } else {
                let (data, resp) = try await sendRetryingLost { session, _ in try await session.data(for: up) }
                let http = resp as? HTTPURLResponse
                status = http?.statusCode ?? 502
                var payload = data
                if (http?.value(forHTTPHeaderField: "Content-Type") ?? "").contains("json") {
                    let (d, u, m) = Transform.processResponse(data, recipe: recipe, inject: s.settings.injectCost)
                    usage = u
                    engineMetrics = m
                    if let d { payload = d }
                }
                try await c.send(Self.head(status, Self.forwardHeaders(http) + [("Content-Length", "\(payload.count)")]) + payload)
            }
        } catch {
            if status == 0 {
                await sendError(c, 502, "Request to the Spark failed: \(error.localizedDescription)", type: "server_error")
                await state.networkTrouble("a request through the gateway failed (\(error.localizedDescription))")
            }
            await state.finishRequest(entry, status: status == 0 ? 502 : status, usage: usage, recipe: recipe,
                                      duration: started.duration(to: ContinuousClock.now).seconds, error: error.localizedDescription)
            return
        }
        let ended = ContinuousClock.now
        let gwTTFT = firstToken.map { started.duration(to: $0).seconds }
        let gwDecode = firstToken.flatMap { f in lastGen.map { f.duration(to: $0).seconds } }
        let resolved = Speed.resolve(usage: usage, engine: engineMetrics,
                                     gatewayTTFT: gwTTFT, gatewayDecodeTime: gwDecode, tokenChunks: tokenChunks)
        await state.finishRequest(entry, status: status, usage: usage, recipe: recipe,
                                  duration: started.duration(to: ended).seconds,
                                  timing: resolved, error: nil)
    }

    /// Engines close idle connections (vLLM after 5 s), and a request sent at that moment is lost unread.
    /// The retry gets its own session because the shared pool may hold more connections that just closed,
    /// and its own delegate because task identifiers are only unique within a session.
    private func sendRetryingLost<T>(_ send: (URLSession, UpstreamStreamDelegate) async throws -> T) async throws -> T {
        let sent = ContinuousClock.now
        do {
            return try await send(session, streamDelegate)
        } catch where Transform.lostUnread(error, after: sent.duration(to: .now).seconds) {
            let delegate = UpstreamStreamDelegate()
            let fresh = URLSession(configuration: session.configuration, delegate: delegate, delegateQueue: nil)
            defer { fresh.finishTasksAndInvalidate() }
            return try await send(fresh, delegate)
        }
    }

    private func modelObject(_ r: Recipe, _ s: GatewaySnapshot) -> [String: Any] {
        [
            "id": r.apiID, "object": "model", "created": 0, "owned_by": "spark",
            "name": r.name,
            "status": s.running.contains(r.id) ? "running" : "stopped",
            // OpenRouter's format (USD per token, as strings), which Hermes and other clients read.
            "pricing": ["prompt": String(r.priceIn / 1e6), "completion": String(r.priceOut / 1e6),
                        "input_cache_read": String((r.priceCache ?? r.priceIn) / 1e6)],
            "architecture": ["input_modalities": r.takesImages ? ["text", "image"] : ["text"], "output_modalities": ["text"]],
            "supported_parameters": r.hasReasoning ? ["reasoning", "include_reasoning", "tools"] : ["tools"],
        ]
    }

    private static func forwardHeaders(_ r: HTTPURLResponse?) -> [(String, String)] {
        (r?.allHeaderFields ?? [:]).compactMap { k, v -> (String, String)? in
            let key = "\(k)", lower = key.lowercased()
            return skipResponse.contains(lower) || lower.hasPrefix("access-control-") ? nil : (key, "\(v)")
        } + cors
    }

    static func head(_ status: Int, _ headers: [(String, String)]) -> Data {
        var s = "HTTP/1.1 \(status) \(status < 400 ? "OK" : "Error")\r\n"
        for (k, v) in headers { s += "\(k): \(v)\r\n" }
        s += "Connection: close\r\n\r\n"
        return Data(s.utf8)
    }

    private func sendJSON(_ c: HTTPConnection, _ status: Int, _ obj: Any) async {
        let d = Transform.serialize(obj) ?? Data()
        try? await c.send(Self.head(status, [("Content-Type", "application/json"), ("Content-Length", "\(d.count)")] + Self.cors) + d)
    }

    private func sendError(_ c: HTTPConnection, _ status: Int, _ message: String,
                           type: String = "invalid_request_error", code: String? = nil) async {
        await sendJSON(c, status, ["error": ["message": message, "type": type, "code": code.map { $0 as Any } ?? NSNull()]])
    }
}
