import Foundation

@main
enum MCPCheck {
    static func decodeJSON(_ text: String) -> [String: Any] {
        (try! JSONSerialization.jsonObject(with: Data(text.utf8))) as! [String: Any]
    }

    static func toolPayload(_ responseText: String) -> (isError: Bool, text: String, json: [String: Any]?) {
        let root = decodeJSON(responseText)
        let result = root["result"] as! [String: Any]
        let isError = result["isError"] as? Bool ?? false
        let content = result["content"] as! [[String: Any]]
        let text = content[0]["text"] as! String
        let parsed = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        return (isError, text, parsed)
    }

    static func encode(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    static func request(_ method: String, id: String, client: String, params: [String: Any] = [:],
                        version: String = "2026-07-28") -> String {
        var params = params
        params["_meta"] = [
            "io.modelcontextprotocol/protocolVersion": version,
            "io.modelcontextprotocol/clientCapabilities": [:],
            "io.modelcontextprotocol/clientInfo": ["name": client, "version": "1"]
        ] as [String: Any]
        return encode(["jsonrpc": "2.0", "id": id, "method": method, "params": params])
    }

    static func checkSharedRequests(databaseURL: URL) {
        let server = MCPServer(databaseURL: databaseURL, domainDatabaseURL: nil, version: "test")
        func response(_ line: String) -> [String: Any] { decodeJSON(server.handleRequestLine(line)!) }

        // Discovery is optional. A different client can discover and send calls on this same pipe.
        for method in ["tools/list", "server/discover", "prompts/list", "resources/list", "ping"] {
            let reply = response(request(method, id: method, client: method == "tools/list" ? "A" : "B"))
            precondition(reply["id"] as? String == method)
            let result = reply["result"] as! [String: Any]
            precondition(result["resultType"] as? String == "complete")
            let meta = result["_meta"] as! [String: Any]
            let info = meta["io.modelcontextprotocol/serverInfo"] as! [String: String]
            precondition(info["name"] == "aime" && info["version"] == "test")
            if method != "ping" {
                precondition(result["ttlMs"] as? Int == 0 && result["cacheScope"] as? String == "private")
            }
            if method == "server/discover" {
                let versions = result["supportedVersions"] as! [String]
                let caps = result["capabilities"] as! [String: Any]
                precondition(versions.first == "2026-07-28" && versions.contains("2025-06-18"))
                precondition(caps["tools"] != nil && caps["prompts"] != nil && result["instructions"] != nil)
            }
        }

        // Invalid envelopes and one-way messages must not reach the lexicon.
        let call: [String: Any] = ["name": "import_words", "arguments": ["words": [["text": "不应写入"]]]]
        let unknown = response(request("tools/call", id: "missing", client: "A", params: ["name": "unknown"]))
        precondition((unknown["error"] as? [String: Any])?["code"] as? Int == -32602)
        let badVersion = response(request("tools/call", id: "bad", client: "B", params: call, version: "2099-01-01"))
        let error = badVersion["error"] as! [String: Any]
        let data = error["data"] as! [String: Any]
        precondition(badVersion["id"] as? String == "bad" && error["code"] as? Int == -32022)
        precondition(data["requested"] as? String == "2099-01-01" && (data["supported"] as? [String])?.first == "2026-07-28")
        var malformed = decodeJSON(request("tools/call", id: "bad", client: "A", params: call))
        malformed["id"] = nil
        precondition(server.handleRequestLine(encode(malformed)) == nil)
        malformed["id"] = 7
        for meta in [[:], ["io.modelcontextprotocol/protocolVersion": "2026-07-28"],
                     ["io.modelcontextprotocol/clientCapabilities": [:]]] as [[String: Any]] {
            var params = call
            params["_meta"] = meta
            malformed["params"] = params
            precondition((response(encode(malformed))["error"] as? [String: Any])?["code"] as? Int == -32602)
        }
        precondition(!FileManager.default.fileExists(atPath: databaseURL.path))
        let valid = response(request("tools/list", id: "again", client: "A"))
        precondition(((valid["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.count == 6)
    }

    static func main() throws {
        // 1. Pinyin normalization & auto-generation
        precondition(MCPServer.normalizePinyinCode("xie jiao zhi guan") == "xiejiaozhiguan")
        precondition(MCPServer.normalizePinyinCode("lǜ sè") == "lvse")
        precondition(MCPServer.normalizePinyinCode("chong'zhu") == "chongzhu")
        precondition(MCPServer.normalizePinyinCode("abc123") == nil)

        precondition(MCPServer.generatePinyinCode(for: "谐角之冠") == "xiejiaozhiguan")
        precondition(MCPServer.generatePinyinCode(for: "无星夜空之戒") == "wuxingyekongzhijie")
        precondition(MCPServer.generatePinyinCode(for: "安达莉尔的仪容") == "andalierdeyirong")
        precondition(MCPServer.generatePinyinCode(for: "泰瑞尔之力") == "tairuierzhili")
        precondition(MCPServer.generatePinyinCode(for: "暗黑4") == "anhei")
        precondition(MCPServer.generatePinyinCode(for: "绿色") == "lvse")
        precondition(MCPServer.generatePinyinCode(for: "女巫") == "nvwu")

        let resources = CommandLine.arguments.count > 1 ? URL(fileURLWithPath: CommandLine.arguments[1]) : nil
        let domainDB = resources?.appendingPathComponent("domain-lexicons.sqlite3")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("aime-mcp-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temp) }
        let dbURL = temp.appendingPathComponent("settings.sqlite3")
        checkSharedRequests(databaseURL: dbURL)

        // 2. Protocol handshake & metadata
        func legacyServer(_ offered: String) -> MCPServer {
            let legacy = MCPServer(databaseURL: dbURL, domainDatabaseURL: domainDB, version: "0.4.0 (37)")
            let initResp = decodeJSON(legacy.handleRequestLine(encode([
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": offered, "capabilities": [:], "clientInfo": ["name": "test", "version": "1"]]
            ]))!)
            let initResult = initResp["result"] as! [String: Any]
            // The modern version can never be negotiated via the legacy handshake.
            let expected = offered == "2026-07-28" ? "2025-03-26" : offered
            precondition(initResult["protocolVersion"] as? String == expected)
            precondition(initResult["resultType"] == nil && initResult["_meta"] == nil)
            precondition((initResult["serverInfo"] as? [String: Any])?["name"] as? String == "aime")
            return legacy
        }
        _ = legacyServer("2024-11-05")
        _ = legacyServer("2025-03-26")
        _ = legacyServer("2026-07-28")
        let server = legacyServer("2025-06-18")

        precondition(server.handleRequestLine(encode(["jsonrpc": "2.0", "method": "notifications/initialized"])) == nil)
        let pingResp = decodeJSON(server.handleRequestLine(encode(["jsonrpc": "2.0", "id": 2, "method": "ping"]))!)
        precondition(pingResp["result"] != nil)

        let toolsResp = decodeJSON(server.handleRequestLine(encode(["jsonrpc": "2.0", "id": 3, "method": "tools/list"]))!)
        let tools = ((toolsResp["result"] as! [String: Any])["tools"] as! [[String: Any]]).compactMap { $0["name"] as? String }
        precondition(tools == ["get_lexicon_info", "list_personal_words", "import_words", "remove_words", "list_domain_lexicons", "set_domain_lexicon"])

        let promptResp = decodeJSON(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 4, "method": "prompts/get",
            "params": ["name": "build_domain_lexicon", "arguments": ["topic": "暗黑破坏神4"]]
        ]))!)
        let promptMsgs = (promptResp["result"] as! [String: Any])["messages"] as! [[String: Any]]
        let promptText = (promptMsgs[0]["content"] as! [String: Any])["text"] as! String
        precondition(promptText.contains("暗黑破坏神4") && promptText.contains("import_words"))

        let parseErr = decodeJSON(server.handleRequestLine("{not valid json")!)
        precondition((parseErr["error"] as! [String: Any])["code"] as? Int == -32700)
        let methodErr = decodeJSON(server.handleRequestLine(encode(["jsonrpc": "2.0", "id": 5, "method": "no/such"]))!)
        precondition((methodErr["error"] as! [String: Any])["code"] as? Int == -32601)

        // 3. Dry-run & real batch import (explicit pinyin + auto pinyin + TSV + weight overwrite)
        let dryRun = toolPayload(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": [
                "name": "import_words",
                "arguments": [
                    "dry_run": true,
                    "words": [
                        ["text": "谐角之冠"],
                        ["text": "军帽", "code": "jun mao", "weight": 20]
                    ]
                ]
            ]
        ]))!)
        precondition(!dryRun.isError && dryRun.json?["imported"] as? Int == 2 && dryRun.json?["total_personal_words"] as? Int == 0)

        let realImport = toolPayload(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 11, "method": "tools/call",
            "params": [
                "name": "import_words",
                "arguments": [
                    "words": [
                        ["text": "谐角之冠", "weight": 50],
                        ["text": "无星夜空之戒"],
                        ["text": "祖父", "code": "zu fu", "weight": 30],
                        ["text": "坏词", "code": "12345"]
                    ],
                    "tsv": "# 暗黑4词库\n安达莉尔的仪容\n泰瑞尔之力\ttai rui er zhi li\t40\n祖父\tzufu\t10\n"
                ]
            ]
        ]))!)
        precondition(!realImport.isError)
        precondition(realImport.json?["imported"] as? Int == 5)
        precondition(realImport.json?["skipped"] as? Int == 1)
        precondition(realImport.json?["failed_count"] as? Int == 1)
        precondition(realImport.json?["total_personal_words"] as? Int == 5)

        // Verify live SQLite lookup works immediately
        let lexicon = try PinyinLexicon(url: dbURL, domainDatabaseURL: domainDB)
        let w1 = try lexicon.words(for: "xiejiaozhiguan", limit: 5)
        let w2 = try lexicon.words(for: "wuxingyekongzhijie", limit: 5)
        let w3 = try lexicon.words(for: "andalierdeyirong", limit: 5)
        let w4 = try lexicon.words(for: "tairuierzhili", limit: 5)
        precondition(w1 == ["谐角之冠"] && w2 == ["无星夜空之戒"] && w3 == ["安达莉尔的仪容"] && w4 == ["泰瑞尔之力"])

        // Overwrite weight test
        let updateWeight = toolPayload(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 12, "method": "tools/call",
            "params": [
                "name": "import_words",
                "arguments": [
                    "overwrite_weight": true,
                    "words": [["text": "祖父", "code": "zufu", "weight": 99]]
                ]
            ]
        ]))!)
        precondition(!updateWeight.isError && updateWeight.json?["updated"] as? Int == 1)

        // List & query
        let list = toolPayload(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 13, "method": "tools/call",
            "params": ["name": "list_personal_words", "arguments": ["query": "祖父"]]
        ]))!)
        precondition(!list.isError && list.json?["total_matched"] as? Int == 1)
        let matchedWords = list.json?["words"] as! [[String: Any]]
        precondition(matchedWords[0]["weight"] as? Int == 99)

        let info = toolPayload(server.handleRequestLine(encode([
            "jsonrpc": "2.0", "id": 13, "method": "tools/call",
            "params": ["name": "get_lexicon_info", "arguments": [:]]
        ]))!)
        precondition(info.json?["personal_word_count"] as? Int == 5 && info.json?["pending_learning_count"] as? Int == 0)
        for query in ["", "  ", "Z", "之", "不存在"] {
            let all = try lexicon.personalWords(matching: query)
            for offset in [0, 1, 4, 5, Int.max] {
                let page = toolPayload(server.handleRequestLine(encode([
                    "jsonrpc": "2.0", "id": 13, "method": "tools/call",
                    "params": ["name": "list_personal_words", "arguments": ["query": query, "limit": 2, "offset": offset]]
                ]))!)
                precondition(page.json?["total_matched"] as? Int == all.count)
                let words = page.json?["words"] as! [[String: Any]]
                let expected = all.dropFirst(offset).prefix(2)
                precondition(words.compactMap { $0["text"] as? String } == expected.map(\.term))
                precondition(words.compactMap { $0["code"] as? String } == expected.map(\.code))
            }
        }

        // Validate the whole batch before deleting any reading.
        func remove(_ words: [[String: Any]]) -> (isError: Bool, text: String, json: [String: Any]?) {
            toolPayload(server.handleRequestLine(encode([
                "jsonrpc": "2.0", "id": 14, "method": "tools/call",
                "params": ["name": "remove_words", "arguments": ["words": words]]
            ]))!)
        }
        _ = try lexicon.batchImportPersonalWords([("和", "he", 0), ("和", "huo", 0), ("和", "hu", 0)])
        for invalid in ["", "  ", "he2", "---", 123, NSNull()] as [Any] {
            precondition(remove([["text": "和", "code": invalid]]).isError)
        }
        for invalid in [["text": "和", "code": "he2"], ["text": "  "], ["code": "he"], ["text": "和", "cod": "he"]] {
            precondition(remove([["text": "祖父"], invalid]).isError)
        }
        let afterInvalid = try lexicon.personalWords()
        precondition(afterInvalid.count == 8)
        let exact = remove([["text": "和", "code": "hé"]])
        let remaining = try lexicon.personalWords(matching: "和")
        precondition(!exact.isError && exact.json?["removed"] as? Int == 1 && Set(remaining.map(\.code)) == ["huo", "hu"])
        let allReadings = remove([["text": "和"]])
        precondition(!allReadings.isError && allReadings.json?["removed"] as? Int == 2)
        // A listed entry can be passed back unchanged, including its weight.
        let removed = remove([matchedWords[0], ["text": "泰瑞尔之力", "code": "tairuierzhili"]])
        precondition(!removed.isError && removed.json?["removed"] as? Int == 2 && removed.json?["total_personal_words"] as? Int == 3)

        // Domain lexicons (when bundled domain DB is provided)
        if let domainDB, FileManager.default.fileExists(atPath: domainDB.path) {
            let domainsResp = toolPayload(server.handleRequestLine(encode([
                "jsonrpc": "2.0", "id": 15, "method": "tools/call",
                "params": ["name": "list_domain_lexicons", "arguments": [:]]
            ]))!)
            let domains = domainsResp.json?["domains"] as! [[String: Any]]
            precondition(!domains.isEmpty)
            let firstID = domains[0]["id"] as! String
            let setResp = toolPayload(server.handleRequestLine(encode([
                "jsonrpc": "2.0", "id": 16, "method": "tools/call",
                "params": ["name": "set_domain_lexicon", "arguments": ["id": firstID, "enabled": true]]
            ]))!)
            precondition(!setResp.isError && setResp.json?["enabled"] as? Bool == true)
            let savedDomains = try lexicon.candidateSettings().domains
            precondition(savedDomains.contains { $0.rawValue == firstID })
        }

        // 4. End-to-end stdio subprocess check against dist/AIME.app binary if present
        let binary = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("dist/AIME.app/Contents/MacOS/AIME")
        if FileManager.default.isExecutableFile(atPath: binary.path) {
            let subDB = temp.appendingPathComponent("sub-mcp.sqlite3")
            let proc = Process()
            proc.executableURL = binary
            proc.arguments = ["--mcp", "--db", subDB.path]
            let inPipe = Pipe()
            let outPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            let script = [
                request("server/discover", id: "discover", client: "A"),
                request("tools/call", id: "write", client: "A", params: [
                    "name": "import_words", "arguments": ["words": [["text": "末日使者", "weight": 88]]]
                ]),
                request("tools/call", id: "read", client: "B", params: ["name": "get_lexicon_info", "arguments": [:]])
            ].joined(separator: "\r\n \n")
            // A large notification spans reads. A split multibyte sequence
            // and a final request without LF must both survive framing.
            let notification = encode(["jsonrpc": "2.0", "method": "notifications/initialized",
                                       "params": ["probe": String(repeating: "界", count: 32768)]])
            let data = Data((notification + "\n" + script).utf8)
            let split = data.range(of: Data("末".utf8))!.lowerBound + 1
            inPipe.fileHandleForWriting.write(data[..<split])
            inPipe.fileHandleForWriting.write(data[split...])
            inPipe.fileHandleForWriting.closeFile()
            let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            precondition(proc.terminationStatus == 0, "AIME --mcp 进程异常退出：\(proc.terminationStatus)")
            let lines = String(decoding: outData, as: UTF8.self)
                .split(separator: "\n")
                .map(String.init)
            precondition(lines.count == 3, "stdout 应只包含 3 条纯净 JSON-RPC 响应，实际 \(lines.count) 条")
            for (line, id) in zip(lines, ["discover", "write", "read"]) {
                let reply = decodeJSON(line)
                precondition(reply["id"] as? String == id)
                precondition((reply["result"] as? [String: Any])?["resultType"] as? String == "complete")
            }
            let info = toolPayload(lines[2])
            precondition(!info.isError && info.json?["personal_word_count"] as? Int == 1)
            let subLexicon = try PinyinLexicon(url: subDB, domainDatabaseURL: nil)
            let subWords = try subLexicon.words(for: "morishizhe", limit: 5)
            precondition(subWords == ["末日使者"])
        }

        print("MCP 服务检查通过，覆盖 2026-07-28 共享连接、旧版握手、自动注音、词库读写和领域词库控制。")
    }
}
