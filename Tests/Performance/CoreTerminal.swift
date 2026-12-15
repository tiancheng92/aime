import Foundation

/// Run once per cold root and backend. No shell, actual paths or live terminal input.
@main
private enum CoreTerminal {
    private typealias Rules = TerminalCompletionRules

    private struct Input {
        let before: String
        let after: String
        let fallback: String?

        init(_ before: String, _ after: String = "", fallback: String? = nil) {
            self.before = before
            self.after = after
            self.fallback = fallback
        }

        @inline(never)
        func request() -> Rules.Request {
            Rules.Request(beforeCursor: before, afterCursor: after, offerPaths: true, fallback: fallback)
        }
    }

    static func main() throws {
        let args = CommandLine.arguments
        precondition(args.count == 2 && ["git", "bat"].contains(args[1]), "Usage: CoreTerminal git|bat")
        let root = args[1]
        let prefix = "terminal_" + root + "_"
        let initial = Input(root == "git" ? "git " : "bat -")
        let local = Rules.LocalValues(branches: ["main", "feature/one", "feature/two", "feature/one"],
                                      scripts: ["build", "build:web", "start", "test:unit"],
                                      directories: ["docs", "中文目录/", "bad;word"],
                                      paths: ["file.txt", "file-示例.txt", "docs/", "-README", "bad\nname"])
        // The first Request loads the bundled rules. Measure both milestones of this same invocation.
        let start = DispatchTime.now().uptimeNanoseconds
        let firstRequest = initial.request()
        let requestNS = DispatchTime.now().uptimeNanoseconds - start
        let firstItems = firstRequest.suggestions(local: local)
        let visibleNS = DispatchTime.now().uptimeNanoseconds - start
        var metrics = [[String: Any]]()
        for (label, ns) in [("cold_request", requestNS), ("cold_visible", visibleNS)] {
            metrics.append(["scene": prefix + label, "first_us": Double(ns) / 1_000, "n": 1, "samples_ns": [ns]])
        }
        metrics.append(memory(prefix + "cold_memory"))
        if root == "git" { precondition(firstItems.contains { $0.value == "switch" }) }
        else { precondition(firstItems.contains(.init(value: "--language=", detail: "指定语法高亮语言"))) }

        let paths = (0..<80).map { "src/module-\($0)/app.js" }.joined(separator: " ")
        let long = Input("git add -- " + paths + " fi", "xt")
        precondition((1_500...2_048).contains(long.before.utf8.count))
        let hot: [(String, [Input])] = [
            ("git", [Input("git "), Input("git sw", "ch"), Input("git switch --"), Input("git diff --color=a"),
                     Input("git status -s --s"), Input("git add -- ")]),
            ("bat", [Input("bat -"), Input("bat --paging=never --co"), Input("bat --color="),
                     Input("bat ./src/ma"), Input("bat --theme ")]),
            ("common", [Input("kubectl --context dev get pods --out"), Input("kubectl get pods --output=js", "n -n dev"),
                        Input("git switch fe", "ture/one", fallback: "files"), Input("yarn run bu", ":web"),
                        Input("cd 中", "录"), Input("docker compose up --de"), Input("eza --icons -lA --sort=si"),
                        Input("curl -X PO"), Input("git switch --detach --"), Input("", fallback: "files")]),
            ("long", [long]),
            ("miss", [Input("aime-unknown --"), Input("git unknown --"), Input("bat --not-a-flag "),
                      Input("git status | ls "), Input("cd $HOME/"), Input("git sw", "xyz")])
        ]
        // All twelve are extended.jsonl roots. Cycling through them exceeds the eight-command cache.
        let rotation = ["xh -", "ansible -", "exa -", "hyperfine -", "starship ", "ghq ",
                        "rclone ", "jupyter ", "nvim -", "cal -", "xattr -", "whois -"].map { Input($0) }

        // The visible path includes parsing and construction of the ordered suggestions.
        // Consume each result without retaining requests or reusing parsed objects between iterations.
        func measure(_ name: String, _ inputs: [Input], _ work: (Input) -> Int) {
            let target = name.hasPrefix("rotation") || name.hasPrefix("long") ? 1_024 : 2_048
            let n = ((target + inputs.count - 1) / inputs.count) * inputs.count
            var expected = 0
            for input in inputs { expected += work(input) }
            var count = 0
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            let cpuStart = clock()
            for i in 0..<n {
                let input = inputs[i % inputs.count]
                let begin = DispatchTime.now().uptimeNanoseconds
                count += work(input)
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
            }
            let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            precondition(count == expected * (n / inputs.count), "Unstable results in \(name)")
            let sorted = samples.sorted()
            func percentile(_ p: Int) -> UInt64 { sorted[(n * p - 1) / 100] }
            metrics.append(["scene": prefix + name, "n": n, "cpu_ns": cpu,
                            "p50_ns": percentile(50), "p95_ns": percentile(95),
                            "p99_ns": percentile(99), "max_ns": sorted[n - 1],
                            "over_50ms": samples.filter { $0 > 50_000_000 }.count,
                            "over_100ms": samples.filter { $0 > 100_000_000 }.count, "samples_ns": samples])
        }
        func pair(_ name: String, _ inputs: [Input]) {
            measure(name + "_request", inputs) { input in
                let request = input.request()
                return (request.source == nil ? 0 : 1) + (request.pathKind?.utf8.count ?? 0)
            }
            measure(name + "_visible", inputs) { $0.request().suggestions(local: local).count }
        }
        for (name, inputs) in hot { pair(name, inputs) }
        metrics.append(memory(prefix + "warm_memory"))
        pair("rotation", rotation)
        metrics.append(memory(prefix + "rotation_memory"))

        // Capture all details after timing and memory sampling. Preserve nil separately from empty strings.
        var checks = [[String: Any]]()
        func record(_ label: String, _ input: Input, _ request: Rules.Request, _ items: [Rules.Item]) {
            let source: String?
            switch request.source {
            case .branches: source = "branches"
            case .directories: source = "directories"
            case .paths: source = "paths"
            case .scripts: source = "scripts"
            case nil: source = nil
            }
            checks.append(["scene": label, "before": input.before, "after": input.after,
                           "fallback": input.fallback as Any, "pathKind": request.pathKind as Any,
                           "source": source as Any, "items": items.map { [$0.value, $0.detail] }])
        }
        record("cold", initial, firstRequest, firstItems)
        for (name, inputs) in hot + [("rotation", rotation)] {
            for input in inputs {
                let request = input.request()
                let items = request.suggestions(local: local)
                if name == "rotation" { precondition(!items.isEmpty, input.before) }
                if name == "long" { precondition(request.source == .paths && items.first?.value == "file.txt") }
                if name == "miss" { precondition(items.isEmpty) }
                record(name, input, request, items)
            }
        }
        guard let dir = Bundle.main.resourceURL?.appendingPathComponent("TerminalCatalog") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let list = try String(contentsOf: dir.appendingPathComponent("commands.txt"), encoding: .utf8)
        let roots = list.split(separator: "\n").map(String.init)
        precondition(roots.count >= 1_000 && roots == Rules.supportedCommands.sorted())
        let empty = Rules.LocalValues()
        for name in roots {
            var input = Input(name + " ")
            var request = input.request()
            var items = request.suggestions(local: empty)
            if items.isEmpty {
                input = Input(name + " -")
                request = input.request()
                items = request.suggestions(local: empty)
            }
            precondition(!items.isEmpty, name)
            record("catalog", input, request, items)
        }
        let result: [String: Any] = ["checks": checks, "metrics": metrics]
        let output = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }

    private static func memory(_ scene: String) -> [String: Any] {
        var heap = malloc_statistics_t(), info = rusage_info_v4(), usage = rusage()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        return ["scene": scene, "heap_bytes": heap.size_in_use, "phys_bytes": Int(info.ri_phys_footprint),
                "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint), "peak_rss_bytes": usage.ru_maxrss]
    }
}
