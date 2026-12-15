import CryptoKit
import Foundation

/// Exercise one long-lived engine. All writes go under a newly created temporary home.
@main
private enum CoreSoak {
    private struct State: Encodable {
        let items: [String]
        let annotations: [String?]
        let remaining: [String?]
    }

    private static func snapshot(_ stage: String, _ start: UInt64, cycles: Int, keys: Int,
                                 predictions: Int, digest: String) throws {
        var info = rusage_info_v4(), heap = malloc_statistics_t(), usage = rusage()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard status == 0, getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.fileReadUnknown) }
        let files = try FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count
        let result: [String: Any] = [
            "stage": stage, "elapsed": Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9,
            "cycles": cycles, "keys": keys, "predictions": predictions, "digest": digest,
            "cpu": Double(clock()) / Double(CLOCKS_PER_SEC), "heap": heap.size_in_use,
            "phys": info.ri_phys_footprint, "peak": info.ri_lifetime_max_phys_footprint,
            "peak_rss": usage.ru_maxrss, "fds": files, "wakeups": info.ri_interrupt_wkups,
            "idle_wakeups": info.ri_pkg_idle_wkups
        ]
        var data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        data.append(10)
        try FileHandle.standardOutput.write(contentsOf: data)
    }

    @MainActor static func main() async throws {
        let args = CommandLine.arguments
        guard args.count == 4, args[1].hasPrefix("/"), let seconds = Int(args[2]), seconds > 0,
              let idle = Int(args[3]), idle >= 0 else { throw CocoaError(.fileReadInvalidFileName) }
        let resources = URL(fileURLWithPath: args[1], isDirectory: true)
        let files = FileManager.default
        let home = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: home) }
        let db = home.appendingPathComponent("settings.sqlite3").standardizedFileURL
        let engine = PinyinEngine(resources: resources, userDirectory: home.appendingPathComponent("Rime"), databaseURL: db)
        guard let lexicon = engine.lexicon, lexicon.databaseURL == db, engine.offlineResources != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try lexicon.setOfflineCorrectionEnabled(true)
        await OfflineInput.shared.warmUp(resources: resources)
        let corpus: [(PinyinScheme, String)] = [(.quanpin, "nihaoshijie"), (.flypy, "nihcuijx"),
                                               (.mspy, "nihc"), (.sogou, "nihc")]
        var reference = [String: String]()
        var cycles = 0, keys = 0, predictions = 0
        let start = DispatchTime.now().uptimeNanoseconds
        let deadline = start + UInt64(seconds) * 1_000_000_000
        var sample = start
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        while DispatchTime.now().uptimeNanoseconds < deadline {
            let (scheme, word) = corpus[(cycles / 4) % corpus.count]
            let limit = cycles % 2 == 0 ? 18 : 90
            if cycles % 4 == 0 { try lexicon.setScheme(scheme) }
            let digest = try autoreleasepool {
                var hash = SHA256()
                for key in (1...word.count).map({ String(word.prefix($0)) }) + [String(word.dropLast()), word, ""] {
                    let items = engine.candidates(for: key, limit: limit)
                    if key == word { precondition(!items.isEmpty) }
                    let state = State(items: items, annotations: engine.candidateAnnotations,
                                      remaining: items.indices.map { engine.remainder(after: $0) })
                    hash.update(data: try encoder.encode(state))
                    keys += 1
                }
                return Data(hash.finalize()).base64EncodedString()
            }
            let name = scheme.rawValue + "-" + String(limit)
            if let value = reference[name] { precondition(digest == value, "Unstable query output for \(name)") }
            reference[name] = digest
            if cycles % 10 == 0 {
                let cancelled = await Task.detached {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return await OfflineInput.shared.predictions(resources: resources, context: "明天", limit: 20)
                }.value
                precondition(cancelled.isEmpty)
                let words = await OfflineInput.shared.predictions(resources: resources, context: "明天", limit: 20)
                precondition(!words.isEmpty && words.count <= 20)
                let result = Data(SHA256.hash(data: try encoder.encode(words))).base64EncodedString()
                if let value = reference["prediction"] { precondition(value == result) }
                reference["prediction"] = result
                predictions += 1
            }
            cycles += 1
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= sample {
                try snapshot("active", start, cycles: cycles, keys: keys, predictions: predictions,
                             digest: reference.keys.sorted().compactMap { reference[$0] }.joined())
                sample += 30_000_000_000
            }
            let next = min(deadline, start + UInt64(cycles) * 500_000_000)
            if next > now { try await Task.sleep(nanoseconds: next - now) }
        }
        let digest = reference.keys.sorted().compactMap { reference[$0] }.joined()
        try snapshot("end", start, cycles: cycles, keys: keys, predictions: predictions, digest: digest)
        if idle > 0 {
            try await Task.sleep(for: .seconds(5))
            try snapshot("idle", start, cycles: cycles, keys: keys, predictions: predictions, digest: digest)
            try await Task.sleep(for: .seconds(idle))
            try snapshot("idle_end", start, cycles: cycles, keys: keys, predictions: predictions, digest: digest)
        }
        withExtendedLifetime(engine) {}
    }
}
