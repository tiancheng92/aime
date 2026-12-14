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
        try checkPredictionHabits(at: temporary.appendingPathComponent("habits.sqlite3"))
        try checkBrowserRules(at: temporary.appendingPathComponent("browser.sqlite3"))
        let engine = PinyinEngine(resources: resources, userDirectory: temporary, databaseURL: database)
        try checkSyllableCaret(resources: resources, directory: temporary)
        try checkCorrectionHints(resources: resources, directory: temporary)
        try checkOfflineCorrection(resources: resources, directory: temporary)
        try checkWordLearning(resources: resources, directory: temporary)
        try checkPersonalIndex(resources: resources, directory: temporary)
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
            precondition(index.exactByCode[first.code]?.map(\.word) == expected)
            precondition(index.fuzzyIndex(for: mask)["xinquexuan"]?.map(\.word) == expected)
            for value in [0, mask] {
                precondition(index.sortedCodes(fuzzyMask: value).map(\.entry.word) == expected)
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
        guard let reranker = NeuralReranker.shared(resources: resources) else { fatalError("知意模型加载失败") }
        // Feather 1206 test_vectors.safetensors cases 0, 2 and 4, before applying Rime's rank prior.
        let cases: [(String, String, [String], [Float])] = [
            ("今天天气很好，我们去公园", "sanbu", ["散步", "散布", "三部"], [1.975, -5.452, -6.358]),
            ("", "nihao", ["你好", "拟好", "泥好"], [2.242, -6.162, -5.883]),
            ("他说下班以后", "huij", ["回家", "会家", "回加"], [2.119, -7.059, -5.845]),
        ]
        for (context, spelling, candidates, expected) in cases {
            guard let scores = reranker.score(context: context, spelling: spelling, syllables: syllables, candidates: candidates)
            else { fatalError("知意模型推理失败：\(spelling)") }
            precondition(scores.count == expected.count && zip(scores, expected).allSatisfy { abs($0 - $1) < 0.5 },
                         "知意选词分数与上游样例偏差过大：\(spelling) → \(scores)")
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

        // Neural context reranker (Zhiyi zhen-feather-1206 CoreML): disambiguates homophones using preceding context,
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
        for (input, maxIndex) in [("woxihuanqiaodanzh", 0), ("woxihuanqiaodanzhishi", 0), ("woxihuanqdzs", 2)] {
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

    private static func checkOfflineCorrection(resources: URL, directory: URL) throws {
        let engine = PinyinEngine(resources: resources, userDirectory: directory,
                                  databaseURL: directory.appendingPathComponent("typos.sqlite3"))
        let store = engine.lexicon!
        precondition(engine.candidateSettings.offlineCorrectionEnabled)
        try benchmarkTypos(engine: engine, store: store)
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

    /// Generate the same 634 single-key errors from 20 common words for both sides of the comparison.
    private static func benchmarkTypos(engine: PinyinEngine, store: PinyinLexicon) throws {
        let pairs = [
            ("nihao", "你好"), ("zhongguo", "中国"), ("shurufa", "输入法"), ("shijie", "世界"),
            ("pengyou", "朋友"), ("mingtian", "明天"), ("gengxin", "更新"), ("fuwuqi", "服务器"),
            ("shujuku", "数据库"), ("peizhi", "配置"), ("kaifa", "开发"), ("wangluo", "网络"),
            ("xiazai", "下载"), ("denglu", "登录"), ("zhanghao", "账号"), ("yingyong", "应用"),
            ("jiankong", "监控"), ("gongneng", "功能"), ("banben", "版本"), ("jintian", "今天")
        ]
        var adjacent = [Character: [Character]]()
        for row in ["qwertyuiop", "asdfghjkl", "zxcvbnm"] {
            for (a, b) in zip(row, row.dropFirst()) {
                adjacent[a, default: []].append(b)
                adjacent[b, default: []].append(a)
            }
        }
        var errors = [(String, String)]()
        for (code, term) in pairs {
            let chars = Array(code)
            var variants = Set<String>()
            for i in chars.indices {
                let left = String(chars[..<i]), right = String(chars[(i + 1)...])
                variants.insert(left + right)
                variants.insert(left + String(repeating: String(chars[i]), count: 2) + right)
                for key in adjacent[chars[i]] ?? [] { variants.insert(left + String(key) + right) }
                if i + 1 < chars.count, chars[i] != chars[i + 1] {
                    var swapped = chars
                    swapped.swapAt(i, i + 1)
                    variants.insert(String(swapped))
                }
            }
            errors += variants.sorted().map { ($0, term) }
        }
        precondition(errors.count == 634)
        var baseline = [[String]](), elapsed = [Double](), deltas = [Double]()
        var oldHits = 0, hits = 0, oldFull = 0, full = 0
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
                } else if index < pairs.count {
                    precondition(top == baseline[index] && top.first == term, "正常拼音改序：\(code) → \(top)")
                } else {
                    precondition(baseline[index].isEmpty || top.first == baseline[index].first, "无上文时首选改变：\(code)")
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
        precondition(full * 10 >= errors.count * 7)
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
