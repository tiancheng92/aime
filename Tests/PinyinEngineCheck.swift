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
        try checkBrowserRules(at: temporary.appendingPathComponent("browser.sqlite3"))
        let engine = PinyinEngine(resources: resources, userDirectory: temporary, databaseURL: database)
        try checkSyllableCaret(resources: resources, directory: temporary)
        try checkCorrectionHints(resources: resources, directory: temporary)
        try checkWordLearning(resources: resources, directory: temporary)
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
        do { try store.save(interrupted); fatalError("写入失败应回滚") } catch {}
        let afterFailure = try store.words(for: "xinci", limit: 9)
        precondition(afterFailure.isEmpty)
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
        try checkDictionarySwitch(engine: engine, otherEngine: nextEngine, store: reopened, directory: temporary)
        print("双词库切换、独立模糊音索引与调频、个人词共享通过")
        try checkMeltEnglish(engine: engine, store: reopened)
        let domains = try PinyinLexicon(url: database, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
        try checkDomains(engine: engine, store: domains, syllables: syllables)
        try checkPersonalLexiconManagement(resources: resources, directory: temporary)
    }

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
        precondition(!date.contains { $0.first?.isNumber == true }, "双拼下 rq 不应出日期：\(date)")

        // The personal dictionary stores full pinyin and is shared by every scheme.
        try store.upsertPersonalWord(code: "xingquexuan", term: "星阙轩")
        expect("xkqtxr", "星阙轩", "小鹤个人词")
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
        try store.setScheme(.quanpin)
        expect("xingquexuan", "星阙轩", "全拼共用个人词")
        expect("nihao", "你好", "切回全拼")
        print("小鹤/微软/搜狗双拼通过：候选、键序纠错、分号 ing、模糊音、快捷输入关闭、个人词共享与全拼收词编码。")
    }

    /// Personal codes come from the entry, not the keystrokes, and older keystroke codes are repaired once.
    private static func checkEntryCodes(resources: URL, directory: URL) throws {
        let hints = PinyinCorrectionHints(databaseURL: resources.appendingPathComponent("pinyin-readings.sqlite3"))
        func code(_ term: String, _ typed: String? = nil) -> String? { PinyinEngine.entryCode(for: term, typedCode: typed, hints: hints) }
        for (term, typed, expected) in [
            ("蓝色大肥鱼", "lansdfy", "lansedafeiyu"), ("双拼音", "shuangpingying", "shuangpinyin"),
            ("重排模型", "chongpaimoxin", "chongpaimoxing"), ("重排模型", nil, "chongpaimoxing"),
            ("重做", "zhongzuo", "chongzuo"), ("卡住了吗", "kazhulema", "kazhulema"), ("卡住了吗", nil, "qiazhulema"),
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

        // Rows written by older builds with keystroke codes, then one repair pass.
        let legacy = directory.appendingPathComponent("legacy-codes.sqlite3")
        do {
            let old = try PinyinLexicon(url: legacy, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
            try old.upsertPersonalWord(code: "wushong", term: "雾凇", uses: 2)
            try old.upsertPersonalWord(code: "wusong", term: "雾凇", uses: 3)
            try old.upsertPersonalWord(code: "kazhulema", term: "卡住了吗")
            try old.upsertPersonalWord(code: "zf", term: "祖", uses: 1)
            try old.upsertPersonalWord(code: "aierduyin", term: "艾尔度因，正义之剑")
            try old.setLearningThreshold(2)
        }
        var handle: OpaquePointer?
        precondition(sqlite3_open(legacy.path, &handle) == SQLITE_OK)
        precondition(sqlite3_exec(handle, """
            DELETE FROM pinyin_preferences WHERE name='personal_codes_normalized';
            INSERT INTO pinyin_word_confirmations VALUES('shangpingmu','上屏幕',1),('shanpingmu','上屏幕',1),
                ('went','问题',2),('b','吧',1),('chongpaimoxin','重排模型',1);
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(handle)
        let repaired = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: legacy).lexicon!
        let personal = Dictionary(try repaired.personalWords().map { ("\($0.code) \($0.term)", $0.uses) }, uniquingKeysWith: +)
        precondition(personal == ["wusong 雾凇": 5, "kazhulema 卡住了吗": 0, "zf 祖": 1, "aierduyin 艾尔度因，正义之剑": 0,
                                  "shangpingmu 上屏幕": 0], "个人词库修复结果不对：\(personal)")
        let left = try repaired.pendingWords().map { "\($0.code) \($0.term) \($0.confirmations)" }
        precondition(left == ["chongpaimoxing 重排模型 1"], "待确认词修复结果不对：\(left)")
        try repaired.upsertPersonalWord(code: "wushong", term: "雾凇")
        _ = PinyinEngine(resources: resources, userDirectory: directory, databaseURL: legacy)
        let edited = try repaired.personalWords().contains { $0.code == "wushong" }
        precondition(edited, "修复应只执行一次，不应改动之后手动编辑的编码")
        print("个人词编码取自词条：半拼/简拼/错拼统一为标准全拼，多音字按词组读音，旧词库一次性修复通过。")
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

    private static func checkPreferences(at url: URL) throws {
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let reader = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let initialSize = try reader.candidatePageSize()
        let initialRules = try reader.appRules()
        let initialMode = try reader.defaultInputMode()
        precondition(initialSize == 5 && initialRules.isEmpty && initialMode == .chinese)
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
        let reopened = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let storedMode = try reopened.defaultInputMode()
        let override = try reader.inputModes(for: "example.EDITOR")
        let unknown = try reader.inputModes(for: "example.browser")
        precondition(storedMode == .english && override.rule == .chinese && override.defaultMode == .english)
        precondition(unknown.rule == nil && unknown.defaultMode == .english)
        try store.setAppRule(AppInputRule(bundleID: "example.editor", name: "编辑器", mode: .english))
        let changed = try reader.appInputMode(bundleID: one.bundleID)
        let savedRules = try reader.appRules()
        precondition(changed == .english && savedRules.count == 2)
        try store.removeAppRule(bundleID: one.bundleID)
        let removed = try reader.appInputMode(bundleID: one.bundleID)
        let remaining = try reader.appRules()
        precondition(removed == nil && remaining == [two])
        try store.setDefaultInputMode(.chinese)
        let explicit = try reopened.inputModes(for: two.bundleID)
        let noHost = try reopened.inputModes(for: nil)
        precondition(explicit.rule == .english && explicit.defaultMode == .chinese)
        precondition(noHost.rule == nil && noHost.defaultMode == .chinese)
    }

    private static func checkBrowserRules(at url: URL) throws {
        let first = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let second = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let empty = try first.browserRules()
        precondition(empty.addressBarMode == nil && empty.sites.isEmpty)
        let docs = BrowserSiteRule(kind: .exact, pattern: "Docs.Example.com", mode: .chinese)
        let example = BrowserSiteRule(kind: .regex, pattern: #"(?:^|\.)EXAMPLE\.com$"#, mode: .english)
        let idn = BrowserSiteRule(kind: .exact, pattern: "例子.中国", mode: .english)
        let local = BrowserSiteRule(kind: .exact, pattern: "[::1]", mode: .english)
        let original = [docs, example, idn, local]
        try first.setBrowserSites(original, replacing: empty.sites)
        try second.setBrowserAddressMode(.english)
        let loaded = try second.browserRules()
        precondition(loaded.addressBarMode == .english && loaded.sites == original)
        precondition(loaded.mode(forHost: "DOCS.example.com.") == .chinese)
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

    private static func checkDomains(engine: PinyinEngine, store: PinyinLexicon, syllables: Set<String>) throws {
        let catalog = Dictionary(uniqueKeysWithValues: store.availableDomains.map { ($0.rawValue, $0) })
        let examples = [("medical", "gaomeixuezheng", "高镁血症"), ("finance", "canyujiazhi", "残余价值"),
                        ("technology", "httpzhuangtaima", "HTTP状态码")]
        let initial = try store.candidateSettings()
        precondition(initial.domains.isEmpty && catalog.count > 30)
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

        // Neural context reranker (Zhiyi zhen-feather-1127 CoreML): disambiguates homophones using preceding context,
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
        try store.setNeuralRerankEnabled(false)
        let plainA = engine.candidates(for: "gongshi", limit: 9, context: "请检查数学")
        let plainB = engine.candidates(for: "gongshi", limit: 9, context: "请核对学校")
        precondition(plainA == plainB, "关闭神经重排后不应再按上下文改序")
        try store.setNeuralRerankEnabled(true)
        print("知意 CoreML 上下文神经重排、防冲突门控与个人词保护通过")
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

        // Longer sentences compose personal phrase + Rime tail and also expose prefix selection.
        let sentence = engine.candidates(for: "qiaodanzhishizhenhao", limit: 9)
        precondition(sentence.contains("乔丹之石真好"), "长句未组合个人词与后续拼音：\(sentence)")
        guard let prefixIndex = sentence.firstIndex(of: "乔丹之石") else {
            fatalError("长句缺少个人词前缀候选：\(sentence)")
        }
        precondition(engine.remainder(after: prefixIndex) == "zhenhao" && engine.select(prefixIndex) == "zhenhao")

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
