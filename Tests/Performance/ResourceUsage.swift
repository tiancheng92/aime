import Darwin
import Foundation

/// Open five independent readers over one synthetic file. Retain all five
/// through the last sample. No settings from the signed-in user are loaded.
@main
enum ResourceUsage {
    private static func report(_ readers: Int, _ start: clock_t) {
        let cpu = Double(clock() - start) * 1000 / Double(CLOCKS_PER_SEC)
        var heap = malloc_statistics_t(), info = rusage_info_v4()
        malloc_zone_statistics(nil, &heap)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        precondition(status == 0)
        print("readers", readers, "heap_bytes", heap.size_in_use, "phys_bytes", info.ri_phys_footprint,
              "cpu_ms", cpu)
    }

    static func main() throws {
        let fs = FileManager.default
        let dir = fs.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fs.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fs.removeItem(at: dir) }
        let db = dir.appendingPathComponent("fixture.sqlite3").standardizedFileURL
        func connect() throws -> PinyinLexicon {
            let reader = try PinyinLexicon(url: db, domainDatabaseURL: nil)
            precondition(reader.databaseURL == db && reader.availableDomains.isEmpty)
            return reader
        }
        let count = Int(ProcessInfo.processInfo.environment["AIME_RESOURCE_COUNT"] ?? "") ?? 10_000
        precondition((0...500_000).contains(count))
        do {
            let seed = try connect()
            try PersonalCorpus.load(db, count: count)
            let actual = try seed.personalWordCount()
            precondition(count == actual)
        }
        var readers = [PinyinLexicon]()
        let start = clock()
        for i in 1...5 {
            let reader = try connect()
            reader.enableBackgroundLearning(domainDatabaseURL: nil)
            PinyinLexicon.waitForBackgroundWork()
            let index = try reader.personalWordIndex()
            precondition(index.count == count)
            readers.append(reader)
            if i == 1 || i == 5 { report(i, start) }
        }
        defer { withExtendedLifetime(readers) {} }
        let reader = readers[0], writer = try connect()
        let stats = UsageStatistics(databaseURL: db)
        stats.record(text: "测试")
        _ = try stats.days()
        let settings = try reader.candidateSettings()
        var revision = reader.queryRevision(recheck: true)!
        var changes = [0, 0], times = [[UInt64](), [UInt64]()]
        for i in 0..<200 {
            let group = i % 2
            if group == 1 { stats.record(text: "测") }
            _ = try stats.days() // Drain the statistics writer outside the timed lookup.
            let begin = DispatchTime.now().uptimeNanoseconds
            let value = try reader.candidateSettings()
            times[group].append(DispatchTime.now().uptimeNanoseconds - begin)
            precondition(settings == value)
            let next = reader.queryRevision(recheck: true)!
            if next != revision { changes[group] += 1 }
            revision = next
        }
        print("changed_revisions", changes, "settings_p50_ns", times.map { $0.sorted()[49] })
        #if !AIME_RESOURCE_BASELINE
        precondition(changes == [0, 0])
        #endif
        try writer.setCandidatePageSize(7)
        let changed = try reader.candidateSettings()
        precondition(changed.pageSize == 7 && reader.queryRevision(recheck: true) != revision)
        revision = reader.queryRevision(recheck: true)!
        let empty = try reader.contextScores(after: "发送")
        precondition(empty.isEmpty)
        for _ in 0..<2 { try writer.recordContextChoice(after: "发送", term: "邮件") }
        let after = try reader.candidateSettings()
        let scores = try reader.contextScores(after: "发送")
        precondition(after == changed && scores["邮件"] == 2 && reader.queryRevision(recheck: true) != revision)
        _ = try writer.clearContextChoices()
        let cleared = try reader.contextScores(after: "发送")
        precondition(cleared.isEmpty)
    }
}
