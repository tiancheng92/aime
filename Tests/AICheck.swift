import Foundation
import CryptoKit
import os
import SQLite3

private final class MockAI: URLProtocol {
    private struct State: Sendable {
        var callCount = 0
        var last: URLRequest?
        var status = 200
        var hold = false
        var body = Data()
        var reply = ""
        var respond: (@Sendable (String) -> String)?
        var usageJSON: Data?
        var rejectedParameters: Set<String> = []
        var emptyJSONReplies = 0
        var queuedStatuses: [Int] = []
        var retryAfter: String?
    }
    private static let state = OSAllocatedUnfairLock(initialState: State())
    static var callCount: Int {
        get { state.withLock { $0.callCount } }
        set { state.withLock { $0.callCount = newValue } }
    }
    static var last: URLRequest? {
        get { state.withLock { $0.last } }
        set { state.withLock { $0.last = newValue } }
    }
    static var status: Int {
        get { state.withLock { $0.status } }
        set { state.withLock { $0.status = newValue } }
    }
    static var hold: Bool {
        get { state.withLock { $0.hold } }
        set { state.withLock { $0.hold = newValue } }
    }
    static var body: Data {
        get { state.withLock { $0.body } }
        set { state.withLock { $0.body = newValue } }
    }
    static var reply: String {
        get { state.withLock { $0.reply } }
        set { state.withLock { $0.reply = newValue } }
    }
    static var respond: (@Sendable (String) -> String)? {
        get { state.withLock { $0.respond } }
        set { state.withLock { $0.respond = newValue } }
    }
    /// Request parameters the mock server answers with HTTP 400, naming the parameter.
    static var rejectedParameters: Set<String> {
        get { state.withLock { $0.rejectedParameters } }
        set { state.withLock { $0.rejectedParameters = newValue } }
    }
    /// The next N requests in JSON mode receive empty content.
    static var emptyJSONReplies: Int {
        get { state.withLock { $0.emptyJSONReplies } }
        set { state.withLock { $0.emptyJSONReplies = newValue } }
    }
    /// Statuses for the next requests, before `status` applies again.
    static var queuedStatuses: [Int] {
        get { state.withLock { $0.queuedStatuses } }
        set { state.withLock { $0.queuedStatuses = newValue } }
    }
    /// The Retry-After header sent with HTTP 429.
    static var retryAfter: String? {
        get { state.withLock { $0.retryAfter } }
        set { state.withLock { $0.retryAfter = newValue } }
    }
    static func parameter(_ name: String) -> Any? {
        (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?[name]
    }
    static var temperature: Double? { parameter("temperature") as? Double }
    static var jsonMode: Bool { (parameter("response_format") as? [String: String]) == ["type": "json_object"] }
    static var usage: [String: Any]? {
        get { state.withLock { $0.usageJSON }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        set {
            let encoded = newValue.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            state.withLock { $0.usageJSON = encoded }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.callCount += 1
        Self.last = request
        Self.body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let read = stream.read(&buffer, maxLength: buffer.count)
                if read <= 0 { break }
                Self.body.append(contentsOf: buffer.prefix(read))
            }
        }
        if Self.hold { return }
        if let rejected = Self.rejectedParameters.sorted().first(where: { Self.parameter($0) != nil }) {
            let response = HTTPURLResponse(url: request.url!, statusCode: 400, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"error":{"message":"Unsupported parameter: '\#(rejected)'"}}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let emptyJSON = Self.jsonMode && Self.state.withLock { state -> Bool in
            guard state.emptyJSONReplies > 0 else { return false }
            state.emptyJSONReplies -= 1
            return true
        }
        let content = emptyJSON ? "" : Self.respond.map { $0((try? Self.fields().text) ?? "") } ?? Self.reply
        let status = Self.state.withLock { $0.queuedStatuses.isEmpty ? $0.status : $0.queuedStatuses.removeFirst() }
        let headers = status == 429 ? Self.retryAfter.map { ["Retry-After": $0] } : nil
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var resultBody: [String: Any] = ["choices": [["message": ["content": content]]]]
        resultBody["usage"] = Self.usage
        let result = try! JSONSerialization.data(withJSONObject: resultBody)
        client?.urlProtocol(self, didLoad: result)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}

    static func fields() throws -> (model: String, text: String, instruction: String) {
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        let messages = json["messages"] as! [[String: String]]
        precondition(messages.count == 2 && messages[1]["role"] == "user")
        return (json["model"] as! String, messages[1]["content"]!, messages[0]["content"]!)
    }

    static func checkThinking(deepSeekDisabled: Bool = false, openAIDisabled: Bool = false) throws {
        let json = try JSONSerialization.jsonObject(with: body) as! [String: Any]
        if deepSeekDisabled { precondition(json["thinking"] as? [String: String] == ["type": "disabled"]) }
        else { precondition(json["thinking"] == nil) }
        if openAIDisabled { precondition(json["reasoning_effort"] as? String == "none") }
        else { precondition(json["reasoning_effort"] == nil) }
    }
}

private func checkPricing() throws {
    let deepSeek = AIEndpoint(baseURL: "https://api.deepseek.com/v1", model: "deepseek-flash")
    let router = AIEndpoint(baseURL: "https://openrouter.ai/api/v1", model: "sample")
    let openAI = AIEndpoint(baseURL: "https://api.openai.com/v1", model: "gpt-5.2-2025-12-11")
    let proxy = AIEndpoint(baseURL: "https://proxy.invalid/v1", model: "deepseek-flash")
    let usage: [String: Any] = ["prompt_tokens": 1_000, "prompt_cache_hit_tokens": 500, "completion_tokens": 20]
    let peak = "2026-12-07T09:00:00+08:00"
    func read(_ endpoint: AIEndpoint, _ fields: [String: Any], _ time: String = "2026-12-07T09:00:00+08:00",
              tier: String = "default") throws -> AIResponseUsage {
        let reply: [String: Any] = ["usage": fields, "service_tier": tier]
        return AIResponseUsage(reply, endpoint: endpoint, at: ISO8601DateFormatter().date(from: time)!)!
    }
    for (time, expected) in [(peak, 0.00118), ("2026-12-07T12:00:00+08:00", 0.00059),
                             ("2026-12-06T10:00:00+08:00", 0.00059), ("2027-02-08T09:30:00+08:00", 0.00059)] {
        let value = try read(deepSeek, usage, time)
        precondition(abs(value.cny! - expected) < 1e-12 && value.usd == nil)
    }
    let cached: [String: Any] = ["prompt_tokens": 1_000, "completion_tokens": 20, "prompt_tokens_details": ["cached_tokens": 500]]
    let standard = try read(openAI, cached)
    let priority = try read(openAI, cached, tier: "priority")
    precondition(standard.cachedInput == 500 && abs(standard.usd! - 0.0012425) < 1e-12 && priority.usd == nil)
    let reported = try read(router, ["cost": 0.000123])
    let zero = try read(router, ["cost": 0])
    let invalid = try read(router, ["cost": true, "prompt_tokens": 10, "prompt_cache_hit_tokens": 11])
    let unpriced = try read(proxy, usage.merging(["cost": 0.1]) { $1 })
    precondition(reported.usd == 0.000123 && zero.usd == 0 && invalid.usd == nil && invalid.cachedInput == nil
                 && invalid.input == 10 && unpriced.usd == nil && unpriced.cny == nil)
    let noBreakdown = try read(deepSeek, ["prompt_tokens": 70, "completion_tokens": 4])
    let onlySplit = try read(deepSeek, ["prompt_cache_hit_tokens": 20, "prompt_cache_miss_tokens": 50, "completion_tokens": 4])
    precondition(noBreakdown.cny == nil && onlySplit.cachedInput == 20 && onlySplit.input == 70 && onlySplit.cny != nil)
}

private func checkMenuActions(_ service: AIService, settings: AISettings) async throws {
    func wire() throws -> [String: Any] {
        let text = try MockAI.fields().text
        return try JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
    }
    func conversion(_ source: String, _ result: String, excluding: [String] = []) async throws -> String {
        let data = try JSONSerialization.data(withJSONObject: ["segments": [["source": source, "text": result]]])
        MockAI.reply = String(decoding: data, as: UTF8.self)
        return try await service.convertText(source, before: "开会", after: "", fuzzyGroups: ["in/ing"], excluding: excluding)
    }
    let stats = UsageStatistics(databaseURL: settings.databaseURL)
    let before = try stats.days()[0]
    MockAI.usage = ["prompt_tokens": 13, "completion_tokens": 4, "total_tokens": 18, "prompt_cache_hit_tokens": 5]
    let fixed = try await conversion("please chekc the config", "please check the config")
    let cached = try await conversion("please chekc the config", "another")
    precondition(fixed == "please check the config" && cached == fixed)
    let received = try wire()
    precondition(received["before"] as? String == "开会" && received["fuzzyGroups"] as? [String] == ["in/ing"])
    let after = try stats.days()[0]
    precondition(after.requests == before.requests + 1 && after.totalTokens == before.totalTokens + 18
                 && after.inputTokens == before.inputTokens + 13 && after.outputTokens == before.outputTokens + 4)
    precondition(after.localHits == before.localHits + 1 && after.cacheInputTokens == before.cacheInputTokens + 13
                 && after.cachedInputTokens == before.cachedInputTokens + 5)
    let pinyin = "womenmingtianshangwujiudiankaihui,qingzhuanshidaochang"
    let phrases = [["source": "womenmingtianshangwujiudiankaihui", "text": "我们明天上午九点开会"],
                   ["source": ",", "text": "，"], ["source": "qingzhuanshidaochang", "text": "请准时到场"]]
    func response(_ segments: [[String: String]]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: ["segments": segments]), as: UTF8.self)
    }
    MockAI.reply = try response(phrases + [["source": "⟦P1⟧", "text": "⟦P1⟧"]])
    let failedAt = MockAI.callCount
    do {
        _ = try await service.convertText(pinyin, before: "", after: "\n幂等", fuzzyGroups: [], excluding: [])
        preconditionFailure("原文不含标记时必须拒绝回复伪造的标记")
    } catch is AIError {}
    let prompt = try MockAI.fields().instruction
    precondition(!prompt.contains("⟦P") && MockAI.callCount == failedAt + 2, "普通拼音不应提示占位符或无限重试")
    let wrongComma = try response([phrases[0], ["source": "，", "text": "，"], phrases[2]])
    let valid = try response(phrases)
    let retryAt = MockAI.callCount
    MockAI.respond = { _ in MockAI.callCount == retryAt + 1 ? wrongComma : valid }
    let sentence = try await service.convertText(pinyin, before: "", after: "\n幂等", fuzzyGroups: [], excluding: [])
    MockAI.respond = nil
    precondition(sentence == "我们明天上午九点开会，请准时到场" && MockAI.callCount == retryAt + 2)
    let mixed = try await conversion("wo yijing reveiw le zhege PR", "我已经 review 了这个 PR")
    precondition(mixed == "我已经 review 了这个 PR")
    let another = try await conversion("gongshi", "工时", excluding: ["公式"])
    let alternativeWire = try MockAI.fields().text
    let alternativeRequest = try wire()
    precondition(another == "工时" && alternativeRequest["excluding"] as? [String] == ["公式"])
    precondition(alternativeWire.range(of: #""text":"#)!.lowerBound < alternativeWire.range(of: #""excluding":"#)!.lowerBound,
                 "换词请求应将变化的 excluding 放在末尾，保证服务端前缀缓存命中")
    MockAI.reply = #"{"segments":[{"source":"gongshi","text":"公式"}],"alternatives":[[{"source":"gongshi","text":"工时"}],[{"source":"gongshi","text":"公示"}]]}"#
    let third = try await service.convertText("gongshi", before: "开会", after: "", fuzzyGroups: ["in/ing"], excluding: ["公式", "工时"])
    precondition(third == "公示", "模型重复首项时应使用尚未展示的备选")
    do {
        _ = try await service.convertText("gongshi", before: "开会", after: "", fuzzyGroups: ["in/ing"], excluding: ["公式", "工时", "公示"])
        preconditionFailure("所有备选已展示时不应重复换词")
    } catch let error as AIError { precondition(error.localizedDescription.contains("没有其他")) }
    let attempts = try stats.days()[0]
    for (source, bad) in [("open https://example.com/foo", "open https://example.net/foo"),
                          ("rename user_id", "rename user id"), ("nihao", "你好！今天如何？")] {
        do { _ = try await conversion(source, bad); preconditionFailure("转换改变了受保护的文字或续写") }
        catch is AIError {}
    }
    let rejected = try stats.days()[0]
    // Each rejected reply is retried once with a stricter prompt, and both requests are billed.
    precondition(rejected.requests == attempts.requests + 6 && rejected.inputTokens == attempts.inputTokens + 78)
    MockAI.usage = nil
    MockAI.reply = "代码评审通过。"
    let explanation = try await service.explain("LGTM", before: "code review", after: "")
    let explained = try wire()
    precondition(explanation == MockAI.reply && explained["before"] as? String == "code review")
    let incomplete = try stats.days()[0]
    precondition(incomplete.incompleteRequests == rejected.incompleteRequests + 1)
    MockAI.reply = #"{"from":"简体中文","to":"英语","text":"The change is ready."}"#
    let auto = try await service.translate("这项改动准备好了。")
    let autoRequest = try wire()
    precondition(auto.from == "简体中文" && auto.to == "英语" && autoRequest["targetLanguage"] == nil)
    let old = try settings.configuration()
    var custom = old
    custom.translationLanguages = TranslationLanguages(first: "法语", second: "日语")
    try settings.save(custom, replacing: old, keys: [:])
    let cold = try AISettings(databaseURL: settings.databaseURL).configuration()
    precondition(cold.translationLanguages == custom.translationLanguages)
    MockAI.reply = #"{"from":"日语","to":"法语","text":"Bonjour"}"#
    let reverse = try await service.translate("こんにちは", targetLanguage: "法语")
    let reverseRequest = try wire()
    precondition(reverse.to == "法语" && reverseRequest["targetLanguage"] as? String == "法语"
                 && reverseRequest["languages"] as? [String] == ["法语", "日语"])
    do { _ = try await service.translate("こんにちは", targetLanguage: "日语"); preconditionFailure("接受了错误方向的翻译") }
    catch is AIError {}
    try settings.save(old, replacing: custom, keys: [:])

    var router = old
    router[router.provider] = AIEndpoint(baseURL: "https://openrouter.ai/api/v1", model: "test/model")
    try settings.save(router, replacing: old, keys: [router.provider: ""])
    MockAI.usage = ["cost": 0.000123, "prompt_tokens": 20, "completion_tokens": 1,
                    "prompt_tokens_details": ["cached_tokens": 12]]
    let start = try stats.days()[0]
    _ = try await service.polish("模拟计费")
    _ = try await service.polish("模拟计费")
    let billed = try stats.days()[0]
    precondition(billed.usdNanounits == start.usdNanounits + 123_000 && billed.usdRequests == start.usdRequests + 1
                 && billed.cachedInputTokens == start.cachedInputTokens + 12 && billed.localHits == start.localHits + 1)

    // HTTP errors without usage and mid-flight cancelled requests must not inflate incomplete counts.
    MockAI.usage = nil
    MockAI.status = 500
    do { _ = try await service.polish("错误响应不计用量不全"); preconditionFailure("HTTP 500 应失败") }
    catch is AIError {}
    MockAI.status = 200
    MockAI.hold = true
    let inflight = Task { try await service.polish("中途取消不计用量不全") }
    try await Task.sleep(for: .milliseconds(30))
    inflight.cancel()
    _ = try? await inflight.value
    MockAI.hold = false
    let afterErrors = try stats.days()[0]
    precondition(afterErrors.requests == billed.requests && afterErrors.incompleteRequests == billed.incompleteRequests
                 && afterErrors.missingInput == billed.missingInput && afterErrors.trackedRequests == billed.trackedRequests,
                 "中途取消或 HTTP 错误不应计入用量不全或请求数")
}

@MainActor
private func checkPersonalConversion(_ service: AIService, settings: AISettings) async throws {
    defer { MockAI.respond = nil }
    @Sendable func json(_ object: Any) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    @Sendable func fields(_ user: String) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: Data(user.utf8))) as! [String: Any]
    }
    // Run directly with the same bundled word and syllable indexes as the installed app.
    let resources = CommandLine.arguments.count == 2 ? URL(fileURLWithPath: CommandLine.arguments[1])
        : URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("dist/AIME.app/Contents/Resources/Rime")
    let lexicon = try PinyinLexicon(url: settings.databaseURL, domainDatabaseURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
    try lexicon.setLearningThreshold(3)
    let input = AITextCandidate(segments: [.init(source: "devflow", text: "Dev Flow")])
    let repeatedWords = Array(repeating: AITextSegment(source: "shijie", text: "世界"), count: 64)
    let regions = AITextCandidate(segments: [.init(source: "🔈", text: "🔈", isProtected: true)] + repeatedWords + input.segments)
    let body = String(repeating: "世界", count: 63)
    precondition(regions.correction(in: "🔈" + body + "时节Dev Flow")?.form == "时节")
    precondition(regions.correction(in: "🔈" + body + "世界DevFlow")?.form == "DevFlow")
    precondition(regions.correction(in: "🔈" + body + "时节DevFlow") == nil)
    precondition(regions.correction(in: "🔈" + body + "时代Dev Flow") == nil)
    for _ in 0..<2 { try lexicon.recordAICorrection(candidate: input, edited: "DevFlow") }
    var hints = try lexicon.conversionHints(for: "devflow", isEnglish: { _ in false })
    precondition(hints.automatic.isEmpty)
    try lexicon.recordAICorrection(candidate: input, edited: "DevFlow")
    try lexicon.recordAICorrection(candidate: input, edited: "重跑构建")
    let samples = "devflow fangan fang’an fang　an review you reveiw don't ai-ime"
    precondition(AIConversionHints.tokens(in: "don't devflow’s ai-ime fang＇an").map { $0.1 } == ["fang", "an"])
    hints = try lexicon.conversionHints(for: samples, isEnglish: { ["review", "you"].contains($0) })
    precondition(hints.automatic == ["devflow": "DevFlow"])
    precondition(hints.readings.count == 1 && hints.readings[0].spelling == "fangan"
                 && Set(hints.readings[0].options.compactMap { $0["reading"] }) == ["fang an", "fan gan"])
    func convert(_ text: String, before: String = "", after: String = "", excluding: [String] = []) async throws -> [AITextCandidate] {
        try await service.convertTextCandidates(text, before: before, after: after, fuzzyGroups: [], excluding: excluding, lexicon: lexicon)
    }
    let fixed = try await { () async throws -> AITextCandidate in
        MockAI.respond = { user in
            precondition(fields(user)["text"] as? String == "DevFlow")
            return json(["segments": [["source": "DevFlow", "text": "DevFlow"]]])
        }
        return try await convert("devflow")[0]
    }()
    precondition(fixed.segments[0].source == "devflow" && fixed.segments[0].appliedForm)
    // A speculative candidate cannot demote a word that was never applied to the document.
    try lexicon.recordAICorrection(candidate: input, edited: "devflow")
    try lexicon.recordAICorrection(candidate: fixed, edited: "devflow")
    hints = try lexicon.conversionHints(for: "devflow", isEnglish: { _ in false })
    precondition(hints.automatic["devflow"] == "DevFlow")
    try lexicon.recordAICorrection(candidate: fixed, edited: "devflow")
    hints = try lexicon.conversionHints(for: "devflow", isEnglish: { _ in false })
    precondition(hints.automatic.isEmpty && hints.personal.contains { $0["form"] == "DevFlow" })
    let secret = "synthetic-fixture-987"
    let code = "printf  'two spaces'"
    let link = "https://example.test/b?x=7#end"
    let source = "qing `" + code + "`，执行 kubectl get pods -n staging，再看" + link + " 与 /tmp/example.txt。"
    let before = "api_key=" + secret + "。", history = ["上次的 " + secret + "，" + code]
    let marker = try NSRegularExpression(pattern: #"⟦P[A-Fa-f0-9-]+:[0-9]+⟧"#)
    @Sendable func pieces(_ text: String) -> [[String: String]] {
        let s = text as NSString
        var result: [[String: String]] = [], end = 0
        func append(_ value: String) {
            if !value.isEmpty { result.append(["source": value, "text": value.replacingOccurrences(of: "qing", with: "请")]) }
        }
        for match in marker.matches(in: text, range: NSRange(location: 0, length: s.length)) {
            append(s.substring(with: NSRange(location: end, length: match.range.location - end)))
            append(s.substring(with: match.range)); end = NSMaxRange(match.range)
        }
        append(s.substring(from: end))
        return result
    }
    for defect in ["none", "swapped", "duplicate", "fromContext", "wrongPosition", "wrongSentence", "split", "omitted", "forged"] {
        MockAI.respond = { user in
            let object = fields(user)
            for reserved in [secret, code, link, "kubectl get pods", "/tmp/example.txt"] {
                precondition(!user.contains(reserved), "请求泄露了技术片段")
            }
            let text = object["text"] as! String
            var parts = pieces(text)
            let protected = parts.indices.filter { parts[$0]["source"]!.hasPrefix("⟦P") }
            precondition(protected.count == 4)
            let first = protected[0], second = protected[1]
            let token = parts[first]["text"]!
            switch defect {
            case "swapped": parts[first]["text"] = parts[second]["text"]; parts[second]["text"] = token
            case "duplicate": parts[second]["text"] = token
            case "fromContext": parts[first]["text"] = pieces(object["before"] as! String)[0]["text"]
            case "wrongPosition": parts[first-1]["text"]! += token; parts[first]["text"] = ""
            case "wrongSentence": parts[first-1]["text"] = "请。"
            case "split":
                parts.replaceSubrange(first...first, with: [["source": String(token.prefix(3)), "text": ""],
                                                            ["source": String(token.dropFirst(3)), "text": "x"]])
            case "omitted": parts.remove(at: first)
            case "forged": parts[first]["text"] = "⟦Pmadeup:0⟧"
            default: break
            }
            return json(["segments": parts])
        }
        do {
            let next = try await convert(source, before: before, excluding: history)
            precondition(defect == "none" && next.map(\.text) == [source.replacingOccurrences(of: "qing", with: "请")])
        } catch is AIError { precondition(defect != "none", "合法候选应逐字还原") }
        let prompt = try MockAI.fields().instruction
        precondition(prompt.contains(AITextProtection.instructions))
    }
    let signature = "ZZFakeSignedQueryValue99"
    let clipped = ["thetic-fixture", "oldZZFakeSign-cropped", "fixture-98"]
    MockAI.respond = { user in
        for original in [secret, signature] + clipped {
            precondition(!user.contains(original), "截断的凭据片段进入了外发字段")
        }
        return json(["segments": [["source": "nihao", "text": "你好"]]])
    }
    let clippedResult = try await convert("nihao", before: "api_key=" + secret + "； https://example.test/?sig=" + signature + "。",
                                          after: "后文 " + clipped[0], excluding: Array(clipped.suffix(2)))
    precondition(clippedResult.map(\.text) == ["你好"])
    let configuration = #"""
        {"password":"first987\"last654","label":"可见"}
        DB_PASSWORD=dbfixture42; OPENAI_API_KEY='api\'fixture73'，保留正文
        AWS_SECRET_ACCESS_KEY=cloudfixture89
        """#
    let tail = " password=\"" + String(repeating: "tail987", count: 40) + "\""
    MockAI.respond = { user in
        for fragment in ["first987", "last654", "dbfixture42", "fixture73", "cloudfixture89", "tail987"] {
            precondition(!user.contains(fragment), "含转义、环境变量前缀或被截断的凭据进入了请求")
        }
        let text = fields(user)["text"] as! String
        precondition(text.contains(#","label":"可见""#) && text.contains("; ") && text.contains("，保留正文"))
        return json(["segments": pieces(text)])
    }
    let roundTrip = try await convert(configuration, after: String(tail.prefix(256)))
    precondition(roundTrip.first?.text == configuration, "受保护的配置须逐字还原")
    let literal = "⟦PAAAA-BBBB:0⟧"
    let repeated = literal + " 与 " + literal
    MockAI.respond = { user in
        precondition(!user.contains(literal))
        let parts = pieces(fields(user)["text"] as! String)
        precondition(parts.first?["source"] != parts.last?["source"])
        return json(["segments": parts])
    }
    let literalResult = try await convert(repeated)
    precondition(literalResult.map(\.text) == [repeated])
    // A token cut by the selection or context boundary is masked, and the request still goes out.
    for (left, selection, right, hidden) in [
        ("地址 https://example.test/?sig=", "fixtureXYZ", "。", "fixtureXYZ"),
        ("打开 /Users/test/Docs/", "fixture", ".txt。", "fixture"),
        ("代码如下\n", "```sh\nprintf fixture", "", "printf"),
        ("上一行代码\n", "fixture\n```", "", "fixture")
    ] {
        MockAI.respond = { user in
            precondition(!user.contains(hidden), "被边界截断的技术片段不应发出：\(hidden)")
            return json(["segments": pieces(fields(user)["text"] as! String)])
        }
        let sent = MockAI.callCount
        _ = try? await convert(selection, before: left, after: right)
        precondition(MockAI.callCount > sent, "截断的技术片段应遮盖后照常请求，而不是报错")
    }
    let quotedPath = #""/Users/test/Secret Files/test key.json""#
    MockAI.respond = { user in
        precondition(!user.contains("Secret Files") && !user.contains("key.json"))
        return json(["segments": pieces(fields(user)["text"] as! String)])
    }
    let pathResult = try await convert("打开 " + quotedPath)
    precondition(pathResult[0].text == "打开 " + quotedPath)
    let privateWord = "localfixtureword"
    MockAI.respond = { user in
        precondition(!user.contains(privateWord))
        return json(["segments": pieces(fields(user)["text"] as! String)])
    }
    let confidential = try await convert(privateWord, before: "password=" + privateWord + "。")
    precondition(confidential[0].segments[0].isProtected && confidential[0].correction(in: "LocalFixtureWord") == nil)
    let ordinary = "qing `" + code + "`。"
    MockAI.respond = { user in
        precondition(!user.contains(code))
        if user.hasPrefix("{"), let object = try? JSONSerialization.jsonObject(with: Data(user.utf8)) as? [String: Any] {
            if object["languages"] != nil {
                return json(["from": (object["languages"] as! [String])[0], "to": (object["languages"] as! [String])[1], "segments": pieces(object["text"] as! String)])
            }
            return "这是一个命令。"
        }
        return json(["segments": pieces(user)])
    }
    let polished = try await service.polish(ordinary)
    let explained = try await service.explain(ordinary, before: "", after: "")
    let translated = try await service.translate(ordinary)
    precondition(polished == ordinary.replacingOccurrences(of: "qing", with: "请") && explained == "这是一个命令。"
                 && translated.text == polished)
    MockAI.respond = { user in
        var segments = pieces(fields(user)["text"] as! String)
        segments[0]["text"] = "执行步骤：" + segments[0]["text"]!
        return json(["segments": segments])
    }
    do {
        _ = try await service.polish(ordinary, before: "执行步骤：", dictation: true)
        preconditionFailure("分段润色不能把前文写回受保护内容旁边")
    } catch is AIError {}
    for context in ["Authorization: Bearer ", "api_key=", "-----BEGIN PRIVATE KEY-----\n"] {
        MockAI.respond = { user in
            precondition(!user.contains("sensitive") && !user.contains("ending"), "跨字段的凭据片段不应发出")
            return json(["segments": pieces(fields(user)["text"] as! String)])
        }
        let sent = MockAI.callCount
        _ = try? await convert("sensitive", before: context, after: "ending")
        precondition(MockAI.callCount > sent, "跨字段的凭据应遮盖后照常请求")
    }
    // Pinyin typed after a shell command is ordinary text, not command arguments.
    let pinyinAfterCommand = "yixiadaimai ranhoufengxi zhege bug"
    for (left, selection) in [("git clone ", pinyinAfterCommand), ("", "git clone " + pinyinAfterCommand)] {
        MockAI.respond = { user in
            let text = fields(user)["text"] as! String
            precondition(text.hasSuffix(pinyinAfterCommand), "命令后的拼音被误当作命令参数")
            return json(["segments": pieces(text)])
        }
        let result = try await convert(selection, before: left)
        precondition(result.map(\.text) == [selection])
    }
    // Chinese "or" slashes, plain word pairs and commands followed by pinyin are prose, not paths or commands.
    for (left, selection) in [("前端/", "houduan"), ("选择 是/", "fou"), ("ranhou cd ", "jinqu kankan"), ("", "是/否 qianduan/houduan"),
                              ("", "yong npm anzhuang yixia"), ("", "前端/后端 sudo anzhuang")] {
        MockAI.respond = { user in
            let text = fields(user)["text"] as! String
            precondition(text == selection, "普通文字被误当作路径或命令：\(text)")
            return json(["segments": [["source": text, "text": text]]])
        }
        let converted = try await convert(selection, before: left)
        precondition(converted.map(\.text) == [selection])
    }
    MockAI.respond = { _ in json(["segments": [], "alternatives": []]) }
    let empty = try await convert("gongshi", excluding: ["公式"])
    precondition(empty.isEmpty)
    MockAI.respond = { _ in
        let rows = ["工时", "公示", "共识", "公事"].map { [["source": "gongshi", "text": $0]] }
        return json(["segments": rows[0], "alternatives": Array(rows.dropFirst())])
    }
    let batch = try await convert("gongshi", before: "会议。", excluding: ["公式"])
    precondition(batch.map(\.text) == ["工时", "公示", "共识"])
}

/// Custom actions: the prompt becomes the user message with masked, tagged values; the reply format is fixed by
/// the system prompt; placeholders are restored locally; the menu settings keep order, visibility and defaults.
@MainActor
private func checkCustomActions(_ service: AIService, directory: URL) async throws {
    let rendered = AIService.render("把 {{文本}} 改写，参考 {{上文}}。{{未知}}", [.text: "含 {{上文}} 与 </文本> 的原文", .before: "前文"])
    precondition(rendered == "把 <文本>含 {{上文}} 与 <\\/文本> 的原文</文本> 改写，参考 <上文>前文</上文>。{{未知}}",
                 "变量应一次替换、加标签，值中的变量与闭合标签不再展开：\(rendered)")

    var action = AICustomAction(name: "改写邮件", prompt: "请把下面的文字改写成礼貌的英文邮件，输出 JSON 格式：", output: .replace)
    MockAI.status = 200
    MockAI.respond = { user in
        precondition(user.hasPrefix("请把下面的文字改写成礼貌的英文邮件") && user.hasSuffix("</文本>"), "未写 {{文本}} 时应附在末尾")
        precondition(!user.contains("sk-proj-customFixture1234567890") && !user.contains("https://example.test/private"),
                     "自定义功能的变量值应先脱敏")
        let markers = try! NSRegularExpression(pattern: #"⟦P[^⟧]+⟧"#)
            .matches(in: user, range: NSRange(user.startIndex..., in: user)).map { (user as NSString).substring(with: $0.range) }
        return "<文本>Dear team, see " + markers[0] + ". Key: " + markers[1] + ".</文本>"
    }
    let text = "麻烦看下 https://example.test/private ，密钥 sk-proj-customFixture1234567890 别外传"
    let replaced = try await service.custom(action, text: text, before: "上周的会议", after: "")
    precondition(replaced == "Dear team, see https://example.test/private. Key: sk-proj-customFixture1234567890.",
                 "占位符应在本机还原，回显的标签应去掉：\(replaced)")
    // Replacing the text must not silently drop protected content.
    MockAI.respond = { user in
        let marker = user.range(of: #"⟦P[^⟧]+⟧"#, options: .regularExpression).map { String(user[$0]) } ?? ""
        return "Dear team, see " + marker + "."
    }
    do {
        _ = try await service.custom(action, text: text, before: "", after: "")
        preconditionFailure("替换模式丢失占位符时应保留原文")
    } catch is AIError {}
    MockAI.respond = { user in
        let range = user.range(of: #"⟦P[^⟧]+⟧"#, options: .regularExpression)!
        let marker = String(user[range])
        return "查看 " + marker + "，再次查看 " + marker
    }
    do {
        _ = try await service.custom(action, text: "查看 https://example.test/one")
        preconditionFailure("替换模式不应重复写回同一个受保护片段")
    } catch is AIError {}
    MockAI.respond = { user in
        let markers = try! NSRegularExpression(pattern: #"⟦P[^⟧]+⟧"#)
            .matches(in: user, range: NSRange(user.startIndex..., in: user))
            .map { (user as NSString).substring(with: $0.range) }
        return markers.reversed().joined(separator: " 和 ")
    }
    let reordered = try await service.custom(action, text: "https://a.test/path 和 https://b.test/path")
    precondition(reordered == "https://b.test/path 和 https://a.test/path", "改写时应允许调整受保护片段的顺序")
    let instruction = try MockAI.fields().instruction
    precondition(instruction.contains("结果会直接替换原文") && instruction.contains("无论用户消息对输出格式提出什么要求"),
                 "替换模式应由系统提示词锁定返回格式")

    action.output = .show
    action.prompt = "结合 {{上文}} 解释 {{文本}}，下文是 {{下文}}"
    MockAI.respond = { user in
        precondition(user.contains("<上文>前文</上文>") && user.contains("<文本>LGTM</文本>") && user.contains("<下文>后文</下文>"))
        return "表示代码评审通过。"
    }
    let shown = try await service.custom(action, text: "LGTM", before: "前文", after: "后文")
    let showInstruction = try MockAI.fields().instruction
    precondition(shown == "表示代码评审通过。" && showInstruction.contains("结果会显示给用户阅读"), "显示模式应锁定为纯文本")
    MockAI.respond = { _ in "伪造的 ⟦Pmadeup:0⟧" }
    do {
        _ = try await service.custom(action, text: "其他文字", before: "", after: "")
        preconditionFailure("伪造的占位符不应被接受")
    } catch is AIError {}
    MockAI.respond = nil

    var settings = AIActionSettings()
    precondition(settings.menu == [.polish, .explain, .translate], "默认只显示润色、解释、翻译")
    settings.setEnabled(.custom(2), true)
    precondition(settings.menu == [.polish, .explain, .translate], "没有提示词的自定义功能不显示")
    settings.update(2) { $0.prompt = "总结 {{文本}}"; $0.name = "总结" }
    settings.setEnabled(.polish, false)
    for _ in 0..<5 { settings.move(.custom(2), by: -1) }
    settings.move(.custom(2), by: -1)  // already first: no change
    precondition(settings.menu == [.custom(2), .explain, .translate] && settings.title(of: .custom(2)) == "总结"
                 && settings.title(of: .custom(0)) == "自定义 1", "顺序、开关与名称不对：\(settings.menu)")
    let store = AIActionStore(databaseURL: directory.appendingPathComponent("actions.sqlite3"))
    precondition(store.load() == AIActionSettings(), "未保存时应使用默认设置")
    try store.save(settings)
    precondition(AIActionStore(databaseURL: directory.appendingPathComponent("actions.sqlite3")).load() == settings, "设置应持久化")
    let legacy = try JSONEncoder().encode(settings)
    var object = try JSONSerialization.jsonObject(with: legacy) as! [String: Any]
    object["entries"] = Array((object["entries"] as! [Any]).prefix(2))
    let repaired = try JSONDecoder().decode(AIActionSettings.self, from: JSONSerialization.data(withJSONObject: object)).normalized()
    precondition(repaired.entries.count == AIMenuItem.all.count && repaired.isEnabled(.translate) && !repaired.isEnabled(.custom(4)),
                 "缺项的设置应补齐默认值")
}

/// Masking hides code and credentials but leaves prose readable, and never refuses a request.
private func checkProtectionLeniency() throws {
    let prose = "做 A/B 测试和 CI/CD，完成 1/2，24/7 在线，I/O 慢；我的 iPhone、iPad 和 macOS、iOS 都用 iCloud；password: 请联系管理员"
    let plain = try AITextProtection(fields: [prose])
    let run = String(repeating: "a", count: 4096)
    for (message, count) in [(run, 0), (run + "，name+tag@test.dev", 1),
                             (run + "@test.dev", 1), ("a@b.co1z@c.dev", 2)] {
        let masked = plain.mask(message)
        precondition(!masked.contains("@") && plain.markerCount(in: masked) == count)
        precondition(plain.restoringMarkers(in: masked) == message)
    }
    let pieces = ["联系 alice+", "support@", "example.test 了解详情"]
    let split = try AITextProtection(fields: pieces, adjacent: pieces)
    for piece in pieces {
        let masked = split.mask(piece)
        precondition(split.markerCount(in: masked) == 1 && split.restoringMarkers(in: masked) == piece)
    }
    precondition(plain.mask(prose) == prose, "斜杠短语、产品名和中文说明不应被当成代码或凭据：\(plain.mask(prose))")
    // Credentials may hold non-ASCII letters; identifiers that merely start like a product name are still code.
    for (value, hidden) in [("secret=café2024", "café2024"), ("password=Pässwörd9", "Pässwörd9")] {
        let masked = try AITextProtection(fields: [value]).mask(value)
        precondition(!masked.contains(hidden), "\(hidden) 应被遮盖：\(masked)")
    }
    for identifier in ["iCloudSyncManager", "eTagCacheKey"] {
        let line = "调用 \(identifier) 刷新"
        let masked = try AITextProtection(fields: [line]).mask(line)
        precondition(!masked.contains(identifier), "\(identifier) 应被遮盖：\(masked)")
    }
    // Editor 转换 of pinyin typed right after a URL: the draft itself is converted, not masked.
    let afterURL = try AITextProtection(fields: ["nihao", "打开 https://example.com/", ""],
                                        adjacent: ["打开 https://example.com/", "nihao", ""], typed: "nihao")
    precondition(afterURL.mask("nihao") == "nihao", "紧接网址的拼音草稿不应被遮盖")
    let code = "调用 getValue 读取 src/app.ts、docs/a/b 和 user_id，token=abc123secret"
    let technical = try AITextProtection(fields: [code])
    let masked = technical.mask(code)
    for hidden in ["getValue", "src/app.ts", "docs/a/b", "user_id", "abc123secret"] {
        precondition(!masked.contains(hidden), "\(hidden) 应被遮盖")
    }
    precondition(technical.markerCount(in: masked) == 5 && masked.count < code.count + 5 * 14, "占位符应足够短")
    // Typing pinyin right after a path, URL or identifier, or inside a code block, is neither refused nor masked.
    for before in ["打开 src/app.ts", "见 https://example.test/x", "字段 user_id", "```swift\nlet a = 1\n", "let a = 1\n```\n正文"] {
        let typed = try AITextProtection(fields: ["wenjian", before, ""], adjacent: [before, "wenjian", ""], typed: "wenjian")
        precondition(typed.mask("wenjian", codeIdentifiers: false) == "wenjian", "紧接 \(before) 输入的拼音不应被遮盖")
        precondition(!typed.mask(before).contains("let a") && !typed.mask(before).contains("app.ts"), "前文中的代码仍应遮盖")
    }
    // A placeholder is never cut in half when the context is clipped.
    let long = try AITextProtection(fields: ["前文 https://example.test/long 后面"])
    let context = long.mask("前文 https://example.test/long 后面")
    for count in 1...context.count {
        let head = AITextProtection.prefix(context, count), tail = AITextProtection.suffix(context, count)
        precondition(head.contains("⟦") == head.contains("⟧") && tail.contains("⟦") == tail.contains("⟧"), "截断的上下文含半个占位符")
    }
}

/// Transient failures are retried a bounded number of times, a rejected reply once with a stricter prompt,
/// configuration errors never; at most `limit` requests start per window, and a newer suggestion supersedes older ones.
private func checkRetries(settings: AISettings, session: URLSession) async throws {
    let throttle = AIRequestThrottle(limit: 3, per: .milliseconds(300))
    let clock = ContinuousClock()
    let begun = clock.now
    for _ in 0..<4 { try await throttle.acquire(throttle.ticket(in: nil)) }
    precondition(clock.now - begun >= .milliseconds(250), "超过限流的请求应等待空出的名额")
    let older = await throttle.ticket(in: .suggestion)
    let plain = await throttle.ticket(in: nil)
    let newer = await throttle.ticket(in: .suggestion)
    do { try await throttle.acquire(older); preconditionFailure("被取代的联想不应再发送") } catch is CancellationError {}
    try await throttle.acquire(plain)
    try await throttle.acquire(newer)

    let service = AIService(settings: settings, session: session, throttle: AIRequestThrottle(limit: 1000),
                            retryDelay: .milliseconds(1))
    MockAI.status = 200
    MockAI.reply = "重试后成功。"
    var start = MockAI.callCount
    MockAI.queuedStatuses = [503, 502]
    let recovered = try await service.polish("偶发故障重试")
    precondition(recovered == "重试后成功。" && MockAI.callCount == start + 3, "5xx 应重试且最多重试两次")
    start = MockAI.callCount
    MockAI.queuedStatuses = [503, 503, 503, 503]
    do { _ = try await service.polish("持续故障放弃"); preconditionFailure("持续 5xx 应失败") } catch is AIError {}
    precondition(MockAI.callCount == start + 3, "重试次数应有上限")
    MockAI.queuedStatuses = []
    for (status, after, calls) in [(401, nil, 1), (429, "60", 1), (429, "1e100", 1),
                                   (429, "1e500", 1), (429, "0", 2)] as [(Int, String?, Int)] {
        start = MockAI.callCount
        MockAI.queuedStatuses = [status]
        MockAI.retryAfter = after
        let text = "状态\(status)\(after ?? "")"
        if calls == 1 {
            do { _ = try await service.polish(text); preconditionFailure("HTTP \(status) 应失败") } catch is AIError {}
        } else { _ = try await service.polish(text) }
        precondition(MockAI.callCount == start + calls, "HTTP \(status) Retry-After=\(after ?? "-") 的请求次数不对")
    }
    MockAI.queuedStatuses = []
    MockAI.retryAfter = nil

    let valid = #"{"segments":[{"source":"ni","text":"你"}]}"#
    let replies = OSAllocatedUnfairLock(initialState: [#"{"segments":[]}"#, valid])
    MockAI.respond = { _ in replies.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
    start = MockAI.callCount
    let converted = try await service.convert(spelling: "ni", before: "校验重试", after: "", candidates: [])
    let stricter = try MockAI.fields().instruction
    precondition(converted == "你" && MockAI.callCount == start + 2 && stricter.contains("上一次回复不符合要求"),
                 "回复不合格时应加严提示重试一次")
    MockAI.respond = { _ in #"{"segments":[]}"# }
    start = MockAI.callCount
    do {
        _ = try await service.convert(spelling: "ni", before: "两次不合格", after: "", candidates: [])
        preconditionFailure("两次不合格应失败")
    } catch is AIError {}
    precondition(MockAI.callCount == start + 2, "不合格回复只重试一次")
    MockAI.respond = nil

    // An older suggestion waiting to retry gives way to a newer one and sends nothing more.
    let slow = AIService(settings: settings, session: session, throttle: AIRequestThrottle(limit: 1000),
                         retryDelay: .milliseconds(300))
    MockAI.reply = valid
    start = MockAI.callCount
    MockAI.queuedStatuses = [503]
    let stale = Task { try await slow.convert(spelling: "ni", before: "旧联想", after: "", candidates: []) }
    while MockAI.callCount == start { try await Task.sleep(for: .milliseconds(5)) }
    let fresh = try await slow.convert(spelling: "ni", before: "新联想", after: "", candidates: [])
    precondition(fresh == "你")
    do { _ = try await stale.value; preconditionFailure("被取代的联想不应返回结果") } catch is CancellationError {}
    precondition(MockAI.callCount == start + 2, "被取代的联想不应再重试")
    MockAI.reply = ""
}

private func checkResultCache(_ service: AIService, settings: AISettings) async throws {
    var start = MockAI.callCount
    let text = "请复核附件。"
    MockAI.reply = "请核对附件。"
    MockAI.status = 503
    do {
        _ = try await service.polish(text)
        preconditionFailure("服务出错时不应返回缓存结果")
    } catch is AIError {}
    precondition(MockAI.callCount == start + 3, "503 应重试两次后放弃")
    start += 2
    MockAI.status = 200
    let original = try await service.polish(text)
    MockAI.reply = "另一回复"
    let repeated = try await service.polish(text)
    precondition(original == repeated && MockAI.callCount == start + 2, "相同请求未命中，或错误被缓存")
    _ = try await service.polish(text + "再确认。")
    precondition(MockAI.callCount == start + 3)

    let previous = try settings.configuration()
    var next = previous
    next[next.provider].model += "-updated"
    try settings.save(next, replacing: previous, keys: [:])
    let switched = try await service.polish(text)
    precondition(switched == MockAI.reply && MockAI.callCount == start + 4, "切换模型后沿用了旧结果")
    try settings.save(next, replacing: next, keys: [next.provider: "rotated-test-key"])
    _ = try await service.polish(text)
    precondition(MockAI.callCount == start + 5, "更换凭据后沿用了旧结果")
}

private func checkLegacyMigration(in directory: URL) throws {
    let file = directory.appendingPathComponent("legacy.sqlite3")
    let oldKey = SymmetricKey(size: .bits256)
    let wrongKey = SymmetricKey(size: .bits256)
    let plain = "test-only-legacy-"
    var legacy = AIConfiguration()
    for provider in AIProvider.allCases {
        legacy[provider].sealedKey = try AES.GCM.seal(Data((plain + provider.rawValue).utf8), using: oldKey,
                                                     authenticating: Data(provider.rawValue.utf8)).combined!
    }
    // Build a database with the schema and ciphertext produced by the previous release.
    var fixture: OpaquePointer?
    precondition(sqlite3_open(file.path, &fixture) == SQLITE_OK)
    defer { sqlite3_close(fixture) }
    func exec(_ sql: String) {
        precondition(sqlite3_exec(fixture, sql, nil, nil, nil) == SQLITE_OK)
    }
    exec("PRAGMA journal_mode=WAL; CREATE TABLE ai_settings(id INTEGER PRIMARY KEY, revision INTEGER, config BLOB)")
    func store(_ config: AIConfiguration) throws {
        let encoded = try JSONEncoder().encode(config).map { String(format: "%02x", $0) }.joined()
        exec("INSERT OR REPLACE INTO ai_settings VALUES (1,1,x'\(encoded)')")
    }
    try store(legacy)
    let fm = FileManager.default
    for suffix in ["", "-wal", "-shm"] {
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path + suffix)
    }

    let migrationState = OSAllocatedUnfairLock(initialState: (attempts: 0, allowed: false))
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    let finished = DispatchSemaphore(value: 0)
    let settings = AISettings(databaseURL: file, legacyKey: {
        let (attempt, allowed) = migrationState.withLock { s -> (Int, Bool) in
            s.attempts += 1
            return (s.attempts, s.allowed)
        }
        if attempt == 1 {
            entered.signal()
            precondition(resume.wait(timeout: .now() + 5) == .success)
            throw AIError("测试拒绝授权")
        }
        return allowed ? oldKey : wrongKey
    })
    let original = try settings.configuration()
    for suffix in ["", "-wal", "-shm"] {
        let mode = try fm.attributesOfItem(atPath: file.path + suffix)[.posixPermissions] as! NSNumber
        precondition(mode.intValue == 0o600)
    }
    DispatchQueue.global().async {
        defer { finished.signal() }
        do {
            _ = try settings.apiKey(for: .compatible, in: original)
            preconditionFailure("拒绝授权时迁移成功")
        } catch {}
    }
    precondition(entered.wait(timeout: .now() + 5) == .success)
    let duringPrompt = try settings.configuration()
    precondition(duringPrompt == original)
    exec("BEGIN IMMEDIATE; ROLLBACK")
    resume.signal()
    precondition(finished.wait(timeout: .now() + 5) == .success)
    do {
        try settings.save(original, replacing: original, keys: [.compatible: "test-only-replacement"])
        preconditionFailure("使用错误密钥覆盖了配置")
    } catch is AIError {}
    var mismatched = legacy
    mismatched.deepSeek.sealedKey = try AES.GCM.seal(Data("fixture".utf8), using: wrongKey,
                                                     authenticating: Data(AIProvider.deepSeek.rawValue.utf8)).combined!
    try store(mismatched)
    migrationState.withLock { $0.allowed = true }
    do {
        _ = try settings.apiKey(for: .compatible, in: original)
        preconditionFailure("另一套服务无法解密时写入了密钥")
    } catch is AIError {}
    try store(legacy)
    let restored = try settings.apiKey(for: .compatible, in: original)
    precondition(restored == plain + AIProvider.compatible.rawValue && migrationState.withLock { $0.attempts } == 4)
    let cold = AISettings(databaseURL: file, legacyKey: { preconditionFailure("旧凭据迁移后再次请求钥匙串") })
    let coldConfig = try cold.configuration()
    precondition(coldConfig == legacy)
    for provider in AIProvider.allCases {
        let restored = try cold.apiKey(for: provider, in: coldConfig)
        precondition(restored == plain + provider.rawValue)
    }
}

private func concurrentWriter(directory: URL, provider: AIProvider) throws {
    let fm = FileManager.default
    let file = directory.appendingPathComponent("concurrent.sqlite3")
    var settings = AISettings(databaseURL: file, legacyKey: { preconditionFailure("并发新库不应读取钥匙串") })
    var original = try settings.configuration()
    try Data().write(to: directory.appendingPathComponent("ready-" + provider.rawValue))
    let peer = AIProvider.allCases.first { $0 != provider }!
    let deadline = Date().addingTimeInterval(10)
    while !fm.fileExists(atPath: directory.appendingPathComponent("ready-" + peer.rawValue).path) {
        precondition(Date() < deadline)
        Thread.sleep(forTimeInterval: 0.01)
    }
    let update = [provider: "test-only-concurrent-" + provider.rawValue]
    do { try settings.save(original, replacing: original, keys: update) }
    catch {
        // The other process saved its provider first. Retry the same operation from its new revision.
        settings = AISettings(databaseURL: file, legacyKey: { preconditionFailure("并发重试读取了钥匙串") })
        original = try settings.configuration()
        try settings.save(original, replacing: original, keys: update)
    }
}

private func checkConcurrentCreation(in directory: URL) throws {
    let workers = try AIProvider.allCases.map { provider in
        let worker = Process()
        worker.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        worker.arguments = ["--concurrent", directory.path, provider.rawValue]
        try worker.run()
        return worker
    }
    for worker in workers { worker.waitUntilExit(); precondition(worker.terminationStatus == 0) }
    let cold = AISettings(databaseURL: directory.appendingPathComponent("concurrent.sqlite3"),
                          legacyKey: { preconditionFailure("并发首写未持久化同一密钥") })
    let config = try cold.configuration()
    for provider in AIProvider.allCases {
        let restored = try cold.apiKey(for: provider, in: config)
        precondition(restored == "test-only-concurrent-" + provider.rawValue)
    }
}

@main
private enum AICheck {
    static func main() async throws {
        if CommandLine.arguments.count == 4, CommandLine.arguments[1] == "--concurrent" {
            try concurrentWriter(directory: URL(fileURLWithPath: CommandLine.arguments[2]), provider: AIProvider(rawValue: CommandLine.arguments[3])!)
            return
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = directory.appendingPathComponent("settings.sqlite3")
        let settings = AISettings(databaseURL: db, legacyKey: { preconditionFailure("新库不应读取钥匙串") })
        let initial = try settings.configuration()
        precondition(!initial.automaticEnabled && initial.manualEnabled && initial.delay == 0.5)
        var first = initial
        first.compatible = AIEndpoint(baseURL: "https://generic.invalid/v1", model: "first-model")
        first.deepSeek = AIEndpoint(baseURL: "https://deepseek.invalid/", model: "second-model")
        first.automaticEnabled = true
        try settings.save(first, replacing: initial, keys: [.compatible: "test-only-secret-a", .deepSeek: "test-only-secret-b"])

        let saved = try settings.configuration()
        try checkLegacyMigration(in: directory)
        try checkConcurrentCreation(in: directory)
        let raw = try Data(contentsOf: db)
        precondition(raw.range(of: Data("test-only-secret".utf8)) == nil)
        precondition(saved.compatible.sealedKey != nil && saved.deepSeek.sealedKey != nil)
        let restored = AISettings(databaseURL: db, legacyKey: { preconditionFailure("重开数据库后不应读取钥匙串") })
        let fromDisk = try restored.configuration()
        precondition(fromDisk == saved)
        let deepKey = try restored.apiKey(for: .deepSeek, in: fromDisk)
        precondition(deepKey == "test-only-secret-b")

        let urlConfig = URLSessionConfiguration.ephemeral
        urlConfig.protocolClasses = [MockAI.self]
        // Throttling and retry timing are checked on their own in checkRetries.
        let service = AIService(settings: settings, session: URLSession(configuration: urlConfig),
                                throttle: AIRequestThrottle(limit: 1000), retryDelay: .milliseconds(1))
        try await checkRetries(settings: settings, session: URLSession(configuration: urlConfig))
        try checkProtectionLeniency()
        try await checkCustomActions(service, directory: directory)
        let spelling = "erqiehaiyaotianjiazhinenjiuchuo"
        let before = String(repeating: "旧", count: 257) + "输入法需求。"
        let after = "请复核。" + String(repeating: "后", count: 130)
        let candidates = ["而且还要添加稚嫩纠戳"]
        let valid = #"{"segments":[{"source":"erqie","text":"而且"},{"source":"haiyao","text":"还需要"},{"source":"tianjia","text":"添加"},{"source":"zhinen","text":"智能"},{"source":"jiuchuo","text":"纠错"}]}"#
        MockAI.reply = valid
        let response = try await service.convert(spelling: spelling, before: before, after: after, candidates: candidates)
        precondition(response == "而且还需要添加智能纠错")
        try MockAI.checkThinking()
        precondition(MockAI.last?.url?.absoluteString == "https://generic.invalid/v1/chat/completions")
        precondition(MockAI.last?.value(forHTTPHeaderField: "Authorization") == "Bearer test-only-secret-a")
        let conversion = try MockAI.fields()
        let context = try JSONSerialization.jsonObject(with: Data(conversion.text.utf8)) as! [String: Any]
        precondition(conversion.model == "first-model" && Set(context.keys) == ["before", "after", "fuzzyGroups", "spelling", "candidates"])
        precondition(context["before"] as? String == String(before.suffix(256)) && context["after"] as? String == String(after.prefix(128)))
        precondition(context["fuzzyGroups"] as? [String] == [])
        precondition(context["spelling"] as? String == spelling && context["candidates"] as? [String] == candidates)
        MockAI.reply = #"{"segments":[{"source":"yong","text":"用"},{"source":"iPhone16","text":"iPhone 16"}]}"#
        let mixed = try await service.convert(spelling: "yongiPhone16", before: before, after: after, candidates: [])
        precondition(mixed == "用iPhone 16")
        let next = try MockAI.fields()
        let prefix = conversion.text.components(separatedBy: #","spelling":"#)[0]
        precondition(prefix.hasPrefix(#"{"before":"#) && prefix.contains(#","after":"#) && prefix.hasSuffix(#","fuzzyGroups":[]"#))
        precondition(next.text.hasPrefix(prefix + #","spelling":"#) && next.text.hasSuffix(#","candidates":[]}"#))
        MockAI.reply = #"{"segments":[{"source":"Swift","text":"Swift"}]}"#
        let english = try await service.convert(spelling: "Swift", before: "", after: "", candidates: [])
        precondition(english == "Swift")
        MockAI.reply = #"{"segments":[{"source":"jiancha","text":"检查"},{"source":"devflow","text":"DevFlow"},{"source":"aime","text":"AIME"},{"source":"clickhouse","text":"ClickHouse"},{"source":"k8s","text":"K8s"}]}"#
        _ = try await service.convert(spelling: "jianchadevflowaimeclickhousek8s", before: "", after: "", candidates: [],
                                      names: ["UnrelatedName", "DevFlow", "AIME", "ClickHouse", "K8s"])
        let prompt = try MockAI.fields().text
        let names = try JSONSerialization.jsonObject(with: Data(prompt.utf8)) as! [String: Any]
        precondition(names["names"] as? [String] == ["DevFlow", "AIME", "ClickHouse"] && !prompt.contains("UnrelatedName"))
        for invalid in [
            "你", #"{"segments":[]}"#, #"{"segments":[{"source":"n","text":"你"}]}"#,
            #"{"segments":[{"source":"ni","text":""}]}"#,
            #"{"segments":[{"source":"ni","text":"你"},{"source":"","text":"了解一下"}]}"#,
            #"{"segments":[{"source":"ni","text":"你看看效果如何"}]}"#,
            #"{"segments":[{"source":"ni","text":"你说"}]}"#
        ] {
            MockAI.reply = invalid
            do {
                _ = try await service.convert(spelling: "ni", before: "", after: "", candidates: [])
                preconditionFailure("接受了无覆盖拼写或带续写的回复")
            } catch is AIError {}
        }
        let whole = "而且还需要添加智能纠错"
        for suffix in ["，看看效果如何", "看看效果如何", ""] {
            let data = try JSONSerialization.data(withJSONObject: ["segments": [["source": spelling, "text": whole + suffix]]])
            MockAI.reply = String(decoding: data, as: UTF8.self)
            do {
                let text = try await service.convert(spelling: spelling, before: "整段转换。", after: "", candidates: [])
                precondition(suffix.isEmpty && text == whole, "单段回复夹带了续写")
            } catch is AIError {
                precondition(!suffix.isEmpty, "单段返回的纠错和自然表达被误拒")
            }
        }
        let startCount = MockAI.callCount
        let fuzzyInput = "liunai"
        func fuzzyConversion(_ groups: [String]) async throws -> String {
            try await service.convert(spelling: fuzzyInput, before: "午餐", after: "", candidates: ["刘乃"], fuzzyGroups: groups)
        }
        MockAI.reply = #"{"segments":[{"source":"liunai","text":"刘乃"}]}"#
        let exact = try await fuzzyConversion([])
        MockAI.reply = #"{"segments":[{"source":"liunai","text":"牛奶"}]}"#
        let enabled = ["n/l", "an/ang"]
        let fuzzy = try await fuzzyConversion(enabled)
        let wire = try MockAI.fields().text
        let fuzzyJSON = try JSONSerialization.jsonObject(with: Data(wire.utf8)) as! [String: Any]
        precondition(fuzzyJSON["fuzzyGroups"] as? [String] == enabled)
        precondition(wire.range(of: #""fuzzyGroups":"#)!.lowerBound < wire.range(of: #""spelling":"#)!.lowerBound)
        let again = try await fuzzyConversion([])
        precondition(exact == "刘乃" && fuzzy == "牛奶" && again == exact && MockAI.callCount == startCount + 2,
                     "音组变化串用了缓存，或恢复开关没有复用曾验证的结果")
        for (raw, converted, suffix, group) in [("liunai", "牛奶", "好喝", "n/l"), ("fanren", "换人", "吧", "f/hu"),
                                               ("hongche", "风车", "真好", "f/hu"), ("hanren", "凡人", "吗", "f/h")] {
            for extra in [suffix, ""] {
                let data = try JSONSerialization.data(withJSONObject: ["segments": [["source": raw, "text": converted + extra]]])
                MockAI.reply = String(decoding: data, as: UTF8.self)
                do {
                    let text = try await service.convert(spelling: raw, before: "", after: "", candidates: [], fuzzyGroups: [group])
                    precondition(extra.isEmpty && text == converted, "带模糊音的候选保留了未拼写的后缀")
                } catch is AIError {
                    precondition(!extra.isEmpty, "合法模糊音转换被拒")
                }
            }
        }
        MockAI.last = nil
        do {
            _ = try await service.convert(spelling: "", before: "已有句子", after: "", candidates: [])
            preconditionFailure("空拼写触发了续写")
        } catch is AIError {}
        precondition(MockAI.last == nil)

        var changedHost = saved
        changedHost.compatible.baseURL = "https://different.invalid/v1"
        do {
            try settings.save(changedHost, replacing: saved, keys: [:])
            preconditionFailure("旧服务器密钥不能跟随地址迁移")
        } catch is AIError {}

        var alternate = saved
        alternate.provider = .deepSeek
        alternate.delay = 1
        try settings.save(alternate, replacing: saved, keys: [:])
        let selectedText = "  只发送选中\n的文字  "
        MockAI.reply = "测试结果"
        let polishedText = try await service.polish(selectedText)
        precondition(polishedText == MockAI.reply)
        try MockAI.checkThinking(deepSeekDisabled: true)
        let polished = try MockAI.fields()
        precondition(polished.text == selectedText && polished.model == "second-model")
        precondition(MockAI.last?.url?.absoluteString == "https://deepseek.invalid/chat/completions")
        precondition(MockAI.last?.value(forHTTPHeaderField: "Authorization") == "Bearer test-only-secret-b")
        let contextSecret = "sk-proj-contextFixture12345"
        let contextualPolish = try await service.polish("这个功能以经完成", before: "token: \(contextSecret)\n关于 AIME 的发布：",
                                                        after: "下周上线，详见 https://example.test/r?sig=ctxSig987。")
        let contextual = try MockAI.fields()
        let sent = try JSONSerialization.jsonObject(with: Data(contextual.text.utf8)) as? [String: String]
        precondition(contextualPolish == MockAI.reply && MockAI.temperature == 0.2 && sent?["text"] == "这个功能以经完成"
                     && sent?["before"]?.hasSuffix("\n关于 AIME 的发布：") == true && sent?["after"]?.hasPrefix("下周上线，详见 ⟦P") == true
                     && contextual.instruction.contains("before 与 after"), "润色应携带前后文")
        precondition(!contextual.text.contains(contextSecret) && !contextual.text.contains("ctxSig987") && !contextual.text.contains("example.test"),
                     "润色前后文必须脱敏")
        _ = try await service.polish("请把之一模型的数据发给我", dictation: true,
                                     terms: ["知意", "sk-proj-termFixture12345", "不可见 → 其他词"])
        let dictated = try MockAI.fields()
        let dictatedSent = try JSONSerialization.jsonObject(with: Data(dictated.text.utf8)) as? [String: Any]
        precondition(dictatedSent?["terms"] as? [String] == ["知意"] && dictatedSent?["text"] as? String == "请把之一模型的数据发给我"
                     && dictated.instruction.contains("terms 是用户词库") && dictated.instruction.contains("多余的语气词") && dictated.instruction.contains("「好的」")
                     && dictated.instruction.contains("拿不准时保留")
                     && !dictated.instruction.contains("不换同义词") && !dictated.text.contains("termFixture"),
                     "听写润色应带上词库提示词并去掉多余语气词，凭据样式的词不得发送")
        _ = try await service.polish("学习 freequent里，接着说 theday after tomorrow", dictation: true)
        let mixedDictation = try MockAI.fields()
        let mixedFields = try JSONSerialization.jsonObject(with: Data(mixedDictation.text.utf8)) as? [String: Any]
        let spellings = mixedFields?["terms"] as? [String] ?? []
        precondition(spellings.contains("freequent里 → frequently") && spellings.contains("theday → the day"),
                     "中英混说应提示被拆开的词尾与粘连的英文")
        _ = try await service.polish("这个功能以经完成")
        let plain = try MockAI.fields()
        precondition(plain.text == "这个功能以经完成" && plain.instruction.contains("不换同义词") && !plain.instruction.contains("语气词"),
                     "普通润色仍应尽量少改")
        let intro = "英语课笔记：今天学习表示频率的副词。"
        let attempts = MockAI.callCount
        MockAI.respond = { _ in MockAI.callCount == attempts + 1 ? intro + "频繁的。" : "频繁的。" }
        let retried = try await service.polish("平凡的", before: intro, dictation: true)
        MockAI.respond = nil
        precondition(retried == "频繁的。" && MockAI.callCount == attempts + 2, "重复前文时应拒绝首次回复并重试")
        for echo in ["今天学习表示频率的副词，接着说。", "接着说。下一个单词"] {
            MockAI.reply = echo
            do {
                _ = try await service.polish("接着说", before: intro, after: "下一个单词。再见。", dictation: true)
                preconditionFailure("重复上下文的回复不能上屏或进入缓存")
            } catch is AIError {}
        }
        MockAI.reply = "好的，好的。"
        let intentional = try await service.polish("好的好的", before: "好的。", dictation: true)
        precondition(intentional == MockAI.reply, "听写本身的重复不能当成前文删除")
        MockAI.reply = "好的，好的，明天见。"
        do {
            _ = try await service.polish("好的明天见", before: "好的。", dictation: true)
            preconditionFailure("前文与原文开头相同也不能多写一遍")
        } catch is AIError {}
        do {
            try restored.save(initial, replacing: saved, keys: [:])
            preconditionFailure("旧窗口覆盖了新设置")
        } catch is AIError {}

        MockAI.reply = valid
        for (address, model, deepSeek, openAI) in [
            ("https://api.deepseek.com/v1", "deepseek-flash", true, false),
            ("https://api.openai.com/v1", "gpt-5.2-2025-12-11", false, true),
            ("https://api.openai.com/v1", "gpt-6.2-astra", false, false),
            ("https://generic.invalid/v1", "gpt-5.2", false, false)
        ] {
            let current = try settings.configuration()
            var next = current
            next.provider = .compatible
            next.compatible = AIEndpoint(baseURL: address, model: model)
            try settings.save(next, replacing: current, keys: [.compatible: ""])
            _ = try await service.convert(spelling: spelling, before: "", after: "", candidates: candidates)
            try MockAI.checkThinking(deepSeekDisabled: deepSeek, openAIDisabled: openAI)
            // OpenAI reasoning models reject sampling parameters; every other route converts deterministically.
            precondition(MockAI.temperature == (model == "gpt-6.2-astra" ? nil : 0) && MockAI.jsonMode, "转换应使用低 temperature 与 JSON 模式")
        }
        do {
            let current = try settings.configuration()
            var next = current
            next.compatible = AIEndpoint(baseURL: "https://generic.invalid/v1", model: "fixed-temperature")
            try settings.save(next, replacing: current, keys: [.compatible: ""])
            MockAI.rejectedParameters = ["temperature", "response_format"]
            defer { MockAI.rejectedParameters = [] }
            let calls = MockAI.callCount
            let converted = try await service.convert(spelling: spelling, before: "", after: "", candidates: candidates)
            precondition(converted == "而且还需要添加智能纠错" && MockAI.callCount == calls + 3 && MockAI.temperature == nil && !MockAI.jsonMode,
                         "拒绝 temperature 或 JSON 模式的模型应逐个去掉参数后重试")
            _ = try await service.convert(spelling: spelling, before: "重试后", after: "", candidates: candidates)
            precondition(MockAI.callCount == calls + 4, "已知不支持的参数不应重复试探")
        }
        do {
            let current = try settings.configuration()
            var next = current
            next.compatible = AIEndpoint(baseURL: "https://generic.invalid/v1", model: "empty-json")
            try settings.save(next, replacing: current, keys: [.compatible: ""])
            let stats = UsageStatistics(databaseURL: settings.databaseURL)
            let before = try stats.days()[0]
            MockAI.emptyJSONReplies = 1
            MockAI.usage = ["prompt_tokens": 13, "completion_tokens": 0]
            defer { MockAI.emptyJSONReplies = 0; MockAI.usage = nil }
            let calls = MockAI.callCount
            let converted = try await service.convert(spelling: spelling, before: "", after: "", candidates: candidates)
            precondition(converted == "而且还需要添加智能纠错" && MockAI.callCount == calls + 2 && !MockAI.jsonMode && MockAI.temperature == 0,
                         "JSON 模式返回空内容时应改用普通模式重试")
            let after = try stats.days()[0]
            precondition(after.requests == before.requests + 2 && after.inputTokens == before.inputTokens + 26,
                         "JSON 空回复与降级重试上报的用量都应计入统计")
            MockAI.usage = nil
            MockAI.reply = "这是解释。"
            _ = try await service.explain("LGTM", before: "", after: "")
            precondition(MockAI.parameter("response_format") == nil && MockAI.temperature == 0.2, "纯文本回复不应启用 JSON 模式")
            MockAI.reply = valid
        }

        MockAI.status = 200
        MockAI.reply = "```json\n" + valid + "\n```"
        let fencedConverted = try await service.convert(spelling: spelling, before: "测试围栏", after: "", candidates: candidates)
        precondition(fencedConverted == "而且还需要添加智能纠错", "带 ```json 代码块包裹的转换响应应正常解析")
        MockAI.reply = "```json\n{\"from\":\"英语\",\"to\":\"简体中文\",\"text\":\"你好世界\"}\n```"
        let fencedTranslated = try await service.translate("Hello world")
        precondition(fencedTranslated.text == "你好世界", "带 ```json 代码块包裹的翻译响应应正常解析")

        MockAI.status = 401
        do {
            _ = try await service.polish(selectedText)
            preconditionFailure("忽略模型错误")
        } catch let e as AIError {
            precondition(e.localizedDescription.contains("401"))
            precondition(!e.localizedDescription.contains(selectedText) && !e.localizedDescription.contains("test-only-secret"))
        }
        try await checkResultCache(service, settings: settings)
        try await checkMenuActions(service, settings: settings)
        try await checkPersonalConversion(service, settings: settings)
        try checkPricing()
        print("AI 模拟接口通过：双服务及密钥迁移、拼音候选、模糊音、缓存、中英混输转换及换词、润色、解释、双向翻译、用量统计和错误处理")
    }
}
