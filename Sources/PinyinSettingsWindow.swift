import AppKit
import ApplicationServices
import ServiceManagement
import UniformTypeIdentifiers

@MainActor
final class PinyinSettingsPane: NSObject {
    let view = NSView()
    let inputView = NSView()
    private let pinyinPage = NSView()
    private var lexiconPage: PersonalLexiconPane?
    private let inputStatus = NSTextField(wrappingLabelWithString: "")
    private lazy var pairToggle = NSButton(checkboxWithTitle: "自动补全括号和引号", target: self, action: #selector(changePunctuation))
    private let loginService: LoginSelectionService?
    private lazy var loginToggle = NSButton(checkboxWithTitle: "登录后自动选用 AIME", target: self, action: #selector(changeLoginSelection))
    private let loginStatus = NSTextField(labelWithString: "")
    private lazy var approveLogin = NSButton(title: "打开登录项设置", target: self, action: #selector(openLoginSettings))
    private let accessIcon = SettingsLayout.statusBadge(symbol: "checkmark.circle.fill", tint: .systemGreen)
    private let accessStatus = SettingsLayout.caption("")
    private lazy var authorizeAccess = NSButton(title: "授权辅助功能", target: self, action: #selector(requestAccessibility))
    private lazy var openAccessSettings = NSButton(title: "打开系统设置", target: self, action: #selector(openAccessibilitySettings))
    private let message = NSTextField(wrappingLabelWithString: "")
    private let dictionaryMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private let schemeMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private var savedScheme = PinyinScheme.quanpin
    private let pageSizeMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var emojiToggle = NSButton(checkboxWithTitle: "Emoji 词库", target: self, action: #selector(changeEmoji))
    private lazy var correctionHintToggle = NSButton(checkboxWithTitle: "拼错时提示正确拼音", target: self, action: #selector(changeCorrectionHint))
    private lazy var neuralRerankToggle = NSButton(checkboxWithTitle: "上下文神经重排", target: self, action: #selector(changeNeuralRerank))
    private let learningCount = NSTextField(string: "3")
    private var savedDictionary = PinyinDictionary.wanxiang
    private let domainScroll = NSScrollView()
    private var displayedDomains = [PinyinDomain]()
    private var domainBoxes = [NSButton]()
    private var boxes = [NSButton]()
    private lazy var fuzzyNaturalToggle = NSButton(checkboxWithTitle: "允许高频模糊词置顶", target: self, action: #selector(changeFuzzyNaturalRank))
    private lazy var manageButton = NSButton(title: "管理词库…", target: self, action: #selector(showPersonalLexicon))
    private lazy var importButton = NSButton(title: "导入 UTF-8 词库…", target: self, action: #selector(openFile))
    private static let fontInstallCommand = "brew install --cask aaron-212/tap/font-babelstone-han"
    private let commandPasteboard: NSPasteboard
    private var store: PinyinLexicon?
    private var busy = false
    private var pendingPreview: PinyinImportPreview?

    static func loginAgentPlist(in bundle: Bundle) -> URL? {
        guard bundle.bundleIdentifier == "io.github.tiancheng92.inputmethod.aime", bundle.bundleURL.pathExtension == "app" else { return nil }
        let plist = bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/io.github.tiancheng92.inputmethod.aime.select-at-login.plist")
        return FileManager.default.isReadableFile(atPath: plist.path) ? plist : nil
    }

    convenience init(commandPasteboard: NSPasteboard = .general) {
        let service = Self.loginAgentPlist(in: .main).map { SMAppService.agent(plistName: $0.lastPathComponent) }
        self.init(commandPasteboard: commandPasteboard, loginService: service)
    }

    init(commandPasteboard: NSPasteboard = .general, loginService: LoginSelectionService?) {
        self.commandPasteboard = commandPasteboard
        self.loginService = loginService
        super.init()
        buildInputTab()
        buildPinyinTab()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshSystemIntegration),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        refreshSystemIntegration()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func buildInputTab() {
        let input = SettingsLayout.column(in: inputView)

        let pairHint = SettingsLayout.caption("输入左括号或左引号时自动补齐配对符号，并将光标置于中间。")
        let pairHintRow = NSStackView(views: [pairHint])
        pairHintRow.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        let pairGroup = NSStackView(views: [pairToggle, pairHintRow])
        pairGroup.orientation = .vertical
        pairGroup.alignment = .leading
        pairGroup.spacing = 3
        pairHintRow.widthAnchor.constraint(equalTo: pairGroup.widthAnchor).isActive = true
        SettingsLayout.group("标点输入", symbol: "text.quote", in: input, rows: [pairGroup])

        pageSizeMenu.setAccessibilityLabel("每页候选数")
        pageSizeMenu.toolTip = "默认每页显示 \(PinyinCandidateSettings().pageSize) 个候选词。"
        pageSizeMenu.widthAnchor.constraint(greaterThanOrEqualToConstant: 68).isActive = true
        for count in 1...9 {
            pageSizeMenu.addItem(withTitle: String(count))
            pageSizeMenu.lastItem?.tag = count
        }
        pageSizeMenu.selectItem(withTag: PinyinCandidateSettings().pageSize)
        pageSizeMenu.target = self
        pageSizeMenu.action = #selector(changePageSize)
        let pageSizeRow = SettingsLayout.row(title: "每页候选数", subtitle: "控制候选框每页展示的词条数量（1–9）。", control: pageSizeMenu)

        let fontHelp = NSButton(title: "生僻字字体…", target: self, action: #selector(showFontHelp))
        fontHelp.bezelStyle = .rounded
        let fontRow = SettingsLayout.row(title: "生僻字显示", subtitle: "候选词出现缺字方块时，可安装 BabelStone Han 字体补充字形。", control: fontHelp)
        SettingsLayout.group("候选框", symbol: "rectangle.and.text.magnifyingglass", in: input, rows: [pageSizeRow, fontRow])

        loginStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        loginStatus.textColor = .secondaryLabelColor
        approveLogin.bezelStyle = .rounded
        let loginTrailing = NSStackView(views: [loginStatus, approveLogin])
        loginTrailing.alignment = .centerY
        loginTrailing.spacing = 8
        let loginSpacer = NSView()
        loginSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let loginRow = NSStackView(views: [loginToggle, loginSpacer, loginTrailing])
        loginRow.alignment = .centerY

        let accessTitle = NSTextField(labelWithString: "辅助功能权限")
        accessTitle.font = .systemFont(ofSize: NSFont.systemFontSize)
        let accessTitleRow = NSStackView(views: [accessTitle, accessIcon])
        accessTitleRow.alignment = .centerY
        accessTitleRow.spacing = 5
        let accessLabels = NSStackView(views: [accessTitleRow, accessStatus])
        accessLabels.orientation = .vertical
        accessLabels.alignment = .leading
        accessLabels.spacing = 3
        accessStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        authorizeAccess.bezelStyle = .rounded
        authorizeAccess.bezelColor = .controlAccentColor
        openAccessSettings.bezelStyle = .rounded
        let accessActions = NSStackView(views: [authorizeAccess, openAccessSettings])
        accessActions.alignment = .centerY
        accessActions.spacing = 6
        let accessSpacer = NSView()
        accessSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let accessRow = NSStackView(views: [accessLabels, accessSpacer, accessActions])
        accessRow.alignment = .centerY
        accessRow.spacing = 12

        SettingsLayout.group("系统集成", symbol: "gearshape", in: input, rows: [loginRow, accessRow])

        inputStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        inputStatus.textColor = .secondaryLabelColor
        input.addArrangedSubview(inputStatus)
    }

    private func buildPinyinTab() {
        pinyinPage.frame = view.bounds
        pinyinPage.autoresizingMask = [.width, .height]
        view.addSubview(pinyinPage)
        let content = SettingsLayout.column(in: pinyinPage, topInset: 14, bottomInset: 12)

        dictionaryMenu.setAccessibilityLabel("系统词库")
        for dictionary in PinyinDictionary.allCases {
            dictionaryMenu.addItem(withTitle: dictionary.title)
            dictionaryMenu.lastItem?.representedObject = dictionary.rawValue
        }
        dictionaryMenu.target = self
        dictionaryMenu.action = #selector(changeDictionary)
        let dictRow = SettingsLayout.row(title: "系统词库", control: dictionaryMenu)
        schemeMenu.setAccessibilityLabel("输入方案")
        for scheme in PinyinScheme.allCases {
            schemeMenu.addItem(withTitle: scheme.title)
            schemeMenu.lastItem?.representedObject = scheme.rawValue
        }
        schemeMenu.target = self
        schemeMenu.action = #selector(changeScheme)
        schemeMenu.toolTip = "双拼与全拼共用系统词库、用户词频和个人词库。双拼下 V/U 快捷输入与日期缩写自动关闭，按键顺序打反（如小鹤 inhc）会自动纠正。"
        let schemeRow = SettingsLayout.row(title: "输入方案", subtitle: "双拼与全拼共用词库和个人词库。", control: schemeMenu)

        let domainTitle = NSTextField(labelWithString: "专业词库")
        domainTitle.font = .systemFont(ofSize: NSFont.systemFontSize)
        let domainHint = SettingsLayout.caption("按需勾选，输入对应领域词汇时自动补充专业术语。")
        let domainHeader = NSStackView(views: [domainTitle, domainHint])
        domainHeader.orientation = .horizontal
        domainHeader.alignment = .firstBaseline
        domainHeader.spacing = 8

        domainScroll.hasVerticalScroller = true
        domainScroll.autohidesScrollers = true
        domainScroll.setAccessibilityLabel("专业词库")
        let domainContainer = SettingsLayout.insetScrollContainer(for: domainScroll)
        domainContainer.heightAnchor.constraint(equalToConstant: 74).isActive = true
        let domainsBlock = NSStackView(views: [domainHeader, domainContainer])
        domainsBlock.orientation = .vertical
        domainsBlock.alignment = .leading
        domainsBlock.spacing = 5
        domainContainer.widthAnchor.constraint(equalTo: domainsBlock.widthAnchor).isActive = true

        neuralRerankToggle.controlSize = .small
        neuralRerankToggle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        neuralRerankToggle.toolTip = "使用内置知意 CoreML 模型结合光标前文实时优化候选顺序，完全离线运行于 Apple 神经网络引擎。"
        let emojiHint = SettingsLayout.caption("按中文候选联想对应表情，如「微笑」→ 😊。")
        let emojiRow = NSStackView(views: [emojiToggle, emojiHint])
        emojiRow.alignment = .firstBaseline
        emojiRow.spacing = 8
        let correctionHintCaption = SettingsLayout.caption("错音、误触或模糊音匹配时，在候选词旁显示带声调拼音（如 角色 jué sè）。")
        let correctionRow = NSStackView(views: [correctionHintToggle, correctionHintCaption])
        correctionRow.alignment = .firstBaseline
        correctionRow.spacing = 8
        SettingsLayout.group("词库", symbol: "book.closed", in: content, rows: [schemeRow, dictRow, emojiRow, correctionRow, domainsBlock],
                             trailing: neuralRerankToggle, rowSpacing: 6, paddingV: 7, spacingAfter: 8)

        let options = NSGridView()
        options.columnSpacing = 22
        options.rowSpacing = 5
        options.xPlacement = .leading
        for (sectionIndex, (label, groups)) in [("声母", PinyinLexicon.initials), ("韵母", PinyinLexicon.finals)].enumerated() {
            for start in stride(from: 0, to: groups.count, by: 3) {
                let rowLabel: NSView
                if start == 0 {
                    let field = NSTextField(labelWithString: label)
                    field.font = .systemFont(ofSize: 12, weight: .medium)
                    field.textColor = .secondaryLabelColor
                    rowLabel = field
                } else {
                    rowLabel = NSGridCell.emptyContentView
                }
                var row: [NSView] = [rowLabel]
                for group in groups[start..<min(start + 3, groups.count)] {
                    let box = NSButton(checkboxWithTitle: group, target: self, action: #selector(toggle(_:)))
                    box.tag = boxes.count
                    boxes.append(box)
                    row.append(box)
                }
                let gridRow = options.addRow(with: row)
                if sectionIndex == 1 && start == 0 {
                    gridRow.topPadding = 3
                }
            }
        }
        options.column(at: 0).width = 42
        fuzzyNaturalToggle.controlSize = .small
        fuzzyNaturalToggle.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        fuzzyNaturalToggle.toolTip = "开启后，常用模糊音词条可随使用频次与上下文语法自然排到首位；关闭时始终优先保留精确全拼首项。"
        let example = SettingsLayout.caption("支持双向模糊匹配（如 f/h 匹配 fan/han，f/hu 匹配 fan/huan）；未勾选「允许高频模糊词置顶」时精确全拼优先。")
        SettingsLayout.group("模糊音", symbol: "waveform", in: content, rows: [options, example], separated: false,
                             trailing: fuzzyNaturalToggle, rowSpacing: 7, paddingV: 8, spacingAfter: 10)

        learningCount.setAccessibilityLabel("自动收词所需上屏次数")
        learningCount.bezelStyle = .roundedBezel
        learningCount.widthAnchor.constraint(equalToConstant: 56).isActive = true
        learningCount.alignment = .right
        learningCount.target = self
        learningCount.action = #selector(changeLearningCount)
        learningCount.cell?.sendsActionOnEndEditing = true
        let unitLabel = SettingsLayout.caption("次")
        let learningControl = NSStackView(views: [learningCount, unitLabel])
        learningControl.alignment = .centerY
        learningControl.spacing = 5
        let learningRow = SettingsLayout.row(title: "自动收词门槛", subtitle: "分段拼出新词并确认上屏达该次数后，自动收录进个人词库。", control: learningControl)

        manageButton.bezelStyle = .rounded
        importButton.bezelStyle = .rounded
        let lexiconActions = NSStackView(views: [manageButton, importButton])
        lexiconActions.alignment = .centerY
        lexiconActions.spacing = 6
        let importRow = SettingsLayout.row(
            title: "词库管理与导入",
            subtitle: "查看/编辑已收录词条与权重，或导入 UTF-8 文本（每行「词条 ⇥ 拼音」）。",
            control: lexiconActions
        )
        SettingsLayout.group("个人词库", symbol: "person.text.rectangle", in: content, rows: [learningRow, importRow],
                             rowSpacing: 7, paddingV: 8, spacingAfter: 6)

        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.textColor = .secondaryLabelColor
        content.addArrangedSubview(message)
    }

    private func loadDomainList(_ choices: [PinyinDomain]) {
        guard choices != displayedDomains else { return }
        displayedDomains = choices
        domainBoxes.removeAll()
        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        list.spacing = 4
        list.translatesAutoresizingMaskIntoConstraints = false
        for start in stride(from: 0, to: choices.count, by: 3) {
            let row = NSStackView()
            row.distribution = .fillEqually
            row.spacing = 6
            for index in start..<min(start + 3, choices.count) {
                let domain = choices[index]
                let box = NSButton(checkboxWithTitle: domain.title, target: self, action: #selector(toggleDomain(_:)))
                box.identifier = NSUserInterfaceItemIdentifier("domain." + domain.rawValue)
                box.tag = index
                box.toolTip = "\(domain.title)，\(domain.entries) 条词条读音记录"
                box.lineBreakMode = .byTruncatingTail
                row.addArrangedSubview(box)
                domainBoxes.append(box)
            }
            while row.arrangedSubviews.count < 3 {
                row.addArrangedSubview(NSView())
            }
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor, constant: -20).isActive = true
        }
        document.addSubview(list)
        domainScroll.documentView = document
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: domainScroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: domainScroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: domainScroll.contentView.widthAnchor),
            list.topAnchor.constraint(equalTo: document.topAnchor),
            list.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            list.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            list.bottomAnchor.constraint(equalTo: document.bottomAnchor)
        ])
    }

    @objc private func refreshSystemIntegration() {
        refreshLoginSelection()
        let trusted = AXIsProcessTrusted()
        accessIcon.image = NSImage(systemSymbolName: trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                   accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        accessIcon.contentTintColor = trusted ? .systemGreen : .systemOrange
        accessStatus.stringValue = trusted
            ? "已授权，支持浏览器规则及更顺滑的成对标点补全。"
            : "未授权，开启后可启用浏览器规则，并在浏览器及 Electron 应用中更顺滑地补全成对标点。"
        authorizeAccess.isHidden = trusted
    }

    private func refreshLoginSelection() {
        let current = loginService?.status ?? .notFound
        loginToggle.state = current == .enabled || current == .requiresApproval ? .on : .off
        approveLogin.isHidden = current != .requiresApproval
        loginToggle.isEnabled = loginService != nil
        switch current {
        // A bundled agent may have no Background Task Management record until its first registration.
        case .notRegistered, .enabled, .notFound:
            loginStatus.stringValue = loginService == nil ? "未找到登录项" : ""
        case .requiresApproval:
            loginStatus.stringValue = "等待系统批准"
        @unknown default:
            loginToggle.isEnabled = false
            loginStatus.stringValue = "无法读取登录项状态"
        }
    }

    @objc private func changeLoginSelection() {
        guard let loginService else { return }
        let enabling = loginToggle.state == .on
        do {
            switch (enabling, loginService.status) {
            case (true, .notRegistered), (true, .notFound): try loginService.register()
            case (false, .enabled), (false, .requiresApproval): try loginService.unregister()
            default: break
            }
            inputStatus.stringValue = ""
        } catch {
            inputStatus.stringValue = "登录项\(enabling ? "注册" : "注销")失败。\(error.localizedDescription)"
        }
        refreshLoginSelection()
    }

    @objc private func openLoginSettings() { SMAppService.openSystemSettingsLoginItems() }

    @objc private func requestAccessibility() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshSystemIntegration()
    }

    @objc private func openAccessibilitySettings() {
        if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) {
            inputStatus.stringValue = "请打开系统设置中的「隐私与安全性 → 辅助功能」。"
        }
    }

    func refresh() {
        refreshSystemIntegration()
        do {
            let connection = try store ?? PinyinLexicon(url: PinyinLexicon.settingsURL)
            let settings = try connection.candidateSettings()
            pageSizeMenu.selectItem(withTag: settings.pageSize)
            emojiToggle.state = settings.emojiEnabled ? .on : .off
            correctionHintToggle.state = settings.pinyinCorrectionHintEnabled ? .on : .off
            neuralRerankToggle.state = settings.neuralRerankEnabled ? .on : .off
            pairToggle.state = try connection.pairedPunctuationEnabled() ? .on : .off
            learningCount.stringValue = String(try connection.learningThreshold())
            store = connection
            savedDictionary = settings.dictionary
            dictionaryMenu.selectItem(withTitle: savedDictionary.title)
            savedScheme = settings.scheme
            schemeMenu.selectItem(withTitle: savedScheme.title)
            loadDomainList(connection.availableDomains)
            for (domain, box) in zip(displayedDomains, domainBoxes) {
                box.state = settings.domains.contains(domain) ? .on : .off
            }
            for box in boxes { box.state = (settings.fuzzyMask & (1 << box.tag)) != 0 ? .on : .off }
            fuzzyNaturalToggle.state = settings.fuzzyNaturalRank ? .on : .off
            if message.stringValue.isEmpty { message.stringValue = "词库与模糊音改动将在下次输入时生效。" }
        } catch {
            store = nil
            message.stringValue = error.localizedDescription
        }
        (boxes + domainBoxes).forEach { $0.isEnabled = store != nil }
        dictionaryMenu.isEnabled = store != nil
        schemeMenu.isEnabled = store != nil
        pairToggle.isEnabled = store != nil
        inputStatus.stringValue = store == nil ? message.stringValue : ""
        pageSizeMenu.isEnabled = store != nil
        emojiToggle.isEnabled = store != nil
        correctionHintToggle.isEnabled = store != nil
        neuralRerankToggle.isEnabled = store != nil
        fuzzyNaturalToggle.isEnabled = store != nil
        learningCount.isEnabled = store != nil
        manageButton.isEnabled = store != nil
        lexiconPage?.reload()
        updateImportButton()
    }

    @objc private func showPersonalLexicon() {
        guard let store, lexiconPage == nil else { return }
        let page = PersonalLexiconPane(store: store) { [weak self] in
            guard let self else { return }
            SettingsLayout.animateTransition(on: view)
            lexiconPage?.removeFromSuperview()
            lexiconPage = nil
            pinyinPage.isHidden = false
            refresh()
        }
        page.frame = view.bounds
        page.autoresizingMask = [.width, .height]
        SettingsLayout.animateTransition(on: view)
        pinyinPage.isHidden = true
        view.addSubview(page)
        lexiconPage = page
    }

    private func updateImportButton() {
        importButton.title = pendingPreview == nil ? "导入 UTF-8 词库…" : "查看导入预览…"
        importButton.isEnabled = !busy && store != nil
    }

    private var presentingWindow: NSWindow? {
        guard let window = view.window, window.isVisible,
              !view.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil else { return nil }
        return window
    }

    @objc private func showFontHelp() {
        guard let window = inputView.window, window.attachedSheet == nil else { return }
        fontInstallAlert().beginSheetModal(for: window)
    }

    func fontInstallAlert() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "BabelStone Han 生僻字字体"
        alert.informativeText = "macOS 未内置 BabelStone Han。可选装这款字体来显示更多生僻汉字。"
        alert.addButton(withTitle: "关闭")

        let source = NSTextField(labelWithString: "Homebrew 安装（第三方源 aaron-212/tap）")
        let command = NSTextField(labelWithString: Self.fontInstallCommand)
        command.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        command.isSelectable = true
        let copy = NSButton(title: "复制安装命令", target: self, action: #selector(copyFontCommand(_:)))
        copy.keyEquivalent = "c"
        copy.keyEquivalentModifierMask = .command
        let url = URL(string: "https://www.babelstone.co.uk/Fonts/Download/BabelStoneHan.ttf")!
        let download = NSTextField(labelWithAttributedString: NSAttributedString(string: "从作者网站下载 BabelStoneHan.ttf",
                                                                                  attributes: [.link: url]))
        download.isSelectable = true
        download.allowsEditingTextAttributes = true
        download.toolTip = url.absoluteString
        let manual = NSTextField(labelWithString: "下载后双击字体文件，在「字体册」中安装。")
        let details = NSStackView(views: [source, command, copy, download, manual])
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 6
        details.edgeInsets = NSEdgeInsets(top: 0, left: 3, bottom: 0, right: 3)
        details.setCustomSpacing(16, after: copy)
        details.widthAnchor.constraint(greaterThanOrEqualTo: command.widthAnchor, constant: 8).isActive = true
        details.frame.size = details.fittingSize
        alert.accessoryView = details
        return alert
    }

    @objc private func copyFontCommand(_ sender: NSButton) {
        commandPasteboard.clearContents()
        sender.title = commandPasteboard.setString(Self.fontInstallCommand, forType: .string) ? "已复制安装命令" : "复制失败，请重试"
    }

    private func prepareSavedSettings(in store: PinyinLexicon, message saved: String) {
        let ready = (try? store.candidateSettings()).map {
            PinyinEngine.prepareFuzzy(mask: $0.fuzzyMask, dictionary: $0.dictionary, scheme: $0.scheme)
        } ?? false
        if !busy && pendingPreview == nil {
            message.stringValue = ready ? saved + "。" : saved + "，将在输入时重试加载。"
        }
    }

    @objc private func changeDictionary() {
        guard let store, let rawValue = dictionaryMenu.selectedItem?.representedObject as? String,
              let dictionary = PinyinDictionary(rawValue: rawValue) else { return }
        do {
            try store.setDictionary(dictionary)
            savedDictionary = dictionary
            prepareSavedSettings(in: store, message: "已保存系统词库设置")
        } catch {
            dictionaryMenu.selectItem(withTitle: savedDictionary.title)
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changeScheme() {
        guard let store, let rawValue = schemeMenu.selectedItem?.representedObject as? String,
              let scheme = PinyinScheme(rawValue: rawValue) else { return }
        do {
            try store.setScheme(scheme)
            savedScheme = scheme
            prepareSavedSettings(in: store, message: "已切换为\(scheme.title)")
        } catch {
            schemeMenu.selectItem(withTitle: savedScheme.title)
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changePunctuation() {
        guard let store else { return }
        do {
            try store.setPairedPunctuation(pairToggle.state == .on)
            inputStatus.stringValue = ""
        } catch {
            refresh()
            inputStatus.stringValue = error.localizedDescription
        }
    }

    @objc private func changePageSize() {
        guard let store else { return }
        do {
            try store.setCandidatePageSize(pageSizeMenu.selectedTag())
            inputStatus.stringValue = ""
        } catch {
            refresh()
            inputStatus.stringValue = error.localizedDescription
        }
    }

    @objc private func changeEmoji() {
        guard let store else { return }
        do {
            try store.setEmojiEnabled(emojiToggle.state == .on)
        } catch {
            refresh()
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changeCorrectionHint() {
        guard let store else { return }
        do {
            try store.setPinyinCorrectionHintEnabled(correctionHintToggle.state == .on)
            if !busy && pendingPreview == nil { message.stringValue = "已保存拼错提示正确拼音设置。" }
        } catch {
            refresh()
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changeNeuralRerank() {
        guard let store else { return }
        do {
            try store.setNeuralRerankEnabled(neuralRerankToggle.state == .on)
            if !busy && pendingPreview == nil { message.stringValue = "已保存上下文神经重排设置。" }
        } catch {
            refresh()
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changeFuzzyNaturalRank() {
        guard let store else { return }
        do {
            try store.setFuzzyNaturalRank(fuzzyNaturalToggle.state == .on)
            if !busy && pendingPreview == nil { message.stringValue = "已保存模糊音排序偏好。" }
        } catch {
            refresh()
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func changeLearningCount() {
        guard let store else { return }
        do {
            let input = learningCount.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            try store.setLearningThreshold(Int(input) ?? 0)
            learningCount.stringValue = String(try store.learningThreshold())
            if !busy && pendingPreview == nil { message.stringValue = "已保存自动收词门槛。" }
        } catch {
            refresh()
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func toggle(_ box: NSButton) {
        guard let store else { return }
        do {
            try store.setFuzzy(PinyinLexicon.groups[box.tag], enabled: box.state == .on)
            prepareSavedSettings(in: store, message: "已保存模糊音设置")
        } catch {
            box.state = box.state == .on ? .off : .on
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func toggleDomain(_ box: NSButton) {
        guard let store else { return }
        do {
            try store.setDomain(displayedDomains[box.tag], enabled: box.state == .on)
            if !busy && pendingPreview == nil { message.stringValue = "已保存专业词库设置，下次输入时生效。" }
        } catch {
            box.state = box.state == .on ? .off : .on
            message.stringValue = error.localizedDescription
        }
    }

    @objc private func openFile() {
        guard !busy, let window = presentingWindow else { return }
        busy = true
        updateImportButton()
        if let pendingPreview {
            confirm(pendingPreview, in: window)
            return
        }
        let panel = NSOpenPanel()
        panel.prompt = "预览词库"
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText, .tabSeparatedText]
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let file = panel.url else {
                busy = false
                updateImportButton()
                return
            }
            preview(file)
        }
    }

    private func preview(_ file: URL) {
        message.stringValue = "正在检查词库…"
        Task {
            do {
                let result = try await Task.detached {
                    let store = try PinyinLexicon(url: PinyinLexicon.settingsURL)
                    guard let data = Bundle.main.url(forResource: "syllables", withExtension: "txt", subdirectory: "Rime") else {
                        throw PinyinDataError("缺少拼音音节表。")
                    }
                    let syllables = Set(try String(contentsOf: data, encoding: .utf8).split(separator: "\n").map(String.init))
                    let text = try String(contentsOf: file, encoding: .utf8)
                    return try store.preview(text, syllables: syllables)
                }.value
                pendingPreview = result
                if let window = presentingWindow {
                    confirm(result, in: window)
                } else {
                    busy = false
                    message.stringValue = "已完成检查，可查看导入预览。"
                    updateImportButton()
                }
            } catch {
                busy = false
                updateImportButton()
                message.stringValue = error.localizedDescription
            }
        }
    }

    private func confirm(_ preview: PinyinImportPreview, in window: NSWindow) {
        let alert = NSAlert()
        alert.messageText = "导入词库预览"
        var summary = "可导入 \(preview.words.count) 条，重复 \(preview.duplicates) 条，无效 \(preview.invalidLines.count) 行。"
        let canSave = preview.invalidLines.isEmpty && !preview.words.isEmpty
        if !preview.invalidLines.isEmpty {
            let lines = preview.invalidLines.prefix(8).map(String.init).joined(separator: "、")
            summary += "\n请修正第 \(lines) 行等无效记录后重新导入。"
        } else if !preview.words.isEmpty {
            summary += "\n" + preview.words.prefix(5).map(\.text).joined(separator: "、")
        }
        alert.informativeText = summary
        alert.addButton(withTitle: canSave ? "确认导入" : "关闭")
        if canSave { alert.addButton(withTitle: "取消") }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            pendingPreview = nil
            guard canSave, response == .alertFirstButtonReturn else {
                busy = false
                updateImportButton()
                message.stringValue = "已取消导入，词库未做更改。"
                return
            }
            message.stringValue = "正在保存词库…"
            Task {
                defer {
                    self.busy = false
                    self.updateImportButton()
                }
                do {
                    let added = try await Task.detached {
                        try PinyinLexicon(url: PinyinLexicon.settingsURL).save(preview)
                    }.value
                    self.message.stringValue = "已导入 \(added) 条，从下次输入开始可选。"
                } catch { self.message.stringValue = error.localizedDescription }
            }
        }
    }
}
