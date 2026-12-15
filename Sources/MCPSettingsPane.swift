import AppKit

@MainActor
final class MCPSettingsPane: NSView {
    enum Client: Int, CaseIterable {
        case claudeCode
        case codex
        case cursor
        case generic

        var title: String {
            switch self {
            case .claudeCode: return "Claude Code"
            case .codex: return "Codex"
            case .cursor: return "Cursor"
            case .generic: return "通用"
            }
        }

        var subtitle: String {
            switch self {
            case .claudeCode:
                return "推荐在终端直接执行下方命令注册，或将 JSON 写入 ~/.claude.json / 项目 .mcp.json。"
            case .codex:
                return "跨项目共享连接请使用下方 TOML 更新 ~/.codex/config.toml。注册命令适用于同一工作目录内的会话。"
            case .cursor:
                return "将下方 JSON 写入 ~/.cursor/mcp.json（全局生效）或项目根目录 .cursor/mcp.json。"
            case .generic:
                return "适用于 Antigravity、Claude Desktop、Windsurf 及任意支持 stdio 传输的 MCP 客户端。"
            }
        }

        func cliCommand(executablePath: String) -> String? {
            let escaped = executablePath.replacingOccurrences(of: "\"", with: "\\\"")
            switch self {
            case .claudeCode:
                return "claude mcp add aime -- \"\(escaped)\" --mcp"
            case .codex:
                return "codex mcp add aime --env CODEX_MCP_PROTOCOL_VERSION=\(MCPServer.protocolVersion) -- \"\(escaped)\" --mcp"
            case .cursor, .generic:
                return nil
            }
        }

        func configTitle() -> String {
            switch self {
            case .claudeCode: return "JSON 配置（.mcp.json / ~/.claude.json）"
            case .codex: return "TOML 配置（~/.codex/config.toml）"
            case .cursor: return "JSON 配置（~/.cursor/mcp.json）"
            case .generic: return "标准 stdio MCP JSON 配置"
            }
        }

        func configSnippet(executablePath: String) -> String {
            switch self {
            case .codex:
                let escaped = executablePath
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return """
                [mcp_servers.aime]
                command = "\(escaped)"
                args = ["--mcp"]
                cwd = "/"
                env = { CODEX_MCP_PROTOCOL_VERSION = "\(MCPServer.protocolVersion)" }
                """
            case .claudeCode, .cursor, .generic:
                let escaped = executablePath
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                return """
                {
                  "mcpServers": {
                    "aime": {
                      "command": "\(escaped)",
                      "args": ["--mcp"]
                    }
                  }
                }
                """
            }
        }
    }

    static let samplePrompt = "帮我整理《暗黑破坏神4》中常用的神话暗金装备、暗金装备和核心词缀名称，附上准确的无声调小写拼音，调用 AIME MCP 的 import_words 工具批量导入我的个人词库。"

    private let pasteboard: NSPasteboard
    private let databaseURL: URL
    private let domainDatabaseURL: URL?
    private let executablePath: String

    private let pathField = NSTextField(wrappingLabelWithString: "")
    private let statusIcon = SettingsLayout.statusBadge(symbol: "checkmark.circle.fill", tint: .systemGreen)
    private let statusLabel = SettingsLayout.caption("")
    private let clientPicker = NSSegmentedControl(labels: Client.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let clientHint = SettingsLayout.caption("")
    private let cliRow = NSStackView()
    private let cliField = NSTextField(wrappingLabelWithString: "")
    private let configTitleLabel = NSTextField(labelWithString: "")
    private let configField = NSTextField(wrappingLabelWithString: "")
    private let feedbackLabel = SettingsLayout.caption("")

    init(frame: NSRect = .zero,
         databaseURL: URL = PinyinLexicon.settingsURL,
         domainDatabaseURL: URL? = PinyinLexicon.bundledDomains,
         executablePath: String? = nil,
         pasteboard: NSPasteboard = .general) {
        self.databaseURL = databaseURL
        self.domainDatabaseURL = domainDatabaseURL
        self.pasteboard = pasteboard
        self.executablePath = executablePath ?? Self.resolveExecutablePath()
        super.init(frame: frame)
        buildUI()
        selectClient(.claudeCode)
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    static func resolveExecutablePath(bundle: Bundle = .main, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        if bundle.bundleIdentifier == "io.github.tiancheng92.inputmethod.aime",
           bundle.bundleURL.pathExtension == "app",
           let exec = bundle.executablePath, !exec.isEmpty {
            return exec
        }
        let installed = homeDirectory
            .appendingPathComponent("Library/Input Methods/AIME.app/Contents/MacOS/AIME").path
        if FileManager.default.isExecutableFile(atPath: installed) {
            return installed
        }
        return installed
    }

    private func buildUI() {
        let (_, page) = SettingsLayout.scrollableColumn(in: self)
        SettingsLayout.addTip("MCP 是 AI 工具调用外部能力的通用接口。接入后，你可以直接让 Claude Code、Cursor 等 AI 助手帮你整理词汇并写进 AIME 个人词库，例如「把这个游戏的装备名都加进词库」。只需在右侧选你的工具，复制命令或配置即可。",
                              title: "这是什么", symbol: "questionmark.bubble.fill", tint: .systemTeal, to: page)
        let (list, guide) = SettingsLayout.columns(in: page)

        // Card 1: Service entry & live status
        pathField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        pathField.textColor = .labelColor
        pathField.isSelectable = true
        pathField.lineBreakMode = .byCharWrapping
        pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathField.stringValue = "\"\(executablePath)\" --mcp"
        let pathBox = makeCodeBox(label: pathField)

        let copyPath = makeButton("复制命令", symbol: "doc.on.doc", action: #selector(copyEntryCommand))
        copyPath.setAccessibilityLabel("复制 MCP 启动命令")
        let entryHeader = makeHeaderRow(title: "stdio 入口命令", trailing: copyPath)

        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let statusLeading = NSStackView(views: [statusIcon, statusLabel])
        statusLeading.alignment = .centerY
        statusLeading.spacing = 6
        let verifyButton = makeButton("自检 MCP", symbol: "bolt.shield", action: #selector(runHealthCheck))
        verifyButton.setAccessibilityLabel("自检 MCP 服务")
        let statusSpacer = NSView()
        statusSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let statusRow = NSStackView(views: [statusLeading, statusSpacer, verifyButton])
        statusRow.alignment = .centerY
        statusRow.spacing = 8

        let entryStack = NSStackView(views: [entryHeader, pathBox])
        entryStack.orientation = .vertical
        entryStack.alignment = .leading
        entryStack.spacing = 6
        entryHeader.widthAnchor.constraint(equalTo: entryStack.widthAnchor).isActive = true
        pathBox.widthAnchor.constraint(equalTo: entryStack.widthAnchor).isActive = true

        SettingsLayout.group("MCP 服务入口", symbol: "terminal.fill", tint: .systemTeal, in: list, rows: [entryStack, statusRow])

        // Card 2: Agent client setup guide
        clientPicker.segmentStyle = .automatic
        clientPicker.segmentDistribution = .fillProportionally
        clientPicker.selectedSegment = 0
        clientPicker.target = self
        clientPicker.action = #selector(clientChanged)
        clientPicker.setAccessibilityLabel("选择 AI Agent 客户端")

        clientHint.maximumNumberOfLines = 2
        clientHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        cliField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        cliField.textColor = .labelColor
        cliField.isSelectable = true
        cliField.lineBreakMode = .byCharWrapping
        cliField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cliBox = makeCodeBox(label: cliField)
        let copyCLI = makeButton("复制命令", symbol: "doc.on.doc", action: #selector(copyCLICommand))
        copyCLI.setAccessibilityLabel("复制客户端注册命令")
        let cliHeader = makeHeaderRow(title: "终端一键注册", trailing: copyCLI)
        cliRow.orientation = .vertical
        cliRow.alignment = .leading
        cliRow.spacing = 6
        cliRow.addArrangedSubview(cliHeader)
        cliRow.addArrangedSubview(cliBox)
        cliHeader.widthAnchor.constraint(equalTo: cliRow.widthAnchor).isActive = true
        cliBox.widthAnchor.constraint(equalTo: cliRow.widthAnchor).isActive = true

        configTitleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        configTitleLabel.textColor = .secondaryLabelColor
        configField.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        configField.textColor = .labelColor
        configField.isSelectable = true
        configField.lineBreakMode = .byCharWrapping
        configField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let configBox = makeCodeBox(label: configField)
        let copyConfig = makeButton("复制配置", symbol: "doc.on.doc", action: #selector(copyConfigSnippet))
        copyConfig.setAccessibilityLabel("复制客户端配置文件内容")
        let configHeader = makeHeaderRow(titleView: configTitleLabel, trailing: copyConfig)
        let configStack = NSStackView(views: [configHeader, configBox])
        configStack.orientation = .vertical
        configStack.alignment = .leading
        configStack.spacing = 6
        configHeader.widthAnchor.constraint(equalTo: configStack.widthAnchor).isActive = true
        configBox.widthAnchor.constraint(equalTo: configStack.widthAnchor).isActive = true

        let guideStack = NSStackView(views: [clientPicker, clientHint, cliRow, configStack])
        guideStack.orientation = .vertical
        guideStack.alignment = .leading
        guideStack.spacing = 10
        clientHint.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true
        cliRow.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true
        configStack.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true

        SettingsLayout.group("配置 AI 工具", symbol: "cpu.fill", tint: .systemBlue, in: guide, rows: [guideStack])
        clientPicker.widthAnchor.constraint(equalTo: guideStack.widthAnchor).isActive = true

        // Card 3: Example prompt & tools overview
        let promptField = NSTextField(wrappingLabelWithString: Self.samplePrompt)
        promptField.font = .systemFont(ofSize: 12)
        promptField.textColor = .labelColor
        promptField.isSelectable = true
        promptField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let promptBox = makeCodeBox(label: promptField)
        let copyPrompt = makeButton("复制示例", symbol: "doc.on.doc", action: #selector(copySamplePrompt))
        copyPrompt.setAccessibilityLabel("复制词库生成示例提示词")
        let promptHeader = makeHeaderRow(title: "可以这样对 AI 说", trailing: copyPrompt)
        let promptStack = NSStackView(views: [promptHeader, promptBox])
        promptStack.orientation = .vertical
        promptStack.alignment = .leading
        promptStack.spacing = 6
        promptHeader.widthAnchor.constraint(equalTo: promptStack.widthAnchor).isActive = true
        promptBox.widthAnchor.constraint(equalTo: promptStack.widthAnchor).isActive = true

        let toolsHint = SettingsLayout.caption(
            "AI 能做的事：批量导入词条（可自动补全拼音）、查找和删除个人词库中的词、查看词库概况、开关专业词库。导入后立即生效，不用重启输入法。"
        )
        toolsHint.toolTip = "工具：import_words、list_personal_words、remove_words、get_lexicon_info、list_domain_lexicons、set_domain_lexicon"
        toolsHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        SettingsLayout.group("用 AI 生成词库", symbol: "sparkles", tint: .systemPurple, in: list, rows: [promptStack, toolsHint], spacingAfter: 8)

        feedbackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        list.addArrangedSubview(feedbackLabel)
        feedbackLabel.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
    }

    private func makeCodeBox(label: NSTextField) -> NSView {
        let box = SettingsInsetContainer()
        box.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -8),
            label.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -10)
        ])
        return box
    }

    private func makeButton(_ title: String, symbol: String, action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .medium))
        button.imagePosition = .imageLeading
        return button
    }

    private func makeHeaderRow(title: String, trailing: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .secondaryLabelColor
        return makeHeaderRow(titleView: label, trailing: trailing)
    }

    private func makeHeaderRow(titleView: NSView, trailing: NSView) -> NSStackView {
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [titleView, spacer, trailing])
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    func refresh() {
        let version = MCPServer.bundleVersion()
        do {
            let lexicon = try PinyinLexicon(url: databaseURL, domainDatabaseURL: domainDatabaseURL)
            let count = try lexicon.personalWordCount()
            statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            statusIcon.contentTintColor = .systemGreen
            statusLabel.stringValue = "AIME \(version) · 个人词库 \(count) 条 · 已提供 \(MCPServer.toolDefinitions().count) 个词库工具"
        } catch {
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            statusIcon.contentTintColor = .systemOrange
            statusLabel.stringValue = "AIME \(version) · 无法读取词库：\(error.localizedDescription)"
        }
    }

    func selectClient(_ client: Client) {
        clientPicker.selectedSegment = client.rawValue
        clientHint.stringValue = client.subtitle
        if let cli = client.cliCommand(executablePath: executablePath) {
            cliRow.isHidden = false
            cliField.stringValue = cli
        } else {
            cliRow.isHidden = true
            cliField.stringValue = ""
        }
        configTitleLabel.stringValue = client.configTitle()
        configField.stringValue = client.configSnippet(executablePath: executablePath)
    }

    private var activeClient: Client {
        Client(rawValue: clientPicker.selectedSegment) ?? .claudeCode
    }

    @objc private func clientChanged() {
        selectClient(activeClient)
    }

    @objc private func copyEntryCommand() {
        copyToPasteboard("\"\(executablePath)\" --mcp", label: "MCP 启动命令")
    }

    @objc private func copyCLICommand() {
        guard let cmd = activeClient.cliCommand(executablePath: executablePath) else { return }
        copyToPasteboard(cmd, label: "\(activeClient.title) 注册命令")
    }

    @objc private func copyConfigSnippet() {
        copyToPasteboard(activeClient.configSnippet(executablePath: executablePath), label: "\(activeClient.title) 配置")
    }

    @objc private func copySamplePrompt() {
        copyToPasteboard(Self.samplePrompt, label: "示例提示词")
    }

    private func copyToPasteboard(_ text: String, label: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        feedbackLabel.stringValue = "已复制\(label)到剪贴板。"
    }

    @objc private func runHealthCheck() {
        let server = MCPServer(databaseURL: databaseURL, domainDatabaseURL: domainDatabaseURL)
        let protocolVersion = MCPServer.protocolVersion
        func request(_ method: String, id: Int) -> [String: Any]? {
            let meta: [String: Any] = [
                "io.modelcontextprotocol/protocolVersion": protocolVersion,
                "io.modelcontextprotocol/clientCapabilities": [:],
                "io.modelcontextprotocol/clientInfo": ["name": "aime-self-check", "version": "1.0"]
            ]
            let rpc: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method, "params": ["_meta": meta]]
            guard let data = try? JSONSerialization.data(withJSONObject: rpc),
                  let reply = server.handleRequestLine(String(decoding: data, as: UTF8.self)),
                  let json = try? JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any],
                  let result = json["result"] as? [String: Any],
                  result["resultType"] as? String == "complete" else { return nil }
            return result
        }
        guard let versions = request("server/discover", id: 1)?["supportedVersions"] as? [String],
              versions.contains(protocolVersion),
              let tools = request("tools/list", id: 2)?["tools"] as? [[String: Any]], !tools.isEmpty else {
            statusIcon.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
            statusIcon.contentTintColor = .systemRed
            feedbackLabel.stringValue = "MCP 自检失败，无法确认协议版本或获取工具列表。"
            return
        }
        statusIcon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        statusIcon.contentTintColor = .systemGreen
        refresh()
        feedbackLabel.stringValue = "MCP 自检通过（协议 \(protocolVersion)，已就绪 \(tools.count) 个工具）。"
    }
}
