import Foundation

/// Built-in stdio Model Context Protocol (MCP) server for AIME.
/// Lets AI agents (Claude Code, Codex, Cursor, Antigravity, etc.) generate, import,
/// search, and manage AIME's personal and domain lexicons directly.
final class MCPServer {
    static let protocolVersion = "2026-07-28"
    private static let legacyVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]
    private static let supportedVersions = [protocolVersion] + legacyVersions
    private static let capabilities = ["tools": ["listChanged": false], "prompts": ["listChanged": false]]
    private static let instructions = "AIME 是 macOS 原生智能中文输入法。你可以使用 import_words 批量为用户导入游戏装备、专有名词或领域词库（例如《暗黑破坏神4》装备与词缀名），写入后无需重启输入法即可立即生效。若不确定多音字读音，请显式传入准确的纯小写无声调拼音 code（ü 用 v 表示，如 lv），否则省略 code 时将自动生成普通话拼音。"

    private let databaseURL: URL
    private let domainDatabaseURL: URL?
    private let version: String
    private var legacyInitialized = false

    private var serverInfo: [String: String] {
        ["name": "aime", "title": "AIME 输入法词库服务", "version": version]
    }

    init(databaseURL: URL = PinyinLexicon.settingsURL,
         domainDatabaseURL: URL? = PinyinLexicon.bundledDomains,
         version: String = MCPServer.bundleVersion()) {
        self.databaseURL = databaseURL
        self.domainDatabaseURL = domainDatabaseURL
        self.version = version
    }

    static func bundleVersion(bundle: Bundle = .main) -> String {
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch (short?.isEmpty == false ? short : nil, build?.isEmpty == false ? build : nil) {
        case let (s?, b?) where s != b: return "\(s) (\(b))"
        case let (s?, _): return s
        case let (_, b?): return b
        default: return "dev"
        }
    }

    /// Normalize a provided pinyin string into lowercase a-z (with ü/ǖ/ǘ/ǚ/ǜ -> v, diacritics/spaces/apostrophes removed).
    static func normalizePinyinCode(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let withV = replaceUmlautU(trimmed)
        let stripped = withV.applyingTransform(.stripDiacritics, reverse: false) ?? withV
        let lowered = stripped.lowercased()
        var out = ""
        out.reserveCapacity(lowered.count)
        for ch in lowered {
            if ch == " " || ch == "'" || ch == "\t" || ch == "-" || ch == "_" { continue }
            guard let ascii = ch.asciiValue, (97...122).contains(ascii) else { return nil }
            out.append(ch)
        }
        return out.isEmpty ? nil : out
    }

    /// Automatically derive a lowercase a-z pinyin input code for a Chinese (or mixed Chinese/ASCII) term.
    static func generatePinyinCode(for term: String) -> String? {
        let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var result = ""
        result.reserveCapacity(trimmed.count * 4)
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (65...90).contains(v) {
                result.append(Character(UnicodeScalar(v + 32)!))
            } else if (97...122).contains(v) {
                result.append(Character(scalar))
            } else if scalar.properties.isIdeographic {
                let single = String(scalar)
                if let latin = single.applyingTransform(.mandarinToLatin, reverse: false) {
                    let withV = replaceUmlautU(latin)
                    let plain = (withV.applyingTransform(.stripDiacritics, reverse: false) ?? withV).lowercased()
                    for ch in plain {
                        if let ascii = ch.asciiValue, (97...122).contains(ascii) {
                            result.append(ch)
                        }
                    }
                }
            }
        }
        return result.isEmpty ? nil : result
    }

    private static func replaceUmlautU(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "ü", "ǖ", "ǘ", "ǚ", "ǜ", "Ü", "Ǖ", "Ǘ", "Ǚ", "Ǜ": out.append("v")
            default: out.append(ch)
            }
        }
        return out
    }

    /// Run blocking newline-delimited JSON-RPC 2.0 loop over stdin/stdout.
    func runStdio() -> Int32 {
        let stdin = FileHandle.standardInput
        let stdout = FileHandle.standardOutput
        var partial = Data()

        // A stdio server has no AppKit run loop to drain temporary Foundation
        // objects. Release JSON values and response buffers after each line.
        func process(_ input: Data) {
            autoreleasepool {
                guard let raw = String(data: input, encoding: .utf8) else { return }
                let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, let response = handleRequestLine(line) else { return }
                var data = Data(response.utf8)
                data.append(0x0A)
                stdout.write(data)
            }
        }

        while true {
            let chunk = autoreleasepool { stdin.availableData }
            if chunk.isEmpty { break }
            // Scan each chunk once. Only lines spanning reads need a copy.
            var start = chunk.startIndex
            while let end = chunk[start...].firstIndex(of: 0x0A) {
                if partial.isEmpty {
                    process(chunk[start..<end])
                } else {
                    partial.append(chunk[start..<end])
                    process(partial)
                    partial = Data()
                }
                start = end + 1
            }
            if start < chunk.endIndex { partial.append(chunk[start...]) }
        }
        if !partial.isEmpty { process(partial) }
        return 0
    }

    /// Process a single JSON-RPC 2.0 request line and return the serialized JSON response line (or nil for notifications).
    func handleRequestLine(_ line: String) -> String? {
        guard let data = line.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return encodeJSON(errorResponse(id: NSNull(), code: -32700, message: "Parse error: invalid JSON"))
        }
        // A notification must never dispatch a mutating tool or initialize a legacy session.
        guard let id = object["id"] else { return nil }
        guard object["jsonrpc"] as? String == "2.0",
              id is String || (id is Int && CFGetTypeID(id as CFTypeRef) != CFBooleanGetTypeID()) else {
            return encodeJSON(errorResponse(id: NSNull(), code: -32600, message: "Invalid Request"))
        }
        func failure(_ code: Int, _ message: String, data: [String: Any]? = nil) -> String {
            encodeJSON(errorResponse(id: id, code: code, message: message, data: data))
        }
        guard let method = object["method"] as? String else {
            return failure(-32600, "Invalid Request: missing method")
        }
        let params = object["params"] as? [String: Any] ?? [:]
        let meta = params["_meta"] as? [String: Any]
        let requested = meta?["io.modelcontextprotocol/protocolVersion"]
        let clientCapabilities = meta?["io.modelcontextprotocol/clientCapabilities"]

        // Only pre-2026 clients negotiate via initialize. Shared stdio requests
        // supply their own version and capabilities, even without discovery.
        if method == "initialize", requested == nil, clientCapabilities == nil {
            let offered = params["protocolVersion"] as? String
            let negotiated = offered.flatMap { Self.legacyVersions.contains($0) ? $0 : nil } ?? "2025-03-26"
            legacyInitialized = true
            return encodeJSON(successResponse(id: id, result: [
                "protocolVersion": negotiated, "capabilities": Self.capabilities,
                "serverInfo": serverInfo, "instructions": Self.instructions
            ]))
        }
        let modern = !legacyInitialized || method == "server/discover" || requested != nil || clientCapabilities != nil
        if modern {
            guard let requested = requested as? String, clientCapabilities is [String: Any] else {
                return failure(-32602, "Expected protocolVersion and clientCapabilities in params._meta")
            }
            guard requested == Self.protocolVersion else {
                return failure(-32022, "Unsupported protocol version",
                               data: ["requested": requested, "supported": Self.supportedVersions])
            }
        }

        func success(_ result: [String: Any], cacheable: Bool = false) -> String {
            var result = result
            if modern {
                result["resultType"] = "complete"
                result["_meta"] = ["io.modelcontextprotocol/serverInfo": serverInfo]
                if cacheable {
                    result["ttlMs"] = 0
                    result["cacheScope"] = "private"
                }
            }
            return encodeJSON(successResponse(id: id, result: result))
        }

        switch method {
        case "server/discover":
            return success(["supportedVersions": Self.supportedVersions, "capabilities": Self.capabilities,
                            "instructions": Self.instructions], cacheable: true)

        case "ping":
            return success([:])

        case "tools/list":
            return success(["tools": Self.toolDefinitions()], cacheable: true)

        case "tools/call":
            guard let name = params["name"] as? String else {
                return failure(-32602, "Missing tool name")
            }
            guard Self.toolNames.contains(name) else {
                return failure(-32602, "Unknown tool: \(name)")
            }
            guard params["arguments"] == nil || params["arguments"] is [String: Any] else {
                return failure(-32602, "Expected an arguments object")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            return success(executeTool(name: name, arguments: args))

        case "prompts/list":
            return success(["prompts": Self.promptDefinitions()], cacheable: true)

        case "prompts/get":
            guard let name = params["name"] as? String else {
                return failure(-32602, "Missing prompt name")
            }
            let args = params["arguments"] as? [String: Any] ?? [:]
            if let prompt = buildPrompt(name: name, arguments: args) {
                return success(prompt)
            }
            return failure(-32602, "Unknown prompt: \(name)")

        case "resources/list":
            return success(["resources": []], cacheable: true)

        default:
            return failure(-32601, "Method not found: \(method)")
        }
    }

    // MARK: - Tool Definitions

    private static let toolNames = Set(toolDefinitions().compactMap { $0["name"] as? String })

    static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "get_lexicon_info",
                "description": "获取 AIME 输入法版本、词库数据库路径、个人词库数量、待学习词条数量以及已启用的内置专业词库概况。",
                "inputSchema": [
                    "type": "object",
                    "properties": [:],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "list_personal_words",
                "description": "查询或检索用户当前的 AIME 个人词库词条，便于查重或核对已导入的内容。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "可选：按词条或拼音子串过滤（留空返回全部）。"],
                        "limit": ["type": "integer", "description": "可选：返回数量上限，默认 100，最大 500。"],
                        "offset": ["type": "integer", "description": "可选：分页偏移量，默认 0。"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "import_words",
                "description": "向 AIME 个人词库批量导入词条（例如游戏装备名、人名、专有术语）。导入后自动通知正在运行的输入法立即生效，无需重启。支持传入结构化 words 数组和/或 tsv 文本；若省略 code，会自动根据中文生成纯小写无声调拼音，遇到多音字建议显式传入准确拼音。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "words": [
                            "type": "array",
                            "description": "词条数组，每项包含 text（词条）及可选的 code（纯小写无声调拼音，可用空格分隔，ü 用 v）与 weight（权重/使用次数，默认 0，设为 10~100 可置前）。",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "text": ["type": "string", "description": "词条内容，如「谐角之冠」「无星夜空之戒」。"],
                                    "code": ["type": "string", "description": "可选：拼音编码，如「xie jiao zhi guan」或「xiejiaozhiguan」。省略时自动生成。"],
                                    "weight": ["type": "integer", "description": "可选：非负权重（越高越靠前），默认 0。"]
                                ],
                                "required": ["text"],
                                "additionalProperties": false
                            ]
                        ],
                        "tsv": [
                            "type": "string",
                            "description": "可选：多行 TSV 文本，每行支持「词条」、「词条\\t拼音」或「词条\\t拼音\\t权重」，以 # 开头的行自动忽略。"
                        ],
                        "overwrite_weight": [
                            "type": "boolean",
                            "description": "可选：词条已存在时是否覆盖权重，默认 false。"
                        ],
                        "dry_run": [
                            "type": "boolean",
                            "description": "可选：为 true 时仅校验与预览结果，不写入数据库，默认 false。"
                        ]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "remove_words",
                "description": "从 AIME 个人词库中批量删除指定词条，删除后立即生效。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "words": [
                            "type": "array",
                            "description": "待删除词条列表；若省略 code，则删除该 text 对应的全部拼音记录。",
                            "items": [
                                "type": "object",
                                "properties": [
                                    "text": ["type": "string", "description": "要删除的词条内容。"],
                                    "code": ["type": "string", "description": "可选：指定只删除该拼音编码下的词条。"],
                                    "weight": ["type": "integer", "description": "可选：list_personal_words 返回的使用次数，删除时忽略，便于原样传回列表结果。"]
                                ],
                                "required": ["text"],
                                "additionalProperties": false
                            ]
                        ]
                    ],
                    "required": ["words"],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "list_domain_lexicons",
                "description": "列出 AIME 内置的全部专业领域词库（含 ID、中文名称、词条数及当前启用状态）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "query": ["type": "string", "description": "可选：按领域名称或 ID 过滤。"]
                    ],
                    "additionalProperties": false
                ]
            ],
            [
                "name": "set_domain_lexicon",
                "description": "启用或停用 AIME 内置的指定专业领域词库（通过 list_domain_lexicons 获取 id）。",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "id": ["type": "string", "description": "领域词库 ID（slug）。"],
                        "enabled": ["type": "boolean", "description": "true 为启用，false 为停用。"]
                    ],
                    "required": ["id", "enabled"],
                    "additionalProperties": false
                ]
            ]
        ]
    }

    static func promptDefinitions() -> [[String: Any]] {
        [
            [
                "name": "build_domain_lexicon",
                "description": "根据用户指定的游戏、行业或主题整理高质量中文词库，并直接调用 import_words 导入 AIME。",
                "arguments": [
                    [
                        "name": "topic",
                        "description": "主题名称，例如「暗黑破坏神4」「魔兽世界」「量化金融」。",
                        "required": true
                    ]
                ]
            ]
        ]
    }

    private func buildPrompt(name: String, arguments: [String: Any]) -> [String: Any]? {
        guard name == "build_domain_lexicon" else { return nil }
        let topic = (arguments["topic"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "指定领域"
        let text = """
            请为我整理与「\(topic)」相关的高频专有名词词库（包含核心装备/物品名、常用简称、关键术语和易打错词条），为每条提供准确的纯小写无声调全拼（多音字务必核对正确读音，ü 用 v 表示），先调用 list_personal_words 避免重复，再调用 AIME MCP 的 import_words 工具批量导入我的个人词库，并在完成后汇报导入数量与代表词条。
            """
        return [
            "description": "为 AIME 生成并导入「\(topic)」专属词库",
            "messages": [
                [
                    "role": "user",
                    "content": ["type": "text", "text": text]
                ]
            ]
        ]
    }

    // MARK: - Tool Execution

    private func executeTool(name: String, arguments: [String: Any]) -> [String: Any] {
        do {
            let lexicon = try PinyinLexicon(url: databaseURL, domainDatabaseURL: domainDatabaseURL)
            switch name {
            case "get_lexicon_info":
                let personal = try lexicon.personalWordCount()
                let pending = try lexicon.pendingWordCount()
                let settings = try lexicon.candidateSettings()
                let payload: [String: Any] = [
                    "version": version,
                    "database_path": lexicon.databaseURL.path,
                    "personal_word_count": personal,
                    "pending_learning_count": pending,
                    "available_domain_count": lexicon.availableDomains.count,
                    "enabled_domains": settings.domains.map { ["id": $0.rawValue, "title": $0.title] }
                        .sorted { ($0["id"] ?? "") < ($1["id"] ?? "") },
                    "pinyin_format_guide": "拼音编码为纯小写 a-z 无声调（ü 用 v 表示），支持传空格分隔自动合并；若省略 code 将自动生成普通话拼音，多音字建议显式传入准确读音。"
                ]
                return toolSuccess(payload)

            case "list_personal_words":
                let query = arguments["query"] as? String ?? ""
                let rawLimit = arguments["limit"] as? Int ?? 100
                let limit = max(1, min(500, rawLimit))
                let offset = max(0, arguments["offset"] as? Int ?? 0)
                let page = try lexicon.personalWordPage(matching: query, offset: offset, limit: limit)
                let payload: [String: Any] = [
                    "total_matched": page.total,
                    "offset": offset,
                    "limit": limit,
                    "words": page.entries.map { ["text": $0.term, "code": $0.code, "weight": $0.uses] }
                ]
                return toolSuccess(payload)

            case "import_words":
                return try handleImportWords(lexicon: lexicon, arguments: arguments)

            case "remove_words":
                guard let rawItems = arguments["words"] as? [[String: Any]], !rawItems.isEmpty else {
                    return toolError("参数 words 必须为非空数组。")
                }
                var parsed = [(term: String, code: String?)]()
                for (index, item) in rawItems.enumerated() {
                    // `weight` comes back from list_personal_words and is ignored. Any other key, such as a
                    // misspelled `code`, is rejected so it cannot widen the deletion to every reading.
                    guard item.keys.allSatisfy({ ["text", "code", "weight"].contains($0) }),
                          let term = (item["text"] as? String).map(PinyinLexicon.cleanedTerm),
                          !term.isEmpty, term.rangeOfCharacter(from: .controlCharacters) == nil else {
                        return toolError("words[\(index)] 仅支持非空词条 text、可选的拼音编码 code 与被忽略的 weight。")
                    }
                    if let value = item["code"] {
                        guard let rawCode = value as? String, let code = Self.normalizePinyinCode(rawCode) else {
                            return toolError("words[\(index)].code 必须是有效的非空拼音编码。")
                        }
                        parsed.append((term, code))
                    } else {
                        parsed.append((term, nil))
                    }
                }
                let removed = try lexicon.batchRemovePersonalWords(parsed)
                let total = try lexicon.personalWordCount()
                return toolSuccess([
                    "removed": removed,
                    "total_personal_words": total
                ])

            case "list_domain_lexicons":
                let query = (arguments["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let enabled = try lexicon.candidateSettings().domains
                let list = lexicon.availableDomains.filter {
                    query.isEmpty || $0.rawValue.lowercased().contains(query) || $0.title.lowercased().contains(query)
                }.map { domain -> [String: Any] in
                    [
                        "id": domain.rawValue,
                        "title": domain.title,
                        "entries": domain.entries,
                        "enabled": enabled.contains(domain)
                    ]
                }
                return toolSuccess(["count": list.count, "domains": list])

            case "set_domain_lexicon":
                guard let id = arguments["id"] as? String,
                      let enabled = arguments["enabled"] as? Bool else {
                    return toolError("参数必须包含字符串 id 与布尔值 enabled。")
                }
                guard let domain = lexicon.availableDomains.first(where: { $0.rawValue == id }) else {
                    return toolError("未找到 ID 为「\(id)」的内置专业词库，请先调用 list_domain_lexicons 查看可用列表。")
                }
                try lexicon.setDomain(domain, enabled: enabled)
                return toolSuccess([
                    "id": domain.rawValue,
                    "title": domain.title,
                    "enabled": enabled
                ])

            default:
                return toolError("未知工具：\(name)")
            }
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    private func handleImportWords(lexicon: PinyinLexicon, arguments: [String: Any]) throws -> [String: Any] {
        let overwriteWeight = arguments["overwrite_weight"] as? Bool ?? false
        let dryRun = arguments["dry_run"] as? Bool ?? false

        var valid = [(term: String, code: String, weight: Int)]()
        var failed = [[String: String]]()

        func accept(rawTerm: String, rawCode: String?, weight: Int) {
            let term = PinyinLexicon.cleanedTerm(rawTerm)
            guard !term.isEmpty, term.rangeOfCharacter(from: .controlCharacters) == nil else {
                failed.append(["input": rawTerm, "reason": "词条为空或包含控制字符"])
                return
            }
            guard weight >= 0 else {
                failed.append(["input": term, "reason": "权重不能为负数"])
                return
            }
            let resolvedCode: String?
            if let rawCode, !rawCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                resolvedCode = Self.normalizePinyinCode(rawCode)
                if resolvedCode == nil {
                    failed.append(["input": "\(term)\t\(rawCode)", "reason": "拼音编码包含非英文字母字符"])
                    return
                }
            } else {
                resolvedCode = Self.generatePinyinCode(for: term)
                if resolvedCode == nil {
                    failed.append(["input": term, "reason": "无法自动生成拼音编码，请显式传入 code"])
                    return
                }
            }
            valid.append((term: term, code: resolvedCode!, weight: weight))
        }

        if let wordsArray = arguments["words"] as? [[String: Any]] {
            for item in wordsArray {
                let text = item["text"] as? String ?? ""
                let code = item["code"] as? String
                let weight = item["weight"] as? Int ?? 0
                accept(rawTerm: text, rawCode: code, weight: weight)
            }
        }

        if let tsv = arguments["tsv"] as? String, !tsv.isEmpty {
            for rawLine in tsv.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty || line.hasPrefix("#") { continue }
                let cols = line.components(separatedBy: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
                if cols.count == 1 {
                    accept(rawTerm: cols[0], rawCode: nil, weight: 0)
                } else if cols.count == 2 {
                    accept(rawTerm: cols[0], rawCode: cols[1], weight: 0)
                } else if cols.count >= 3, let weight = Int(cols[2]) {
                    accept(rawTerm: cols[0], rawCode: cols[1], weight: weight)
                } else {
                    failed.append(["input": line, "reason": "TSV 第 3 列权重必须为整数"])
                }
            }
        }

        guard !valid.isEmpty || !failed.isEmpty else {
            return toolError("请至少提供 words 数组或 tsv 文本。")
        }

        let summary = try lexicon.batchImportPersonalWords(valid, overwriteWeight: overwriteWeight, dryRun: dryRun)
        let total = try lexicon.personalWordCount()
        let payload: [String: Any] = [
            "dry_run": dryRun,
            "imported": summary.imported,
            "updated": summary.updated,
            "skipped": summary.skipped,
            "failed_count": failed.count,
            "failed": Array(failed.prefix(20)),
            "sample_entries": valid.prefix(10).map { ["text": $0.term, "code": $0.code, "weight": $0.weight] },
            "total_personal_words": total
        ]
        return toolSuccess(payload)
    }

    // MARK: - JSON-RPC Helpers

    private func toolSuccess(_ payload: [String: Any]) -> [String: Any] {
        let jsonText = encodeJSON(payload, pretty: true)
        return [
            "content": [["type": "text", "text": jsonText]],
            "isError": false
        ]
    }

    private func toolError(_ message: String) -> [String: Any] {
        [
            "content": [["type": "text", "text": message]],
            "isError": true
        ]
    }

    private func successResponse(id: Any, result: [String: Any]) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private func errorResponse(id: Any, code: Int, message: String, data: [String: Any]? = nil) -> [String: Any] {
        var error: [String: Any] = ["code": code, "message": message]
        error["data"] = data
        return ["jsonrpc": "2.0", "id": id, "error": error]
    }

    private func encodeJSON(_ object: Any, pretty: Bool = false) -> String {
        let options: JSONSerialization.WritingOptions = pretty
            ? [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            : [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
