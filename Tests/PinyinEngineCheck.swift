import Foundation
import SQLite3

@main
struct PinyinEngineCheck {
    static func main() throws {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let database = temporary.appendingPathComponent("settings.sqlite3")
        try checkPreferences(at: temporary.appendingPathComponent("preferences.sqlite3"))
        try checkBatchImport(at: temporary.appendingPathComponent("batch.sqlite3"))
        try checkDomainLookup(in: temporary)
        try checkPersonalArchive(at: temporary.appendingPathComponent("archive.sqlite3"))
        try checkPredictionHabits(at: temporary.appendingPathComponent("habits.sqlite3"))
        try checkBrowserRules(at: temporary.appendingPathComponent("browser.sqlite3"))
        #if AIME_RERANK_AUDIT
        PinyinEngine.pauseRerankerLoad()
        #endif
        let engine = PinyinEngine(resources: resources, userDirectory: temporary, databaseURL: database)
        #if AIME_RERANK_AUDIT
        try checkRerankerStartup(engine)
        let cases = RerankCases.verify()
        print("M07 排列对照通过，共 \(cases) 组，Rust 保序、重排和拒绝次数 \(CandidateReranking.calls)")
        #endif
        #if AIME_CORE_CHECK
        try checkMenuPreviews(resources: resources, directory: temporary)
        #endif
        try checkSyllableCaret(resources: resources, directory: temporary)
        try checkCorrectionHints(resources: resources, directory: temporary)
        try checkOfflineCorrection(resources: resources, directory: temporary)
        #if AIME_CORE_CHECK
        TypoAudit.verify()
        try checkTypoIndex(resources: resources, directory: temporary)
        try ShuangpinCases.verify(resources: resources)
        let spellingList = try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
        SpellingCases.verify(syllables: Set(spellingList.split(separator: "\n")))
        #endif
        try checkWordLearning(resources: resources, directory: temporary)
        try checkPersonalIndex(resources: resources, directory: temporary)
        #if AIME_CORE_CHECK
        try checkPersonalQueries(resources: resources, directory: temporary)
        try checkPersonalSnapshots(directory: temporary)
        try checkBackgroundLearning(resources: resources, directory: temporary)
        try checkSharedPersonalIndexes(resources: resources, directory: temporary)
        try checkSharedStartup(directory: temporary)
        PersonalIndexAudit.verify()
        try checkLegacyPersonalIndex(directory: temporary)
        #endif
        #if AIME_HINTS_AUDIT
        let snapshots = try HintCases.snapshot(resources: resources)
        try HintBatchCases.verify(resources: resources, snapshots: snapshots)
        precondition(!snapshots.isEmpty && PinyinCorrectionHints.auditQueries > 0)
        let calls = NativeHints.calls
        precondition(calls[4] == 0 && calls.prefix(4).allSatisfy { $0 > 0 })
        print("M04 注音检查通过，匹配、选音、对齐、组合及错误次数 \(calls)")
        #endif
        try checkEntryCodes(resources: resources, directory: temporary)
        try checkShuangpin(resources: resources, directory: temporary)
        try checkEmoji(resources: resources, directory: temporary)
        for (input, expected) in [("nihao", "你好"), ("zhongguo", "中国"), ("xi'an", "西安"), ("mingtian", "明天")] {
            let words = engine.candidates(for: input, limit: 36)
            guard let index = words.firstIndex(of: expected) else { fatalError("缺少 \(input) → \(expected)；候选 \(words)") }
            precondition(engine.select(index) == "")
        }
        let words = engine.candidates(for: "nihaoshijie", limit: 50)
        guard let prefix = words.firstIndex(of: "你好") else { fatalError("缺少前缀词，候选 \(words)") }
        precondition(engine.remainder(after: prefix) == "shijie")
        precondition(engine.select(prefix) == "shijie")
        precondition(engine.select(prefix) == nil)
        precondition(engine.candidates(for: "", limit: 10).isEmpty)
        for english in ["Swift", "OpenAI", "API", "Aileen", "Airplane", "AirPods", "SwiftUI", "iPhone", "Python"] {
            precondition(engine.candidates(for: english, limit: 9).first == english)
            precondition(engine.maxLocalCandidateLength == 0)
            precondition(engine.select(0) == "")
        }
        for latin in ["Ai", "AI", "GPU", "CPU", "Swift", "OpenAI", "API", "Python", "Docker"] {
            let input = "wolaiceshiyixia" + latin + "lianxiang"
            let words = engine.candidates(for: input, limit: 90)
            let expected = "我来测试一下" + latin + "联想"
            precondition(words.first == expected, "混输首选不匹配：\(words)")
            precondition(engine.maxLocalCandidateLength >= expected.count && engine.select(0) == "")
            let repeated = engine.candidates(for: input, limit: 9)
            guard let raw = repeated.firstIndex(of: input) else { fatalError("缺少原文候选") }
            precondition(engine.select(raw) == "")
            let prefixWords = engine.candidates(for: "nihao" + latin + "nihaoshijie", limit: 90)
            guard let part = prefixWords.firstIndex(of: "你好" + latin + "你好") else { fatalError("缺少混输局部候选") }
            precondition(engine.remainder(after: part) == "shijie" && engine.select(part) == "shijie")
        }
        for latin in ["AI", "Ai"] {
            for ending in ["gonneng", "gongneng"] {
                let input = "wolaiceshiyixia" + latin + "lianxiang" + ending
                let prefix = "我来测试一下" + latin + "联想"
                let words = engine.candidates(for: input, limit: 9)
                precondition(words.first == prefix + "功能", "含漏键拼音的混输首选不匹配：\(words)")
                precondition(words.contains(input))
                guard let part = words.firstIndex(of: prefix) else { fatalError("缺少分段候选") }
                precondition(engine.select(part) == ending, "分段选择必须保留原始拼写")
                _ = engine.candidates(for: input, limit: 9)
                precondition(engine.select(0) == "")
            }
        }
        precondition(engine.candidates(for: "nihaoOpenAI", limit: 9).first == "你好OpenAI")
        precondition(engine.candidates(for: "APIlianxiang", limit: 9).first == "API联想")
        precondition(PinyinEngine.punctuation(for: "\"", preceding: "他说：“你好") == "”")
        precondition(PinyinEngine.punctuation(for: "?", preceding: "好吗") == "？")
        let store = try PinyinLexicon(url: database)
        precondition(!engine.candidates(for: "zongguo", limit: 50).contains("中国"))
        try store.setFuzzy("z/zh", enabled: true)
        precondition(engine.candidates(for: "zongguo", limit: 50).contains("中国"))
        precondition(engine.candidates(for: "zong", limit: 50).first == "总")
        try store.setFuzzy("c/ch", enabled: true)
        precondition(engine.candidates(for: "cifan", limit: 50).contains("吃饭"))
        try store.setFuzzy("s/sh", enabled: true)
        precondition(engine.candidates(for: "sengri", limit: 50).contains("生日"))
        try store.setFuzzy("z/zh", enabled: false)
        precondition(!engine.candidates(for: "zongguo", limit: 50).contains("中国"))
        try store.setFuzzy("c/ch", enabled: false)
        try store.setFuzzy("s/sh", enabled: false)
        try checkFuzzyGroups(engine, store: store)

        let syllables = Set(try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
            .split(separator: "\n").map(String.init))
        let text = "星桥计划\txing qiao ji hua\r\n兴侨计划\txing qiao ji hua\r\n星桥计划\txing qiao ji hua"
        let good = try store.preview(text, syllables: syllables)
        precondition(good.invalidLines.isEmpty && good.duplicates == 1 && good.words.count == 2)
        let inserted = try store.save(good)
        precondition(inserted == 2)
        let spelling = "xingqiaojihua"
        let imported = engine.candidates(for: spelling, limit: 9)
        precondition(Array(imported.prefix(2)) == ["星桥计划", "兴侨计划"])
        precondition(engine.maxLocalCandidateLength == imported.map(\.count).max())
        precondition(engine.select(1) == "")
        let again = try store.preview(text, syllables: syllables)
        precondition(again.words.isEmpty && again.duplicates == 3)
        let insertedAgain = try store.save(good)
        precondition(insertedAgain == 0)
        try store.setFuzzy("c/ch", enabled: true)
        let reopened = try PinyinLexicon(url: database)
        let savedMask = try store.fuzzyMask()
        let reopenedMask = try reopened.fuzzyMask()
        precondition(savedMask != 0 && savedMask == reopenedMask)
        let nextEngine = PinyinEngine(resources: resources, userDirectory: temporary, databaseURL: database)
        precondition(nextEngine.candidates(for: "cifan", limit: 9).contains("吃饭"))
        precondition(nextEngine.candidates(for: "nindao", limit: 9).contains("领导"))
        precondition(!nextEngine.candidates(for: "zongguo", limit: 90).contains("中国"))
        let learned = try reopened.words(for: spelling, limit: 2)
        precondition(learned == ["兴侨计划", "星桥计划"])
        let bad = try store.preview("新词\txin ci\n坏行\txyz", syllables: syllables)
        precondition(bad.invalidLines == [2] && bad.words.count == 1)
        do { try store.save(bad); fatalError("含坏行的导入应失败") } catch {}
        let afterBad = try store.words(for: "xinci", limit: 9)
        precondition(afterBad.isEmpty)

        // Induce a write error on the second valid row in this test-only database.
        var db: OpaquePointer?
        precondition(sqlite3_open(database.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TRIGGER reject_test BEFORE INSERT ON pinyin_words WHEN NEW.term='失败' BEGIN SELECT RAISE(ABORT,'test'); END", nil, nil, nil) == SQLITE_OK)
        let interrupted = try store.preview("新词\txin ci\n失败\tshi bai", syllables: syllables)
        let beforeFailure = try store.personalWordIndex()
        do { try store.save(interrupted); fatalError("写入失败应回滚") } catch {}
        let afterFailure = try store.words(for: "xinci", limit: 9)
        let afterRollback = try store.personalWordIndex()
        precondition(afterFailure.isEmpty && beforeFailure === afterRollback, "回滚不能改变个人词索引")
        print("离线拼音、部分选词、原样混输、模糊音切换、中文标点、导入去重、词频和事务回滚通过")
        var queryTimes = [Double](), previewTimes = [Double]()
        for _ in 0..<20 {
            for spelling in ["ni", "nihao", "womenxiazhousan", "sengri", "review", "xingqiaojihua"] {
                let start = DispatchTime.now().uptimeNanoseconds
                let words = engine.candidates(for: spelling, limit: 90)
                precondition(!words.isEmpty && engine.maxLocalCandidateLength > 0)
                let queried = DispatchTime.now().uptimeNanoseconds
                precondition(engine.remainder(after: min(8, words.count - 1)) != nil)
                let previewed = DispatchTime.now().uptimeNanoseconds
                queryTimes.append(Double(queried - start) / 1_000_000)
                previewTimes.append(Double(previewed - queried) / 1_000_000)
            }
        }
        let rank = Int(ceil(0.95 * Double(queryTimes.count))) - 1
        print(String(format: "%d 个热样本，至多 90 个候选含最大字数 p95 %.3f 毫秒，候选剩余拼音预览 p95 %.3f 毫秒",
                     queryTimes.count, queryTimes.sorted()[rank], previewTimes.sorted()[rank]))
        checkNeuralReranker(resources: resources, syllables: Set(syllables.map { $0[...] }))
        try checkDictionarySwitch(engine: engine, otherEngine: nextEngine, store: reopened, directory: temporary)
        print("双词库切换、独立模糊音索引与调频、个人词共享通过")
        try checkMeltEnglish(engine: engine, store: reopened)
        let domains = try PinyinLexicon(url: database, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
        try checkDomains(engine: engine, store: domains, syllables: syllables)
        try checkLatinNames(resources: resources, directory: temporary, syllables: syllables)
        try checkMixedRanking(resources: resources, directory: temporary)
        try checkPersonalLexiconManagement(resources: resources, directory: temporary)
        #if AIME_CORE_CHECK
        try checkPersonalAbbreviations(resources: resources, directory: temporary)
        try checkContextChoices(resources: resources, directory: temporary)
        #endif
    }

    #if AIME_RERANK_AUDIT
    private static func checkRerankerStartup(_ engine: PinyinEngine) throws {
        let technical = "请重启生产环境的"
        let store = engine.lexicon!
        // The loading queue stays suspended through these queries. A synchronous
        // load on the caller would either stall or change the protected order.
        try store.setNeuralRerankEnabled(false)
        let plain = engine.candidates(for: "fuwuqu", limit: 18, context: technical)
        let full = engine.candidates(for: "fuwuqu", limit: 90, context: technical)
        try store.setNeuralRerankEnabled(true)
        let start = ContinuousClock.now
        let first = engine.candidates(for: "beijingdaxue", limit: 18)
        let cold = engine.candidates(for: "fuwuqu", limit: 18, context: technical)
        precondition(first.contains("北京大学") && cold == plain && cold.first == "服务区")
        precondition(!PinyinEngine.rerankerReady && ContinuousClock.now - start < .seconds(1))
        let hints = engine.candidateAnnotations
        let remainders = cold.indices.map { engine.remainder(after: $0) }
        NeuralReranker.measure(true)
        PinyinEngine.resumeRerankerLoad()
        let deadline = ContinuousClock.now + .seconds(45)
        while !PinyinEngine.rerankerReady && ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.005)
        }
        precondition(PinyinEngine.rerankerReady, "后台重排模型未就绪")
        let warmup = NeuralReranker.measurements
        NeuralReranker.measure(false)
        precondition(warmup.calls == 1 && warmup.hits == 0 && warmup.misses == 0, "短输入预热应绕过候选缓存")
        precondition(engine.candidateAnnotations == hints && cold.indices.map { engine.remainder(after: $0) } == remainders)
        let expanded = engine.candidates(for: "fuwuqu", limit: 90, context: technical, expanding: true)
        precondition(expanded == full && expanded.first == cold.first, "展开时更改了已显示的候选顺序")
        let ranked = engine.candidates(for: "fuwuqu", limit: 18, context: technical)
        precondition(ranked.first == "服务器" && engine.candidateAnnotations.first == "fú wù qì")
        precondition(engine.select(0) == "" && engine.select(0) == nil)
        print("M07 后台加载、冷态首屏、展开保序、下一次查询重排及上屏通过。")
    }
    #endif

    private static func checkSyllableCaret(resources: URL, directory: URL) throws {
        let engine = PinyinEngine(resources: resources, userDirectory: directory,
                                  databaseURL: directory.appendingPathComponent("caret.sqlite3"))
        for dictionary in PinyinDictionary.allCases {
            try engine.lexicon!.setDictionary(dictionary)
            try engine.lexicon!.setFuzzy("z/zh", enabled: true)
            // Navigation uses the whole spelling even while the live menu belongs to a prefix.
            let words = engine.candidates(for: "nihao", limit: 20)
            let index = words.firstIndex(of: "你好")!
            for (spelling, positions) in [("nihaoshijie", [0, 2, 5, 8, 11]), ("xi'an", [0, 3, 5]),
                                          ("xian", [0, 4]), ("nvelve", [0, 3, 6]), ("zongguo", [0, 4, 7]),
                                          ("nihaoAPIzhoumo", [0, 2, 5, 8, 12, 14]), ("OpenAI", [0, 6])] {
                for (left, right) in zip(positions, positions.dropFirst()) {
                    precondition(engine.syllableCaret(in: spelling, from: right, movingLeft: true) == left,
                                 "向左分词失败：\(spelling) @ \(right)")
                    precondition(engine.syllableCaret(in: spelling, from: left, movingLeft: false) == right,
                                 "向右分词失败：\(spelling) @ \(left)")
                }
                precondition(engine.syllableCaret(in: spelling, from: 0, movingLeft: true) == 0)
                precondition(engine.syllableCaret(in: spelling, from: spelling.count, movingLeft: false) == spelling.count)
            }
            precondition(engine.select(index) == "")
        }
        print("两个拼音方案均通过音节移动、显式分隔、模糊音、中英混输和原候选保留检查。")
    }

    private static func checkEmoji(resources: URL, directory: URL) throws {
        let engine = PinyinEngine(resources: resources, userDirectory: directory,
                                  databaseURL: directory.appendingPathComponent("emoji.sqlite3"))
        let store = engine.lexicon!
        for dictionary in PinyinDictionary.allCases {
            try store.setDictionary(dictionary)
            try store.setEmojiEnabled(false)
            let text = engine.candidates(for: "weixiao", limit: 9)
            precondition(!text.contains("😊"))
            let triggerLength = engine.maxLocalCandidateLength
            try store.setEmojiEnabled(true)
            let choices = engine.candidates(for: "weixiao", limit: 9)
            guard let word = choices.firstIndex(of: "微笑"), let emoji = choices.firstIndex(of: "😊") else {
                fatalError("缺少微笑表情候选：\(choices)")
            }
            precondition(word < emoji && choices.first == text.first && choices.count <= 9)
            precondition(engine.maxLocalCandidateLength == triggerLength && engine.isEmoji(at: emoji))
            precondition(engine.select(emoji) == "" && engine.select(emoji) == nil)
            let phrase = engine.candidates(for: "nihaoshijie", limit: 50)
            guard let part = phrase.firstIndex(of: "你好") else { fatalError("缺少可分段的你好") }
            precondition(!phrase.contains("👋") && engine.remainder(after: part) == "shijie")
            precondition(engine.candidates(for: "weixiao", limit: 1) == Array(text.prefix(1)))
            precondition(engine.candidates(for: "weixiao", limit: 0).isEmpty)
        }
        print("Emoji 词库通过：两套系统词库、完整匹配、候选位置、上屏和候选数量限制。")
    }

    private static func checkShuangpin(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("shuangpin.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let store = engine.lexicon!
        func expect(_ input: String, _ word: String, first: Bool = true, _ note: String) {
            let words = engine.candidates(for: input, limit: 36)
            precondition(first ? words.first == word : words.contains(word), "\(note)：\(input) 候选 \(words.prefix(8))")
        }
        let quanpin = engine.candidates(for: "nihc", limit: 9)
        precondition(quanpin.first != "你好", "全拼下 nihc 不应是你好：\(quanpin)")

        try store.setScheme(.flypy)
        precondition(engine.scheme == .flypy)
        expect("nihc", "你好", "小鹤双拼")
        expect("vsgo", "中国", "小鹤 v 是 zh，不进入 V 模式")
        expect("inhc", "你好", first: false, "小鹤按键顺序打反")
        precondition(engine.fullPinyin(for: "nihc") == "nihao" && engine.fullPinyin(for: "nih") == "nih")
        let date = engine.candidates(for: "rq", limit: 9)
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        var clockReads = 0
        func fixedTime() -> Date { clockReads += 1; return Date(timeIntervalSince1970: 0) }
        for (input, expected) in [("nihao", nil), ("rq", "1970-01-01"), ("time", "00:00"), ("xq", "星期四")] {
            let result = InputExpansions.dateTimeCandidates(for: input, now: fixedTime(), calendar: utc)
            precondition(result?.items.first?.text == expected)
        }
        precondition(clockReads == 3, "普通拼音无需读取时钟")
        precondition(!date.contains { $0.first?.isNumber == true }, "双拼下 rq 不应出日期：\(date)")

        // Pasted terms can carry invisible format characters; they are dropped instead of rejecting the word.
        precondition(PinyinLexicon.cleanedTerm(" 蛮\u{200B}啾\u{FEFF}\u{200E} ") == "蛮啾"
                     && PinyinLexicon.cleanedTerm("👨\u{200D}💻") == "👨\u{200D}💻", "不可见字符清理错误")
        try store.upsertPersonalWord(code: "manjiu", term: "蛮\u{200B}啾", uses: 1)
        let cleaned = try store.personalWords(matching: "蛮啾").map(\.term)
        precondition(cleaned == ["蛮啾"], "含零宽空格的词条应以清理后的形式保存：\(cleaned)")
        do {
            try store.upsertPersonalWord(code: "manjiu", term: "蛮\u{1}啾")
            preconditionFailure("含控制字符的词条被保存")
        } catch { precondition(error.localizedDescription.contains("控制字符")) }
        try store.deletePersonalWord(code: "manjiu", term: "蛮啾")
        // The personal dictionary stores full pinyin and is shared by every scheme.
        try store.upsertPersonalWord(code: "xingquexuan", term: "星阙轩")
        expect("xkqtxr", "星阙轩", "小鹤个人词")
        // Unfinished keys, initials only and the end of a sentence reach personal words in shuangpin too.
        for (input, text) in [("xkqtx", "星阙轩"), ("xkqt", "星阙轩"), ("xqx", "星阙轩"),
                              ("nihcxkqtx", "你好星阙轩")] {
            let words = engine.candidates(for: input, limit: 9)
            guard let index = words.firstIndex(of: text), index <= 2 else { fatalError("小鹤 \(input) 应补全 \(text)：\(words)") }
            precondition(engine.remainder(after: index) == "", "小鹤 \(input) 补全后不应残留按键")
        }
        let phrase = engine.candidates(for: "xkqtxr'ni'hc", limit: 9)
        guard let prefix = phrase.firstIndex(of: "星阙轩") else { fatalError("双拼缺少个人词前缀：\(phrase)") }
        precondition(engine.select(prefix) == "ni'hc", "双拼分段必须保留原始按键和音节分隔符")
        engine.recordConfirmedWord(spelling: "ytx", text: "月弦星")
        engine.recordConfirmedWord(spelling: "ytxmxk", text: "月弦星")
        let pending = try store.pendingWords().map { "\($0.code) \($0.confirmations)" }
        precondition(pending.contains("yuexianxing 2"), "双拼半拼和全码都应记成同一全拼编码：\(pending)")

        try store.setFuzzy("z/zh", enabled: true)
        expect("zsgo", "中国", first: false, "小鹤模糊音 z/zh")
        try store.setFuzzy("z/zh", enabled: false)

        for scheme in [PinyinScheme.mspy, .sogou] {
            try store.setScheme(scheme)
            expect("nihk", "你好", "\(scheme.title)")
            expect("x;", "行", first: false, "\(scheme.title) 分号是 ing")
            expect("x;qtxr", "星阙轩", "\(scheme.title) 个人词")
        }
        // The final 行 is outside a dictionary phrase. Keep the reading the
        // user typed, including the semicolon key in Microsoft and Sogou.
        try store.setLearningThreshold(5)
        for scheme in [PinyinScheme.flypy, .mspy, .sogou] {
            try store.setScheme(scheme)
            engine.recordConfirmedWord(spelling: scheme == .flypy ? "yt'xm'xk" : "yt'xm'x;", text: "月弦行")
            engine.recordConfirmedWord(spelling: "yt'xm'hh", text: "月弦行")
        }
        let readings = try store.pendingWords(matching: "月弦行").map { "\($0.code) \($0.confirmations)" }.sorted()
        precondition(readings == ["yuexianhang 3", "yuexianxing 3"], "双拼多音字收词错误：\(readings)")
        try store.setScheme(.quanpin)
        expect("xingquexuan", "星阙轩", "全拼共用个人词")
        expect("nihao", "你好", "切回全拼")
        let missing = directory.appendingPathComponent("no-layouts")
        precondition(ShuangpinDecoder.shared(.flypy, resources: missing) == nil
                     && ShuangpinDecoder.shared(.flypy, resources: missing) == nil, "缺失键位表应返回空")
        precondition(ShuangpinDecoder.shared(.flypy, resources: resources)?.decode("nihc")?.pinyin == "nihao",
                     "缺失目录的失败缓存不应影响正常资源")
        print("小鹤/微软/搜狗双拼通过：候选、键序纠错、分号 ing、模糊音、快捷输入关闭、个人词共享与全拼收词编码。")
    }

    /// Personal codes come from the entry, not the keystrokes.
    private static func checkEntryCodes(resources: URL, directory: URL) throws {
        let hints = PinyinCorrectionHints(databaseURL: resources.appendingPathComponent("pinyin-readings.sqlite3"))
        func code(_ term: String, _ typed: String? = nil) -> String? {
            hints.standardSyllables(for: term, typedCode: typed)?.joined() ?? hints.standardCode(for: term)
        }
        for (term, typed, expected) in [
            ("蓝色大肥鱼", "lansdfy", "lansedafeiyu"), ("双拼音", "shuangpingying", "shuangpinyin"),
            ("重排模型", "chongpaimoxin", "chongpaimoxing"), ("重排模型", nil, "chongpaimoxing"),
            ("重做", "zhongzuo", "chongzuo"), ("银行", "yinxing", "yinhang"),
            ("卡住了吗", "kazhulema", "kazhulema"), ("卡住了吗", nil, "qiazhulema"),
            ("单按", "danan", "danan"), ("雾凇", "wushong", "wusong"), ("塔·拉夏", "talaxia", "talaxia"),
            ("上传git", "shangcgit", "shangchuangit"), ("测试一下AI的功能", nil, "ceshiyixiaaidegongneng"),
        ] as [(String, String?, String)] {
            precondition(code(term, typed) == expected, "\(term) 编码 \(code(term, typed) ?? "nil")，应为 \(expected)")
        }
        precondition(code("艾尔度因，正义之剑") == nil && code("Latin") == nil, "含标点或无汉字的词条不应改码")

        let path = directory.appendingPathComponent("entry-codes.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let store = engine.lexicon!
        try store.setLearningThreshold(3)
        engine.recordConfirmedWord(spelling: "lansdfy", text: "蓝色大肥鱼")
        engine.recordConfirmedWord(spelling: "lanseda'feiyu", text: "蓝色大肥鱼")
        let pending = try store.pendingWords()
        precondition(pending.map(\.code) == ["lansedafeiyu"] && pending[0].confirmations == 2, "半拼与全拼未记成同一编码：\(pending)")

        print("个人词编码取自词条：半拼/简拼/错拼统一为标准全拼，多音字按词组读音通过。")
    }

    private static func checkWordLearning(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("new-words.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let store = engine.lexicon!
        let project = "星阙轩", spelling = "xingquexuan"
        func words(_ code: String) throws -> [String] { try store.words(for: code, limit: 100) }
        let threshold = try store.learningThreshold()
        precondition(threshold == 3)
        engine.recordConfirmedWord(spelling: "xing'que'xuan", text: project)
        try store.setDictionary(.wanxiang)
        engine.recordConfirmedWord(spelling: spelling, text: project)
        let notYet = try words(spelling)
        precondition(notYet.isEmpty)
        engine.recordConfirmedWord(spelling: spelling, text: project)
        precondition(engine.candidates(for: spelling, limit: 5).first == project)
        engine.recordConfirmedWord(spelling: spelling, text: project)
        let once = try words(spelling)
        precondition(once == [project])

        try store.setLearningThreshold(5)
        do { try store.setLearningThreshold(0); fatalError("保存了无效的上屏次数") }
        catch is PinyinDataError { }
        let another = "月弦星", reading = "yuexianxing"
        for _ in 0..<4 { engine.recordConfirmedWord(spelling: reading, text: another) }
        let restored = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let reloadedThreshold = try restored.lexicon!.learningThreshold()
        let pending = try words(reading)
        precondition(reloadedThreshold == 5 && pending.isEmpty)
        restored.recordConfirmedWord(spelling: reading, text: another)
        precondition(restored.candidates(for: reading, limit: 5).first == another)

        try store.setLearningThreshold(1)
        let rare = "𫗤"
        precondition(!engine.candidates(for: "shi", limit: 90).contains(rare))
        engine.recordConfirmedWord(spelling: "shi", text: rare)
        let deepMatch = try words("shi")
        precondition(deepMatch.isEmpty, "已收录的首 90 项以外词条被重复收录")
        engine.recordConfirmedWord(spelling: "xuexi", text: "学习")
        let simplified = try words("xuexi")
        precondition(simplified.isEmpty, "系统已有词条被重复收录")
        engine.recordConfirmedWord(spelling: "latin", text: "Latin")
        engine.recordConfirmedWord(spelling: "xingquexuan", text: "星阙轩。")
        let latin = try words("latin"), punctuated = try words(spelling)
        precondition(latin.isEmpty && punctuated == [project])
        print("自动收词通过：三次确认、阈值和计数持久化、首屏以外精确查重及防重复。")
    }

    private static func checkPersonalIndex(resources: URL, directory: URL) throws {
        let db = directory.appendingPathComponent("personal-index.sqlite3")
        let store = try PinyinLexicon(url: db, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
        let other = try PinyinLexicon(url: db, domainDatabaseURL: nil)
        let first = PinyinWord(text: "星阙轩", code: "xingquexuan")
        let second = PinyinWord(text: "星雀轩", code: first.code)
        try store.upsertPersonalWord(code: first.code, term: first.text)
        let warm = try store.personalWordIndex()
        try store.recordNewWord(PinyinWord(text: "学习", code: "xuexi"))
        try store.recordNewWord(first)
        try store.recordNewWord(second)
        let known = try store.personalWordIndex()
        precondition(known === warm, "确认已有词或仅累积待收录次数不应重建个人词索引")

        // The host writes usage through a second connection after a commit.
        let usage = UsageStatistics(databaseURL: db)
        usage.record(text: "学习")
        let days = try usage.days()
        precondition(days.first?.characters == 2)
        try other.setCandidatePageSize(7)
        try other.upsertPersonalWord(code: first.code, term: first.text, uses: 0)
        let pageSize = try store.candidatePageSize()
        let unchanged = try store.personalWordIndex()
        precondition(pageSize == 7 && unchanged === warm, "统计、设置或相同权重写入不应清除个人词索引")

        try store.recordNewWord(second)
        try store.recordNewWord(second)
        let added = try store.words(for: first.code, limit: 2)
        precondition(added == [first.text, second.text], "达到收词阈值后索引未刷新")
        let mask = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        let fuzzy = try store.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(fuzzy == [first, second])
        // Learn with both exact and fuzzy completion tables already in use. A tie must restore rowid order.
        let index = try store.personalWordIndex()
        let total = try store.personalWordCount()
        precondition(total == 2)
        func checkOrder(_ expected: [PinyinWord]) {
            precondition(index.entries.map(\.word) == expected)
            for value in [0, mask] {
                let key = PinyinLexicon.fuzzyCanonical(first.code, mask: value)
                precondition(index.bucket(key, mask: value)?.map(\.word) == expected)
                var completed = [PinyinWord]()
                index.completions("xi", mask: value) { _, entry in completed.append(entry.word) }
                precondition(completed == expected)
            }
        }
        checkOrder([first, second])
        try store.learn(second)
        checkOrder([second, first])
        try store.learn(first)
        checkOrder([first, second])
        let updated = try store.personalWordIndex()
        precondition(index === updated)
        try other.learn(second)
        _ = try store.candidateSettings()
        let ranked = try store.words(for: first.code, limit: 2)
        let reranked = try store.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(ranked == [second.text, first.text] && reranked == [second, first], "其他连接调频后精确或模糊排序未刷新")
        try other.deletePersonalWord(code: second.code, term: second.text)
        let remaining = try store.personalTerms(limit: 2)
        let remainingCount = try store.personalWordCount()
        precondition(remaining == [first.text] && remainingCount == 1, "其他连接删除的个人词仍在索引中")
        print("个人词索引通过：已有词、待收录计数、上屏统计与设置复用索引，收词、跨连接调频与删除即时生效。")
    }

    #if AIME_CORE_CHECK
    private static func checkPersonalQueries(resources: URL, directory: URL) throws {
        let db = directory.appendingPathComponent("personal-queries.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: db)
        let store = engine.lexicon!
        let other = try PinyinLexicon(url: db, domainDatabaseURL: nil)
        let first = PinyinWord(text: "星阙轩", code: "xingquexuan")
        let second = PinyinWord(text: "星雀轩", code: first.code)
        let similar = PinyinWord(text: "新阙轩", code: "xinquexuan")
        let short = PinyinWord(text: "星阙", code: "xingque")
        let nasal = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        let unrelated = 1 << PinyinLexicon.groups.firstIndex(of: "z/zh")!

        for word in [first, second] {
            try store.upsertPersonalWord(code: word.code, term: word.text)
        }
        let index = try store.personalWordIndex()
        func checkRank(_ expected: [PinyinWord]) throws {
            let exact = try store.matchingPersonalWords(for: first.code, fuzzyMask: 0, limit: 2)
            let fuzzy = try store.matchingPersonalWords(for: similar.code, fuzzyMask: nasal, limit: 2)
            let completed = PinyinLexicon.personalCompletions(for: "xinqu", fuzzyMask: nasal, limit: 2, in: index)
            precondition(exact == expected && fuzzy == expected && completed.map(\.word) == expected)
            precondition(completed.map(\.missing) == [5, 5])
        }
        try checkRank([first, second])
        for _ in 0..<100 {
            try store.learn(second)
            try checkRank([second, first])
            try store.learn(first)
            try checkRank([first, second])  // Equal counts restore insertion order.
        }
        let learned = try store.personalWordIndex()
        let counts = try other.personalWords().map(\.uses)
        precondition(learned === index && counts == [100, 100])

        let menu = engine.candidates(for: first.code, limit: 9)
        precondition(Array(menu.prefix(2)) == [first.text, second.text])
        precondition(engine.remainder(after: 1) == "" && engine.select(1) == "")
        precondition(engine.candidates(for: "xqx", limit: 9).contains(second.text))
        try store.setScheme(.flypy)
        let phrase = engine.candidates(for: "xkqtxr'ni'hc", limit: 9)
        guard let part = phrase.firstIndex(of: second.text) else { fatalError("缺少调频后的双拼前缀 \(phrase)") }
        precondition(engine.remainder(after: part) == "ni'hc" && engine.select(part) == "ni'hc")
        try store.setScheme(.quanpin)
        precondition(engine.candidates(for: first.code, limit: 9).first == second.text)

        // A high-weight alternate reading must not displace or duplicate an exact hit.
        try other.upsertPersonalWord(code: similar.code, term: first.text, uses: 500)
        try other.upsertPersonalWord(code: similar.code, term: similar.text, uses: 300)
        try other.upsertPersonalWord(code: short.code, term: short.text, uses: 400)
        let added = try store.personalWordIndex()
        precondition(added !== index)
        for mask in [nasal, unrelated, nasal] {
            let matches = try store.matchingPersonalWords(for: first.code, fuzzyMask: mask, limit: 8)
            let expected = mask == nasal ? [second, first, similar] : [second, first]
            precondition(matches == expected)
        }
        let prefixes = try store.personalPrefixMatches(for: first.code + "nihao", fuzzyMask: nasal, limit: 8)
        precondition(prefixes.map(\.word) == [second, first, short, similar])
        precondition(prefixes.map(\.rest) == ["nihao", "nihao", "xuannihao", "nihao"])
        let tails = PinyinLexicon.personalCompletions(for: "xingqu", fuzzyMask: nasal, limit: 8, in: added)
        precondition(tails.map(\.word) == [short, similar, second, first] && tails.map(\.missing) == [1, 5, 5, 5])
        let limited = PinyinLexicon.personalCompletions(for: "xingqu", fuzzyMask: nasal, limit: 1, in: added)
        precondition(limited.map(\.word) == [short])

        let original = PersonalWordEntry(code: short.code, term: short.text, uses: 400)
        try other.upsertPersonalWord(code: "xingqiao", term: "星桥", uses: 400, replacing: original)
        let previous = try store.personalWordIndex()
        let removed = try store.words(for: short.code, limit: 1)
        let renamed = try store.words(for: "xingqiao", limit: 1)
        precondition(removed.isEmpty && renamed == ["星桥"])
        try other.deletePersonalWord(code: "xingqiao", term: "星桥")
        let current = try store.personalWordIndex()
        // The older snapshot must not republish a deleted entry.
        let oldHit = PinyinLexicon.matchingPersonalWords(for: "xinqiao", fuzzyMask: nasal, limit: 1, in: previous)
        let retained = try store.personalWordIndex()
        let deleted = try store.matchingPersonalWords(for: "xinqiao", fuzzyMask: nasal, limit: 1)
        precondition(previous !== current && retained === current)
        precondition(oldHit.map(\.text) == ["星桥"] && deleted.isEmpty)
        print("个人词查询、200 次增量调频、方案切换和跨连接版本更新通过。")
    }

    private static func checkPersonalSnapshots(directory: URL) throws {
        let db = directory.appendingPathComponent("pending-index.sqlite3")
        let store = try PinyinLexicon(url: db, domainDatabaseURL: nil)
        let writer = try PinyinLexicon(url: db, domainDatabaseURL: nil)
        let mask = 1 << 8
        let words = (0..<80).map { PinyinWord(text: "词条\($0)", code: "xingquexuan") }
        _ = try writer.batchImportPersonalWords(words.map { ($0.text, $0.code, 1) })
        let ranked = [words.last!] + words.dropLast()
        func check(_ index: PinyinLexicon.PersonalWordIndex, _ expected: [PinyinWord]) {
            let exact = PinyinLexicon.matchingPersonalWords(for: "xingquexuan", fuzzyMask: 0, limit: 90, in: index)
            let fuzzy = PinyinLexicon.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 90, in: index)
            let prefix = PinyinLexicon.personalPrefixMatches(for: "xingquexuanhao", fuzzyMask: 0, limit: 90, in: index)
            let more = PinyinLexicon.personalCompletions(for: "xinqu", fuzzyMask: mask, limit: 90, in: index)
            precondition(exact == expected && fuzzy == expected)
            precondition(prefix.map(\.word) == expected && more.map(\.word) == expected)
        }
        let old = try store.personalWordIndex()
        try store.learn(words.last!)
        check(old, Array(ranked))
        try writer.deletePersonalWord(code: words[0].code, term: words[0].text)
        let new = try store.personalWordIndex()
        // Exercise the same paths through the 32-ID buffer's retry.
        check(old, Array(ranked))
        check(new, ranked.filter { $0 != words[0] })
        let installed = try store.personalWordIndex()
        precondition(installed === new)
    }

    private static func checkContextChoices(resources: URL, directory: URL) throws {
        let db = directory.appendingPathComponent("context-choices.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: db,
                                  backgroundLearning: true)
        let store = engine.lexicon!
        let editor = try PinyinLexicon(url: db, domainDatabaseURL: nil)
        PinyinLexicon.waitForBackgroundWork()
        defer { PinyinLexicon.waitForBackgroundWork() }

        // A real bundled model must use the existing right side without
        // inventing an absent row or changing the underlying selection.
        func check(_ input: String, _ before: String, _ after: String, _ expected: String) {
            let page = engine.menu(for: input, context: before, following: after)
            let expanded = engine.menu(for: input, context: before, following: after, expanding: true)
            precondition(page.words.first == expected && expanded.words.first == expected,
                         "前后文排序错误，\(before)[\(input)]\(after) → \(page.words.prefix(5))")
            precondition(engine.remainder(after: 0) == "")
        }
        check("youxiang", "请填写", "地址", "邮箱")
        check("youxiang", "帮我把", "加满", "油箱")
        check("youxiang", "我们的QQ", "加满", "邮箱")
        check("gongshi", "", "期满后", "公示")
        check("jiekou", "", "超时", "接口")
        for (input, context) in [("an", "我觉得这个"), ("shi", "我觉得这个"),
                                 ("fuwuqu", "西安"), ("haiyoyqitawentima", "")] {
            let page = engine.menu(for: input, context: context)
            let suffixes = page.words.indices.map { engine.remainder(after: $0) }
            let more = engine.menu(for: input, context: context, expanding: true)
            precondition(page.canExpand && more.words.starts(with: page.words) &&
                         page.words.indices.map { engine.remainder(after: $0) } == suffixes,
                         "展开后首批候选或余码改变 \(input)")
            if input == "fuwuqu" || input == "haiyoyqitawentima" {
                guard let raw = page.words.firstIndex(of: input) else { fatalError("缺少原文") }
                precondition(engine.select(raw) == "")
            }
        }
        let original = engine.candidates(for: "gongshi", limit: 18)
        for weak in ["的", "。期满后", " API", ""] {
            precondition(engine.candidates(for: "gongshi", limit: 18, following: weak) == original)
        }

        let day = Int(Date().timeIntervalSince1970 / 86400)
        for (context, expected) in [("工作", "工时"), ("数学计算", "公式")] {
            for i in 1...2 {
                let words = engine.candidates(for: "gongshi", limit: 18, context: context)
                guard let slot = words.firstIndex(of: expected) else { preconditionFailure("同音词缺失") }
                precondition(engine.select(slot, learningAfter: context) == "")
                PinyinLexicon.waitForBackgroundWork()
                let scores = try editor.contextScores(after: context)
                precondition(i == 1 ? scores.isEmpty : scores == [expected: 2])
            }
        }
        check("gongshi", "今天工作", "", "工时")
        check("gongshi", "数学计算", "", "公式")
        let faded = try editor.contextScores(after: "工作", day: day + 30)
        let mismatch = try editor.contextScores(after: "工作。")
        let count = try editor.contextChoiceCount()
        precondition(faded.isEmpty && mismatch.isEmpty && count == 2)
        precondition(PinyinLexicon.choiceKey(after: "只保存末尾工作") == "工作")
        precondition(PinyinLexicon.choiceKey(after: "API") == nil)

        // A manual pin remains authoritative even after earlier explicit choices.
        try editor.upsertPersonalWord(code: "gongshi", term: "工时")
        try editor.upsertPersonalWord(code: "gongshi", term: "公式", uses: 5)
        check("gongshi", "工作", "", "工时")
        let formula = PinyinWord(text: "公式", code: "gongshi")
        _ = try editor.editCandidate(editor.candidateRecord(formula), .pin)
        check("gongshi", "工作", "", "公式")
        try editor.deletePersonalWord(code: "gongshi", term: "公式")
        let forgotten = try editor.contextScores(after: "数学计算")
        precondition(forgotten.isEmpty)

        try editor.setNeuralRerankEnabled(false)
        let unranked = engine.candidates(for: "youxiang", limit: 18, context: "测试")
        precondition(engine.candidates(for: "youxiang", limit: 18, context: "测试", following: "加满") == unranked)
        precondition(engine.select(0, learningAfter: "测试") == "")
        PinyinLexicon.waitForBackgroundWork()
        let disabledCount = try editor.contextChoiceCount()
        precondition(disabledCount == 1)
        try editor.setNeuralRerankEnabled(true)
        let held = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: held)
        try store.recordContextChoice(after: "工作", term: "工时")
        let removed = try editor.clearContextChoices()
        held.signal()
        PinyinLexicon.waitForBackgroundWork()
        let remaining = try editor.contextChoiceCount()
        precondition(removed == 1 && remaining == 0)
        for i in 1...2 {
            try editor.recordFollowup(context: "帮我把", following: "加满", term: "油箱", day: day)
            let learned = try editor.followupScores(context: "我把", following: "加满", day: day)
            precondition((learned["油箱"] != nil) == (i == 2))
        }
        let unrelated = try editor.followupScores(context: "我把", following: "地址", day: day)
        let fadedFollowup = try editor.followupScores(context: "我把", following: "加满", day: day + 31)
        precondition(unrelated.isEmpty && fadedFollowup.isEmpty)
        try editor.recordFollowup(context: "我把", following: "加满", term: "油箱", undo: true)
        let undone = try editor.followupScores(context: "我把", following: "加满")
        precondition(undone.isEmpty)
        print("上下文选词、时间衰减、置顶与清除、右侧语境消歧和低置信保护通过。")
    }

    #if AIME_CORE_CHECK
    private static func checkSharedPersonalIndexes(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("shared-index.sqlite3")
        let catalog = resources.appendingPathComponent("domain-lexicons.sqlite3")
        let editor = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        try editor.setFuzzy("in/ing", enabled: true)
        try editor.setPredictionEnabled(true)
        let first = PinyinWord(text: "星阙轩", code: "xingquexuan")
        let second = PinyinWord(text: "星雀轩", code: first.code)
        _ = try editor.batchImportPersonalWords([(first.text, first.code, 0), (second.text, second.code, 0)] +
            (0..<512).map { ("临时词\($0)", "linshici", 0) })
        let alias = directory.appendingPathComponent("shared-alias.sqlite3")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: path)
        func reader(_ url: URL) throws -> PinyinLexicon {
            let store = try PinyinLexicon(url: url, domainDatabaseURL: catalog)
            store.enableBackgroundLearning(domainDatabaseURL: catalog)
            return store
        }
        var readers = [try reader(path)]
        PinyinLexicon.waitForBackgroundWork()
        let initial = try readers[0].personalWordIndex()
        let single = readers[0].sharedIndexAudit!
        precondition(single.builds == 1 && single.backupChecks == 1 && single.warmups == 1)
        for index in 1..<5 { readers.append(try reader(index == 4 ? alias : path)) }
        PinyinLexicon.waitForBackgroundWork()
        let snapshots = try readers.map { try $0.personalWordIndex() }
        precondition(Set(snapshots.map(ObjectIdentifier.init)).count == 5)
        precondition(initial.sharedStorageIDs.count == 3)
        for (reader, snapshot) in zip(readers, snapshots) {
            let audit = reader.sharedIndexAudit!
            precondition(audit.worker == single.worker && audit.builds == 1 && audit.backupChecks == 1 && audit.warmups == 1)
            precondition(snapshot.sharedStorageIDs == initial.sharedStorageIDs && snapshot.base.first === initial.base.first)
        }
        let separate = try reader(directory.appendingPathComponent("separate.sqlite3"))
        PinyinLexicon.waitForBackgroundWork()
        let other = try separate.personalWordIndex()
        precondition(separate.sharedIndexAudit?.worker != single.worker && other.isEmpty)

        // Freeze the worker to distinguish optimistic changes from committed ones.
        let pending = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: pending)
        func abbreviation(_ snapshot: PinyinLexicon.PersonalWordIndex) -> [PinyinWord] {
            snapshot.abbreviationCache!.index.longest(Array("xqx".utf8), starts: [0],
                rank: snapshot.rankRevision, limit: 3)!.words
        }
        try readers[0].learn(second)
        precondition(abbreviation(initial) == [second, first] && abbreviation(snapshots[1]) == [first, second])
        precondition(snapshots[1].bucket(first.code)?.first?.word == first)
        let mask = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        let fuzzy = try readers[0].matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(fuzzy == [second, first])
        let oldFuzzy = try readers[1].matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(oldFuzzy == [first, second])
        readers[0].domainOverrides = .init(app: ["finance"])
        readers[1].domainOverrides = .init(app: ["medical"])
        let domains = try readers.map { try $0.candidateSettings().domains.map(\.rawValue) }
        precondition(domains[0] == ["finance"] && domains[1] == ["medical"] && domains[2].isEmpty)
        pending.signal()
        PinyinLexicon.waitForBackgroundWork()
        let held = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: held)
        for reader in readers {
            let words = try reader.words(for: first.code, limit: 2)
            precondition(words == [second.text, first.text])
        }
        for weight in 1...12 {
            try editor.upsertPersonalWord(code: first.code, term: first.text, uses: weight + 2)
            for reader in readers {
                let snapshot = try reader.personalWordIndex()
                precondition(abbreviation(snapshot) == [first, second])
                precondition(snapshot.bucket(first.code)?.first?.uses == weight + 2)
            }
        }
        try editor.deletePersonalWord(code: first.code, term: first.text)
        let firstRead = try readers[0].personalWordIndex()
        precondition(abbreviation(firstRead) == [second])
        precondition(abbreviation(snapshots[1]) == [first, second], "一个会话的删除标记污染其他会话")
        for reader in readers {
            let snapshot = try reader.personalWordIndex()
            precondition(abbreviation(snapshot) == [second] && snapshot.count == 513)
        }
        held.signal()
        let deadline = Date().addingTimeInterval(3)
        while readers[0].sharedIndexAudit!.builds < 2 && Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        PinyinLexicon.waitForBackgroundWork()
        let latest = try readers.map { try $0.personalWordIndex() }
        precondition(latest[0].sharedStorageIDs != initial.sharedStorageIDs)
        precondition(latest.allSatisfy { $0.sharedStorageIDs == latest[0].sharedStorageIDs && abbreviation($0) == [second] })
        let final = readers[0].sharedIndexAudit!
        precondition(final.builds == 2 && final.backupChecks == 1)
        // Repeated deletion with no inserts must also cross the compaction
        // threshold. A barrier keeps the timer from making the result flaky.
        let deleting = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: deleting)
        for start in stride(from: 0, to: 96, by: 16) {
            _ = try editor.batchRemovePersonalWords((start..<(start + 16)).map { ("临时词\($0)", "linshici") })
            let interim = try readers[0].personalWordIndex()
            precondition(interim.count == 513 - start - 16)
        }
        deleting.signal()
        PinyinLexicon.waitForBackgroundWork()
        precondition(readers[0].sharedIndexAudit?.builds == 3, "纯删除也应触发及时整理")
        print("个人词 1→5 会话共用一组精确、模糊与简拼索引、一次预热和备份检查，连续调权及删除合并成一次整理。")
    }

    private static func checkSharedStartup(directory: URL) throws {
        let path = directory.appendingPathComponent("shared-startup.sqlite3")
        let editor = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        let code = "xingqiao"
        let first = PinyinWord(text: "星桥", code: code), second = PinyinWord(text: "星乔", code: code)
        try editor.upsertPersonalWord(code: code, term: first.text)
        try editor.upsertPersonalWord(code: code, term: second.text)
        let warming = DispatchSemaphore(value: 0), writing = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: warming)
        reader.enableBackgroundLearning(domainDatabaseURL: nil)
        PinyinLexicon.pauseBackgroundWork(until: writing)
        let early = try reader.personalWordIndex()
        try reader.learn(second)
        warming.signal()
        let deadline = Date().addingTimeInterval(3)
        while reader.sharedIndexAudit!.builds == 0 && Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        let pending = try reader.personalWordIndex()
        precondition(reader.sharedIndexAudit!.builds == 1 && early === pending && pending.bucket(code)?.first?.word == second,
                     "后台启动完成不能覆盖尚未落盘的临时调频")
        writing.signal()
        PinyinLexicon.waitForBackgroundWork()
        let committed = try reader.words(for: code, limit: 2)
        precondition(committed == [second.text, first.text])
        let cancelled = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: cancelled)
        try reader.learn(first)
        try editor.deletePendingWord(code: "test", term: "临时词")
        try editor.upsertPersonalWord(code: "xin", term: "新")
        cancelled.signal()
        PinyinLexicon.waitForBackgroundWork()
        let restored = try reader.words(for: code, limit: 2)
        precondition(restored == committed, "失效的调频不能随其他词的增量更新残留")
        print("小词库首查、启动并发选词和跨连接学习失效通过。")
    }
    #endif

    private static func checkBackgroundLearning(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("personal-queue.sqlite3")
        let editor = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        let code = "xingquexuan"
        let mask = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        try editor.upsertPersonalWord(code: code, term: "星阙轩")
        try editor.upsertPersonalWord(code: code, term: "星雀轩")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path,
                                  backgroundLearning: true)
        let store = engine.lexicon!
        PinyinLexicon.waitForBackgroundWork()
        defer { PinyinLexicon.waitForBackgroundWork() }
        let before = try store.personalWordIndex()
        let first = engine.candidates(for: code, limit: 9)
        precondition(first.prefix(2).elementsEqual(["星阙轩", "星雀轩"]))

        // A real reserved write lock must not delay selection, learning or the next lookup.
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        let start = ProcessInfo.processInfo.systemUptime
        precondition(engine.select(1) == "")
        engine.recordConfirmedWord(spelling: "anheihe", text: "暗黑核")
        try store.recordPredictionHabit(after: "请", next: "稍候", weight: 2)
        precondition(engine.candidates(for: code, limit: 9).first == "星雀轩")
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        precondition(sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK)
        precondition(elapsed < 0.5, "选词或收词在前台等待数据库写锁")
        PinyinLexicon.waitForBackgroundWork()
        let after = try store.personalWordIndex()
        let saved = try editor.personalWords(matching: "星雀轩")
        let pending = try editor.pendingWords(matching: "暗黑核")
        let habits = try editor.predictionHabits(after: "请", limit: 2)
        precondition(before === after && saved.first?.uses == 1)
        precondition(pending.first?.confirmations == 1 && habits == ["稍候"])

        // Hold the worker so neither an asynchronous rebuild nor its scheduling
        // can hide stale or missing data during this batch.
        let importing = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: importing)
        let batch = (0..<1024).map { ("临时条目\($0)", "linshitiao", $0) }
        _ = try editor.batchImportPersonalWords(batch + [("青岚星", "qinglanxing", 1)])
        let newWord = engine.candidates(for: "qinglanxing", limit: 9)
        let oldHits = try store.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(newWord.first == "青岚星" && oldHits.map(\.text) == ["星雀轩", "星阙轩"])
        importing.signal()
        PinyinLexicon.waitForBackgroundWork()

        // Delete after the worker has finished but before it hands off the new index.
        try editor.deletePersonalWord(code: "qinglanxing", term: "青岚星")
        precondition(!engine.candidates(for: "qinglanxing", limit: 9).contains("青岚星"))
        PinyinLexicon.waitForBackgroundWork()
        let full = try store.personalWordIndex()
        precondition(full.entries.count == 1026 && !full.entries.contains { $0.word.text == "青岚星" })

        // A small change to a large dictionary must not drop the existing
        // native indexes or wait for consolidation.
        let updating = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: updating)
        try editor.upsertPersonalWord(code: "qinglanxing", term: "青岚星")
        let interim = try store.personalWordIndex()
        let newFuzzy = try store.matchingPersonalWords(for: "qinlanxin", fuzzyMask: mask, limit: 2)
        let completion = PinyinLexicon.personalCompletions(for: "qinglan", fuzzyMask: 0, limit: 5, in: interim)
        precondition(newFuzzy.contains { $0.text == "青岚星" } && completion.contains { $0.word.text == "青岚星" })
        precondition(engine.candidates(for: "qlx", limit: 18).contains("青岚星"))
        try editor.deletePersonalWord(code: code, term: "星阙轩")
        precondition(!engine.candidates(for: "xqx", limit: 18).contains("星阙轩"))
        precondition(engine.candidates(for: "qlx", limit: 18).contains("青岚星"))
        let surviving = try store.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 2)
        precondition(surviving.map(\.text) == ["星雀轩"])
        try editor.upsertPersonalWord(code: code, term: "星阙轩")
        precondition(engine.candidates(for: "xqx", limit: 18).contains("星阙轩"))
        updating.signal()
        PinyinLexicon.waitForBackgroundWork()
        let clearing = DispatchSemaphore(value: 0)
        PinyinLexicon.pauseBackgroundWork(until: clearing)
        try store.learn(PinyinWord(text: "星雀轩", code: code))
        engine.recordConfirmedWord(spelling: "anheihe", text: "暗黑核")
        try store.recordPredictionHabit(after: "请", next: "稍候", weight: 2)
        try editor.deletePendingWord(code: "anheihe", term: "暗黑核")
        try editor.deletePersonalWord(code: code, term: "星雀轩")
        try editor.upsertPersonalWord(code: code, term: "星雀轩", uses: 7)
        _ = try editor.clearPredictionHabits()
        clearing.signal()
        PinyinLexicon.waitForBackgroundWork()
        let replacement = try editor.personalWords(matching: "星雀轩")
        let cleared = try editor.predictionHabitCount()
        let remaining = try editor.pendingWords()
        precondition(replacement.first?.uses == 7 && cleared == 0 && remaining.isEmpty)
        print("个人词后台调频、导入、失效及清空验证通过，持写锁选词至下一次查询 \(elapsed * 1000) 毫秒")
    }

    private static func checkLegacyPersonalIndex(directory: URL) throws {
        // Only this disposable database contains a legacy code rejected by normal imports.
        let path = directory.appendingPathComponent("personal-malformed.sqlite3")
        let store = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        try store.upsertPersonalWord(code: "xingquexuan", term: "星阙轩")
        var db: OpaquePointer?
        precondition(sqlite3_open_v2(path.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "INSERT INTO pinyin_words(code,term) VALUES('xQ2星','混合编码'),('','空白编码'),('中文','短码')"
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        let mask = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        let mixed = try store.words(for: "xQ2星", limit: 1)
        let fuzzy = try store.matchingPersonalWords(for: "xinquexuan", fuzzyMask: mask, limit: 1)
        precondition(mixed == ["混合编码"] && fuzzy.map(\.text) == ["星阙轩"])
        let prefixes = try store.personalPrefixMatches(for: "xQ2星hao", fuzzyMask: 0, limit: 1)
        let short = try store.personalPrefixMatches(for: "中文hao", fuzzyMask: 0, limit: 1)
        precondition(prefixes.first?.word.text == "混合编码" && prefixes.first?.rest == "hao" && short.isEmpty)
    }
    #endif

    private static func checkBatchImport(at url: URL) throws {
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let initial = [("和", "he", 5), ("合", "he", 4), ("和", "huo", 3), ("Café", "cafe", 1)]
        _ = try store.batchImportPersonalWords(initial)
        // Both the code and term matter. The first spelling in a batch wins,
        // and Swift still treats composed and decomposed accents as equal.
        let items = [("和", "he", 6), ("和", "he", 8), ("核", "he", 7), ("Cafe\u{301}", "cafe", 1)]
        let dry = try store.batchImportPersonalWords(items, overwriteWeight: true, dryRun: true)
        let count = try store.personalWordCount()
        precondition(dry.imported == 1 && dry.updated == 1 && dry.skipped == 2 && count == 4)
        let saved = try store.batchImportPersonalWords(items, overwriteWeight: true)
        let words = try store.personalWords()
        precondition(saved.imported == 1 && saved.updated == 1 && saved.skipped == 2)
        precondition(words.map(\.term) == ["核", "和", "合", "和", "Café"] && words.map(\.uses) == [7, 6, 4, 3, 1])
        let removed = try store.batchRemovePersonalWords([("和", "huo"), ("合", nil), ("核", "he")])
        let kept = try store.words(for: "he", limit: 4)
        precondition(removed == 3 && kept == ["和"])
        let accent = try store.batchImportPersonalWords([("Cafe\u{301}", "cafe", 2)], overwriteWeight: true)
        let equivalent = try store.personalWords(matching: "café")
        precondition(accent.updated == 1 && equivalent.count == 1 && equivalent[0].uses == 2)
        precondition(equivalent[0].term.utf8.elementsEqual("Café".utf8))

        let many = (1...520).map { (i: Int) in ("词条\(i)", String(repeating: "a", count: i), i) }
        let bulk = try store.batchImportPersonalWords(many + [("和", "he", 0)], dryRun: true)
        precondition(bulk.imported == 520 && bulk.skipped == 1)
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let reject = "CREATE TRIGGER reject_update BEFORE UPDATE ON pinyin_words BEGIN SELECT RAISE(ABORT,'test'); END"
        precondition(sqlite3_exec(db, reject, nil, nil, nil) == SQLITE_OK)
        do {
            _ = try store.batchImportPersonalWords([("新词", "xinci", 1), ("和", "he", 9)], overwriteWeight: true)
            fatalError("批量更新失败时必须回滚新增词条")
        } catch is PinyinDataError {}
        let after = try store.personalWords()
        precondition(after.map(\.term) == ["和", "Café"] && after.map(\.uses) == [6, 2])
    }

    private static func checkPreferences(at url: URL) throws {
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let initialSize = try reader.candidatePageSize()
        let initialRules = try reader.appRules()
        let initialMode = try reader.defaultInputMode()
        let initialTerminal = try reader.terminalInputMode()
        precondition(initialSize == 5 && initialRules.isEmpty && initialMode == .chinese && initialTerminal == nil)
        let defaults = try reader.candidateSettings()
        precondition(!defaults.predictionEnabled && defaults.predictionCount == 3 && defaults.continuousPredictionEnabled)
        try store.setCandidatePageSize(1)
        for invalid in [0, 10] {
            do { try store.setCandidatePageSize(invalid); fatalError("越界候选数被保存") }
            catch is PinyinDataError { }
        }
        let savedSize = try reader.candidatePageSize()
        precondition(savedSize == 1)
        let one = AppInputRule(bundleID: "example.Editor", name: "编辑器", mode: .chinese)
        let two = AppInputRule(bundleID: "example.Terminal", name: "终端", mode: .english)
        try store.setAppRule(one)
        try store.setAppRule(two)
        try store.setDefaultInputMode(.english)
        try store.setTerminalInputMode(.chinese)
        try store.setPredictionEnabled(true)
        // Recreate 0.7.0's optional column in this temporary store. New databases need no such
        // column, and changing a language rule in an upgraded database must leave its old data intact.
        var legacy: OpaquePointer?
        precondition(sqlite3_open(url.path, &legacy) == SQLITE_OK)
        defer { sqlite3_close(legacy) }
        precondition(sqlite3_exec(legacy, """
            ALTER TABLE app_input_rules ADD COLUMN prediction_disabled INTEGER NOT NULL DEFAULT 0;
            UPDATE app_input_rules SET prediction_disabled=1 WHERE bundle_id='example.Editor';
            """, nil, nil, nil) == SQLITE_OK)
        let reopened = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let savedPrediction = try reopened.candidateSettings()
        precondition(savedPrediction.predictionEnabled, "重新打开旧词库时应保留明确开启的上屏预测")
        let storedMode = try reopened.defaultInputMode()
        let storedTerminal = try reopened.terminalInputMode()
        precondition(storedTerminal == .chinese)
        try store.setTerminalInputMode(.english)
        let updatedTerminal = try reader.terminalInputMode()
        precondition(updatedTerminal == .english)
        try reader.setTerminalInputMode(nil)
        let clearedTerminal = try reopened.terminalInputMode()
        precondition(clearedTerminal == nil)
        let override = try reader.inputModes(for: "example.EDITOR")
        let unknown = try reader.inputModes(for: "example.browser")
        precondition(storedMode == .english && override.rule == .chinese && override.defaultMode == .english)
        precondition(unknown.rule == nil && unknown.defaultMode == .english)
        try store.setAppRule(AppInputRule(bundleID: "example.editor", name: "编辑器", mode: .english))
        let changed = try reader.appInputMode(bundleID: one.bundleID)
        let savedRules = try reader.appRules()
        precondition(changed == .english && savedRules.count == 2)
        var statement: OpaquePointer?
        precondition(sqlite3_prepare_v2(legacy, "SELECT prediction_disabled FROM app_input_rules WHERE bundle_id='example.Editor'",
                                        -1, &statement, nil) == SQLITE_OK)
        precondition(sqlite3_step(statement) == SQLITE_ROW && sqlite3_column_int(statement, 0) == 1)
        sqlite3_finalize(statement)
        try store.setPredictionEnabled(false)
        let disabled = try reader.candidateSettings()
        precondition(!disabled.predictionEnabled)
        try store.removeAppRule(bundleID: one.bundleID)
        let removed = try reader.appInputMode(bundleID: one.bundleID)
        let remaining = try reader.appRules()
        precondition(removed == nil && remaining == [two])
        let afterRemoval = try reopened.candidateSettings()
        precondition(!afterRemoval.predictionEnabled)
        try store.setDefaultInputMode(.chinese)
        let explicit = try reopened.inputModes(for: two.bundleID)
        let noHost = try reopened.inputModes(for: nil)
        precondition(explicit.rule == .english && explicit.defaultMode == .chinese)
        precondition(noHost.rule == nil && noHost.defaultMode == .chinese)
    }

    private static func checkPredictionHabits(at url: URL) throws {
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        // Keys: a short word is its own key; a long commit keys on its last two Chinese characters.
        precondition(PinyinLexicon.predictionKey(after: "请") == "请" && PinyinLexicon.predictionKey(after: "人工智能") == "人工智能")
        precondition(PinyinLexicon.predictionKey(after: "我已经把文件发给你了请") == "了请")
        precondition(PinyinLexicon.predictionKey(after: "发给你了，请") == "请" && PinyinLexicon.predictionKey(after: "OK，") == nil)
        try store.recordPredictionHabit(after: "请", next: "查收", weight: 1)
        let once = try reader.predictionHabits(after: "请", limit: 3)
        precondition(once.isEmpty, "只接着打过一次的词不应马上出现在预测里")
        try store.recordPredictionHabit(after: "请", next: "查收", weight: 1)
        try store.recordPredictionHabit(after: "请", next: "稍等", weight: 2)
        try store.recordPredictionHabit(after: "请", next: "稍等", weight: 2)
        for (next, weight) in [("x", 2), ("查", 2), ("OK", 2), ("一二三四五六七", 2), ("查收", 0)] {
            try store.recordPredictionHabit(after: "请", next: next, weight: weight)
        }
        try store.recordPredictionHabit(after: "Hi", next: "你好", weight: 2)
        let learned = try reader.predictionHabits(after: "发给你了，请", limit: 3)
        precondition(learned == ["稍等", "查收"], "预测习惯排序或过滤错误：\(learned)")
        let first = try reader.predictionHabits(after: "请", limit: 1)
        let count = try reader.predictionHabitCount()
        precondition(first == ["稍等"] && count == 2)
        for index in 0..<5 { try store.recordPredictionHabit(after: "明天", next: "会议" + ["一", "二", "三", "四", "五"][index], weight: 1) }
        try store.prunePredictionHabits(keeping: 3)
        let kept = try reader.predictionHabits(after: "请", limit: 3)
        let keptCount = try reader.predictionHabitCount()
        precondition(keptCount == 3 && kept == ["稍等", "查收"], "超出上限时应先淘汰最少使用的预测习惯")
        let cleared = try store.clearPredictionHabits()
        let left = try reader.predictionHabitCount()
        precondition(cleared == 3 && left == 0)
        print("预测习惯通过：键规则、出现门槛、排序、过滤、淘汰与清除。")
    }

    private static func checkBrowserRules(at url: URL) throws {
        let first = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let second = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let empty = try first.browserRules()
        precondition(empty.addressBarMode == nil && empty.sites.isEmpty)
        let docs = BrowserSiteRule(kind: .exact, pattern: "Docs.Example.com", mode: .chinese, domainIDs: ["finance"])
        let example = BrowserSiteRule(kind: .regex, pattern: #"(?:^|\.)EXAMPLE\.com$"#, mode: .english, domainIDs: [])
        let idn = BrowserSiteRule(kind: .exact, pattern: "例子.中国", mode: .english)
        let local = BrowserSiteRule(kind: .exact, pattern: "[::1]", mode: .english)
        let original = [docs, example, idn, local]
        try first.setBrowserSites(original, replacing: empty.sites)
        try second.setBrowserAddressMode(.english)
        let loaded = try second.browserRules()
        precondition(loaded.addressBarMode == .english && loaded.sites == original)
        precondition(loaded.mode(forHost: "DOCS.example.com.") == .chinese)
        precondition(loaded.rule(forHost: "DOCS.example.com.")?.domainIDs == ["finance"])
        precondition(loaded.rule(forHost: "other.example.com")?.domainIDs == [])
        precondition(loaded.rule(forHost: "例子.中国")?.domainIDs == nil)
        precondition(loaded.mode(forHost: "other.example.com") == .english)
        precondition(loaded.mode(forHost: "xn--fsqu00a.xn--fiqs8s") == .english)
        precondition(loaded.mode(forHost: "0:0:0:0:0:0:0:1") == .english)
        for input in ["example.com.other", "notexample.com", "https://docs.example.com", "x/other.example.com",
                      "example.com:80", "user@example.com", ""] {
            precondition(loaded.mode(forHost: input) == nil)
        }
        let reordered = [example, docs]
        try first.setBrowserSites(reordered, replacing: loaded.sites)
        do { try second.setBrowserSites([], replacing: loaded.sites); fatalError("过期设置覆盖了网站规则") }
        catch is PinyinDataError { }
        for rule in [BrowserSiteRule(kind: .regex, pattern: "[", mode: .chinese),
                     BrowserSiteRule(kind: .exact, pattern: "*.example.com", mode: .chinese),
                     BrowserSiteRule(kind: .exact, pattern: "https://example.com/a", mode: .english)] {
            do { try first.setBrowserSites([docs, rule]); fatalError("无效规则被保存") }
            catch is PinyinDataError { }
        }
        let reopened = try PinyinLexicon(url: url, domainDatabaseURL: nil).browserRules()
        precondition(reopened.sites == reordered && reopened.addressBarMode == .english)
        precondition(reopened.mode(forHost: "docs.example.com") == .english)
        precondition(reopened.rule(forHost: "docs.example.com")?.domainIDs == [])
        try second.setBrowserAddressMode(nil)
        let cleared = try first.browserRules()
        precondition(cleared.addressBarMode == nil && cleared.sites == reordered)
        try first.setBrowserSites([], replacing: cleared.sites)
        let final = try second.browserRules()
        precondition(final.sites.isEmpty)
        print("浏览器地址栏及网站规则通过：整域名、正则、优先顺序、持久化、无效规则及多窗口更新。")
    }

    private static func checkMeltEnglish(engine: PinyinEngine, store: PinyinLexicon) throws {
        try store.setDictionary(.wanxiang)
        for (input, expected) in [("kuber", "Kubernetes"), ("config", "configuration"), ("GItH", "GitHub"),
                                  ("gith", "GitHub Pages"), ("sql", "SQL"), ("hel", "he'll")] {
            let words = engine.candidates(for: input, limit: 9)
            guard let index = words.firstIndex(of: expected) else { fatalError("\(input) 首屏缺少 \(expected)：\(words)") }
            precondition(Set(words).count == words.count && engine.select(index) == "")
        }
        let configuredSize = try store.candidatePageSize()
        for size in [configuredSize, 9] {
            try store.setCandidatePageSize(size)
            let shi = engine.candidates(for: "shi", limit: 90)
            precondition(shi.prefix(size).contains("是") && shi.prefix(size).allSatisfy { $0.unicodeScalars.allSatisfy { $0.properties.isIdeographic } },
                         "shi(\(size)) 首屏含非汉字或缺少「是」：\(Array(shi.prefix(size)))")
        }
        try store.setCandidatePageSize(configuredSize)
        precondition(engine.candidates(for: "xi'an", limit: 9).first == "西安")
        let raw = engine.candidates(for: "iPhone", limit: 9)
        precondition(raw.first == "iPhone" && raw.count > 1 && engine.maxLocalCandidateLength == 0)
        try store.setFuzzy("n/l", enabled: true)
        precondition(engine.candidates(for: "javasc", limit: 9).contains("JavaScript"))
        precondition(engine.candidates(for: "liunai", limit: 9).contains("牛奶"))
        try store.setFuzzy("n/l", enabled: false)
        let personal = try store.preview("专用Config\tconfig", syllables: [])
        try store.save(personal)
        precondition(engine.candidates(for: "config", limit: 9).first == "专用Config")
        print("万象英文前缀补全、大小写与短缩写、中文首屏、模糊音与个人词优先通过")
    }

    private static func checkPersonalArchive(at url: URL) throws {
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        try store.upsertPersonalWord(code: "xingqiao", term: "星桥", uses: 10)
        let before = try store.automaticBackups()
        try store.backupIfDue()
        let empty = try store.backups()
        precondition(!before && empty.isEmpty)
        let preview = try store.preview("星桥\txing qiao\n心桥\txin qiao\n心桥\txin qiao", syllables: ["xing", "qiao", "xin"])
        precondition(preview.unchanged.map(\.text) == ["星桥"] && preview.inFileDuplicates == 1)
        _ = try store.save(preview)
        let word = PinyinWord(text: "星桥", code: "xingqiao")
        try store.learn(word)
        try store.editCandidate(store.candidateRecord(word), .pin)
        let items = try store.managedWords()
        precondition(items.count == 2 && items[0].source == .manual && items[1].source == .file)
        precondition(items[0].lastUsed != nil && items[0].selections == 1 && items[0].pinned)
        try store.setAutomaticBackups(true)
        try store.backupIfDue()
        let files = try store.backups()
        precondition(files.count == 1)
        try store.adjustWeights(items.map(\.entry), by: -1)
        let adjusted = try store.managedWords()
        precondition(adjusted[0].weight == 10 && adjusted[0].selections == 1 && adjusted[1].weight == 0)
        try store.deletePersonalWord(code: "xinqiao", term: "心桥")
        try store.upsertPersonalWord(code: "shanchu", term: "删除")
        let restore = try store.restorePreview(files[0])
        precondition(restore.added == 1 && restore.updated == 1 && restore.removed == 1)
        try store.restore(restore)
        let restored = try store.managedWords()
        precondition(items == restored)
        do { try store.restore(restore); fatalError("过期预览不应覆盖词库") } catch is PinyinDataError {}
        let reader = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let reopened = try reader.managedWords()
        precondition(reopened == items)
        try reader.setAutomaticBackups(false)
        let total = try store.backups().count
        try store.backupIfDue(now: Date().addingTimeInterval(90000))
        let final = try store.backups().count
        precondition(total == final)
        print("个人词来源、独立使用次数、导入差异、批量调权、本机备份、恢复与过期预览保护通过。")
    }

    private static func checkDomainLookup(in directory: URL) throws {
        let file = directory.appendingPathComponent("terms.sqlite3")
        var db: OpaquePointer?
        precondition(sqlite3_open(file.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let schema = """
            CREATE TABLE domains(slug TEXT, title TEXT, entries INTEGER);
            INSERT INTO domains VALUES ('a','甲',3),('b','乙',2);
            CREATE TABLE terms(code TEXT, domain TEXT, term TEXT, reading TEXT, weight INTEGER,
                               PRIMARY KEY(code,domain,term,reading)) WITHOUT ROWID;
            INSERT INTO terms VALUES
                ('xian','b','先','xian',100), ('xian','a','西安','xi an',90),
                ('xian','b','西安','xi an',80), ('xian','a','锡安','xi an',70),
                ('xian','a','仙','xian',60),
                ('zzz','b','ZZZZ词','zzzz ci',50), ('zzzci','b','ZZZ词','zzz ci',40);
            """
        precondition(sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK)
        let store = try PinyinLexicon(url: directory.appendingPathComponent("lookup.sqlite3"), domainDatabaseURL: file)
        let a = store.availableDomains[0], b = store.availableDomains[1]
        let balanced = try store.domainTerms(enabled: [a, b], limit: 2)
        precondition(balanced == ["西安", "先"])
        let legacy = try store.domainLatinTerms(enabled: [b])
        precondition(Set(legacy) == ["ZZZZ", "ZZZ"])
        let index = """
            CREATE TABLE aime_names_v1(domain TEXT, name TEXT, ordinal INTEGER);
            INSERT INTO aime_names_v1 VALUES ('a','Acme',1),('b','Aime',2);
            """
        precondition(sqlite3_exec(db, index, nil, nil, nil) == SQLITE_OK)
        let built = try PinyinLexicon(url: store.databaseURL, domainDatabaseURL: file)
        let one = try built.domainLatinTerms(enabled: [a])
        let both = try built.domainLatinTerms(enabled: [a,b])
        precondition(sqlite3_exec(db, "UPDATE aime_names_v1 SET name='Updated' WHERE domain='a'", nil, nil, nil) == SQLITE_OK)
        let prior = try built.domainLatinTerms(enabled: [a])
        precondition(one == ["Acme"] && both == ["Acme","Aime"] && prior == one)
        built.trimCaches()
        let refreshed = try built.domainLatinTerms(enabled: [a])
        precondition(refreshed == ["Updated"])
        // The same statement must honor each new domain set. Filter disabled
        // and duplicate rows and invalid syllable boundaries before the limit.
        func check(_ code: String, _ domains: Set<PinyinDomain>, _ limit: Int, _ expected: [String]) throws {
            let rows = try store.domainWords(for: code, enabled: domains, limit: limit)
            precondition(rows == expected, "\(code) → \(rows)")
        }
        try check("xian", [a], 1, ["西安"])
        try check("xian", [b], 1, ["先"])
        try check("XI'AN", [a, b], 2, ["西安", "锡安"])
        try check("xian'", [a, b], 8, ["先", "西安", "锡安", "仙"])
        for bad in ["", "'xian", "xi''an", "x'ian", "xian''", "other"] {
            try check(bad, [a, b], 1, [])
        }
        try check("xian", [a], 3, ["西安", "锡安", "仙"])
        // No precompiled layout in this fixture. The malformed reading must
        // not slice beyond the input or hide the valid row in the same bucket.
        let short = try store.mixedMatches(in: "zzz", enabled: [b], syllables: [])
        let valid = try store.mixedMatches(in: "zzzci", enabled: [b], syllables: [])
        precondition(short.isEmpty && valid.map(\.text) == ["ZZZ词"])
    }

    private static func checkLatinNames(resources: URL, directory: URL, syllables: Set<String>) throws {
        let database = directory.appendingPathComponent("latin.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: database)
        let store = try PinyinLexicon(url: database, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
        let data = store.availableDomains.first { $0.rawValue == "data_engineering" }!
        let click = "clickhousechaxunhenman"
        _ = engine.candidates(for: click, limit: 9)
        precondition(engine.nameHints(for: click).isEmpty)
        try store.setDomain(data, enabled: true)
        _ = engine.candidates(for: click, limit: 9)
        precondition(engine.nameHints(for: click) == ["ClickHouse"])
        try store.setDomain(data, enabled: false)
        _ = engine.candidates(for: click, limit: 9)
        precondition(engine.nameHints(for: click).isEmpty)
        let profile = try store.preview("DevFlow\tdevflow\nAIME\taime\nClickHouse\tclickhouse\nK8s\tk ba s\nSecretName\tsecretname", syllables: syllables)
        precondition(profile.words.count == 5 && profile.invalidLines.isEmpty)
        try store.save(profile)
        for (keys, name, text) in [("bangwochakandevflow", "DevFlow", "帮我查看DevFlow"),
                                   ("aimeyouhuafangan", "AIME", "AIME优化方案"),
                                   (click, "ClickHouse", "ClickHouse查询很慢"),
                                   ("jianchak8sjiqun", "K8s", "检查K8s集群"),
                                   ("jiancha'k8s'jiqun", "K8s", "检查K8s集群"),
                                   ("jianchaDEVFLOW", "DEVFLOW", "检查DEVFLOW")] {
            let words = engine.candidates(for: keys, limit: 9)
            precondition(words.first == text && engine.select(0) == "", "\(keys) → \(words)")
            precondition(engine.nameHints(for: keys) == [name])
            precondition(engine.sentenceSegments(keys).filter(\.literal).map(\.text) == [name])
        }
        let line = engine.candidates(for: "jianchak8sjiqun", limit: 9)
        guard let part = line.firstIndex(of: "检查K8s") else { fatalError("缺少专名分段候选") }
        precondition(engine.select(part) == "jiqun")
        precondition(engine.acceptsNameDigit("8", after: "jianchak"))
        for bad in ["k", "nihao", "jiancha", "xxxk", "jianchak8s"] {
            precondition(!engine.acceptsNameDigit("8", after: bad))
        }
        for bad in ["dev'flow", "xxxdevflow", "devflowxyz", "woaimeiguo"] {
            precondition(engine.nameHints(for: bad).isEmpty, "误匹配 \(bad)")
        }
        precondition(engine.nameHints(for: "jianchadevfloWheaimeheclickhousehek8s") == ["devfloW", "AIME", "ClickHouse"])
        _ = try store.batchRemovePersonalWords([("DevFlow", nil)])
        precondition(engine.nameHints(for: "bangwochakandevflow").isEmpty)
        let ambiguous = try store.preview("AIS\tais\nIDE\tide\nAI的\tai de\nAI上海\tai shang hai", syllables: syllables)
        precondition(ambiguous.words.count == 4)
        try store.save(ambiguous)
        for (keys, expected) in [("aishang", "爱上"), ("woaideren", "我爱的人"), ("aidehua", "爱的话")] {
            let words = engine.candidates(for: keys, limit: 9)
            precondition(words.first == expected && engine.nameHints(for: keys).isEmpty, "\(keys) → \(words)")
        }
        precondition(engine.candidates(for: "aide", limit: 9).first == "AI的")
        precondition(engine.candidates(for: "aidehua", limit: 1) == ["爱的话"])
        let parts = engine.candidates(for: "aidehua", limit: 9)
        guard let prefix = parts.firstIndex(of: "AI的") else { fatalError("个人混输分段丢失：\(parts)") }
        precondition(parts.contains("AI的花") && engine.select(prefix) == "hua")
        print("连续拼音专名、数字缩写、原始大小写、分段和启用词库切换通过")
    }

    private static func checkMixedRanking(resources: URL, directory: URL) throws {
        let database = directory.appendingPathComponent("mixed-ranking.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: database)
        let store = engine.lexicon!
        try store.setNeuralRerankEnabled(false)
        for domain in store.availableDomains { try store.setDomain(domain, enabled: true) }
        let table = try String(contentsOf: resources.appendingPathComponent("typo-words.tsv"), encoding: .utf8)
        let rows = table.split(separator: "\n")
        precondition(!rows.isEmpty && !store.availableDomains.isEmpty)
        for row in rows {
            let keys = String(row.prefix { $0 != "\t" })
            let words = engine.menu(for: keys, context: "").words
            precondition(words.first?.unicodeScalars.allSatisfy(\.properties.isIdeographic) == true
                         && engine.remainder(after: 0) == "" && engine.nameHints(for: keys).isEmpty,
                         "专业词库干扰高频拼音：\(keys) → \(words.prefix(5))")
        }
        print("启用全部专业词库后，\(rows.count) 条高频拼音均保留完整中文首选。")
    }

    private static func checkDomains(engine: PinyinEngine, store: PinyinLexicon, syllables: Set<String>) throws {
        let catalog = Dictionary(uniqueKeysWithValues: store.availableDomains.map { ($0.rawValue, $0) })
        let examples = [("medical", "gaomeixuezheng", "高镁血症"), ("finance", "canyujiazhi", "残余价值"),
                        ("technology", "httpzhuangtaima", "HTTP状态码")]
        let initial = try store.candidateSettings()
        precondition(initial.domains.isEmpty && catalog.count > 30)
        let finance = catalog["finance"]!, medical = catalog["medical"]!
        let base = engine.candidates(for: "gaomeixuezheng", limit: 9)
        try store.setDomain(finance, enabled: true)
        precondition(engine.currentSettings?.domains == [finance])
        engine.lexicon?.domainOverrides = .init(app: ["medical"], site: ["missing"])
        precondition(engine.currentSettings?.domains == [medical])
        precondition(engine.candidates(for: "gaomeixuezheng", limit: 9).first == "高镁血症")
        engine.lexicon?.domainOverrides = .init(app: ["medical"], site: [])
        precondition(engine.currentSettings?.domains == [])
        precondition(engine.candidates(for: "gaomeixuezheng", limit: 9) == base)
        engine.lexicon?.domainOverrides = .init(app: [], site: ["medical", "finance", "missing"])
        precondition(engine.currentSettings?.domains == [medical, finance])
        engine.lexicon?.domainOverrides = .init(app: ["missing"])
        precondition(engine.currentSettings?.domains == [finance])
        engine.lexicon?.domainOverrides = .init()
        precondition(engine.currentSettings?.domains == [finance])
        try store.setDomain(finance, enabled: false)
        let medicine = try store.domainWords(for: "ajiatuoyao", enabled: [catalog["pharmaceuticals"]!], limit: 9)
        let chemistry = try store.domainWords(for: "gamaanjidingsuan", enabled: [catalog["chemistry"]!], limit: 9)
        let mathematics = try store.domainWords(for: "niqiu", enabled: [catalog["mathematics"]!], limit: 9)
        precondition(medicine.contains("阿伽陀药"))
        precondition(chemistry.contains("伽马氨基丁酸") && !chemistry.contains("伽玛氨基丁酸"))
        precondition(!mathematics.contains("拟球"))
        for dictionary in PinyinDictionary.allCases {
            try store.setDictionary(dictionary)
            for (slug, spelling, term) in examples {
                let base = engine.candidates(for: spelling, limit: 9)
                let domain = catalog[slug]!
                try store.setDomain(domain, enabled: true)
                let words = engine.candidates(for: spelling, limit: 9)
                precondition(words.first == term && words.filter { $0 == term }.count == 1 && engine.select(0) == "")
                try store.setDomain(domain, enabled: false)
                precondition(engine.candidates(for: spelling, limit: 9) == base)
            }
        }
        for (slug, spelling, homophone) in [("mathematics", "kaifang", "开方"), ("religion", "shijie", "十戒"),
                                            ("species", "yaokongqi", "钥孔䗩"), ("education", "wanxingtiankong", "完型填空")] {
            let first = engine.candidates(for: spelling, limit: 9).first
            try store.setDomain(catalog[slug]!, enabled: true)
            let words = engine.candidates(for: spelling, limit: 9)
            precondition(words.first == first && words.contains(homophone))
        }
        for slug in ["technology", "cloud_native", "mixed_terms"] { try store.setDomain(catalog[slug]!, enabled: true) }
        for keyCount in 3...7 {
            let keys = String("aishang".prefix(keyCount))
            let page = engine.menu(for: keys, context: "").words
            precondition(page.first?.unicodeScalars.allSatisfy(\.properties.isIdeographic) == true, "\(keys) → \(page)")
        }
        let readings = engine.candidates(for: "aishang", limit: 9)
        precondition(readings.prefix(2).elementsEqual(["爱上", "哀伤"]), "\(readings)")
        for (keys, expected) in [("aishang", "爱上"), ("wo'aishangni", "我爱上你"), ("qinaide", "亲爱的"),
                                 ("aide", "爱的"), ("nimen", "你们"), ("bugou", "不够"), ("haokan", "好看"),
                                 ("gaibugai", "该不该"), ("baiduyixia", "百度一下"), ("baiduditu", "百度地图"),
                                 ("wojuedehaokan", "我觉得好看"), ("woxiangdonghuapian", "我想动画片")] {
            precondition(engine.candidates(for: keys, limit: 1) == [expected], keys)
            let page = engine.menu(for: keys, context: "").words
            precondition(page.first == expected && engine.remainder(after: 0) == "", "\(keys) → \(page)")
            precondition(engine.nameHints(for: keys).isEmpty && !engine.sentenceSegments(keys).contains(where: \.literal), keys)
            let expanded = engine.menu(for: keys, context: "", expanding: true).words
            precondition(expanded.prefix(5) == page.prefix(5) && engine.select(0) == "", keys)
        }
        let map = engine.candidates(for: "baiduditu", limit: 9)
        guard let alternate = map.firstIndex(of: "Baidu地图") else { fatalError("混输备选丢失：\(map)") }
        precondition(alternate > 0 && engine.select(alternate) == "")
        for (keys, expected) in [("AIde", "AI的"), ("AIshurufa", "AI输入法"), ("AIshengcheng", "AI生成"),
                                 ("AIshuru'fa", "AI输入法"), ("AIshuruAPI", "AI输入API"), ("Aishurufa", "Ai输入法"),
                                 ("AISshebei", "AIS设备"), ("apijiekou", "API接口"), ("redishuancun", "Redis缓存"),
                                 ("chakanredishuancun", "查看Redis缓存"), ("chakanapijiekou", "查看API接口")] {
            let words = engine.candidates(for: keys, limit: 9)
            precondition(words.first == expected && engine.select(0) == "", "\(keys) → \(words)")
        }
        precondition(engine.nameHints(for: "chakanredishuancun") == ["Redis"])
        precondition(engine.sentenceSegments("AIshurufa").filter(\.literal).map(\.text) == ["AI"])
        let learnedPrefix = engine.candidates(for: "ceshi", limit: 1).first!
        for (spelling, term) in [("HTTPzhuangtaima", "HTTP状态码"), ("iosyingyongkaifa", "iOS应用开发"),
                                 ("chakanhttpzhuangtaima", "查看HTTP状态码"), ("chakanHTTPzhuangtaima", "查看HTTP状态码"),
                                 ("chakanKubernetesjiqun", "查看Kubernetes集群"), ("Redis'huancun", "Redis缓存"),
                                 ("wugwangluo", "5G网络"), ("chakanwifimima", "查看Wi-Fi密码"),
                                 ("ceshiwugwangluo", learnedPrefix + "5G网络")] {
            let words = engine.candidates(for: spelling, limit: 9)
            guard let index = words.firstIndex(of: term) else { fatalError("\(spelling) 缺少 \(term)：\(words)") }
            precondition(engine.remainder(after: index) == "" && engine.select(index) == "")
        }
        let sentence = engine.candidates(for: "chakanHTTPzhuangtaimawendang", limit: 90)
        precondition(sentence.contains("查看HTTP状态码文档"))
        guard let part = sentence.firstIndex(of: "查看HTTP状态码") else { fatalError("缺少混输前缀候选") }
        precondition(engine.select(part) == "wendang")
        let tech: Set<PinyinDomain> = [catalog["technology"]!]
        let validBoundary = try store.domainWords(for: "http'zhuangtaima", enabled: tech, limit: 9)
        let wrongBoundary = try store.domainWords(for: "htt'pzhuangtaima", enabled: tech, limit: 9)
        precondition(validBoundary.contains("HTTP状态码") && !wrongBoundary.contains("HTTP状态码"))
        let personal = try store.preview("OpenAI接口\tOpenAI jie kou\n自用HTTP状态码\thttp zhuang tai ma", syllables: syllables)
        let bad = try store.preview("OpenAI接口\tbogus jie kou", syllables: syllables)
        precondition(personal.words.count == 2 && personal.invalidLines.isEmpty && bad.invalidLines == [1])
        try store.save(personal)
        for (spelling, term) in [("openaijiekou", "OpenAI接口"), ("OpenAIjiekou", "OpenAI接口"),
                                 ("HTTPzhuangtaima", "自用HTTP状态码")] {
            let words = engine.candidates(for: spelling, limit: 9)
            precondition(words.first == term && engine.select(0) == "", "个人混输词未优先：\(words)")
        }
        print("\(catalog.count) 组可选词库、跨基础词库开关、专业词和个人词中英混输、分段提交通过")
    }

    private static func checkNeuralReranker(resources: URL, syllables: Set<Substring>) {
        guard let reranker = NeuralReranker.shared(resources: resources) else { fatalError("VimeML 模型加载失败") }
        // The same text competes under different readings and with no spelling evidence.
        let pair = ["输入方法", "输入法"]
        func scores(_ keys: String) -> [Float] {
            reranker.score(context: "", spelling: keys, syllables: syllables, candidates: pair) ?? []
        }
        let plain = scores(""), long = scores("shurufangfa"), short = scores("shurufa")
        precondition(long.count == 2 && short.count == 2 && long[0] > long[1] && short[1] > short[0])
        precondition(plain.count == 2 && plain != short && scores("") == plain && scores("shurufangfa") == long)
        // Check the preferred homophone before applying Rime's rank prior.
        for (context, spelling, candidates) in [
            ("今天天气很好，我们去公园", "sanbu", ["散步", "散布", "三部"]),
            ("", "nihao", ["你好", "拟好", "泥好"]),
            ("他说下班以后", "huij", ["回家", "会家", "回加"])
        ] {
            guard let scores = reranker.score(context: context, spelling: spelling, syllables: syllables, candidates: candidates)
            else { fatalError("VimeML 模型推理失败：\(spelling)") }
            precondition(scores.count == candidates.count && scores.allSatisfy(\.isFinite)
                         && scores.dropFirst().allSatisfy { $0 < scores[0] }, "VimeML 选词异常：\(scores)")
        }
    }

    private static func checkDictionarySwitch(engine: PinyinEngine, otherEngine: PinyinEngine, store: PinyinLexicon,
                                              directory: URL) throws {
        func learn(_ word: String, in engine: PinyinEngine) {
            let words = engine.candidates(for: "ceshi", limit: 9)
            guard let index = words.firstIndex(of: word) else { fatalError("ceshi 缺少用于验证调频的 \(word)") }
            precondition(engine.select(index) == "" && engine.candidates(for: "ceshi", limit: 9).first == word,
                         "未保留 ceshi 的选择频率")
        }

        for group in ["c/ch", "in/ing", "n/l"] { try store.setFuzzy(group, enabled: false) }
        try store.setFuzzyNaturalRank(false)

        // B1: Offline Wanxiang grammar model disambiguates full sentences.
        for (input, expected) in [
            ("gaitianzailiao", "改天再聊"),
            ("zheyangzuoyoumeiyouwenti", "这样做有没有问题"),
            ("womenjinliangbuyaochuxianbuzhunquedexinxi", "我们尽量不要出现不准确的信息"),
            ("tapaodehenkuai", "他跑得很快")
        ] {
            let words = engine.candidates(for: input, limit: 9)
            precondition(words.first == expected, "离线语法模型首选不符：\(input) -> \(words)")
        }

        // B3: Typo-correction spelling algebra fixes common transposed keystrokes.
        for (typo, expected) in [("wie", "为"), ("jui", "就"), ("bign", "并"), ("qign", "请"), ("shiu", "水"), ("yuo", "有"), ("zih", "只")] {
            let words = engine.candidates(for: typo, limit: 9)
            precondition(words.contains(expected), "手滑纠错缺少 \(typo) → \(expected)：\(words)")
        }

        // B4: Fuzzy natural ranking toggle allows frequent fuzzy words/sentences to rank #1.
        try store.setFuzzy("in/ing", enabled: true)
        precondition(engine.candidates(for: "jingliang", limit: 9).first == "精良", "默认应保留精确全拼首项")
        try store.setFuzzyNaturalRank(true)
        precondition(engine.candidates(for: "jingliang", limit: 9).first == "尽量", "开启高频模糊词置顶后尽量应排首项")
        precondition(engine.candidates(for: "jingliangbuyao", limit: 9).first == "尽量不要", "开启高频模糊词置顶后尽量不要应排首项")
        try store.setFuzzyNaturalRank(false)
        try store.setFuzzy("in/ing", enabled: false)

        let saved = try PinyinLexicon(url: directory.appendingPathComponent("settings.sqlite3")).selectedDictionary()
        precondition(saved == .wanxiang, "重新打开 SQLite 后应默认使用万象方案")
        try store.setFuzzy("n/l", enabled: true)
        for opened in [engine, otherEngine] {
            precondition(opened.candidates(for: "liunai", limit: 9).contains("牛奶"), "万象未沿用 n/l 设置")
        }
        try store.setFuzzy("n/l", enabled: false)
        precondition(!engine.candidates(for: "liunai", limit: 90).contains("牛奶"))
        learn("侧视", in: engine)
        let personal = "xingqiaojihua"
        precondition(Array(engine.candidates(for: personal, limit: 9).prefix(2)) == ["兴侨计划", "星桥计划"],
                     "丢失了个人词库或其学习顺序")
        for _ in 0..<2 {
            let words = engine.candidates(for: personal, limit: 9)
            guard let i = words.firstIndex(of: "星桥计划") else { fatalError("缺少已导入个人词") }
            precondition(engine.select(i) == "")
        }
        precondition(otherEngine.candidates(for: personal, limit: 9).first == "星桥计划", "未共享个人词频")
        precondition(engine.candidates(for: "ceshi", limit: 9).first == "侧视", "丢失了 Rime 调频")

        // Neural context reranker (VimeML zh-v2 800M Q8): disambiguates homophones using preceding context,
        // keeps personal words pinned, and respects its settings toggle.
        for (ctx, input, expected) in [
            ("请检查数学", "gongshi", "公式"),
            ("请核对学校", "gongshi", "公示"),
            ("今天天气很好，我们去公园", "sanbu", "散步"),
            ("她刚走进办公室，", "tashuo", "她说"),
            ("他刚走进办公室，", "tashuo", "他说"),
        ] {
            let ranked = engine.candidates(for: input, limit: 9, context: ctx)
            precondition(ranked.first == expected, "神经重排上下文消歧失败：[\(ctx)] + \(input) -> \(ranked)")
            precondition(engine.select(0) == "", "神经重排后 Rime 候选索引错位：\(input)")
        }
        precondition(engine.candidates(for: personal, limit: 9, context: "明天继续推进").first == "星桥计划",
                     "神经重排不应覆盖个人词优先")
        // 大 is normally beyond the Chinese slots left after inserting English completions.
        let short = engine.menu(for: "d", context: "这是一栋").words
        precondition(short.first == "大" && short.contains { $0.count > 1 && $0.first?.isASCII == true })
        let expanded = engine.menu(for: "d", context: "这是一栋", expanding: true).words
        precondition(expanded.prefix(short.count).elementsEqual(short) && engine.select(0) == "")
        // Fuzzy groups (natural rank off) list most candidates from the fuzzy session; exact readings still rerank.
        try store.setFuzzy("s/sh", enabled: true)
        try store.setFuzzy("an/ang", enabled: true)
        for (ctx, input, expected) in [("请检查数学", "gongshi", "公式"), ("请核对学校", "gongshi", "公示"),
                                       ("今天天气很好，我们去公园", "sanbu", "散步")] {
            let ranked = engine.candidates(for: input, limit: 9, context: ctx)
            precondition(ranked.first == expected, "开启模糊音后神经重排失效：[\(ctx)] + \(input) -> \(ranked)")
            if input == "gongshi" {
                // 公司 (gong si) only matches through s/sh: it proves the fuzzy list is in use and must not be promoted.
                precondition(ranked.contains("公司") && ranked.firstIndex(of: "公司")! > ranked.firstIndex(of: expected)!,
                             "模糊音读法被重排提前或未走模糊音路径：\(ranked)")
            }
            precondition(engine.select(0) == "", "模糊音下神经重排后候选索引错位：\(input)")
        }
        try store.setFuzzy("s/sh", enabled: false)
        try store.setFuzzy("an/ang", enabled: false)
        try store.setNeuralRerankEnabled(false)
        let plainA = engine.candidates(for: "gongshi", limit: 9, context: "请检查数学")
        let plainB = engine.candidates(for: "gongshi", limit: 9, context: "请核对学校")
        precondition(plainA == plainB, "关闭神经重排后不应再按上下文改序")
        try store.setNeuralRerankEnabled(true)
        print("VimeML 上下文神经重排、防冲突门控与个人词保护通过")
    }

    private static func checkFuzzyGroups(_ engine: PinyinEngine, store: PinyinLexicon) throws {
        typealias Example = (input: String, word: String)
        let examples: [(group: String, enabled: [Example], excluded: [Example])] = [
            ("n/l", [("liunai", "牛奶"), ("nixiang", "理想")], [("nindao", "领导")]),
            ("f/h", [("heiji", "飞机"), ("feise", "黑色")], [("feijia", "回家")]),
            ("f/hu", [("feijia", "回家"), ("huiji", "飞机"), ("fengse", "红色"), ("huanwan", "饭碗")], [("heiji", "飞机")]),
            ("an/ang", [("banmang", "帮忙"), ("shangdong", "山东")], [("liangxi", "联系"), ("guangxi", "关系")]),
            ("en/eng", [("shenri", "生日"), ("shengti", "身体")], [("xingwen", "新闻")]),
            ("in/ing", [("xinqi", "星期"), ("xingwen", "新闻")], [("shenri", "生日"), ("nindao", "领导")]),
            ("ian/iang", [("lianxiang", "亮相"), ("liangxi", "联系")], [("banmang", "帮忙"), ("guangxi", "关系")]),
            ("uan/uang", [("guanchang", "广场"), ("guangxi", "关系")], [("banmang", "帮忙"), ("liangxi", "联系")])
        ]
        for example in examples {
            let exact = example.enabled.map { input, word in
                let words = engine.candidates(for: input, limit: 90)
                precondition(!words.contains(word), "未开启 \(example.group) 时 \(input) 出现了 \(word)")
                return words.first
            }
            try store.setFuzzy(example.group, enabled: true)
            for ((input, word), first) in zip(example.enabled, exact) {
                let words = engine.candidates(for: input, limit: 9)
                guard let index = words.firstIndex(of: word) else { fatalError("\(example.group)：\(input) 首屏缺少 \(word)，候选 \(words)") }
                precondition(first != nil && words.first == first, "\(example.group)：\(input) 的精确首选被替换")
                precondition(engine.remainder(after: index) == "", "\(word) 未覆盖完整拼写 \(input)")
            }
            for (input, word) in example.excluded {
                precondition(!engine.candidates(for: input, limit: 90).contains(word), "只开 \(example.group) 时 \(input) 不应出现 \(word)")
            }
            try store.setFuzzy(example.group, enabled: false)
            let first = example.enabled[0]
            precondition(!engine.candidates(for: first.input, limit: 90).contains(first.word), "关闭 \(example.group) 后未恢复")
        }
        try store.setFuzzy("f/h", enabled: true)
        let converted = engine.candidates(for: "fuiguo", limit: 9)
        precondition(converted.first == "回国" && engine.remainder(after: 0) == "", "完整模糊拼音应首选回国：\(converted)")
        guard let original = converted.firstIndex(of: "fuiguo") else { fatalError("缺少原始拼写 fuiguo") }
        precondition(engine.select(original) == "")
        precondition(engine.candidates(for: "review", limit: 9).first == "review", "英文 review 应保持原样首选")
        try store.setFuzzy("f/h", enabled: false)
        try store.setFuzzy("n/l", enabled: true)
        try store.setFuzzy("in/ing", enabled: true)
        precondition(engine.candidates(for: "nindao", limit: 9).contains("领导"), "两组模糊音没有作用于同一音节")
        let partial = engine.candidates(for: "nindaogonneng", limit: 9)
        guard let index = partial.firstIndex(of: "领导") else { fatalError("缺少按模糊音得到的前缀候选：\(partial)") }
        precondition(engine.remainder(after: index) == "gonneng" && engine.select(index) == "gonneng",
                     "选择模糊音前缀更改了末尾的原始拼写")
    }

    #if AIME_CORE_CHECK
    private static func checkPersonalAbbreviations(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("abbreviations.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let store = engine.lexicon!
        let other = try PinyinLexicon(url: path, domainDatabaseURL: nil)
        // Each synthetic term must have four ideographs to qualify for the same four initials.
        let code = "qiaodanzhishi"
        let words = (0..<40).map { PinyinWord(text: "乔丹之" + String(UnicodeScalar(0x4e00 + $0)!), code: code) }
        _ = try store.batchImportPersonalWords(words.map { ($0.text, $0.code, 0) })
        let terms = Set(words.map(\.text) + ["异常旧码", "Q丹之石"])
        func expect(_ input: String, _ indices: [Int]) {
            let menu = engine.candidates(for: input, limit: 36)
            let hits = menu.filter { terms.contains($0) }
            precondition(hits == indices.map { words[$0].text }, "\(input) 简拼排序错误 \(hits)")
        }
        expect("qdzs", [0, 1, 2])
        try store.learn(words[39])
        expect("qdzs", [39, 0, 1])
        expect("qiao'd'z's", [39, 0, 1])
        try store.setScheme(.flypy)
        expect("q'd'v'u", [39, 0, 1])
        expect("qdzs", [])
        try store.setScheme(.quanpin)
        expect("qdzs", [39, 0, 1])
        try other.deletePersonalWord(code: code, term: words[39].text)
        expect("qiaodzs", [0, 1, 2])

        // Both xihuanqdzs and qdzs match. The longer tail wins even if a shorter one is more frequent.
        try other.learn(words[3])
        let longer = PinyinWord(text: "喜幻乔丹之石", code: "xihuanqiaodanzhishi")
        try other.upsertPersonalWord(code: longer.code, term: longer.text)
        let sentence = engine.candidates(for: "woxihuanqdzs", limit: 36)
        guard let selected = sentence.firstIndex(of: "我" + longer.text) else {
            fatalError("未匹配最长简拼尾词 \(sentence)")
        }
        precondition(!sentence.contains("我喜欢" + words[3].text))
        precondition(engine.remainder(after: selected) == "" && engine.select(selected) == "")
        let used = try other.personalWords().filter { $0.uses > 0 }
        precondition(used.count == 2 && used.allSatisfy { $0.uses == 1 })
        precondition(Set(used.map(\.term)) == [longer.text, words[3].text], "选句只能调频实际命中的尾词")

        // Old databases can contain invalid readings or terms with Latin text.
        _ = try other.batchImportPersonalWords([("异常旧码", "qiaod2星shi", 500), ("Q丹之石", code, 500)])
        expect("qdzs", [3, 0, 1])
        let counts = AbbreviationAudit.counts
        precondition(counts["lookup", default: 0] > 0 && counts["build", default: 0] > 0
                     && counts["failed", default: 0] == 0, "简拼原生路径未通过 \(counts)")
        print("个人词简拼、跨方案调频、最长尾词选择及跨连接重载通过。")
    }
    #endif

    private static func checkPersonalLexiconManagement(resources: URL, directory: URL) throws {
        let path = directory.appendingPathComponent("personal-manage.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: path)
        let store = engine.lexicon!
        try store.setDictionary(.wanxiang)
        try store.setFuzzy("z/zh", enabled: true)
        try store.setFuzzy("s/sh", enabled: true)
        try store.setFuzzy("an/ang", enabled: true)

        try store.upsertPersonalWord(code: "qiao dan zhi shi", term: "乔丹之石", uses: 0)
        try store.upsertPersonalWord(code: "qiaodanzhishi", term: "乔丹之石备用", uses: 0)
        let exact = engine.candidates(for: "qiaodanzhishi", limit: 9)
        precondition(exact.first == "乔丹之石", "精确个人词未排首项：\(exact)")
        precondition(engine.select(0) == "")
        let afterSelect = try store.personalWords(matching: "乔丹之石")
        precondition(afterSelect.first(where: { $0.term == "乔丹之石" })?.uses == 1, "选中个人词后未累计使用次数")

        // Raising the competing personal word's uses reorders it ahead of the first one.
        try store.upsertPersonalWord(code: "qiaodanzhishi", term: "乔丹之石备用", uses: 5)
        precondition(engine.candidates(for: "qiaodanzhishi", limit: 9).first == "乔丹之石备用", "提高个人词权重后未排首项")
        try store.deletePersonalWord(code: "qiaodanzhishi", term: "乔丹之石备用")

        // Fuzzy variants match the saved personal phrase.
        for fuzzy in ["qiaodanzishi", "qiaodanzhisi", "qiaodangzhishi"] {
            let words = engine.candidates(for: fuzzy, limit: 9)
            guard let index = words.firstIndex(of: "乔丹之石") else {
                fatalError("模糊音输入 \(fuzzy) 缺少个人词 乔丹之石：\(words)")
            }
            precondition(engine.remainder(after: index) == "" && engine.select(index) == "")
        }

        // Unfinished readings and syllable abbreviations reach personal words; most of the reading typed leads.
        try store.upsertPersonalWord(code: "aisaixiya", term: "艾赛西亚", uses: 0)
        for (input, word, maxIndex) in [("qiaodanzhi", "乔丹之石", 0), ("qiaodanz", "乔丹之石", 1), ("qiaodanzi", "乔丹之石", 1),
                                        ("qiaodan", "乔丹之石", 1), ("qdzs", "乔丹之石", 2), ("qiaodzs", "乔丹之石", 2),
                                        ("aisaixi", "艾赛西亚", 0), ("aisai", "艾赛西亚", 1), ("aisxy", "艾赛西亚", 1)] {
            let words = engine.candidates(for: input, limit: 9)
            guard let index = words.firstIndex(of: word), index <= maxIndex else {
                fatalError("\(input) 应在前 \(maxIndex + 1) 项给出个人词 \(word)：\(words)")
            }
            precondition(engine.remainder(after: index) == "", "\(input) 补全个人词后不应残留拼音")
        }
        let completed = engine.candidates(for: "aisxy", limit: 9)
        precondition(engine.select(completed.firstIndex(of: "艾赛西亚")!) == "")
        let completedUses = try store.personalWords(matching: "艾赛西亚").first?.uses
        precondition(completedUses == 1, "选中补全的个人词后应累计使用次数")
        for (input, first) in [("nihao", "你好"), ("zhongguo", "中国")] {
            let words = engine.candidates(for: input, limit: 9)
            precondition(words.first == first, "个人词补全不应抢占普通输入 \(input)：\(words)")
        }

        // The end of a sentence completes or abbreviates a personal word after a head Rime converts in full.
        for (input, maxIndex) in [("woxihuanqiaodanzh", 0), ("woxihuanqiaodanzhishi", 0), ("woxihuanqdzs", 2),
                                  ("woxihuanqiao'd'z's", 2)] {
            let words = engine.candidates(for: input, limit: 9)
            guard let index = words.firstIndex(of: "我喜欢乔丹之石"), index <= maxIndex else {
                fatalError("\(input) 应在前 \(maxIndex + 1) 项给出「我喜欢乔丹之石」：\(words)")
            }
            precondition(engine.remainder(after: index) == "", "\(input) 句尾补全后不应残留拼音")
        }
        let usesBeforeSentence = try store.personalWords(matching: "乔丹之石").first { $0.term == "乔丹之石" }?.uses ?? -1
        let sentence = engine.candidates(for: "woxihuanqiaodanzh", limit: 9)
        precondition(engine.select(sentence.firstIndex(of: "我喜欢乔丹之石")!) == "")
        let usesAfterSentence = try store.personalWords(matching: "乔丹之石").first { $0.term == "乔丹之石" }?.uses ?? -1
        precondition(usesAfterSentence == usesBeforeSentence + 1, "选中句尾补全应累计个人词使用次数")
        let mixedInput = "nihaoAPIqiaodanzhi"
        let mixed = engine.candidates(for: mixedInput, limit: 9)
        guard let mixedIndex = mixed.firstIndex(of: "你好API乔丹之石") else { fatalError("混输尾词丢失 \(mixed)") }
        precondition(mixed.contains(mixedInput) && engine.remainder(after: mixedIndex) == "" && engine.select(mixedIndex) == "")

        // Choosing a personal word updates the loaded index in place; the order must match a fresh load.
        try store.upsertPersonalWord(code: "jiayi", term: "甲乙", uses: 0)
        try store.upsertPersonalWord(code: "jiayi", term: "佳艺", uses: 0)
        precondition(engine.candidates(for: "jiayi", limit: 9).prefix(2).elementsEqual(["甲乙", "佳艺"]))
        for _ in 0..<2 {
            let words = engine.candidates(for: "jiayi", limit: 9)
            precondition(engine.select(words.firstIndex(of: "佳艺")!) == "")
        }
        let reordered = engine.candidates(for: "jiayi", limit: 9)
        let reloaded = try PinyinLexicon(url: path).words(for: "jiayi", limit: 2)
        precondition(reordered.first == "佳艺" && reloaded == ["佳艺", "甲乙"],
                     "选词后原地更新的排序应与重新载入一致：\(reordered.prefix(2)) / \(reloaded)")

        // Prediction continues a personal word that the text just typed begins.
        let continuations = try store.personalContinuations(after: "我喜欢乔丹", limit: 2)
        let noContinuation = try store.personalContinuations(after: "我喜欢", limit: 2)
        precondition(continuations.contains("之石") && noContinuation.isEmpty,
                     "个人词续写预测：\(continuations) / \(noContinuation)")

        // Longer sentences compose personal phrase + Rime tail and also expose prefix selection.
        for (input, rest, tail) in [("qiaodanzhishizhenhao", "zhenhao", "真好"),
                                    ("qiaodanzhishixi'an", "xi'an", "西安"),
                                    ("qiao'danzishi'xi'an", "xi'an", "西安"),
                                    ("qiaodangzhishi'xi'an", "xi'an", "西安")] {
            let sentence = engine.candidates(for: input, limit: 9)
            precondition(sentence.contains("乔丹之石" + tail), "\(input) 未组合个人词与后续拼音：\(sentence)")
            guard let prefixIndex = sentence.firstIndex(of: "乔丹之石") else {
                fatalError("\(input) 缺少个人词前缀候选：\(sentence)")
            }
            precondition(engine.remainder(after: prefixIndex) == rest && engine.select(prefixIndex) == rest,
                         "\(input) 分段后应保留原始拼写 \(rest)")
        }

        // Pending word listing, promotion, deletion, rename/update, and TSV export.
        engine.recordConfirmedWord(spelling: "anheihe", text: "暗黑核")
        let pending = try store.pendingWords(matching: "anhei")
        precondition(pending.count == 1 && pending[0].term == "暗黑核" && pending[0].confirmations == 1)
        try store.promotePendingWord(code: "anheihe", term: "暗黑核")
        let remainingAnhei = try store.pendingWords(matching: "anhei")
        precondition(remainingAnhei.isEmpty)
        precondition(engine.candidates(for: "anheihe", limit: 5).first == "暗黑核")

        engine.recordConfirmedWord(spelling: "linshici", text: "临时词")
        try store.deletePendingWord(code: "linshici", term: "临时词")
        let remainingLinshi = try store.pendingWords(matching: "linshi")
        precondition(remainingLinshi.isEmpty)

        let existing = try store.personalWords(matching: "暗黑核")[0]
        try store.upsertPersonalWord(code: "anheihewang", term: "暗黑核网", uses: 4, replacing: existing)
        let oldCodeWords = try store.words(for: "anheihe", limit: 5)
        let newCodeWords = try store.words(for: "anheihewang", limit: 5)
        precondition(oldCodeWords.isEmpty)
        precondition(newCodeWords == ["暗黑核网"])

        let tsv = try store.exportPersonalWordsTSV()
        precondition(tsv.contains("乔丹之石\tqiaodanzhishi") && tsv.contains("暗黑核网\tanheihewang"))

        // Exported TSV (unspaced codes) and mixed English+Chinese unspaced codes must re-import cleanly.
        let syllables = Set(try String(contentsOf: resources.appendingPathComponent("syllables.txt"), encoding: .utf8)
            .split(separator: "\n").map(String.init))
        let reimportDB = directory.appendingPathComponent("reimport.sqlite3")
        let reimportStore = try PinyinLexicon(url: reimportDB)
        let roundTrip = try reimportStore.preview(tsv + "OpenAI接口\topenaijiekou\n", syllables: syllables)
        precondition(roundTrip.invalidLines.isEmpty && roundTrip.words.count >= 3,
                     "导出的连写拼音 TSV 应能无错重新导入，无效行：\(roundTrip.invalidLines)")
        let roundTripSaved = try reimportStore.save(roundTrip)
        precondition(roundTripSaved == roundTrip.words.count)
        let invalidUnspaced = try reimportStore.preview("坏词\tbogus\n", syllables: syllables)
        precondition(invalidUnspaced.invalidLines == [1], "非法连写编码仍应判为无效行")

        // Verify f/hu canonicalization and simultaneous f/h + f/hu matching.
        let fhuMask = 1 << PinyinLexicon.groups.firstIndex(of: "f/hu")!
        let fhMask = 1 << PinyinLexicon.groups.firstIndex(of: "f/h")!
        for (a, b) in [("hu", "fu"), ("hong", "feng"), ("hui", "fei"), ("hunli", "fenli"),
                       ("huan", "fan"), ("huo", "fo"), ("huni", "funi")] {
            precondition(PinyinLexicon.fuzzyCanonical(a, mask: fhuMask) == PinyinLexicon.fuzzyCanonical(b, mask: fhuMask),
                         "f/hu 规范化未对齐：\(a) vs \(b)")
        }
        precondition(PinyinLexicon.fuzzyCanonical("han", mask: fhuMask) != PinyinLexicon.fuzzyCanonical("fan", mask: fhuMask))
        let bothFH = fhMask | fhuMask
        precondition(PinyinLexicon.fuzzyCanonical("huan", mask: bothFH) == PinyinLexicon.fuzzyCanonical("fan", mask: bothFH)
                     && PinyinLexicon.fuzzyCanonical("han", mask: bothFH) == PinyinLexicon.fuzzyCanonical("fan", mask: bothFH),
                     "同时开启 f/h 与 f/hu 时 huan/han/fan 应均可互相匹配")

        // Auto-learning must reject single chars, incomplete spellings, fuzzy duplicates of system/personal words.
        try store.setFuzzy("en/eng", enabled: true)
        try store.setFuzzy("in/ing", enabled: true)
        try store.setFuzzy("uan/uang", enabled: true)
        try store.setLearningThreshold(1)
        for (badCode, badTerm) in [("nen", "能"), ("zhe", "则"), ("zh", "中"),
                                   ("shur", "输入"), ("dangq", "当前"), ("shif", "是否"),
                                   ("guanbiao", "光标"), ("yinwen", "英文"),
                                   ("qiaodanzishi", "乔丹之石")] {
            engine.recordConfirmedWord(spelling: badCode, text: badTerm)
            let saved = try store.words(for: badCode, limit: 5)
            precondition(!saved.contains(badTerm), "不应自动收录 \(badCode) → \(badTerm)，实际：\(saved)")
        }

        // Cross-connection cache coherence: writes from a separate SQLite connection must invalidate caches immediately.
        let externalStore = try PinyinLexicon(url: store.databaseURL)
        _ = try store.candidateSettings()
        _ = try store.words(for: "kuajincheng", limit: 5)
        try externalStore.setCandidatePageSize(7)
        try externalStore.upsertPersonalWord(code: "kuajincheng", term: "跨进程词", uses: 2)
        let refreshedPageSize = try store.candidateSettings().pageSize
        let refreshedWords = try store.words(for: "kuajincheng", limit: 5)
        precondition(refreshedPageSize == 7, "跨连接修改每页候选数后缓存应立即失效")
        precondition(refreshedWords == ["跨进程词"], "跨连接新增个人词后缓存应立即失效")
        print("个人词库管理、模糊音个人词匹配、长句前缀组合、学习中收录与防污染过滤通过")
    }

    #if AIME_CORE_CHECK
    private static func checkTypoIndex(resources: URL, directory: URL) throws {
        let root = directory.appendingPathComponent("probe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let table = root.appendingPathComponent("typo-words.tsv")
        let packed = resources.appendingPathComponent("typo-words.bin")
        let indexed = PinyinTypoCorrection(resources: resources)
        let rows = try String(contentsOf: resources.appendingPathComponent("typo-words.tsv"), encoding: .utf8)
        for line in rows.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            precondition(indexed.frequency(of: String(fields[0])) == Int(fields[2]))
        }
        // A valid index for another TSV must not supply offsets or weights to this one.
        try Data(contentsOf: packed).write(to: table.deletingPathExtension().appendingPathExtension("bin"))
        let row = "nihao\t你好\t100\n"
        try (row + "中文\t无效\t10\n").write(to: table, atomically: true, encoding: .utf8)
        let matcher = PinyinTypoCorrection(resources: root)
        precondition(matcher.frequency(of: "nihao") == 100 && matcher.frequency(of: "shurufa") == 0)
        guard let index = matcher.lookup else { preconditionFailure("Missing Rust index") }
        let expected = matcher.match("nihaao", syllables: [])
        precondition(expected?.word == "你好")
        // Reject malformed input without poisoning subsequent requests.
        let rejected = index.probe(Array("BAD!".utf8)[...], valid: false) { _, _ in preconditionFailure() }
        precondition(!rejected && matcher.match("nihaao", syllables: []) == expected)
        // 130 insertions, including duplicates, force the bounded retry beyond 64 hits.
        let bytes = Array("abcd".utf8)
        var codes = [String]()
        for i in 0...bytes.count {
            for c: UInt8 in 97...122 {
                var variant = bytes
                variant.insert(c, at: i)
                codes.append(String(decoding: variant, as: UTF8.self))
            }
        }
        guard let dense = NativeTypoIndex(codes: codes) else { preconditionFailure() }
        var hits = [String]()
        let success = dense.probe(bytes[...], valid: false) { hit, weight in
            precondition(weight == 1)
            hits.append(String(decoding: hit, as: UTF8.self))
        }
        precondition(success && hits == codes)
        // Inserting "a" on either side of the first letter yields the same
        // repair. It must not compete with itself in the confidence test.
        for (weight, confident) in [(30, false), (11, false), (10, true)] {
            let rows = "abacd\t乙\t\(weight)\naabcd\t甲\t30\n"
            try rows.write(to: table, atomically: true, encoding: .utf8)
            let ranked = PinyinTypoCorrection(resources: root).match("abcd", syllables: [])
            precondition(ranked?.spelling == "aabcd" && ranked?.word == "甲" && ranked?.confident == confident)
        }
        print("错拼索引跳过无效记录、异常请求隔离和密集结果重试通过")
    }
    #endif

    private static func checkOfflineCorrection(resources: URL, directory: URL) throws {
        let engine = PinyinEngine(resources: resources, userDirectory: directory,
                                  databaseURL: directory.appendingPathComponent("typos.sqlite3"))
        let store = engine.lexicon!
        precondition(engine.candidateSettings.offlineCorrectionEnabled)
        try benchmarkTypos(engine: engine, store: store)
        try checkPersonalTypos(engine, store)
        try checkRepairRanking(engine, store)
        for (input, expected, reading) in [
            ("ihao", "你好", "nǐ hǎo"), ("fuwuuqi", "服务器", "fú wù qì"),
            ("shujuxku", "数据库", "shù jù kù"), ("fuwuqu", "服务器", "fú wù qì"),
            ("nhiao", "你好", "nǐ hǎo"), ("juucio", "纠错", "jiū cuò")
        ] {
            let words = engine.candidates(for: input, limit: 9)
            guard let index = words.prefix(5).firstIndex(of: expected), let raw = words.firstIndex(of: input)
            else { fatalError("首屏纠错或原文缺失：\(input) → \(words)") }
            precondition(engine.candidateAnnotations[index] == reading && words.count == Set(words).count)
            precondition(engine.select(index) == "" && engine.select(index) == nil)
            precondition(engine.candidates(for: input, limit: 9)[raw] == input && engine.select(raw) == "")
        }
        // The expanded Rime list also contains the same text as a partial
        // conversion. Expanding must not turn an accepted repair into a prefix.
        for (input, word, suffix) in [
            ("jues", "巨额", "s"), ("shangh", "山谷", "h"),
            ("zhonggio", "中国", "io"), ("shuruffa", "输入法", "fa"), ("shijjie", "世界", "jie")
        ] {
            try store.setOfflineCorrectionEnabled(false)
            let partial = engine.candidates(for: input, limit: 90)
            guard let prefix = partial.firstIndex(of: word) else { fatalError("缺少部分转换 \(input)") }
            precondition(engine.remainder(after: prefix) == suffix)
            try store.setOfflineCorrectionEnabled(true)
            for showHints in [true, false] {
                try store.setPinyinCorrectionHintEnabled(showHints)
                let first = engine.candidates(for: input, limit: engine.initialCandidateLimit, deferHints: true)
                let labels = engine.annotations(for: 0..<5)
                guard let slot = first.prefix(5).firstIndex(of: word) else { fatalError("缺少纠错 \(input)") }
                precondition(engine.remainder(after: slot) == "" && (labels[slot] != nil) == showHints)
                let more = engine.candidates(for: input, limit: 90, expanding: true, deferHints: true)
                precondition(more.prefix(5) == first.prefix(5) && engine.annotations(for: 0..<5) == labels,
                             "展开后纠错候选移位 \(input)")
                precondition(more.count == Set(more).count && more.contains(input))
                precondition(engine.select(slot) == "")
                precondition(engine.candidates(for: input, limit: 90) == more && engine.select(slot) == "")
            }
        }
        try store.setPinyinCorrectionHintEnabled(true)
        for (input, word, suffix) in [
            ("nihaoo", "你好", "o"), ("mingtiann", "明天", "n"),
            ("dengly", "登录", "y"), ("gengxn", "更新", "n"), ("gengxni", "更新", "ni")
        ] {
            let first = engine.candidates(for: input, limit: engine.initialCandidateLimit)
            guard let slot = first.firstIndex(of: word) else { fatalError("分段选词缺失 \(input) → \(word)") }
            precondition(engine.remainder(after: slot) == suffix)
            let expanded = engine.candidates(for: input, limit: 90, expanding: true)
            precondition(expanded[slot] == word && engine.select(slot) == suffix, "分段余码丢失 \(input)")
        }
        for (input, word) in [("penggyou", "朋友"), ("genggxin", "更新")] {
            let first = engine.candidates(for: input, limit: 18)
            guard let slot = first.prefix(5).firstIndex(of: word) else { fatalError("音节间重复按键未纠正 \(input)") }
            precondition(engine.select(slot) == "")
        }
        let sentence = "nihaoshijjie"
        let words = engine.candidates(for: sentence, limit: 18)
        guard let prefix = words.firstIndex(of: "你好"), let repaired = words.firstIndex(of: "你好世界")
        else { fatalError("长句无法分段或纠错：\(words)") }
        precondition(engine.correctedPinyinForDecoding(sentence) == "nihaoshijie")
        precondition(engine.remainder(after: repaired) == "" && engine.select(prefix) == "shijjie")
        for input in ["shujuk", "nhao", "fuwuqu", "zongguo", "review", "OpenAI", "xi'an"] {
            precondition(engine.correctedPinyinForDecoding(input) == input)
        }
        for cap in 1...5 {
            let small = engine.candidates(for: "fuwuqu", limit: cap)
            precondition(small.first == "服务区" && small.count <= cap && engine.candidateAnnotations.count == small.count)
            if cap >= 3 { precondition(small.contains("服务器") && small.contains("fuwuqu")) }
        }
        let technical = "请重启生产环境的", road = "前面有一个高速"
        let server = engine.candidates(for: "fuwuqu", limit: 9, context: technical)
        precondition(server.first == "服务器" && server.contains("服务区") && server.contains("fuwuqu"),
                     "高置信度上下文纠错失败：\(server)")
        precondition(engine.candidateAnnotations[0] == "fú wù qì" && engine.select(0) == "")
        precondition(engine.candidates(for: "fuwuqu", limit: 9, context: road).first == "服务区")
        try store.setNeuralRerankEnabled(false)
        precondition(engine.candidates(for: "fuwuqu", limit: 9, context: technical).first == "服务区")
        try store.setNeuralRerankEnabled(true)
        try store.setPinyinCorrectionHintEnabled(false)
        precondition(engine.candidates(for: "fuwuuqi", limit: 9).contains("服务器"))
        precondition(engine.candidateAnnotations.allSatisfy { $0 == nil })
        try store.setOfflineCorrectionEnabled(false)
        precondition(!engine.candidates(for: "fuwuuqi", limit: 9).contains("服务器"))
        precondition(engine.correctedPinyinForDecoding("fuwuuqi") == "fuwuuqi")
        try store.setOfflineCorrectionEnabled(true)
        try store.upsertPersonalWord(code: "fuwuqu", term: "服务渠")
        precondition(engine.candidates(for: "fuwuqu", limit: 9, context: technical).first == "服务渠")
        print("离线漏键、重复、多键、邻键、换位、带调提示、上下文及分段保护通过。")
    }

    private static func checkRepairRanking(_ engine: PinyinEngine, _ store: PinyinLexicon) throws {
        let protected = ["nihao", "nihaoo", "mingtiann", "gengxn", "shujuk", "dengly", "qingsh",
                         "shijji", "kanddong", "tingddong", "tongydda", "cchaodaidai", "zhanggong",
                         "taolunnjtian", "qiehuannzneng", "buyaoyyong", "nihaodaxuedde", "guanyuwn",
                         "wohenddongxide", "nihewyyangya", "mingtianbbuduoshihou", "zaisjfangashihou",
                         "guanyuzhejjia", "zenmeyanghahha", "woshuodexinniagnne", "guanyushishenmegiu",
                         "zhegefuwuquhenhao", "gaosugonglufuwuqu", "jingsaibangazi", "buyongdanxi",
                         "womengangdaobangongzhi", "womengangdaoshiyanshu", "womengangdaoxinxiaoqi",
                         "chakanfujindefuwuqule", "gonglusuidaofuwuqule", "qianfangdaodafuwuqule",
                         "jihsu", "taashuo", "jinseichen", "biansshehuiren", "woaizzhuanyede",
                         "shifoudoudzzhuanma", "wozaishuoruguody", "wozhidaobaodaaomenma",
                         "womengengjiaandan", "taolunxieezuowende", "nizhidaobuguifaanma",
                         "aiyigeeren", "sshujuku", "nnihao", "nizhidaoomeile", "nizhidaoomeiguojia",
                         "jiaowbiechuan", "sbuxiadafu", "zchuandiqun", "mingtianwanshangfenlyijinghaole",
                         "qingxuanzesyicai", "qingxuanzehaisshi", "qingshuoyixiazhaubu", "tajuedegeshiu",
                         "huanlsshijie", "qinggaosuwodw", "redisshouji", "naumannite", "reintitule",
                         "hoyidenglu", "hoyishurufangfa", "ljyijingduankai",
                         "openid", "honda", "bufing", "review", "DevFlow", "xi'an", "fangan",
                         "tamenzailiaoliao", "nizhidaobuzaishuohuaba", "shangcishuoguoleileilema",
                         "zhegebanbenhaoyongma", "woxianzaizaikaihui", "zhanghaodenglu",
                         "jintianzaijiabangong", "woxiangdinggoudanyijingjieshule",
                         "womenzailiaotian", "shenqingdanyijingtaiwanle", "zhezhouzuijinrenbuduo",
                         "zhegebanbenhaohaishishangyigebanbenhao", "jiujingshidiyigebanbenhao",
                         "zuotianzhongwutongshizaiqueren", "jintianzaibuxing", "jieshouddu",
                         "qingzaijiadengwo", "qingzaishurukuangzhongshuru", "xianzaishuruyici",
                         "wotongshizaichuliliangjianshi", "taqingwobamensuoshang", "womenhaiyouyiba"]
        func primary(_ input: String) -> [String?] {
            [engine.candidates(for: input, limit: 18).first, engine.remainder(after: 0)]
        }
        let joint = "qingchongqishengchanhuanjingdefuwuqu"
        let mistyped = "mimgtianjidianchufa"
        let version = "qingchakandangqiandebanbenhao"
        try store.setOfflineCorrectionEnabled(false)
        let plain = protected.map(primary)
        let beforeVersion = primary(version)
        let original = primary(mistyped)
        precondition(original.first != "明天几点出发")
        precondition(primary(joint).first == "请重启生产环境的服务区")
        try store.setOfflineCorrectionEnabled(true)
        for (i, input) in protected.enumerated() {
            precondition(primary(input) == plain[i], "正常拼写、混拼或余码改变：\(input)")
        }
        for (input, term) in [("womenkantta", "我们看他"), ("haoxiangmeiuile", "好像没对了")] {
            let words = engine.candidates(for: input, limit: 18)
            guard let slot = words.prefix(5).firstIndex(of: term) else { fatalError("跨词纠错丢失：\(input)") }
            precondition(engine.select(slot) == "")
        }
        precondition(engine.candidates(for: "nanben", limit: 18, context: "最新").first == "版本")
        for (input, left, right, expected) in [
            ("fuwuqu", "", "宕机了", "服务器"), ("fuwuqu", "", "需要重启", "服务器"),
            ("fuwuqu", "请重启", "停车场", "服务区"), ("fuwuqu", "高速公路", "需要重启", "服务区"),
            ("fuwuqu", "", "。需要重启", "服务区"), ("anquandao", "", "使用", "安全岛"),
            ("dajiahui", "", "正在进行", "大家会"), ("shangxuequ", "", "正在进行", "上学去"),
            ("tebieshu", "", "正在进行", "特别熟")
        ] {
            let page = engine.menu(for: input, context: left, following: right)
            precondition(page.words.first == expected && engine.remainder(after: 0) == "",
                         "前后文消歧错误：\(left)[\(input)]\(right) → \(page.words)")
        }
        for (input, result) in [("nihaao", "你好"), ("zhognguo", "中国"), ("shuruffa", "输入法"),
                                ("zhonggguo", "中国"), ("mingtiaan", "明天"), ("shujukku", "数据库"),
                                ("jiqixueexi", "机器学习"), ("zhegeefangxiang", "这个方向"),
                                ("mimgtianzaiquma", "明天再去吗"),
                                ("hnazi", "汉字"), ("gongnenng", "功能"), ("zhaghao", "账号"), ("jintisn", "今天"),
                                ("qiehuanshurfua", "切换输入法"),
                                (mistyped, "明天几点出发"), ("mingtianjidiacnhufa", "明天几点出发"),
                                ("dengwoshifezhong", "等我十分钟"), ("woianququkuaidi", "我先去取快递"),
                                ("banebn", "版本"), ("zhanghaao", "账号"), ("penggyou", "朋友"),
                                ("lianjieshujjuku", "连接数据库"), ("wuxianwaangluole", "无线网络了"),
                                ("jinglinihaao", "经理你好"), ("ninabianzeenmeyang", "你那边怎么样"),
                                ("fuwuqqi", "服务器"), ("lianjieshujuuku", "连接数据库"),
                                ("lianjieshhujukule", "连接数据库了"),
                                ("zhucezhannghao", "注册账号"), ("dengdaominngtianle", "等到明天了"),
                                ("chakanjianjongle", "查看监控了"), ("jiuzaijntianle", "就在今天了"),
                                ("qiehuanshuruffa", "切换输入法"), (joint, "请重启生产环境的服务器"),
                                (joint + "le", "请重启生产环境的服务器了"),
                                ("dengwodaolezaidiancai", "等我到了再点菜"),
                                ("woyizhizaihuifu", "我一直在回复"),
                                ("qingzaishuruyici", "请再输入一次"), ("qingshaohouzaichongshi", "请稍后再重试"),
                                ("wotongshiyijingdaole", "我同事已经到了"), ("womenyiqiquchifanba", "我们一起去吃饭吧"),
                                ("taifengjijiangdenglu", "台风即将登陆"),
                                ("tianqiyubaoshuojintianyouyu", "天气预报说今天有雨"),
                                ("nidaoditiezhandeshihoujidegeiwofagexiaoxi", "你到地铁站的时候记得给我发个消息"),
                                (version, "请查看当前的版本号")] {
            let menu = engine.menu(for: input, context: "")
            precondition(menu.words.first == result && menu.words.contains(input) && engine.remainder(after: 0) == "",
                         "首选或原文错误：\(input) → \(menu.words)")
            if input == joint { precondition(menu.words.contains("请重启生产环境的服务区")) }
            if input == mistyped {
                precondition(menu.words[1] == original[0] && !engine.confirmsTypo(input, term: result))
                precondition(engine.correctedPinyinForDecoding(input) == input)
            }
            let more = engine.menu(for: input, context: "", expanding: true)
            precondition(more.words.prefix(5) == menu.words.prefix(5) && engine.select(0) == "")
        }
        precondition(engine.menu(for: version, context: "", following: "用吗").words.first == beforeVersion[0])
        let versionMenu = engine.menu(for: version, context: "")
        precondition(versionMenu.words[1] == beforeVersion[0] && engine.select(1) == beforeVersion[1])
        try store.setNeuralRerankEnabled(false)
        precondition(primary(version) == beforeVersion)
        precondition(primary(mistyped) == original)
        precondition(primary(joint).first == "请重启生产环境的服务区")
        precondition(engine.menu(for: "fuwuqu", context: "", following: "需要重启").words.first == "服务区")
        try store.setNeuralRerankEnabled(true)
        let saved = PinyinWord(text: "家里还有水果吗", code: "jialihaiyoushuiguoma")
        let omitted = "jialhaiyoushuiguoma"
        try store.upsertPersonalWord(code: saved.code, term: saved.text)
        try store.upsertPersonalWord(code: "liangjian", term: "两件")
        try store.upsertPersonalWord(code: "shuamao", term: "刷毛")
        try store.setOfflineCorrectionEnabled(false)
        let partial = engine.candidates(for: "lianj", limit: 18).prefix(5)
        precondition(partial.contains("两件") && partial.contains("练级"))
        precondition(engine.candidates(for: omitted, limit: 18).dropFirst().first == saved.text)
        try store.setOfflineCorrectionEnabled(true)
        precondition(engine.candidates(for: "lianj", limit: 18).prefix(5) == partial)
        precondition(primary("nintingdwshuama") == ["你能听到我说话吗", ""])
        precondition(primary(omitted) == [saved.text, ""])
        precondition(engine.candidateInfo(at: 0, input: omitted, text: saved.text)?.entry == saved)
        precondition(primary("jialihaiyoushuiguo") == [saved.text, ""])
        try store.deletePersonalWord(code: "shuamao", term: "刷毛")
        try store.deletePersonalWord(code: "liangjian", term: "两件")
        try store.deletePersonalWord(code: saved.code, term: saved.text)
        let colleague = PinyinWord(text: "新同事已经入职了", code: "xintongshiyijingruzhile")
        try store.upsertPersonalWord(code: colleague.code, term: colleague.text)
        try store.upsertPersonalWord(code: "mingtianjidianchufa", term: "明田几点出发")
        precondition(primary("xintonshiyijingruzhile") == [colleague.text, ""])
        precondition(primary("mingtianjidianchuufa") == ["明天几点出发", ""])
        precondition(primary("mingtianjidianchufa") == ["明田几点出发", ""])
        try store.deletePersonalWord(code: "mingtianjidianchufa", term: "明田几点出发")
        try store.deletePersonalWord(code: colleague.code, term: colleague.text)
        let noise = PinyinWord(text: "明天几点处发", code: "mingtianjidianchufa")
        let incomplete = String(noise.code.dropLast())
        try store.upsertPersonalWord(code: noise.code, term: noise.text)
        try store.setOfflineCorrectionEnabled(false)
        precondition(primary(incomplete) == [noise.text, ""])
        try store.setOfflineCorrectionEnabled(true)
        precondition(primary(noise.code) == [noise.text, ""])
        precondition(engine.menu(for: incomplete, context: "", following: "的时间").words.first == noise.text)
        let pin = try store.editCandidate(store.candidateRecord(noise), .pin)
        precondition(primary(incomplete) == [noise.text, ""])
        try store.undoCandidateEdit(pin)
        let shown = engine.menu(for: incomplete, context: "").words
        precondition(shown.prefix(2).elementsEqual(["明天几点出发", noise.text]) && shown.contains(incomplete))
        precondition(engine.remainder(after: 0) == "" && !engine.confirmsTypo(incomplete, term: shown[0]))
        precondition(engine.menu(for: incomplete, context: "", expanding: true).words.prefix(5) == shown.prefix(5))
        precondition(engine.candidateInfo(at: 1, input: incomplete, text: noise.text)?.entry == noise)
        precondition(engine.select(1) == "" && primary(incomplete) == [noise.text, ""])
        try store.upsertPersonalWord(code: noise.code, term: noise.text, uses: 0)
        precondition(primary(incomplete) == [noise.text, ""])
        try store.deletePersonalWord(code: noise.code, term: noise.text)
        for (code, personal, keys, expected) in [
            ("bangmangzhuangeimengxiang", "帮忙转给孟想", "bangmangzhuangeimengxian", "帮忙转给孟想"),
            ("bangongshiyijingyudinghaole", "办公室已经预定好了", "bangobgshiyijingyudinghaole", "办公室已经预订好了"),
            ("gangcaizaikaihui", "港才在开会", "gngcaizaikaihui", "刚才在开会"),
            ("mafanzaiheduiyibian", "麻烦在核对一遍", "msfanzaiheduiyibian", "麻烦再核对一遍"),
            ("zhoumo", "周默", "zhoumozaijiama", "周默在家吗"),
            ("gaoxing", "高星", "gaoxingnidekuaididaole", "高星你的快递到了"),
            ("shangchuan", "上船", "shangchuanwenjianshibai", "上传文件失败"),
            ("baoxiaodan", "报销但", "qingtianxiebaoxiaodan", "请填写报销单"),
            ("denglu", "登录", "taifengjijiangdenglu", "台风即将登陆"),
            ("xiazai", "下栽", "qingshaohouzaixiazai", "请稍后再下载"),
            ("diancai", "点彩", "dengwodaolezaidiancai", "等我到了再点菜"),
            ("jiaowo", "叫我", "kuaidaodeshihoujiaowo", "快到的时候叫我")
        ] {
            try store.upsertPersonalWord(code: code, term: personal, uses: 1)
            precondition(primary(code) == [personal, ""])
            precondition(primary(keys) == [expected, ""], "个人词「\(personal)」干扰整句 \(keys)")
            try store.deletePersonalWord(code: code, term: personal)
        }
        let landing = PinyinWord(text: "登陆", code: "denglu")
        try store.upsertPersonalWord(code: landing.code, term: landing.text)
        let loginKeys = "denglumimabuzhengque"
        let loginChoices = engine.menu(for: loginKeys, context: "").words
        precondition(loginChoices.prefix(2).elementsEqual(["登录密码不正确", "登陆密码不正确"]))
        precondition(engine.remainder(after: 0) == "" && engine.remainder(after: 1) == "")
        try store.learn(landing)
        precondition(primary(loginKeys) == ["登陆密码不正确", ""])
        try store.deletePersonalWord(code: landing.code, term: landing.text)
        for (code, term, keys) in [("shijian", "时见", "yushijian"), ("yixia", "以下", "yyixia"),
                                   ("zhaopian", "照骗", "szhaopian"), ("gongsi", "公私", "zgongsi")] {
            try store.upsertPersonalWord(code: code, term: term)
            try store.setOfflineCorrectionEnabled(false)
            let shortPage = engine.menu(for: keys, context: "").words.prefix(5)
            try store.setOfflineCorrectionEnabled(true)
            precondition(engine.menu(for: keys, context: "").words.prefix(5) == shortPage)
            try store.deletePersonalWord(code: code, term: term)
        }
        let tail = PinyinWord(text: "确认一下具体时间", code: "querenyixiajutishijian")
        try store.upsertPersonalWord(code: tail.code, term: tail.text)
        let beforeTail = "xoan" + tail.code
        try store.setOfflineCorrectionEnabled(false)
        let combined = engine.candidates(for: beforeTail, limit: 18)[0]
        try store.setOfflineCorrectionEnabled(true)
        let repaired = engine.candidates(for: beforeTail, limit: 18)
        precondition(repaired.prefix(2).elementsEqual(["先" + tail.text, combined]) && engine.remainder(after: 0) == "")
        precondition(engine.candidateInfo(at: 1, input: beforeTail, text: combined)?.entry == tail)
        try store.deletePersonalWord(code: tail.code, term: tail.text)
        try store.upsertPersonalWord(code: "lazaijialile", term: "落在家里了")
        precondition(primary("jiuhyilazaijialile") == ["九合一落在家里了", ""])
        try store.deletePersonalWord(code: "lazaijialile", term: "落在家里了")
        try store.upsertPersonalWord(code: "jidianchufa", term: "几点触发")
        precondition(primary("mnigtianjidianchufa")[0]?.hasSuffix("几点触发") == true)
        try store.deletePersonalWord(code: "jidianchufa", term: "几点触发")
        let server = PinyinWord(text: "重启服务器", code: "chongqifuwuqi")
        try store.upsertPersonalWord(code: server.code, term: server.text)
        let service = "xianbuyaochongqifuwu"
        let options = engine.menu(for: service, context: "").words
        precondition(options.prefix(2).elementsEqual(["先不要重启服务", "先不要重启服务器"]))
        precondition(engine.candidateInfo(at: 1, input: service, text: options[1])?.entry == server)
        precondition(engine.select(0) == "" && primary(service + "qi") == [options[1], ""])
        try store.deletePersonalWord(code: server.code, term: server.text)
        let address = "badizhifageiwo"
        try store.upsertPersonalWord(code: address, term: "把地址发给我")
        precondition(primary("badizhiafgeiwo") == ["把地址发给我", ""])
        precondition(primary("badizhifaggeiwo") == ["把地址发给我", ""])
        try store.deletePersonalWord(code: address, term: "把地址发给我")
        for (code, repeated, text) in [
            ("jialihaiyoukafeima", "jialiihaiyoukafeima", "家里还有咖啡吗"),
            ("zhouwuwanshangyiqichifanba", "zhouwwuwanshangyiqichifanba", "周五晚上一起吃饭吧")
        ] {
            try store.upsertPersonalWord(code: code, term: text)
            precondition(primary(repeated) == [text, ""] && !engine.confirmsTypo(repeated, term: text),
                         "个人词连按纠错或学习保护异常：\(repeated)")
            try store.deletePersonalWord(code: code, term: text)
        }
        let weather = "tianqiyubaoshuojintianyouyu", swapped = "tianqiyubaoshuoijntianyouyu"
        let rain = "天气预报说今天有雨", pinned = PinyinWord(text: "天气预报说今天由于", code: weather)
        try store.upsertPersonalWord(code: weather, term: rain, uses: 5)
        precondition(primary(swapped) == [rain, ""])
        _ = try store.editCandidate(store.candidateRecord(pinned), .pin)
        precondition(primary(weather) == [pinned.text, ""] && primary(swapped) == [pinned.text, ""])
        try store.deletePersonalWord(code: weather, term: pinned.text)
        try store.deletePersonalWord(code: weather, term: rain)
        let response = "mingzaogeiniyigedafu", typo = "mingzaoginiyigedafu"
        let beforeNoise = primary(typo)
        try store.upsertPersonalWord(code: response, term: "明早给你一哥答复")
        precondition(primary(typo) == beforeNoise && primary(response) == ["明早给你一哥答复", ""])
        try store.deletePersonalWord(code: response, term: "明早给你一哥答复")
        print("首选纠错、句中修正、原文和展开选词通过，保护 \(protected.count) 条首选及余码")
    }

    private static func checkPersonalTypos(_ engine: PinyinEngine, _ store: PinyinLexicon) throws {
        for (typed, intended, slip) in [("zhognguo", "zhongguo", "gn>ng"), ("hsuru", "shuru", "hs>sh"),
                                        ("bungdu", "bingdu", "u>i"), ("fuwuuqi", "fuwuqi", "uu>u"),
                                        ("tonkuai", "tongkuai", ">g")] {
            precondition(PinyinTypoCorrection.slip(from: typed, to: intended) == slip)
        }
        precondition(PinyinTypoCorrection.slip(from: "nihao", to: "nihao") == nil)
        precondition(PinyinTypoCorrection.slip(from: "nixyo", to: "nihao") == nil)
        let safe = ["nihao", "nihaoo", "mingtiann", "dengly", "gengxn", "gengxni", "zhongguo", "womende",
                    "fuwuqu", "fangan", "API", "HTTP2", "DevFlow", "review", "zhong", "xi'an", "nihaoshijie",
                    "shi", "sz", "nhao", "zhg", "jiancha", "zhichi", "hello", "beijing", "xiaban"]
        let original = safe.map { engine.candidates(for: $0, limit: 18) }
        var learned = 0
        for (input, term) in [("fuwuuqi", "服务器"), ("shujuxku", "数据库"), ("shuruffa", "输入法"),
                              ("nhiao", "你好"), ("shijjie", "世界"), ("penggyou", "朋友"), ("genggxin", "更新")] {
            let first = engine.candidates(for: input, limit: 18)
            guard engine.confirmsTypo(input, term: term), first.first != term, first.contains(term) else { continue }
            try store.recordTypo(input, term: term)
            precondition(engine.candidates(for: input, limit: 18) == first)
            try store.recordTypo(input, term: term)
            let second = engine.candidates(for: input, limit: 18)
            precondition(second.first == term && second.contains(input) && engine.remainder(after: 0) == "", "\(input) → \(second)")
            learned += 1
        }
        precondition(learned > 0)
        let changed = safe.indices.filter { engine.candidates(for: safe[$0], limit: 18) != original[$0] }
        precondition(changed.isEmpty)
        _ = try store.clearContextChoices()
        precondition(safe.indices.allSatisfy { engine.candidates(for: safe[$0], limit: 18) == original[$0] })
        let unseen = "duujue", unrelated = "weiishi"
        let before = engine.candidates(for: unseen, limit: 18)
        let other = engine.candidates(for: unrelated, limit: 18)
        precondition(before.first != "杜绝" && before.contains("杜绝"))
        for (keys, term) in [("fuwuuqi", "服务器"), ("shujuuku", "数据库")] {
            _ = engine.candidates(for: keys, limit: 18)
            precondition(engine.confirmsTypo(keys, term: term))
            try store.recordTypo(keys, term: term)
            precondition(engine.candidates(for: unseen, limit: 18) == before)
            try store.recordTypo(keys, term: term)
        }
        precondition(engine.candidates(for: unseen, limit: 18).first == "杜绝" && engine.remainder(after: 0) == "")
        precondition(!engine.confirmsTypo(unseen, term: "杜绝"))
        precondition(engine.candidates(for: unrelated, limit: 18) == other)
        precondition(safe.indices.allSatisfy { engine.candidates(for: safe[$0], limit: 18) == original[$0] })
        let nextMonth = Int(Date().timeIntervalSince1970 / 86400) + 30
        let expired = try store.learnedSlips(day: nextMonth) { _, _ in preconditionFailure("过期偏好仍参与归纳") }
        precondition(expired.isEmpty)
        let removed = try store.clearContextChoices()
        precondition(removed == 2 && engine.candidates(for: unseen, limit: 18) == before)
        print("个人错拼重复确认提升 \(learned) 项，独立保护样本额外误纠正 \(changed.count)/\(safe.count)")
    }

    private static func benchmarkTypos(engine: PinyinEngine, store: PinyinLexicon) throws {
        let (pairs, errors) = TypoCases.generate()
        var baseline = [[String]](), elapsed = [Double](), deltas = [Double]()
        var oldHits = 0, hits = 0, oldFull = 0, full = 0
        var oldFirst = Set<Int>(), first = 0
        for enabled in [false, true] {
            try store.setOfflineCorrectionEnabled(enabled)
            for (index, (code, term)) in (pairs + errors).enumerated() {
                let start = DispatchTime.now().uptimeNanoseconds
                let words = engine.candidates(for: code, limit: 18)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
                let top = Array(words.prefix(5))
                let complete = top.firstIndex(of: term).map { engine.remainder(after: $0) == "" } ?? false
                if !enabled {
                    baseline.append(top)
                    elapsed.append(ms)
                    if index >= pairs.count && top.contains(term) { oldHits += 1 }
                    if index >= pairs.count && complete { oldFull += 1 }
                    if index >= pairs.count && complete && top.first == term { oldFirst.insert(index) }
                } else if index < pairs.count {
                    precondition(top == baseline[index] && top.first == term, "正常拼音改序：\(code) → \(top)")
                } else {
                    if let previous = baseline[index].first, top.first != previous {
                        precondition(words.contains(previous) && words.contains(code) && engine.remainder(after: 0) == "",
                                     "纠错丢失原候选、原文或有余码：\(code)")
                    }
                    if complete && top.first == term { first += 1 }
                    else { precondition(!oldFirst.contains(index), "丢失原有完整首选：\(code)") }
                    if top.contains(term) { hits += 1 }
                    if complete { full += 1 }
                    deltas.append(ms - elapsed[index])
                }
            }
        }
        let p95 = deltas.sorted()[Int(ceil(0.95 * Double(deltas.count))) - 1]
        print(String(format: "离线错拼前五命中 %d/%d → %d/%d (%.1f%%)，20 组正常词前五保持，逐项耗时增量 p95 %.3f 毫秒",
                     oldHits, errors.count, hits, errors.count, 100 * Double(hits) / Double(errors.count), p95))
        print(String(format: "要求选词后没有剩余拼音时，前五命中 %d/%d → %d/%d (%.1f%%)",
                     oldFull, errors.count, full, errors.count, 100 * Double(full) / Double(errors.count)))
        print("错拼完整首选 \(oldFirst.count)/\(errors.count) → \(first)/\(errors.count)")
        precondition(first >= 290 && hits >= 548 && full * 100 >= errors.count * 85)
    }

    #if AIME_CORE_CHECK
    private static func checkMenuPreviews(resources: URL, directory: URL) throws {
        let engine = PinyinEngine(resources: resources, userDirectory: directory,
                                  databaseURL: directory.appendingPathComponent("preview.sqlite3"))
        let lexicon = engine.lexicon!
        var verified = 0
        for (input, limit) in [("shi", 200), ("nihaoshijie", 18), ("ni'hao'shijie", 90), ("iphone", 18)] {
            let words = engine.candidates(for: input, limit: limit, context: "今天")
            precondition(!words.isEmpty && words.count <= limit)
            let count = engine.verifyMenuPreviews()
            if input == "shi" { precondition(count > 128, "未覆盖第二批候选") }
            verified += count
        }
        try lexicon.setFuzzy("z/zh", enabled: true)
        for natural in [false, true] {
            try lexicon.setFuzzyNaturalRank(natural)
            _ = engine.candidates(for: "zidao", limit: 90, context: "你")
            verified += engine.verifyMenuPreviews()
        }
        try lexicon.setFuzzy("z/zh", enabled: false)
        try lexicon.setScheme(.flypy)
        _ = engine.candidates(for: "nihcuijx", limit: 90)
        verified += engine.verifyMenuPreviews()
        _ = engine.candidates(for: "", limit: 18)
        precondition(engine.remainder(after: 0) == nil && engine.select(0) == nil)
        print("M16 批量候选与实时预览一致，共 \(verified) 项。")
        try lexicon.setScheme(.quanpin)
        try lexicon.setNeuralRerankEnabled(false)
        let replayInput = "nihaoshijie"
        let replayMenu = engine.menu(for: replayInput, context: "").words
        let labels = engine.candidateAnnotations
        let suffixes = replayMenu.indices.map { engine.remainder(after: $0) }
        _ = engine.menu(for: replayInput + "a", context: "")
        let hits = engine.editHits
        precondition(engine.menu(for: replayInput, context: "").words == replayMenu && engine.editHits == hits + 1)
        precondition(engine.candidateAnnotations == labels && replayMenu.indices.map { engine.remainder(after: $0) } == suffixes)
        guard let part = replayMenu.firstIndex(of: "你好") else { fatalError("退格缺少分段") }
        // A different reader can update ranking between restoring the page and accepting a word.
        let other = try PinyinLexicon(url: lexicon.databaseURL)
        try other.upsertPersonalWord(code: replayInput, term: "你好视界", uses: 99)
        precondition(engine.select(part) == "shijie" && engine.select(part) == nil)
        let refreshed = engine.candidates(for: replayInput, limit: engine.initialCandidateLimit)
        precondition(refreshed.first == "你好视界" && refreshed.firstIndex(of: "你好") != part)
        try other.deletePersonalWord(code: replayInput, term: "你好视界")
        let longMenu = engine.candidates(for: "shi", limit: 200, deferHints: true)
        precondition(longMenu.count > 128)
        // English completions already require coverage checks during merging.
        let merged = engine.verifyMenuPreviews()
        let first = engine.annotations(for: 0..<5)
        let before = engine.verifyMenuPreviews()
        precondition((1...5).contains(before - merged))
        precondition(engine.annotations(for: 0..<5) == first && engine.verifyMenuPreviews() == before)
        _ = engine.annotations(for: 15..<20)
        precondition(engine.verifyMenuPreviews() > before)
        _ = engine.candidateAnnotations
        precondition(engine.verifyMenuPreviews() > 128)
        // A menu of ordinary Rime rows can be continued even after the
        // entire first batch has been annotated or hints are disabled.
        let input = "nihao", limit = engine.initialCandidateLimit
        for hints in [true, false] {
            try lexicon.setPinyinCorrectionHintEnabled(hints)
            let expected = engine.candidates(for: input, limit: 90)
            let labels = engine.candidateAnnotations
            let tails = expected.indices.map { engine.remainder(after: $0) }
            let short = engine.candidates(for: input, limit: limit, deferHints: true)
            precondition(short.count == limit && short.count < expected.count)
            for page in stride(from: 0, to: limit, by: 5) {
                _ = engine.annotations(for: page..<(page + 5))
            }
            let before = engine.resumedMenuCount
            let full = engine.candidates(for: input, limit: 90, expanding: true, deferHints: true)
            precondition(engine.resumedMenuCount == before + 1, "未接续首屏，纠错提示 \(hints)")
            precondition(full == expected && engine.candidateAnnotations == labels)
            precondition(full.indices.map { engine.remainder(after: $0) } == tails)
        }
        let continued = engine.resumedMenuCount
        _ = engine.candidates(for: input, limit: limit, deferHints: true)
        try lexicon.setPinyinCorrectionHintEnabled(true)
        _ = engine.candidates(for: input, limit: 90, expanding: true, deferHints: true)
        _ = engine.candidates(for: input, limit: limit, deferHints: true)
        _ = engine.candidates(for: "", limit: limit)
        _ = engine.candidates(for: input, limit: 90, expanding: true, deferHints: true)
        precondition(engine.resumedMenuCount == continued, "设置改变或清空后复用了旧候选")
        try lexicon.setNeuralRerankEnabled(true)

        func checkPage(_ input: String, context: String = "") {
            let expected = engine.candidates(for: input, limit: 90, context: context)
            let notes = engine.candidateAnnotations
            let tails = expected.indices.map { engine.remainder(after: $0) }
            let short = engine.candidates(for: input, limit: 18, context: context, deferHints: true)
            _ = engine.annotations(for: 0..<min(5, short.count))
            let words = engine.candidates(for: input, limit: 90, context: context, expanding: true, deferHints: true)
            precondition(words == expected, "展开顺序变化 \(input)")
            for page in [5..<10, 1..<7, 15..<20, 0..<5, 80..<90, 0..<90] {
                let labels = engine.annotations(for: page)
                precondition(labels == Array(notes[page.clamped(to: notes.indices)]), "翻页注音变化 \(input)")
            }
            precondition(engine.candidateAnnotations == notes && words.indices.map { engine.remainder(after: $0) } == tails)
        }
        for input in ["shi", "nihaoshijie", "ni'hao'shijie", "jiaose", "bign", "iPhone", "v12", "umu", "rq",
                      "httpzhuangtaima", "zhonghuarenmingongh"] {
            checkPage(input)
        }
        try lexicon.setEmojiEnabled(true)
        checkPage("weixiao")
        try lexicon.setFuzzy("z/zh", enabled: true)
        for natural in [false, true] {
            try lexicon.setFuzzyNaturalRank(natural)
            checkPage("zidao", context: "你")
        }
        try lexicon.setFuzzy("z/zh", enabled: false)
        try lexicon.setScheme(.flypy)
        checkPage("nihcuijx")
        try lexicon.setScheme(.quanpin)
        try lexicon.setPinyinCorrectionHintEnabled(false)
        checkPage("jiaose")
        try lexicon.setPinyinCorrectionHintEnabled(true)
        _ = engine.candidates(for: "shi", limit: 18, deferHints: true)
        let fresh = engine.candidates(for: "nihaoshijie", limit: 90, expanding: true, deferHints: true)
        let prefix = fresh.firstIndex(of: "你好")!
        precondition(engine.select(prefix) == "shijie" && engine.select(prefix) == nil)
        _ = engine.candidates(for: "", limit: 18, deferHints: true)
        precondition(engine.annotations(for: 0..<5).isEmpty && engine.candidateAnnotations.isEmpty)

        // A short English prefix can be reused after another spelling. Check the
        // live ordinals, including the last one, then force a pinned duplicate.
        try lexicon.setEmojiEnabled(false)
        try lexicon.setNeuralRerankEnabled(false)
        func englishRows(_ words: [String]) -> [Int] {
            words.indices.filter { i in words[i] != "ni" && words[i].utf8.allSatisfy { $0 < 128 } }
        }
        let initial = engine.candidates(for: "ni", limit: 18)
        let english = englishRows(initial)
        precondition(english.count == 9)
        _ = engine.candidates(for: "x", limit: 18)
        precondition(engine.candidates(for: "ni", limit: 18) == initial)
        precondition(english.allSatisfy { engine.remainder(after: $0) == "" })
        let pinned = initial[english[0]]
        try lexicon.upsertPersonalWord(code: "ni", term: pinned, uses: 7)
        let replaced = engine.candidates(for: "ni", limit: 18)
        let rows = englishRows(replaced)
        precondition(replaced.first == pinned && Set(replaced).count == replaced.count && rows.count == 10)
        precondition(engine.select(rows.last!) == "")
        print("M19 首屏、重复显示、跨页、展开、切换拼写与分段选词通过。")
    }
    #endif

    private static func checkCorrectionHints(resources: URL, directory: URL) throws {
        let db = directory.appendingPathComponent("correction-hints.sqlite3")
        let engine = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: db)
        let store = try PinyinLexicon(url: db)

        func annotation(for input: String, word: String, limit: Int = 36) -> String? {
            let words = engine.candidates(for: input, limit: limit)
            guard let index = words.firstIndex(of: word) else {
                fatalError("缺少候选 \(input) → \(word)；实际：\(words.prefix(12))")
            }
            return engine.candidateAnnotations.indices.contains(index) ? engine.candidateAnnotations[index] : nil
        }

        // 1. Zero false positives for exact spellings, 简拼, u/v equivalences, and mid-typing prefixes.
        for (input, word) in [
            ("nihao", "你好"), ("nh", "你好"), ("nih", "你好"),
            ("zhongguo", "中国"), ("zg", "中国"), ("zhg", "中国"), ("zhongg", "中国"),
            ("xi'an", "西安"), ("juese", "角色"), ("js", "角色"), ("jues", "角色"),
            ("jiyu", "给予"), ("chenzhi", "称职"), ("huisu", "回溯"),
            ("bing", "并"), ("wei", "为"), ("jiu", "就"), ("shang", "上"),
            ("nue", "虐"), ("nve", "虐"), ("lue", "略"), ("lve", "略"),
        ] {
            let hint = annotation(for: input, word: word)
            precondition(hint == nil, "正确拼写或简拼不应显示纠错提示：\(input) → \(word)，实际：\(String(describing: hint))")
        }

        // Direct unit checks on mid-typing prefix vs fuzzy mismatch.
        let directHints = PinyinCorrectionHints(databaseURL: resources.appendingPathComponent("pinyin-readings.sqlite3"))
        // A single syllable still accepts initials, alternate spellings and
        // partial finals. A complete fuzzy final keeps its tone-marked hint.
        let nasal = 1 << PinyinLexicon.groups.firstIndex(of: "an/ang")!
        for (word, input) in [("张", "zh"), ("张", "zhan"), ("略", "lue"), ("双", "shuang")] {
            precondition(directHints.annotation(for: word, coveredInput: input, fuzzyMask: 0) == nil)
        }
        precondition(directHints.annotation(for: "张", coveredInput: "zhan", fuzzyMask: nasal) == "zhāng")
        precondition(directHints.annotation(for: "双", coveredInput: "shuangx", fuzzyMask: 0) == "shuāng")
        let zZhMask = 1 << PinyinLexicon.groups.firstIndex(of: "z/zh")!
        let inIngMask = 1 << PinyinLexicon.groups.firstIndex(of: "in/ing")!
        precondition(directHints.annotation(for: "知道", coveredInput: "zhida", fuzzyMask: zZhMask) == nil,
                     "正常输入前缀 zhida 在开启 z/zh 时不应误报")
        precondition(directHints.annotation(for: "知道", coveredInput: "zida", fuzzyMask: zZhMask) == "zhī dào",
                     "模糊音错误前缀 zida 应提示 zhī dào")
        precondition(directHints.annotation(for: "任命", coveredInput: "renmin", fuzzyMask: 0) == nil,
                     "未开启 in/ing 时 renmin 视为输入前缀不应误报")
        precondition(directHints.annotation(for: "任命", coveredInput: "renmin", fuzzyMask: inIngMask) == "rèn mìng",
                     "开启 in/ing 时 renmin 对应 任命 应提示 rèn mìng")
        // Phrases dropped from the readings database fall back to per-character readings, and Rime
        // word completions are judged only by the part the user actually typed.
        for (word, input) in [("为什么", "weishenme"), ("更好地", "genghaode"), ("类似的", "leiside"), ("每天都", "meitiandou"),
                              ("看得懂", "kandedong"), ("北京大学星", "beijingdaxue"), ("中国人民大学", "zhongguorenmin"),
                              ("为什么而活", "weisme")] {
            precondition(directHints.annotation(for: word, coveredInput: input, fuzzyMask: 0) == nil, "正确拼写 \(input) 对应 \(word) 不应误报")
        }
        precondition(directHints.annotation(for: "你好吗", coveredInput: "lihao", fuzzyMask: 1 << PinyinLexicon.groups.firstIndex(of: "n/l")!) != nil,
                     "补全候选的已输入部分有模糊音时仍应提示")

        // 2. Common mispronunciations (cuoyin) show tone-marked standard pinyin.
        for (input, word, expected) in [
            ("jiaose", "角色", "jué sè"),
            ("geiyu", "给予", "jǐ yǔ"),
            ("chengzhi", "称职", "chèn zhí"),
            ("huishuo", "回溯", "huí sù"),
            ("molingliangke", "模棱两可", "mó léng liǎng kě"),
        ] {
            let hint = annotation(for: input, word: word)
            precondition(hint == expected, "错音提示不匹配：\(input) → \(word)，期望 \(expected)，实际 \(String(describing: hint))")
        }

        // 3. Keystroke transposition / typo corrections from schema algebra.
        for (input, word, expected) in [
            ("bign", "并", "bìng"),
            ("wie", "为", "wèi"),
            ("jui", "就", "jiù"),
            ("shnag", "上", "shàng"),
            ("nihoa", "你好", "nǐ hǎo"),
        ] {
            let hint = annotation(for: input, word: word)
            precondition(hint == expected, "手滑误触提示不匹配：\(input) → \(word)，期望 \(expected)，实际 \(String(describing: hint))")
        }

        // 4. Fuzzy pinyin mismatches (including nasal prefix confusion like renmin → 任命).
        try store.setFuzzy("z/zh", enabled: true)
        try store.setFuzzy("in/ing", enabled: true)
        try store.setFuzzy("n/l", enabled: true)
        precondition(annotation(for: "zidao", word: "知道") == "zhī dào", "z/zh 模糊音应提示 知道 zhī dào")
        precondition(annotation(for: "zhidao", word: "知道") == nil, "开启 z/zh 后精确拼写 zhidao 不应误报")
        precondition(annotation(for: "zg", word: "中国") == nil, "开启 z/zh 后简拼 zg 不应误报")
        precondition(annotation(for: "lihao", word: "你好") == "nǐ hǎo", "n/l 模糊音应提示 你好 nǐ hǎo")
        precondition(annotation(for: "renming", word: "人民") == "rén mín", "in/ing 模糊音应提示 人民 rén mín")
        precondition(annotation(for: "renmin", word: "人民") == nil, "精确拼写 renmin 对应 人民 不应提示")
        precondition(annotation(for: "renmin", word: "任命") == "rèn mìng", "in/ing 模糊音应提示 任命 rèn mìng")
        precondition(annotation(for: "renming", word: "任命") == nil, "精确拼写 renming 对应 任命 不应提示")

        // 5. Polyphonic disambiguation picks the closest reading.
        try store.setFuzzy("c/ch", enabled: true)
        precondition(annotation(for: "cang", word: "长") == "cháng", "c/ch 模糊音 cang→长 应提示 cháng")
        precondition(annotation(for: "zang", word: "长") == "zhǎng", "z/zh 模糊音 zang→长 应提示 zhǎng")

        // 6. Disabling the preference suppresses all correction hints.
        try store.setPinyinCorrectionHintEnabled(false)
        precondition(annotation(for: "jiaose", word: "角色") == nil)
        precondition(annotation(for: "bign", word: "并") == nil)
        precondition(annotation(for: "zidao", word: "知道") == nil)
        try store.setPinyinCorrectionHintEnabled(true)
        precondition(annotation(for: "jiaose", word: "角色") == "jué sè")
        print("拼错提示正确拼音（错音/误触/模糊音/零误报/开关控制）通过")
    }
}
