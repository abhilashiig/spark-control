import Charts
import SwiftUI

// MARK: Running

extension AppState {
    /// Starts the model if needed, runs the benchmark on the Spark and keeps the result.
    /// Other models can't be switched to while it runs.
    func runBenchmark(_ r: Recipe) async {
        guard bench?.running != true else { return }
        bench = (r.id, [], nil, true)
        defer { bench?.running = false }
        func say(_ s: String) { bench?.lines.append(s) }

        if phase(for: r) != .ready {
            say("Starting \(r.name)…")
            do { try await switchTo(r) } catch {
                say("Couldn't start \(r.name): \(error.localizedDescription)")
                return
            }
        }
        guard let target = sshTarget, let r = config.recipes.first(where: { $0.id == r.id }) else {
            say("The Spark is unreachable.")
            return
        }
        let key: String? = r.tensorfold != nil || r.vllm != nil ? "\"$(cat \"\(TensorFold.dataDir)/api-key\")\"" : r.backendKey.map(SSH.quote)
        let launch = Benchmark.launchScript(port: port(of: r), model: r.upstreamModel, keyExpr: key)
        let res = await SSH.run(target, "bash -c \(SSH.quote(launch))", timeout: 30)
        guard res.code == 0, let pid = res.output.split(separator: "\n").last.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }) else {
            say("Couldn't start the benchmark: \(res.output.trimmingCharacters(in: .whitespacesAndNewlines))")
            return
        }
        bench?.pid = pid
        event("Benchmarking \(r.name)")

        // Follow the log. If SSH drops (the Mac slept), reattach while the run is still going.
        let found = Box<Benchmark.Result?>(nil)
        let log = "\"\(Benchmark.dir)/run.log\""
        var from = "+1"
        repeat {
            await SSH.run(target, "tail -n \(from) -f --pid=\(pid) \(log)", timeout: 4 * 3600) { [weak self] line in
                if let result = Benchmark.parse(line) { found.value = result; return }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.bench?.lines.append(line) } }
            }
            from = "0"
            if found.value != nil || bench?.pid == nil { break }
            try? await Task.sleep(for: .seconds(5))
        } while await SSH.run(target, "kill -0 \(pid)", timeout: 15).code == 0

        if found.value == nil, bench?.pid != nil {
            // The result line may have been written while we were disconnected.
            let tail = await SSH.run(target, "grep -a '^\(Benchmark.marker)' \(log) | tail -1", timeout: 30)
            found.value = Benchmark.parse(tail.output.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        guard let result = found.value else {
            let why = bench?.pid == nil ? "Benchmark cancelled" : "Benchmark ended without results"
            say(why)
            event("\(why): \(r.name)")
            if bench?.pid != nil { Notify.post("Benchmark of \(r.name) ended without results") }
            return
        }
        var run = result
        // What the running server started in. Unknown only if the app relaunched while it ran: then its saved mode.
        run.mode = startedModes[r.id] ?? r.mode
        benchResults[r.id, default: []].append(run)
        benchResults[r.id] = Array(benchResults[r.id]!.suffix(10))
        Store.save(benchResults)
        event("Benchmark of \(r.name) finished")
        Notify.post("Benchmark of \(r.name) finished")
    }

    func deleteBenchmark(_ id: UUID, started: String) {
        benchResults[id]?.removeAll { $0.started == started }
        Store.save(benchResults)
    }

    func clearBenchmarks() {
        benchResults = [:]
        Store.save(benchResults)
    }

    func cancelBenchmark() {
        guard let pid = bench?.pid, let target = sshTarget else { return }
        bench?.pid = nil
        Task { await SSH.run(target, "kill \(pid)", timeout: 15) }
    }
}

// MARK: Model page section

struct BenchmarkSection: View {
    @Environment(AppState.self) private var state
    let recipe: Recipe
    @State private var shown: String?
    @State private var showLog = false
    @State private var showDetails = false

    var body: some View {
        let runs = state.benchResults[recipe.id] ?? []
        let mine = state.bench.flatMap { $0.recipe == recipe.id ? $0 : nil }
        let running = mine?.running == true
        let result = runs.last { $0.started == shown } ?? runs.last
        let previous = result.flatMap { r in runs.firstIndex { $0.started == r.started } }.flatMap { $0 > 0 ? runs[$0 - 1] : nil }
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Benchmark").font(.system(size: 15, weight: .semibold))
                    HStack(spacing: 6) {
                        if running {
                            ProgressView().controlSize(.small)
                            Text("Running… this can take several minutes.")
                        } else if let result {
                            Text(Self.date(result.started))
                            if let m = result.mode { ModePill(mode: m) }
                        } else {
                            Text("Not run yet")
                        }
                    }
                    .font(.system(size: 12)).foregroundStyle(Color.text2)
                }
                Spacer()
                if running {
                    Button("Cancel") { state.cancelBenchmark() }.disabled(mine?.pid == nil)
                } else {
                    Button {
                        shown = nil
                        showLog = true
                        Task { await state.runBenchmark(recipe) }
                    } label: {
                        Label("Run Benchmark", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!recipe.enabled || recipe.startCommand.isEmpty || state.route == nil || state.isBusy)
                }
            }
            if let mine, !mine.lines.isEmpty {
                if running {
                    LogBox(lines: mine.lines)
                } else {
                    DisclosureGroup("Output", isExpanded: $showLog) { LogBox(lines: mine.lines) }
                }
            }
            if let result, !running {
                Headline(result: result, previous: previous)
                Charts(result: result)
                DisclosureGroup("Details", isExpanded: $showDetails) { ResultTables(result: result).padding(.top, 8) }
            }
            if runs.count > 1, !running {
                RunComparison(recipe: recipe.id, runs: runs, selected: result?.started) { shown = $0 }
            }
            Text("Starts the model if needed. Other models can't start until it finishes.")
                .font(.system(size: 12)).foregroundStyle(Color.text2)
        }
    }

    static func date(_ iso: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f.date(from: iso)?.formatted(date: .abbreviated, time: .shortened) ?? iso
    }
}

/// The mode a run was taken in, as a small tinted label.
struct ModePill: View {
    let mode: VLLM.Mode

    var body: some View {
        Label(mode.label, systemImage: mode.icon)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(Color.brand)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Color.brand.opacity(0.12), in: Capsule())
            .fixedSize()
    }
}

private enum BenchColor {
    static let decode = Color.brand
    static let prefill = Color(light: 0x0D9488, dark: 0x5EEAD4)
    static let grid = Color(light: 0xEDEDF0, dark: 0x1F1F23)
}

/// The run's headline numbers, each with its change against the run before it.
private struct Headline: View {
    let result: Benchmark.Result
    let previous: Benchmark.Result?

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 120), spacing: 10)], spacing: 10) {
            tile("Decode", result.decode, \.decode, unit: "t/s", digits: 1)
            tile("Prefill", result.prefill, \.prefill, unit: "t/s", digits: 0)
            tile("TTFT", result.ttft, \.ttft, unit: "s", digits: 2, lowerIsBetter: true)
            tile("Concurrent", result.batchDecode, \.batchDecode, unit: "t/s", digits: 0)
            tile("Peak mem", result.peakMem, \.peakMem, unit: "GB", digits: 1, lowerIsBetter: true)
        }
    }

    private func tile(_ title: String, _ v: Double?, _ key: KeyPath<Benchmark.Result, Double?>, unit: String, digits: Int,
                      lowerIsBetter: Bool = false) -> some View {
        let before = previous?[keyPath: key]
        let change = v.flatMap { v in before.flatMap { $0 > 0 ? (v - $0) / $0 * 100 : nil } }
        return VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 12)).foregroundStyle(Color.text3)
            (Text(v.map { $0.formatted(.number.precision(.fractionLength(digits))) } ?? "–")
                .font(.system(size: 20, weight: .semibold)).foregroundStyle(Color.text)
                + Text(v == nil ? "" : " " + unit).font(.system(size: 12, weight: .medium)).foregroundStyle(Color.text2))
                .monospacedDigit().tracking(-0.3)
            if let change, abs(change) >= 0.5 {
                let better = (change > 0) != lowerIsBetter
                Label(String(format: "%.0f%%", abs(change)), systemImage: change > 0 ? "arrow.up" : "arrow.down")
                    .font(.system(size: 11, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(better ? Color.running : Color.danger)
                    .help("Against the run of \(previous.map { BenchmarkSection.date($0.started) } ?? "")")
            } else {
                Text(previous == nil ? " " : "No change").font(.system(size: 11)).foregroundStyle(Color.text2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.well.opacity(0.6), in: RoundedRectangle(cornerRadius: .corner(10), style: .continuous))
    }
}

/// Prefill and decode by prompt size, and decode by concurrent requests: one measure per chart.
private struct Charts: View {
    let result: Benchmark.Result

    var body: some View {
        let ok = result.single.filter { $0.error == nil }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 200), spacing: 10)], spacing: 10) {
            BarChart(title: "Prefill by prompt", color: BenchColor.prefill,
                     bars: ok.compactMap { s in s.ppTps.map { (tokens(s.pp), $0) } }) { $0 >= 1000 ? String(format: "%.1fk", $0 / 1000) : String(format: "%.0f", $0) }
            BarChart(title: "Decode by prompt", color: BenchColor.decode,
                     bars: ok.compactMap { s in s.tgTps.map { (tokens(s.pp), $0) } }) { String(format: "%.0f", $0) }
            BarChart(title: "Decode by requests", color: BenchColor.decode,
                     bars: result.batch.filter { $0.error == nil }.compactMap { b in b.tgTps.map { ("\(b.batch)×", $0) } }) { String(format: "%.0f", $0) }
        }
    }

    private func tokens(_ n: Int) -> String { n >= 1024 && n % 1024 == 0 ? "\(n / 1024)k" : n >= 1000 ? "\(n / 1000)k" : "\(n)" }
}

private struct BarChart: View {
    let title: String
    let color: Color
    let bars: [(String, Double)]
    let label: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.text3)
                Spacer()
                Text("t/s").font(.system(size: 11)).foregroundStyle(Color.text2)
            }
            if bars.isEmpty {
                Text("No data").font(.system(size: 12)).foregroundStyle(Color.text2).frame(maxWidth: .infinity, minHeight: 110)
            } else {
                Chart(bars, id: \.0) { b in
                    BarMark(x: .value("Size", b.0), y: .value("t/s", b.1), width: .ratio(0.5))
                        .foregroundStyle(color)
                        .cornerRadius(4)
                        .annotation(position: .top, spacing: 3) {
                            Text(label(b.1)).font(.system(size: 11, weight: .medium)).monospacedDigit().foregroundStyle(Color.text3)
                        }
                }
                .chartYAxis {
                    AxisMarks(values: .automatic(desiredCount: 3)) { v in
                        AxisGridLine(stroke: StrokeStyle(lineWidth: 1)).foregroundStyle(v.index == 0 ? Color.hairline : BenchColor.grid)
                    }
                }
                .chartXAxis {
                    AxisMarks { AxisValueLabel().font(.system(size: 11)).foregroundStyle(Color.text2) }
                }
                .chartYScale(domain: .automatic(includesZero: true))
                .padding(.top, 14)
                .frame(height: 120)
            }
        }
        .padding(12)
        .background(Color.well.opacity(0.6), in: RoundedRectangle(cornerRadius: .corner(10), style: .continuous))
    }
}

extension Benchmark.Result {
    private static func mean(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.reduce(0, +) / Double(v.count) }
    /// Averages over the single-request sizes, so they're comparable across runs with the same sizes.
    var decode: Double? { Self.mean(single.compactMap(\.tgTps)) }
    var prefill: Double? { Self.mean(single.compactMap(\.ppTps)) }
    /// At the smallest prompt.
    var ttft: Double? { single.first { $0.error == nil }?.ttftMs.map { $0 / 1000 } }
    var batchDecode: Double? { batch.compactMap(\.tgTps).max() }
    var peakMem: Double? { single.compactMap(\.peakMemGb).max() }
}

/// The saved runs of one model side by side, best first by the chosen metric.
private struct RunComparison: View {
    enum SortKey: String, CaseIterable, Identifiable {
        case decode = "Decode", prefill = "Prefill", ttft = "TTFT", batch = "Concurrent", newest = "Newest"
        var id: Self { self }
    }

    @Environment(AppState.self) private var state
    let recipe: UUID
    let runs: [Benchmark.Result]
    let selected: String?
    let select: (String) -> Void
    @AppStorage("benchSort") private var sort = SortKey.decode
    @State private var hover: String?

    private var sorted: [Benchmark.Result] {
        // Higher is better except TTFT; runs missing the metric go last.
        func key(_ r: Benchmark.Result) -> Double? {
            switch sort {
            case .decode: r.decode
            case .prefill: r.prefill
            case .ttft: r.ttft.map { -$0 }
            case .batch: r.batchDecode
            case .newest: nil
            }
        }
        if sort == .newest { return runs.reversed() }
        return runs.sorted { (key($0) ?? -.infinity) > (key($1) ?? -.infinity) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Runs").font(.system(size: 13, weight: .semibold))
                Spacer()
                Picker("Sort by", selection: $sort) {
                    ForEach(SortKey.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.menu).fixedSize()
            }
            HStack(spacing: 0) {
                Text("Run").frame(maxWidth: .infinity, alignment: .leading)
                column("Decode", .decode); column("Prefill", .prefill); column("TTFT", .ttft); column("Concurrent", .batch)
                Text("Peak mem").frame(width: 76, alignment: .trailing)
            }
            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.text2)
            .padding(.horizontal, 10)
            VStack(spacing: 2) {
                ForEach(Array(sorted.enumerated()), id: \.element.started) { i, r in
                    row(r, best: i == 0 && sort != .newest)
                }
            }
        }
    }

    private func column(_ title: String, _ key: SortKey) -> some View {
        Text(title).foregroundStyle(sort == key ? Color.text : Color.text2).frame(width: 86, alignment: .trailing)
    }

    private func row(_ r: Benchmark.Result, best: Bool) -> some View {
        let on = r.started == selected
        let shape = RoundedRectangle(cornerRadius: .corner(8), style: .continuous)
        return HStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(BenchmarkSection.date(r.started)).foregroundStyle(Color.text).lineLimit(1)
                if let m = r.mode { ModePill(mode: m) }
                if best { Image(systemName: "trophy.fill").font(.system(size: 10)).foregroundStyle(VizColor.warning).help("Best by \(sort.rawValue)") }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            value(rate(r.decode), .decode); value(rate(r.prefill), .prefill)
            value(r.ttft.map { String(format: "%.2f s", $0) } ?? "–", .ttft); value(rate(r.batchDecode), .batch)
            Text(r.peakMem.map { String(format: "%.1f GB", $0) } ?? "–").foregroundStyle(Color.text3).frame(width: 76, alignment: .trailing)
        }
        .font(.system(size: 12)).monospacedDigit()
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(on ? Color.brand.opacity(0.1) : hover == r.started ? Color.well : .clear, in: shape)
        .overlay(shape.strokeBorder(on ? Color.brand.opacity(0.5) : .clear))
        .contentShape(shape)
        .onHover { hover = $0 ? r.started : (hover == r.started ? nil : hover) }
        .onTapGesture { select(r.started) }
        .contextMenu {
            Button("Delete Run", role: .destructive) { state.deleteBenchmark(recipe, started: r.started) }
        }
    }

    private func value(_ s: String, _ key: SortKey) -> some View {
        Text(s).fontWeight(sort == key ? .semibold : .regular).foregroundStyle(sort == key ? Color.text : Color.text3)
            .frame(width: 86, alignment: .trailing)
    }

    private func rate(_ v: Double?) -> String { v.map { "\($0.formatted(.number.precision(.fractionLength($0 < 100 ? 1 : 0)))) t/s" } ?? "–" }
}

private struct ResultTables: View {
    let result: Benchmark.Result

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !result.single.isEmpty {
                Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("Prompt").gridColumnAlignment(.leading)
                        Text("TTFT"); Text("Prefill"); Text("Decode"); Text("E2E"); Text("Peak mem")
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(result.single, id: \.self) { s in
                        GridRow {
                            Text(tokens(s.pp))
                            if let error = s.error {
                                Text(error).foregroundStyle(.red).lineLimit(2).gridCellColumns(5).gridCellAnchor(.leading)
                            } else {
                                Text(seconds(s.ttftMs.map { $0 / 1000 }))
                                Text(rate(s.ppTps)); Text(rate(s.tgTps))
                                Text(seconds(s.e2eS))
                                Text(s.peakMemGb.map { String(format: "%.1f GB", $0) } ?? "–")
                            }
                        }
                    }
                }
            }
            if !result.batch.isEmpty {
                Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 6) {
                    GridRow {
                        Text("Concurrent \(tokens(result.batchPp ?? 1024))").gridColumnAlignment(.leading)
                        Text("Decode"); Text("Speedup"); Text("Prefill"); Text("TTFT"); Text("E2E")
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(result.batch, id: \.self) { b in
                        GridRow {
                            Text("\(b.batch)×")
                            if let error = b.error {
                                Text(error).foregroundStyle(.red).lineLimit(2).gridCellColumns(5).gridCellAnchor(.leading)
                            } else {
                                Text(rate(b.tgTps))
                                Text(b.speedup.map { String(format: "%.2f×", $0) } ?? "–")
                                Text(rate(b.ppTps))
                                Text(seconds(b.ttftMs.map { $0 / 1000 }))
                                Text(seconds(b.e2eS))
                            }
                        }
                    }
                }
            }
            if let note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
        .font(.callout)
        .textSelection(.enabled)
        .padding(.vertical, 4)
    }

    private var note: String? {
        var parts: [String] = []
        if let skipped = result.skipped, !skipped.isEmpty {
            parts.append("Skipped \(skipped.map(tokens).joined(separator: ", ")): past the \(result.context.map { $0.formatted() } ?? "")-token context.")
        }
        if !result.exactSizing { parts.append("Prompt sizes are approximate: the server has no /tokenize.") }
        parts.append("Decode is per request for single prompts and the total across requests when concurrent. Model: \(result.model).")
        return parts.joined(separator: " ")
    }

    private func tokens(_ n: Int) -> String { n >= 1024 && n % 1024 == 0 ? "\(n / 1024)k" : n.formatted() }
    private func rate(_ v: Double?) -> String { v.map { "\($0.formatted(.number.precision(.fractionLength($0 < 100 ? 1 : 0)))) t/s" } ?? "–" }
    private func seconds(_ v: Double?) -> String { v.map { $0 < 10 ? String(format: "%.2f s", $0) : String(format: "%.1f s", $0) } ?? "–" }
}
