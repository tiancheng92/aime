import Foundation

/// All catalog requests use the production menu. Shell data is synthetic.
@main
private enum CoreCompletion {
    private typealias Rules = TerminalCompletionRules
    private typealias Item = Rules.Item

    private struct Input {
        let name: String
        let before: String
        let after: String
        let local: Rules.LocalValues
        let arguments: [Item]

        init(_ name: String, _ before: String, _ after: String = "",
             local: Rules.LocalValues = .init(), arguments: [Item] = []) {
            self.name = name
            self.before = before
            self.after = after
            self.local = local
            self.arguments = arguments
        }

        @inline(never)
        func request() -> Rules.Request {
            Rules.Request(beforeCursor: before, afterCursor: after, offerPaths: true)
        }

        func suffix(_ item: Item) -> String? {
            Rules.suffix(for: item, beforeCursor: before, afterCursor: after, local: local)
        }

        func filter() -> Rules.Menu {
            request().menu(local: local, arguments: arguments)
        }
    }

    static func main() throws {
        precondition(Rules.native, "Missing compiled terminal catalog")
        var metrics = [[String: Any]]()
        func measure(_ name: String, n: Int = 2_048, _ work: () -> Int) {
            let expected = work()
            var count = 0
            var samples = [UInt64]()
            samples.reserveCapacity(n)
            let cpuStart = clock()
            for _ in 0..<n {
                let begin = DispatchTime.now().uptimeNanoseconds
                count += work()
                samples.append(DispatchTime.now().uptimeNanoseconds - begin)
            }
            let cpu = Double(clock() - cpuStart) * 1e9 / Double(CLOCKS_PER_SEC) / Double(n)
            precondition(count == expected * n, "Unstable results in \(name)")
            let sorted = samples.sorted()
            func percentile(_ p: Int) -> UInt64 { sorted[(n * p - 1) / 100] }
            metrics.append(["scene": "completion_" + name, "n": n, "cpu_ns": cpu,
                            "p50_ns": percentile(50), "p95_ns": percentile(95),
                            "p99_ns": percentile(99), "max_ns": sorted[n - 1],
                            "over_50ms": samples.filter { $0 > 50_000_000 }.count,
                            "over_100ms": samples.filter { $0 > 100_000_000 }.count, "samples_ns": samples])
        }

        let catalog = [Item(value: "--flag=", detail: "指定格式"), Item(value: "-f", detail: "简写"),
                       Item(value: "--other", detail: "其他参数")]
        let values = ["--extra", "--flag", "--extra=", "-f", "-f=", "--other=", "--flag=", "--new"]
        let arguments = (values + (0..<56).map { "--arg-\(($0 * 17) % 41)" }).enumerated().map {
            Item(value: $0.element, detail: "动态参数 \($0.offset)")
        }
        let batches = [0, 1, 7, 8, 64].map { Array(arguments.prefix($0)) }
        for batch in batches {
            measure("merge_\(batch.count)") { Rules.merging(catalog, with: batch).count }
        }
        precondition(Rules.merging(catalog, with: batches[3]) == catalog + [arguments[0], arguments[4], arguments[7]])

        let paths = (0..<64).map { "src/文件-\($0).swift" }
        let flags = ["--language", "--color", "--extension", "--language=", "-l", "-l", "--runtime", "--version"]
            .map { Item(value: $0, detail: "shell") }
        let inputs = [
            Input("git", "git ", arguments: ["switch", "sync", "sync", "status"].map { Item(value: $0, detail: "shell") }),
            Input("bat", "bat -", arguments: flags),
            Input("git_tail", "git sw", "ch", arguments: [.init(value: "switch", detail: "shell")]),
            Input("bat_tail", "bat --lan", "ge", arguments: [flags[0]]),
            Input("branch", "git switch fe", "ture/one", local: .init(branches: ["main", "feature/one", "feature/one"])),
            Input("directory", "cd 中", "录", local: .init(directories: ["中文目录", "中文目录/", "bad;word"])),
            Input("paths", "git add -- src/", ".swift", local: .init(paths: paths)),
            Input("mpv", "mpv -", arguments: arguments)
        ]

        for input in inputs {
            // A saved Request isolates the list construction. Acceptance and FILTER reparse the edit.
            let request = input.request()
            let items = request.suggestions(local: input.local)
            guard let selected = items.last else { fatalError("Empty fixture: \(input.name)") }
            if input.name == "mpv" { precondition(items.count > 100) }
            if input.name == "paths" { precondition(items.map(\.value) == paths) }
            precondition(input.suffix(selected) != nil, input.name)
            let n = input.name == "mpv" ? 256 : 2_048
            measure("suggestions_" + input.name, n: n) { request.suggestions(local: input.local).count }
            measure("suffix_" + input.name, n: n) { input.suffix(selected)?.utf8.count ?? 0 }
            measure("filter_" + input.name, n: n) { input.filter().count }
            measure("page_" + input.name, n: n) {
                let menu = input.filter()
                let page = menu.page(0..<min(7, menu.count))
                return page.reduce(menu.count) { $0 + $1.value.utf8.count + $1.detail.utf8.count }
            }
        }
        metrics.append(memory())

        // Compare complete ordered values and descriptions across binaries outside the timed path.
        func rows(_ items: [Item]) -> [[String]] { items.map { [$0.value, $0.detail] } }
        var checks = [[String: Any]]()
        for batch in batches {
            checks.append(["scene": "merge_\(batch.count)", "items": rows(Rules.merging(catalog, with: batch))])
        }
        for input in inputs {
            let items = input.request().suggestions(local: input.local)
            let item = items.last!
            let stale = Item(value: item.value, detail: item.detail + "!")
            let suffix = input.suffix(item)
            let rejected = input.suffix(stale)
            precondition(rejected == nil && suffix != nil)
            if input.name == "git_tail" { precondition(suffix == "itch") }
            if input.name == "bat_tail" { precondition(suffix == "guage=") }
            if input.name == "directory" { precondition(suffix == "文目录/") }
            checks.append(["scene": input.name, "items": rows(items), "merged": rows(input.filter().items),
                           "selected": item.value, "suffix": suffix as Any, "stale": rejected as Any])
        }
        let output = try JSONSerialization.data(withJSONObject: ["checks": checks, "metrics": metrics],
                                                options: [.sortedKeys, .withoutEscapingSlashes])
        print(String(decoding: output, as: UTF8.self))
    }

    private static func memory() -> [String: Any] {
        var heap = malloc_statistics_t(), info = rusage_info_v4(), usage = rusage()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0 && getrusage(RUSAGE_SELF, &usage) == 0)
        return ["scene": "completion_warm_memory", "heap_bytes": heap.size_in_use,
                "phys_bytes": Int(info.ri_phys_footprint), "peak_phys_bytes": Int(info.ri_lifetime_max_phys_footprint),
                "peak_rss_bytes": usage.ru_maxrss]
    }
}
