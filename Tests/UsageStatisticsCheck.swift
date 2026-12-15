import AppKit
import Carbon
import SQLite3

@main
@MainActor
enum UsageStatisticsCheck {
    static func main() throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        try checkDays(file: temp.appendingPathComponent("daily.sqlite3"))
        try checkCacheAndCost(file: temp.appendingPathComponent("upgraded.sqlite3"))
        try checkPassthrough(file: temp.appendingPathComponent("direct.sqlite3"))
        print("每日统计通过：跨午夜、重启、旧统计升级、两种缓存命中率、分币种费用、未知用量、并发累加、快速英文直输、快捷键和光标移动。")
    }

    static func checkCacheAndCost(file: URL) throws {
        var old: OpaquePointer?
        precondition(sqlite3_open(file.path, &old) == SQLITE_OK)
        let oldSchema = """
            CREATE TABLE daily_usage(day TEXT PRIMARY KEY, characters INTEGER NOT NULL, input INTEGER NOT NULL,
                output INTEGER NOT NULL, total INTEGER NOT NULL, incomplete INTEGER NOT NULL, requests INTEGER NOT NULL,
                missing_input INTEGER NOT NULL, missing_output INTEGER NOT NULL, missing_total INTEGER NOT NULL);
            INSERT INTO daily_usage VALUES('2026-04-05', 7, 80, 20, 100, 0, 2, 0, 0, 0);
            """
        precondition(sqlite3_exec(old, oldSchema, nil, nil, nil) == SQLITE_OK)
        precondition(sqlite3_close(old) == SQLITE_OK)

        let date = Calendar.current.date(from: .init(calendar: Calendar(identifier: .gregorian), year: 2026, month: 4, day: 5))!
        let stats = UsageStatistics(databaseURL: file)
        let previous = try stats.days(at: date)[0]
        precondition(previous.requests == 2 && previous.characters == 7 && previous.totalTokens == 100)
        precondition(previous.localCacheText == "未知" && previous.serverCacheText == "未知" && previous.costText == "未知")
        stats.recordLocalHit(at: date)
        stats.recordRequest(input: 10, output: 1, total: 11, cachedInput: 10, estimatedCNY: 0.000000025, at: date)
        stats.recordRequest(input: 30, output: 2, total: 32, cachedInput: 0, estimatedUSD: 0.000012, at: date)
        stats.recordRequest(input: 5, output: nil, total: nil, cachedInput: 6, estimatedUSD: .nan, at: date)
        let mixed = try UsageStatistics(databaseURL: file).days(at: date)[0]
        precondition(mixed.requests == 5 && mixed.localHits == 1 && mixed.trackedRequests == 3)
        precondition(mixed.cacheRequests == 2 && mixed.cacheInputTokens == 40 && mixed.cachedInputTokens == 10)
        precondition(mixed.localCacheText == "25.0%（部分）" && mixed.serverCacheText == "25.0%（部分）")
        precondition(mixed.cnyNanounits == 25 && mixed.usdNanounits == 12_000)
        precondition(mixed.costText == "¥0.000000025\n$0.000012（部分）")
        // Two of the three token counts determine the third; untimed transcriptions are not incomplete.
        let derivedDay = date.addingTimeInterval(-86_400)
        stats.recordRequest(input: nil, output: 4, total: 10, at: derivedDay)
        stats.recordRequest(input: 7, output: nil, total: 9, at: derivedDay)
        stats.recordRequest(input: nil, output: nil, total: nil, billedByTokens: false, at: derivedDay)
        let derived = try stats.days(at: date).first { $0.day != mixed.day && $0.requests == 3 }!
        precondition(derived.inputTokens == 13 && derived.outputTokens == 6 && derived.totalTokens == 19
                     && derived.incompleteRequests == 0 && !derived.hasMissingTokens,
                     "推算 token 或按时长计费的请求被记为用量不全")

        let next = date.addingTimeInterval(86_400)
        stats.recordLocalHit(at: next)
        let local = try stats.days(at: next)[0]
        precondition(local.localCacheText == "100.0%" && local.serverCacheText == "—" && local.costText == "0")
        stats.recordRequest(input: 20, output: 0, total: 20, cachedInput: 0, estimatedCNY: 0, at: next)
        let known = try stats.days(at: next)[0]
        precondition(known.localCacheText == "50.0%" && known.serverCacheText == "0.0%" && known.costText == "¥0")
    }

    static func checkDays(file: URL) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let before = calendar.date(from: .init(year: 2026, month: 4, day: 5, hour: 23, minute: 59, second: 59))!
        let after = before.addingTimeInterval(2)
        let stats = UsageStatistics(databaseURL: file)
        let empty = try stats.days(at: before)
        precondition(empty.count == 1 && empty[0].day == "2026-04-05" && empty[0].characters == 0)
        stats.record(text: "你好  \n👨‍👩‍👧‍👧\t\u{200B}", at: before)
        stats.recordRequest(input: 12, output: 3, total: 18, at: before)
        stats.recordRequest(input: 5, output: 4, total: nil, at: before)
        stats.recordRequest(input: nil, output: 0, total: nil, at: before)
        stats.recordRequest(input: nil, output: nil, total: nil, at: after)
        stats.record(text: "abc", at: after)
        DispatchQueue.concurrentPerform(iterations: 40) { _ in
            UsageStatistics(databaseURL: file).record(text: "字", at: after)
        }
        let rows = try UsageStatistics(databaseURL: file).days(at: after)
        precondition(rows.map(\.day) == ["2026-04-06", "2026-04-05"])
        let today = rows[0], yesterday = rows[1]
        precondition(today.characters == 43 && today.requests == 1 && today.incompleteRequests == 1)
        precondition(today.tokenText(today.totalTokens, missing: today.missingTotal) == "未知")
        precondition(yesterday.characters == 3 && yesterday.requests == 3 && yesterday.incompleteRequests == 1)
        precondition(yesterday.inputTokens == 17 && yesterday.outputTokens == 7 && yesterday.totalTokens == 27)
        precondition(yesterday.tokenText(yesterday.inputTokens, missing: yesterday.missingInput) == "≥17")
        precondition(yesterday.tokenText(yesterday.outputTokens, missing: yesterday.missingOutput) == "7")

        // One instance can receive a burst spanning midnight. Another
        // connection must see the full totals immediately after submission.
        DispatchQueue.concurrentPerform(iterations: 1_500) { index in
            stats.record(text: "A 👋🏽", at: index.isMultiple(of: 3) ? before : after)
        }
        stats.recordLocalHit(at: after)
        let burst = try UsageStatistics(databaseURL: file).days(at: after)
        precondition(burst.count == 2 && burst[0].characters == 2_043 && burst[1].characters == 1_003)
        precondition(burst[0].localHits == 1 && burst[1].localHits == 0)
        precondition(burst[0].requests == today.requests && burst[1].requests == yesterday.requests)
    }

    static func checkPassthrough(file: URL) throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let editor = NSTextView(frame: .init(x: 0, y: 0, width: 320, height: 80))
        let target = CompositionTarget.trial(editor)
        let counter = EnglishInputCounter()
        let stats = UsageStatistics(databaseURL: file)
        func key(_ text: String, _ flags: NSEvent.ModifierFlags = [], code: Int = kVK_ANSI_A) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                             context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!
        }
        for char in "aab" {
            counter.finish()
            counter.expect(key(String(char)), in: target, statistics: stats)
            editor.insertText(String(char), replacementRange: editor.selectedRange())
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.14))
        let typed = try stats.days()[0].characters
        precondition(typed == 3, "快速输入需逐个核对，最后一个键也应在宿主插入后计数")
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        counter.expect(key("a"), in: target, statistics: stats)
        editor.setSelectedRange(NSRange(location: 1, length: 0))
        counter.finish()
        counter.expect(key("b", .command), in: target, statistics: stats)
        counter.finish()
        counter.expect(key("\u{f703}", code: kVK_RightArrow), in: target, statistics: stats)
        editor.setSelectedRange(NSRange(location: 2, length: 0))
        counter.finish()
        editor.setSelectedRange(NSRange(location: 0, length: 1))
        counter.expect(key("X", .shift), in: target, statistics: stats)
        editor.insertText("X", replacementRange: editor.selectedRange())
        counter.finish()
        let final = try stats.days()[0].characters
        precondition(final == 4 && editor.string == "Xab")
    }
}
