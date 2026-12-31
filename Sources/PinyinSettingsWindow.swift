import AppKit
import ApplicationServices
import ServiceManagement
import UniformTypeIdentifiers

/// The preview is the actual candidate strip. Draw its backdrop separately
/// so the pattern never moves or participates in pointer tracking.
private final class CandidatePreviewBackdrop: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        NotificationCenter.default.addObserver(self, selector: #selector(redraw),
                                               name: .candidateThemeChanged, object: nil)
    }
    required init?(coder: NSCoder) { nil }
    @objc private func redraw() {
        needsDisplay = true
        ThemeSwatch.animateChange(on: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let tint = CandidateTheme.current.accent
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
        if dark {
            SettingsLayout.rgb(0x101011).setFill()
            path.fill()
        } else {
            let paper = CandidateTheme.current.skin.paper
            NSGradient(starting: paper, ending: .white)?.draw(in: path, angle: 90)
        }
        tint.withAlphaComponent(0.20).setStroke()
        path.lineWidth = 0.5
        path.stroke()
        guard !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else { return }
        path.addClip()
        if dark {
            NSGradient(starting: tint.withAlphaComponent(0.13), ending: tint.withAlphaComponent(0))?
                .draw(in: bounds.insetBy(dx: 0, dy: -bounds.height), relativeCenterPosition: .zero)
        }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.cgContext.setAlpha(dark ? 0.34 : 0.26)
        ThemeSwatch.drawPattern(CandidateTheme.current, in: bounds, dark: dark)
        NSGraphicsContext.restoreGraphicsState()
    }
}

@MainActor
final class PinyinSettingsPane: NSObject {
    /// 「拼音」: scheme, ranking and fuzzy pinyin.
    let view = NSView()
    /// 「通用」: candidate window and system integration.
    let inputView = NSView()
    /// 「词库」: dictionaries, domain lexicons and the personal lexicon.
    let dictionaryView = NSView()
    private let dictionaryPage = NSView()
    private var lexiconPage: PersonalLexiconPane?
    private let inputStatus = NSTextField(wrappingLabelWithString: "")
    private let loginService: LoginSelectionService?
    private lazy var loginToggle = NSButton(checkboxWithTitle: "登录后自动选用 AIME", target: self, action: #selector(changeLoginSelection))
    private let loginStatus = NSTextField(labelWithString: "")
    private lazy var approveLogin = NSButton(title: "打开登录项设置", target: self, action: #selector(openLoginSettings))
    private let accessIcon = SettingsLayout.statusBadge(symbol: "checkmark.circle.fill", tint: .systemGreen)
    private let accessStatus = SettingsLayout.caption("")
    private lazy var authorizeAccess = NSButton(title: "授权辅助功能", target: self, action: #selector(requestAccessibility))
    private lazy var openAccessSettings = NSButton(title: "打开系统设置", target: self, action: #selector(openAccessibilitySettings))
    private let message = NSTextField(wrappingLabelWithString: "")
    private let pinyinMessage = NSTextField(wrappingLabelWithString: "")
    /// Save results show on both pages, since a change on either page reports through the same store.
    private var messageText: String {
        get { message.stringValue }
        set { message.stringValue = newValue; pinyinMessage.stringValue = newValue }
    }
    private let dictionaryMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private let schemeMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private var savedScheme = PinyinScheme.quanpin
    private let candidatePreview = SettingsCandidatePreview()
    private let themeButtons = CandidateTheme.allCases.map { ThemeSwatch(theme: $0) }
    var openSettings: ((String) -> Void)?
    private let pageSizeMenu = NSPopUpButton(frame: .zero, pullsDown: false)
    private lazy var emojiToggle = NSButton(checkboxWithTitle: "Emoji 词库", target: self, action: #selector(changeEmoji))
    private lazy var correctionHintToggle = NSButton(checkboxWithTitle: "拼错时提示正确拼音", target: self, action: #selector(changeCorrectionHint))
    private lazy var correctionToggle = NSButton(checkboxWithTitle: "智能纠错", target: self, action: #selector(changePredictionSetting(_:)))
    private lazy var followupCorrectionToggle = NSButton(checkboxWithTitle: "后文纠错", target: self, action: #selector(changePredictionSetting(_:)))
    private let sentenceModeMenu = NSPopUpButton()
    var didChangeSentenceMode: (() -> Void)?
    private lazy var predictionToggle = NSButton(checkboxWithTitle: "上屏预测", target: self, action: #selector(changePredictionSetting(_:)))
    private lazy var inlinePredictionToggle = NSButton(checkboxWithTitle: "悬浮补全", target: self, action: #selector(changePredictionSetting(_:)))
    private lazy var continuationToggle = NSButton(checkboxWithTitle: "连续预测", target: self, action: #selector(changePredictionSetting(_:)))
    private lazy var continuationRow = SettingsLayout.toggleRow(continuationToggle, detail: "选择预测词后继续联想，选择标点后停止。")
    private let predictionCountMenu = NSPopUpButton()
    private lazy var predictionCountRow = SettingsLayout.row(title: "预测数量", subtitle: "默认最多显示 3 个，没把握的词不会凑数。", control: predictionCountMenu)
    private let predictionHint = SettingsLayout.caption("")
    private lazy var clearHabitsButton = NSButton(title: "清除…", target: self, action: #selector(clearPredictionHabits))
    private lazy var clearChoicesButton = NSButton(title: "清除选词偏好…", target: self, action: #selector(clearContextChoices))
    private lazy var neuralRerankToggle = NSButton(checkboxWithTitle: "上下文神经重排", target: self, action: #selector(changeNeuralRerank))
    private let learningCount = NSTextField(string: "3")
    private var savedDictionary = PinyinDictionary.wanxiang
    private let domainGrid = NSGridView()
    private let domainCount = SettingsLayout.caption("")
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
        buildDictionaryTab()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshSystemIntegration),
                                               name: NSApplication.didBecomeActiveNotification, object: nil)
        refreshSystemIntegration()
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    private func buildInputTab() {
        let input = SettingsLayout.column(in: inputView)

        let themes = NSStackView(views: themeButtons)
        themes.orientation = .horizontal
        themes.distribution = .fillEqually
        themes.spacing = 8
        themes.setAccessibilityLabel("候选框主题")
        for button in themeButtons {
            button.target = self
            button.action = #selector(changeCandidateTheme(_:))
        }
        NotificationCenter.default.addObserver(self, selector: #selector(refreshTheme),
                                               name: .candidateThemeChanged, object: nil)
        refreshTheme()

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
        let preview = CandidatePreviewBackdrop()
        candidatePreview.translatesAutoresizingMaskIntoConstraints = false
        preview.addSubview(candidatePreview)
        let count = NSStackView(views: [NSTextField(labelWithString: "每页候选数"), pageSizeMenu])
        count.alignment = .centerY
        let candidates = NSStackView(views: [preview, themes])
        candidates.orientation = .vertical
        candidates.alignment = .leading
        candidates.spacing = 10
        NSLayoutConstraint.activate([
            preview.widthAnchor.constraint(equalTo: candidates.widthAnchor),
            preview.heightAnchor.constraint(equalToConstant: 74),
            themes.widthAnchor.constraint(equalTo: candidates.widthAnchor),
            candidatePreview.centerXAnchor.constraint(equalTo: preview.centerXAnchor),
            candidatePreview.centerYAnchor.constraint(equalTo: preview.centerYAnchor),
            candidatePreview.widthAnchor.constraint(lessThanOrEqualTo: preview.widthAnchor, constant: -24)
        ])

        let fontHelp = NSButton(title: "生僻字字体…", target: self, action: #selector(showFontHelp))
        fontHelp.bezelStyle = .rounded
        let fontRow = SettingsLayout.row(title: "生僻字显示",
                                         subtitle: "如果候选词显示为「□」，可按说明安装扩展字体。", control: fontHelp)
        let hint = NSStackView(views: [SettingsLayout.statusBadge(symbol: "cursorarrow.motionlines", tint: .secondaryLabelColor),
                                       SettingsLayout.caption("移动鼠标预览选词效果")])
        hint.spacing = 4
        hint.alignment = .centerY
        let options = NSStackView(views: [hint, count])
        options.alignment = .centerY
        options.spacing = 20
        SettingsLayout.group("候选框", symbol: "rectangle.and.text.magnifyingglass", tint: .systemBlue,
                             in: input, rows: [candidates, fontRow], trailing: options, rowSpacing: 11, paddingV: 12)

        loginStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        loginStatus.textColor = .secondaryLabelColor
        approveLogin.bezelStyle = .rounded
        let loginTrailing = NSStackView(views: [loginStatus, approveLogin])
        loginTrailing.alignment = .centerY
        loginTrailing.spacing = 8
        let loginSpacer = NSView()
        loginSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let loginToggleRow = SettingsLayout.toggleRow(loginToggle, detail: "登录 Mac 后自动切换到 AIME。")
        let loginRow = NSStackView(views: [loginToggleRow, loginSpacer, loginTrailing])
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

        SettingsLayout.group("系统集成", symbol: "gearshape.2.fill", tint: .systemGray, in: input, rows: [loginRow, accessRow], rowSpacing: 14, paddingV: 16)

        let guide: [(String, String, NSColor, String, String)] = [
            ("keyboard.fill", "选词与翻页", .systemBlue, "用空格或数字选词，设置翻页按键。", "快捷键"),
            ("sparkles", "整句建议", .systemPurple, "选择本机或云端建议，按 Tab 接受整句。", "拼音"),
            ("wand.and.stars", "动作菜单", .systemPink, "选中文字后，快速润色、解释或翻译。", "AI 功能"),
            ("mic.fill", "语音输入", .systemRed, "默认按住地球键（Fn）说话，松开输入。", "语音输入")
        ]
        let heading = SettingsLayout.heading("快速上手")
        let headingRow = NSStackView(views: [SettingsIconTile(symbol: "graduationcap.fill", color: .systemGreen, size: 18), heading])
        headingRow.alignment = .centerY
        headingRow.spacing = 7
        headingRow.edgeInsets = NSEdgeInsets(top: 0, left: 2, bottom: 1, right: 2)
        input.addArrangedSubview(headingRow)
        for index in stride(from: 0, to: guide.count, by: 2) {
            let links = guide[index...index + 1].map { symbol, title, color, text, destination in
                let link = SettingsTipView(symbol: symbol, tint: color, title: title, text: text,
                                           destination: destination)
                link.button?.target = self
                link.button?.action = #selector(openGuide(_:))
                return link
            }
            let row = NSStackView(views: links)
            row.alignment = .top
            row.distribution = .fillEqually
            row.spacing = 12
            input.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: input.widthAnchor).isActive = true
            links[0].heightAnchor.constraint(equalTo: links[1].heightAnchor).isActive = true
            input.setCustomSpacing(10, after: row)
        }

        inputStatus.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        inputStatus.textColor = .secondaryLabelColor
        input.addArrangedSubview(inputStatus)
    }

    @objc private func openGuide(_ sender: NSButton) {
        if let page = sender.identifier?.rawValue { openSettings?(page) }
    }

    private func buildPinyinTab() {
        let content = SettingsLayout.column(in: view)

        schemeMenu.setAccessibilityLabel("输入方案")
        for scheme in PinyinScheme.allCases {
            schemeMenu.addItem(withTitle: scheme.title)
            schemeMenu.lastItem?.representedObject = scheme.rawValue
        }
        schemeMenu.target = self
        schemeMenu.action = #selector(changeScheme)
        schemeMenu.toolTip = "双拼与全拼共用系统词库、用户词频和个人词库。双拼下 V/U 快捷输入与日期缩写自动关闭，按键顺序打反（如小鹤 inhc）会自动纠正。"
        let (left, right) = SettingsLayout.columns(in: content)
        let schemeRow = SettingsLayout.row(title: "输入方案", control: schemeMenu)
        sentenceModeMenu.setAccessibilityLabel("整句建议")
        sentenceModeMenu.addItems(withTitles: SentenceMode.allCases.map(\.title))
        sentenceModeMenu.target = self
        sentenceModeMenu.action = #selector(changeSentenceMode)
        let sentenceRow = SettingsLayout.row(title: "整句建议", control: sentenceModeMenu)
        let sentenceHint = SettingsLayout.caption("只转换当前拼音。本机优先时，可手动请求云端。云端优先时，重试失败后自动使用本机结果。")
        SettingsLayout.group("拼音与整句", symbol: "character.cursor.ibeam", tint: .systemBlue, in: left,
                             rows: [schemeRow, sentenceRow, sentenceHint], separated: false, rowSpacing: 10, spacingAfter: 17)

        neuralRerankToggle.toolTip = "VimeML 800M 8 位模型在本机结合前后文重排候选。手动选词时只记录前两个汉字、所选短词、次数和日期。关闭后停止学习和使用偏好，已有记录保留。"
        clearChoicesButton.controlSize = .small
        clearChoicesButton.setAccessibilityLabel("清除选词偏好")
        let ranking = SettingsLayout.toggleRow(neuralRerankToggle, detail: "本机学习短词对，关闭后停用。")
        let notice = NSButton(title: "模型许可", target: self, action: #selector(openModelNotice))
        notice.controlSize = .small
        notice.toolTip = "VimeML 800M（8 位）许可和训练数据来源"
        let rerankRow = NSStackView(views: [ranking, notice, clearChoicesButton])
        rerankRow.alignment = .top
        rerankRow.spacing = 6
        let correctionRow = SettingsLayout.toggleRow(correctionToggle, detail: "拼音打错时，在本机尝试纠正并推荐候选。")
        let hintRow = SettingsLayout.toggleRow(correctionHintToggle, detail: "在候选词旁标出读音，例如「角色 jué sè」。")
        let followupRow = SettingsLayout.toggleRow(followupCorrectionToggle, detail: "在本机结合后文检查刚上屏的同音词，确认后才替换。")
        SettingsLayout.group("候选与纠错", symbol: "brain.head.profile", tint: .systemPurple, in: left,
                             rows: [rerankRow, correctionRow, hintRow, followupRow], separated: false, rowSpacing: 10, spacingAfter: 0)

        predictionCountMenu.setAccessibilityLabel("预测数量")
        for count in PinyinCandidateSettings.predictionCounts {
            predictionCountMenu.addItem(withTitle: String(count))
            predictionCountMenu.lastItem?.tag = count
        }
        predictionCountMenu.target = self
        predictionCountMenu.action = #selector(changePredictionSetting(_:))
        let predictionRow = SettingsLayout.toggleRow(predictionToggle, detail: "根据上下文在本机补全整句、短语和标点。")
        let inlineRow = SettingsLayout.toggleRow(inlinePredictionToggle, detail: "关闭后使用自动预测栏。")
        clearHabitsButton.setAccessibilityLabel("清除预测习惯")
        let habitsRow = SettingsLayout.row(title: "预测习惯",
                                           subtitle: "记住你选过的预测和常接着打的词，下次优先显示。只保存在本机。",
                                           control: clearHabitsButton)
        SettingsLayout.group("上屏预测", symbol: "text.bubble.fill", tint: .systemTeal, in: right,
                             rows: [predictionRow, inlineRow, predictionCountRow, continuationRow, habitsRow, predictionHint],
                             separated: false, rowSpacing: 10, spacingAfter: 0)

        let options = NSGridView()
        options.columnSpacing = 22
        options.rowSpacing = 10
        options.xPlacement = .leading
        for (label, groups) in [("声母", PinyinLexicon.initials), ("韵母", PinyinLexicon.finals)] {
            let field = NSTextField(labelWithString: label)
            field.font = .systemFont(ofSize: 12, weight: .medium)
            field.textColor = .secondaryLabelColor
            var row: [NSView] = [field]
            for group in groups {
                let box = NSButton(checkboxWithTitle: group, target: self, action: #selector(toggle(_:)))
                box.tag = boxes.count
                boxes.append(box)
                row.append(box)
            }
            options.addRow(with: row)
        }
        options.column(at: 0).width = 36
        fuzzyNaturalToggle.toolTip = "开启后，常用模糊音词条可随使用频次与上下文语法自然排到首位；关闭时始终优先保留精确全拼首项。"
        let explain = SettingsLayout.caption("勾选后，两种读音可以互相匹配。例如，勾选 z/zh 后，输入「zi」也能找到「只」。")
        let naturalRow = SettingsLayout.toggleRow(fuzzyNaturalToggle,
                                                  detail: "开启后，常用的模糊音词可以排到第一位。关闭时，优先显示读音完全匹配的词。")
        SettingsLayout.group("模糊音", symbol: "ear.fill", tint: .systemOrange, in: content,
                             rows: [explain, options, SettingsLayout.hairline(), naturalRow], separated: false, rowSpacing: 10, spacingAfter: 12)

        pinyinMessage.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pinyinMessage.textColor = .secondaryLabelColor
        content.addArrangedSubview(pinyinMessage)
        pinyinMessage.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    private func buildDictionaryTab() {
        dictionaryPage.frame = dictionaryView.bounds
        dictionaryPage.autoresizingMask = [.width, .height]
        dictionaryView.addSubview(dictionaryPage)
        let content = SettingsLayout.column(in: dictionaryPage)
        let (left, right) = SettingsLayout.columns(in: content)

        dictionaryMenu.setAccessibilityLabel("系统词库")
        for dictionary in PinyinDictionary.allCases {
            dictionaryMenu.addItem(withTitle: dictionary.title)
            dictionaryMenu.lastItem?.representedObject = dictionary.rawValue
        }
        dictionaryMenu.target = self
        dictionaryMenu.action = #selector(changeDictionary)
        let dictRow = SettingsLayout.stackedRow(title: "系统词库", subtitle: "输入法自带的基础词汇，日常打字都靠它。", control: dictionaryMenu)
        let emojiRow = SettingsLayout.toggleRow(emojiToggle, detail: "打中文时顺带给出对应表情，例如「微笑」→ 😊。")
        SettingsLayout.group("基础词库", symbol: "books.vertical.fill", tint: .systemOrange, in: left, rows: [dictRow, emojiRow])

        learningCount.setAccessibilityLabel("自动收词所需上屏次数")
        learningCount.bezelStyle = .roundedBezel
        learningCount.widthAnchor.constraint(equalToConstant: 52).isActive = true
        learningCount.alignment = .right
        learningCount.target = self
        learningCount.action = #selector(changeLearningCount)
        learningCount.cell?.sendsActionOnEndEditing = true
        let unitLabel = SettingsLayout.caption("次")
        let learningControl = NSStackView(views: [learningCount, unitLabel])
        learningControl.alignment = .centerY
        learningControl.spacing = 5
        let learningRow = SettingsLayout.row(title: "自动记住新词", subtitle: "词库里没有的词，你一字一字拼出并输入满这个次数后，就会自动记住。",
                                             control: learningControl)

        manageButton.bezelStyle = .rounded
        importButton.bezelStyle = .rounded
        let lexiconActions = NSStackView(views: [manageButton, importButton])
        lexiconActions.alignment = .centerY
        lexiconActions.spacing = 6
        let importRow = SettingsLayout.stackedRow(title: "管理与导入",
                                                  subtitle: "查看、修改已记住的词；或导入文本词库（每行「词条 ⇥ 拼音」）。",
                                                  control: lexiconActions)
        SettingsLayout.group("个人词库", symbol: "person.text.rectangle.fill", tint: .systemGreen, in: right, rows: [learningRow, importRow])

        domainGrid.rowSpacing = 3
        domainGrid.columnSpacing = 10
        domainGrid.setAccessibilityLabel("专业词库")
        SettingsLayout.group("专业词库", symbol: "graduationcap.fill", tint: .systemIndigo, in: content, rows: [
            SettingsLayout.caption("按需勾选你常接触的行业，打这些领域的专业词汇时会更准。不用的不必勾选，避免干扰日常输入。"),
            domainGrid
        ], separated: false, trailing: domainCount, rowSpacing: 12)

        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.textColor = .secondaryLabelColor
        content.addArrangedSubview(message)
        message.widthAnchor.constraint(equalTo: content.widthAnchor).isActive = true
    }

    private static let domainColumns = 4

    private func loadDomainList(_ choices: [PinyinDomain]) {
        guard choices != displayedDomains else { return }
        displayedDomains = choices
        domainBoxes.removeAll()
        while domainGrid.numberOfRows > 0 { domainGrid.removeRow(at: 0) }
        for start in stride(from: 0, to: choices.count, by: Self.domainColumns) {
            var row = [NSView]()
            for index in start..<start + Self.domainColumns {
                guard index < choices.count else { row.append(NSGridCell.emptyContentView); continue }
                let domain = choices[index]
                let box = NSButton(checkboxWithTitle: domain.title, target: self, action: #selector(toggleDomain(_:)))
                box.identifier = NSUserInterfaceItemIdentifier("domain." + domain.rawValue)
                box.tag = index
                box.toolTip = "\(domain.title)，\(domain.entries) 条词条读音记录"
                box.lineBreakMode = .byTruncatingTail
                row.append(box)
                domainBoxes.append(box)
            }
            domainGrid.addRow(with: row)
        }
        for column in 0..<domainGrid.numberOfColumns {
            domainGrid.column(at: column).width = 154
        }
    }

    private func updateDomainCount() {
        let count = domainBoxes.filter { $0.state == .on }.count
        domainCount.stringValue = count == 0 ? "未启用" : "已启用 \(count) 个"
    }

    @objc private func refreshSystemIntegration() {
        refreshLoginSelection()
        let trusted = AXIsProcessTrusted()
        accessIcon.image = NSImage(systemSymbolName: trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                   accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        accessIcon.contentTintColor = trusted ? .systemGreen : .systemOrange
        accessStatus.stringValue = trusted
            ? "已授权，支持浏览器规则，并能在浏览器及 Electron 应用中读取光标前后文。"
            : "未授权，开启后可启用浏览器规则，并在浏览器及 Electron 应用中读取光标前后文。"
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

    func refreshShortcutHints() {
        let shortcuts = ShortcutSettings.shared
        if inlinePredictionToggle.state == .on {
            let accept = shortcuts.key(for: .acceptSuggestion) ?? .unbound
            let triggers = shortcuts.gestures(for: .completion).compactMap { binding -> String? in
                guard !binding.key.chord.isEmpty else { return nil }
                let key = binding.key.chord == ShortcutKey.backtab.chord ? "Shift + Tab" : binding.key.label
                return "\(binding.gesture.title) \(key)"
            }
            if triggers.isEmpty || accept.chord.isEmpty {
                let missing = triggers.isEmpty ? GestureAction.completion.title : ShortcutAction.acceptSuggestion.title
                predictionHint.stringValue = "请在「快捷键」中绑定「\(missing)」。"
            } else {
                predictionHint.stringValue = "文中或文末\(triggers.joined(separator: " 或 ")) 调出，\(accept.label) 接受，Esc 关闭。"
            }
        } else {
            let next = shortcuts.label(for: .nextPage), previous = shortcuts.label(for: .previousPage)
            predictionHint.stringValue = "按 \(next) 展开预测栏或下移，按 \(previous) 上移或在首行收起。"
                + "每行数量由「通用」中的「每页候选数」决定。按数字或点击选词，Esc 关闭，空格正常输入。"
        }
    }

    func refresh() {
        refreshSystemIntegration()
        refreshSentenceMode()
        refreshTheme()
        do {
            let connection = try store ?? PinyinLexicon(url: PinyinLexicon.settingsURL)
            let settings = try connection.candidateSettings()
            pageSizeMenu.selectItem(withTag: settings.pageSize)
            candidatePreview.setPageSize(settings.pageSize)
            emojiToggle.state = settings.emojiEnabled ? .on : .off
            correctionHintToggle.state = settings.pinyinCorrectionHintEnabled ? .on : .off
            correctionToggle.state = settings.offlineCorrectionEnabled ? .on : .off
            followupCorrectionToggle.state = settings.followupCorrectionEnabled ? .on : .off
            predictionToggle.state = settings.predictionEnabled ? .on : .off
            inlinePredictionToggle.state = settings.inlinePredictionEnabled ? .on : .off
            predictionCountMenu.selectItem(withTag: settings.predictionCount)
            continuationToggle.state = settings.continuousPredictionEnabled ? .on : .off
            neuralRerankToggle.state = settings.neuralRerankEnabled ? .on : .off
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
            updateDomainCount()
            for box in boxes { box.state = (settings.fuzzyMask & (1 << box.tag)) != 0 ? .on : .off }
            fuzzyNaturalToggle.state = settings.fuzzyNaturalRank ? .on : .off
            if messageText.isEmpty { messageText = "改动会立即保存，下次输入时生效。" }
        } catch {
            store = nil
            messageText = error.localizedDescription
        }
        (boxes + domainBoxes).forEach { $0.isEnabled = store != nil }
        dictionaryMenu.isEnabled = store != nil
        schemeMenu.isEnabled = store != nil
        inputStatus.stringValue = store == nil ? messageText : ""
        pageSizeMenu.isEnabled = store != nil
        emojiToggle.isEnabled = store != nil
        correctionHintToggle.isEnabled = store != nil
        correctionToggle.isEnabled = store != nil
        followupCorrectionToggle.isEnabled = store != nil
        predictionToggle.isEnabled = store != nil
        updatePredictionControls()
        neuralRerankToggle.isEnabled = store != nil
        fuzzyNaturalToggle.isEnabled = store != nil
        learningCount.isEnabled = store != nil
        manageButton.isEnabled = store != nil
        lexiconPage?.reload()
        updateImportButton()
    }

    @objc private func openModelNotice() {
        guard let file = Bundle.main.resourceURL?.appendingPathComponent("Licenses/VimeML.txt") else { return }
        NSWorkspace.shared.open(file)
    }

    @objc private func showPersonalLexicon() {
        guard let store, lexiconPage == nil else { return }
        let page = PersonalLexiconPane(store: store) { [weak self] in
            guard let self else { return }
            SettingsLayout.animateTransition(on: dictionaryView)
            lexiconPage?.removeFromSuperview()
            lexiconPage = nil
            dictionaryPage.isHidden = false
            refresh()
        }
        page.frame = dictionaryView.bounds
        page.autoresizingMask = [.width, .height]
        SettingsLayout.animateTransition(on: dictionaryView)
        dictionaryPage.isHidden = true
        dictionaryView.addSubview(page)
        lexiconPage = page
    }

    private func updateImportButton() {
        importButton.title = pendingPreview == nil ? "导入 UTF-8 词库…" : "查看导入预览…"
        importButton.isEnabled = !busy && store != nil
    }

    private var presentingWindow: NSWindow? {
        guard let window = dictionaryView.window, window.isVisible,
              !dictionaryView.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil else { return nil }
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
            messageText = ready ? saved + "。" : saved + "，将在输入时重试加载。"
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
            messageText = error.localizedDescription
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
            messageText = error.localizedDescription
        }
    }

    @objc private func refreshTheme() {
        let theme = CandidateTheme.current
        for button in themeButtons {
            let active = button.theme == theme
            guard active != (button.state == .on) else { continue }
            ThemeSwatch.animateChange(on: button)
            button.state = active ? .on : .off
        }
    }

    @objc private func changeCandidateTheme(_ sender: ThemeSwatch) {
        guard CandidateTheme.current != sender.theme else { return }
        CandidateTheme.current = sender.theme
        SettingsLayout.pop(sender, from: 0.96)
    }

    @objc private func changePageSize() {
        guard let store else { return }
        do {
            try store.setCandidatePageSize(pageSizeMenu.selectedTag())
            candidatePreview.setPageSize(pageSizeMenu.selectedTag())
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
            messageText = error.localizedDescription
        }
    }

    @objc private func changeCorrectionHint() {
        guard let store else { return }
        do {
            try store.setPinyinCorrectionHintEnabled(correctionHintToggle.state == .on)
            if !busy && pendingPreview == nil { messageText = "已保存拼错提示正确拼音设置。" }
        } catch {
            refresh()
            messageText = error.localizedDescription
        }
    }

    private func refreshSentenceMode() {
        do {
            sentenceModeMenu.selectItem(withTitle: try AISettings.shared.configuration().sentenceMode.title)
            sentenceModeMenu.isEnabled = true
        } catch {
            sentenceModeMenu.isEnabled = false
            messageText = error.localizedDescription
        }
    }

    @objc private func changeSentenceMode() {
        guard let mode = SentenceMode.allCases.first(where: { $0.title == sentenceModeMenu.titleOfSelectedItem }) else { return }
        do {
            let original = try AISettings.shared.configuration()
            var updated = original
            updated.sentenceMode = mode
            try AISettings.shared.save(updated, replacing: original, keys: [:])
            didChangeSentenceMode?()
            messageText = mode.usesCloudForAutomaticSuggestions && !updated.isConfigured
                ? "已选择「\(mode.title)」，请在「AI 服务」中配置模型。" : "整句建议已设为「\(mode.title)」。"
        } catch {
            refreshSentenceMode()
            messageText = error.localizedDescription
        }
    }

    private func updatePredictionControls() {
        let enabled = store != nil && predictionToggle.state == .on
        inlinePredictionToggle.isEnabled = enabled
        let floating = inlinePredictionToggle.state == .on
        continuationRow.isHidden = floating
        continuationToggle.isEnabled = enabled && !floating
        predictionCountRow.isHidden = floating
        predictionCountMenu.isEnabled = enabled && !floating
        refreshShortcutHints()
        let habits = (try? store?.predictionHabitCount()) ?? 0
        clearHabitsButton.title = habits > 0 ? "清除 \(habits) 条…" : "清除…"
        clearHabitsButton.isEnabled = store != nil && habits > 0
        clearChoicesButton.isEnabled = ((try? store?.contextChoiceCount()) ?? 0) > 0
    }

    @objc private func clearContextChoices() {
        guard let store, let window = clearChoicesButton.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "清除选词偏好？"
        alert.informativeText = "删除本机学习的上下文选词、后文纠错及个人错拼偏好，包括确认次数和日期。个人词库、置顶和下一词预测习惯保留。"
        alert.addButton(withTitle: "清除")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                let removed = try store.clearContextChoices()
                messageText = "已清除 \(removed) 条选词偏好。"
            } catch {
                messageText = error.localizedDescription
            }
            updatePredictionControls()
        }
    }

    @objc private func clearPredictionHabits() {
        // The button lives on the pinyin page; `inputView` is not in the window while that page is shown.
        guard let store, let window = clearHabitsButton.window, window.attachedSheet == nil else { return }
        let alert = NSAlert()
        alert.messageText = "清除预测习惯？"
        alert.informativeText = "已学习的下一词会被删除，预测恢复为只使用本机模型。个人词库和词频不受影响。"
        alert.addButton(withTitle: "清除")
        alert.addButton(withTitle: "取消")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            do {
                let removed = try store.clearPredictionHabits()
                messageText = "已清除 \(removed) 条预测习惯。"
            } catch {
                messageText = error.localizedDescription
            }
            updatePredictionControls()
        }
    }

    @objc private func changePredictionSetting(_ sender: NSButton) {
        guard let store else { return }
        do {
            switch sender {
            case correctionToggle: try store.setOfflineCorrectionEnabled(sender.state == .on)
            case followupCorrectionToggle: try store.setFollowupCorrectionEnabled(sender.state == .on)
            case predictionToggle: try store.setPredictionEnabled(sender.state == .on)
            case inlinePredictionToggle: try store.setInlinePredictionEnabled(sender.state == .on)
            case predictionCountMenu: try store.setPredictionCount(predictionCountMenu.selectedTag())
            case continuationToggle: try store.setContinuousPredictionEnabled(sender.state == .on)
            default: return
            }
            updatePredictionControls()
            if !busy && pendingPreview == nil { messageText = "已保存拼音设置。" }
        } catch {
            refresh()
            messageText = error.localizedDescription
        }
    }

    @objc private func changeNeuralRerank() {
        guard let store else { return }
        do {
            try store.setNeuralRerankEnabled(neuralRerankToggle.state == .on)
            if !busy && pendingPreview == nil { messageText = "已保存上下文神经重排设置。" }
        } catch {
            refresh()
            messageText = error.localizedDescription
        }
    }

    @objc private func changeFuzzyNaturalRank() {
        guard let store else { return }
        do {
            try store.setFuzzyNaturalRank(fuzzyNaturalToggle.state == .on)
            if !busy && pendingPreview == nil { messageText = "已保存模糊音排序偏好。" }
        } catch {
            refresh()
            messageText = error.localizedDescription
        }
    }

    @objc private func changeLearningCount() {
        guard let store else { return }
        do {
            let input = learningCount.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            try store.setLearningThreshold(Int(input) ?? 0)
            learningCount.stringValue = String(try store.learningThreshold())
            if !busy && pendingPreview == nil { messageText = "已保存自动收词门槛。" }
        } catch {
            refresh()
            messageText = error.localizedDescription
        }
    }

    @objc private func toggle(_ box: NSButton) {
        guard let store else { return }
        do {
            try store.setFuzzy(PinyinLexicon.groups[box.tag], enabled: box.state == .on)
            prepareSavedSettings(in: store, message: "已保存模糊音设置")
        } catch {
            box.state = box.state == .on ? .off : .on
            messageText = error.localizedDescription
        }
    }

    @objc private func toggleDomain(_ box: NSButton) {
        guard let store else { return }
        do {
            try store.setDomain(displayedDomains[box.tag], enabled: box.state == .on)
            if !busy && pendingPreview == nil { messageText = "已保存专业词库设置，下次输入时生效。" }
        } catch {
            box.state = box.state == .on ? .off : .on
            messageText = error.localizedDescription
        }
        updateDomainCount()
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
        messageText = "正在检查词库…"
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
                    messageText = "已完成检查，可查看导入预览。"
                    updateImportButton()
                }
            } catch {
                busy = false
                updateImportButton()
                messageText = error.localizedDescription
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
        summary += "\n现有 \(preview.unchanged.count) 条保留原权重，文件内重复 \(preview.inFileDuplicates) 条。不会移除其他词条。"
        let list = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 144))
        list.hasVerticalScroller = true
        let details = NSTextView(frame: list.contentView.bounds)
        details.isEditable = false
        details.isVerticallyResizable = true
        details.autoresizingMask = [.width]
        details.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        details.string = (preview.words.map { "+  \($0.text)\t\($0.code)" }
            + preview.unchanged.map { "=  \($0.text)\t\($0.code)" }
            + preview.invalidLines.map { "!  第 \($0) 行无效" }).joined(separator: "\n")
        details.setAccessibilityLabel("词库导入差异")
        list.documentView = details
        alert.accessoryView = list
        alert.informativeText = summary
        alert.addButton(withTitle: canSave ? "确认导入" : "关闭")
        if canSave { alert.addButton(withTitle: "取消") }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            pendingPreview = nil
            guard canSave, response == .alertFirstButtonReturn else {
                busy = false
                updateImportButton()
                messageText = "已取消导入，词库未做更改。"
                return
            }
            messageText = "正在保存词库…"
            Task {
                defer {
                    self.busy = false
                    self.updateImportButton()
                }
                do {
                    let added = try await Task.detached {
                        try PinyinLexicon(url: PinyinLexicon.settingsURL).save(preview)
                    }.value
                    self.messageText = "已导入 \(added) 条，从下次输入开始可选。"
                } catch { self.messageText = error.localizedDescription }
            }
        }
    }
}
