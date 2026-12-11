import AppKit
import Carbon

private final class ShortcutCaptureWindow: NSWindow {
    var capture: ((NSEvent) -> Void)? { didSet { globe = GlobeKeyState() } }
    private var globe = GlobeKeyState()

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if capture == nil, event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()
            let action: Selector?
            if flags == .command {
                switch key {
                case "c": action = #selector(NSText.copy(_:))
                case "v": action = #selector(NSText.paste(_:))
                case "x": action = #selector(NSText.cut(_:))
                case "a": action = #selector(NSText.selectAll(_:))
                case "z": action = Selector(("undo:"))
                case "w":
                    performClose(self)
                    return true
                default: action = nil
                }
            } else if flags == [.command, .shift], key == "z" {
                action = Selector(("redo:"))
            } else {
                action = nil
            }
            if let action {
                if let responder = firstResponder, responder.tryToPerform(action, with: self) {
                    return true
                }
                if NSApp.sendAction(action, to: nil, from: self) {
                    return true
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        guard let capture else {
            super.sendEvent(event)
            return
        }
        let edge = globe.consume(event)
        if ![.flagsChanged, .keyDown, .keyUp].contains(event.type) {
            super.sendEvent(event)
        } else if edge == .released {
            capture(event)
        } else if edge != nil || globe.isDown || event.keyCode == kVK_Function {
            return
        } else if event.type == .flagsChanged, event.keyCode == kVK_CapsLock {
            capture(event)
        } else if event.type == .keyDown {
            if !event.isARepeat { capture(event) }
        } else {
            super.sendEvent(event)
        }
    }
}

/// One entry of the settings sidebar: a coloured icon tile and a title.
private final class SettingsSidebarItem: NSButton {
    var isCurrent = false {
        didSet {
            guard isCurrent != oldValue else { return }
            refresh()
            if isCurrent { springHighlight() }
        }
    }
    private let label: NSTextField
    private let highlight = CALayer()
    private let hover = CALayer()
    private var hovering = false
    private var tracking: NSTrackingArea?

    init(title: String, symbol: String, color: NSColor, target: AnyObject, action: Selector) {
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        self.title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        self.target = target
        self.action = action
        identifier = NSUserInterfaceItemIdentifier("sidebar." + title)
        setAccessibilityLabel(title)
        toolTip = title
        wantsLayer = true
        for sublayer in [hover, highlight] {
            sublayer.cornerRadius = 7
            sublayer.cornerCurve = .continuous
            sublayer.opacity = 0
            layer?.insertSublayer(sublayer, at: 0)
        }
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        let row = NSStackView(views: [SettingsIconTile(symbol: symbol, color: color, size: 22), label])
        row.alignment = .centerY
        row.spacing = 9
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            row.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -7),
            row.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for sublayer in [hover, highlight] {
            sublayer.bounds = bounds.insetBy(dx: 0, dy: 1)
            sublayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        CATransaction.commit()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true; refresh() }
    override func mouseExited(with event: NSEvent) { hovering = false; refresh() }

    func refresh() {
        let emphasized = isCurrent && window?.isKeyWindow != false
        label.textColor = emphasized ? .alternateSelectedControlTextColor : .labelColor
        label.font = .systemFont(ofSize: 13, weight: isCurrent ? .medium : .regular)
        setAccessibilityValue(isCurrent ? "已选中" : nil)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let fill: NSColor = window?.isKeyWindow != false ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
            highlight.backgroundColor = fill.cgColor
            hover.backgroundColor = NSColor.labelColor.withAlphaComponent(0.07).cgColor
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(SettingsLayout.reduceMotion ? 0 : 0.22)
        CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0))
        highlight.opacity = isCurrent ? 1 : 0
        hover.opacity = hovering && !isCurrent ? 1 : 0
        CATransaction.commit()
    }

    private func springHighlight() {
        guard !SettingsLayout.reduceMotion else { return }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue = 0.9
        spring.toValue = 1
        spring.mass = 1
        spring.stiffness = 340
        spring.damping = 16
        spring.duration = spring.settlingDuration
        highlight.add(spring, forKey: "settings.select")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func draw(_ dirtyRect: NSRect) {}
}

@MainActor
final class SettingsWindow: NSObject, NSTabViewDelegate, NSWindowDelegate {
    static let shared = SettingsWindow()

    /// The window is fixed in size; every page is laid out to fit without scrolling.
    static let contentSize = NSSize(width: 980, height: 760)
    static let sidebarWidth: CGFloat = 214

    private let window = ShortcutCaptureWindow(contentRect: NSRect(origin: .zero, size: SettingsWindow.contentSize),
                                               styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                                               backing: .buffered, defer: false)
    private let pinyin = PinyinSettingsPane()
    private let ai = AISettingsPane()
    private let actions = AIActionsPane()
    private let apps = AppRulesPane(frame: .zero)
    private let mcp = MCPSettingsPane(frame: .zero)
    private let usage = UsageStatisticsPane(frame: .zero)
    private let tabs = NSTabView()

    private struct Section {
        let title: String
        let symbol: String
        let color: NSColor
        let summary: String
        let group: String
    }

    private let sections = [
        Section(title: "通用", symbol: "gearshape.fill", color: .systemGray,
                summary: "候选框的显示方式、登录后自动选用 AIME，以及需要的系统权限。", group: "输入"),
        Section(title: "拼音", symbol: "keyboard.fill", color: .systemBlue,
                summary: "选择输入方案，调整整句建议、智能纠错、上屏预测和模糊音。", group: "输入"),
        Section(title: "词库", symbol: "character.book.closed.fill", color: .systemOrange,
                summary: "决定能打出哪些词：基础词库、行业术语，以及你自己的常用词。", group: "输入"),
        Section(title: "按应用设置", symbol: "macwindow", color: .systemGreen,
                summary: "为应用、浏览器地址栏或指定网站选择默认的中英文输入模式。", group: "输入"),
        Section(title: "快捷键", symbol: "command", color: .systemIndigo,
                summary: "修改切换中英文、选词、AI 动作和语音输入用到的按键。", group: "输入"),
        Section(title: "AI 服务", symbol: "sparkles", color: .systemPurple,
                summary: "连接云端模型，设置整句建议的云端触发方式、润色和翻译服务。", group: "AI"),
        Section(title: "AI 功能", symbol: "wand.and.stars", color: .systemPink,
                summary: "安排动作菜单里出现哪些功能、按什么顺序，也可以自己写提示词添加新功能。", group: "AI"),
        Section(title: "语音输入", symbol: "mic.fill", color: .systemRed,
                summary: "按住快捷键说话，松开后自动把语音转成文字，并去掉口头语、补上标点。", group: "AI"),
        Section(title: "MCP 接入", symbol: "point.3.connected.trianglepath.dotted", color: .systemTeal,
                summary: "让 Claude Code、Cursor 等 AI 工具直接读写你的个人词库，例如批量导入游戏或行业词汇。", group: "更多"),
        Section(title: "使用统计", symbol: "chart.bar.fill", color: .systemCyan,
                summary: "查看每天输入了多少字、调用了多少次 AI，以及大约花了多少钱。", group: "更多")
    ]
    private var sidebarItems: [SettingsSidebarItem] = []
    private var root = NSView()
    private let pageIcon = NSView()
    private let pageTitle = NSTextField(labelWithString: "")
    private let pageSummary = SettingsLayout.caption("")

    private struct GestureSlotControls {
        let action: GestureAction
        let slot: Int
        let type: NSPopUpButton
        let key: NSButton
        let clear: NSButton
    }

    private let status = SettingsLayout.caption("")
    private let useGlobe = NSButton(title: "使用地球键", target: nil, action: nil)
    private var recordingGesture: (action: GestureAction, slot: Int)? { didSet { useGlobe.isHidden = recordingGesture == nil } }
    private var shortcutButtons: [ShortcutAction: NSButton] = [:]
    private var gestureControls: [GestureSlotControls] = []
    private let capsHint = SettingsLayout.caption("")
    private let capsHintRow = NSStackView()
    private let settings = ShortcutSettings.shared

    private override init() {
        super.init()
        pinyin.didChangeSentenceMode = { [weak ai] in ai?.refresh() }
        window.title = "AIME 设置"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenNone]
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.contentMinSize = Self.contentSize
        window.contentMaxSize = Self.contentSize
        window.delegate = self

        tabs.tabViewType = .noTabsNoBorder
        let pages: [NSView] = [pinyin.inputView, pinyin.view, pinyin.dictionaryView, apps, makeShortcutPage(),
                               ai.view, actions, ai.dictationView, mcp, usage]
        for (section, page) in zip(sections, pages) {
            let item = NSTabViewItem(identifier: section.title)
            item.label = section.title
            item.view = page
            tabs.addTabViewItem(item)
        }
        tabs.delegate = self
        root = makeShell()
        window.contentView = root
        select(sections[0].title)
        window.center()
    }

    private func makeShell() -> NSView {
        let root = NSView()
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .followsWindowActiveState
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 3
        list.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(list)
        var group: String?
        for section in sections {
            if section.group != group {
                group = section.group
                let heading = NSTextField(labelWithString: section.group)
                heading.font = .systemFont(ofSize: 11, weight: .semibold)
                heading.textColor = .tertiaryLabelColor
                let wrapper = NSStackView(views: [heading])
                wrapper.edgeInsets = NSEdgeInsets(top: list.arrangedSubviews.isEmpty ? 0 : 12, left: 9, bottom: 3, right: 0)
                list.addArrangedSubview(wrapper)
            }
            let item = SettingsSidebarItem(title: section.title, symbol: section.symbol, color: section.color,
                                           target: self, action: #selector(selectSidebarItem(_:)))
            list.addArrangedSubview(item)
            item.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            sidebarItems.append(item)
        }
        let version = SettingsLayout.caption("AIME · " + InputController.versionMenuTitle())
        version.textColor = .tertiaryLabelColor
        version.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(version)

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        pageTitle.font = .systemFont(ofSize: 19, weight: .bold)
        pageSummary.textColor = .secondaryLabelColor
        pageSummary.maximumNumberOfLines = 2
        pageSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pageIcon.translatesAutoresizingMaskIntoConstraints = false
        let titles = NSStackView(views: [pageTitle, pageSummary])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        let header = NSStackView(views: [pageIcon, titles])
        header.alignment = .centerY
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(header)
        let headerLine = SettingsLayout.hairline()
        headerLine.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(headerLine)
        tabs.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tabs)

        NSLayoutConstraint.activate([
            sidebar.topAnchor.constraint(equalTo: root.topAnchor),
            sidebar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            sidebar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sidebar.widthAnchor.constraint(equalToConstant: Self.sidebarWidth),
            list.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 52),
            list.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 10),
            list.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -10),
            version.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 19),
            version.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -12),
            version.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor, constant: -14),
            divider.topAnchor.constraint(equalTo: root.topAnchor),
            divider.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            header.leadingAnchor.constraint(equalTo: divider.trailingAnchor, constant: SettingsLayout.horizontalInset),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -SettingsLayout.horizontalInset),
            header.heightAnchor.constraint(equalToConstant: 46),
            headerLine.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            headerLine.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            headerLine.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.topAnchor.constraint(equalTo: headerLine.bottomAnchor),
            tabs.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            tabs.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        return root
    }

    private func select(_ title: String) {
        if tabs.selectedTabViewItem?.identifier as? String != title {
            tabs.selectTabViewItem(withIdentifier: title)
        } else {
            updateHeader(for: title)
        }
    }

    private func updateHeader(for title: String) {
        guard let section = sections.first(where: { $0.title == title }) else { return }
        for item in sidebarItems { item.isCurrent = item.accessibilityLabel() == title }
        pageIcon.subviews.forEach { $0.removeFromSuperview() }
        let tile = SettingsIconTile(symbol: section.symbol, color: section.color, size: 38)
        pageIcon.addSubview(tile)
        NSLayoutConstraint.activate([
            pageIcon.widthAnchor.constraint(equalToConstant: 38),
            pageIcon.heightAnchor.constraint(equalToConstant: 38),
            tile.centerXAnchor.constraint(equalTo: pageIcon.centerXAnchor),
            tile.centerYAnchor.constraint(equalTo: pageIcon.centerYAnchor)
        ])
        pageTitle.stringValue = section.title
        pageSummary.stringValue = section.summary
        guard window.isVisible else { return }
        root.layoutSubtreeIfNeeded()
        SettingsLayout.pop(tile)
        SettingsLayout.reveal(pageTitle, offset: 6)
        SettingsLayout.reveal(pageSummary, offset: 6, delay: 0.03)
    }

    /// The sidebar title currently highlighted; for checks.
    var selectedSidebarTitle: String? { sidebarItems.first { $0.isCurrent }?.accessibilityLabel() }

    @objc private func selectSidebarItem(_ sender: NSButton) {
        guard let title = sender.accessibilityLabel() else { return }
        select(title)
    }

    private func makeShortcutPage() -> NSView {
        let page = NSView()
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        useGlobe.isHidden = true
        useGlobe.bezelStyle = .rounded
        useGlobe.target = self
        useGlobe.action = #selector(selectGlobe)
        let headerIcon = SettingsLayout.statusBadge(symbol: "hand.point.up.left", tint: .systemIndigo)
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [headerIcon, status, headerSpacer, useGlobe])
        header.alignment = .centerY
        header.spacing = 8

        let (_, list) = SettingsLayout.scrollableColumn(in: page, header: header)
        let (left, right) = SettingsLayout.columns(in: list)

        var gestureRows = [NSView]()
        for action in GestureAction.allCases {
            var lines = [NSView]()
            let title = NSTextField(labelWithString: action.title)
            title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            let kinds = action.allowedGestures.count == 1
                ? "仅支持\(action.allowedGestures[0].title)"
                : "可设两个按键，支持\(action.allowedGestures.map(\.title).joined(separator: "或"))"
            let detail = SettingsLayout.caption(Self.gestureDetail(action) + "（\(kinds)）")
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            lines.append(title)
            lines.append(detail)
            for slot in 0..<GestureAction.slotCount {
                let tag = gestureControls.count
                let slotLabel = NSTextField(labelWithString: "按键 \(slot + 1)")
                slotLabel.font = .systemFont(ofSize: 11.5)
                slotLabel.textColor = .secondaryLabelColor
                slotLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true

                let type = NSPopUpButton()
                type.addItems(withTitles: action.allowedGestures.map(\.title))
                type.isEnabled = action.allowedGestures.count > 1
                type.tag = tag
                type.target = self
                type.action = #selector(changeGestureType(_:))
                type.setAccessibilityLabel("\(action.title)第 \(slot + 1) 条触发手势")
                type.widthAnchor.constraint(equalToConstant: 72).isActive = true

                let key = NSButton(title: "", target: self, action: #selector(recordGesture(_:)))
                key.bezelStyle = .rounded
                key.font = .systemFont(ofSize: 12.5, weight: .medium)
                key.tag = tag
                key.widthAnchor.constraint(equalToConstant: 116).isActive = true
                key.setAccessibilityLabel("更改\(action.title)第 \(slot + 1) 条手势键位")

                let clear = NSButton(title: "清除", target: self, action: #selector(clearGesture(_:)))
                clear.bezelStyle = .rounded
                clear.tag = tag
                clear.setAccessibilityLabel("清除\(action.title)第 \(slot + 1) 条手势绑定")

                gestureControls.append(GestureSlotControls(action: action, slot: slot, type: type, key: key, clear: clear))

                let line = NSStackView(views: [slotLabel, type, key, clear])
                line.alignment = .centerY
                line.spacing = 6
                lines.append(line)
            }
            let block = NSStackView(views: lines)
            block.orientation = .vertical
            block.alignment = .leading
            block.spacing = 7
            block.setCustomSpacing(2, after: title)
            block.setCustomSpacing(10, after: detail)
            detail.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
            gestureRows.append(block)
        }
        SettingsLayout.group("快捷手势", symbol: "hand.tap.fill", tint: .systemIndigo, in: left, rows: gestureRows, spacingAfter: 12)

        let capsIcon = SettingsLayout.statusBadge(symbol: "info.circle", tint: .systemOrange)
        capsHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        capsHintRow.orientation = .horizontal
        capsHintRow.alignment = .top
        capsHintRow.spacing = 6
        capsHintRow.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        capsHintRow.addArrangedSubview(capsIcon)
        capsHintRow.addArrangedSubview(capsHint)
        left.addArrangedSubview(capsHintRow)
        capsHintRow.widthAnchor.constraint(equalTo: left.widthAnchor).isActive = true

        func keyButton(_ action: ShortcutAction, width: CGFloat) -> NSButton {
            let button = NSButton(title: "", target: self, action: #selector(beginRecording(_:)))
            button.bezelStyle = .rounded
            button.font = .systemFont(ofSize: 12.5, weight: .medium)
            button.tag = ShortcutAction.all.firstIndex(of: action) ?? 0
            button.setAccessibilityLabel("更改\(action.title)快捷键")
            button.widthAnchor.constraint(equalToConstant: width).isActive = true
            shortcutButtons[action] = button
            return button
        }
        let inputActions: [ShortcutAction] = [.toggleEnglish, .commit, .acceptSuggestion, .insertRaw, .cancel, .previousPage, .nextPage]
        let inputRows: [NSView] = inputActions.map { action in
            SettingsLayout.row(title: action.title, subtitle: Self.shortcutDetail(action), control: keyButton(action, width: 96))
        }
        SettingsLayout.group("输入与候选", symbol: "keyboard.fill", tint: .systemBlue, in: right, rows: inputRows, rowSpacing: 7)

        let grid = NSGridView()
        grid.rowSpacing = 8
        grid.columnSpacing = 10
        for start in stride(from: 1, through: 9, by: 3) {
            grid.addRow(with: (start..<start + 3).map { number in
                let action = ShortcutAction.candidate(number)
                let cell = NSStackView(views: [Self.numberBadge(number), keyButton(action, width: 70)])
                cell.orientation = .horizontal
                cell.alignment = .centerY
                cell.spacing = 5
                cell.toolTip = "选取第 \(number) 个候选"
                return cell
            })
        }
        SettingsLayout.group("按数字选词", symbol: "number", tint: .systemTeal, in: right, rows: [
            SettingsLayout.caption("以下按键用于普通拼音候选。联想词只按高亮行编号 1–9 上屏。"), grid
        ], separated: false, rowSpacing: 11)
        return page
    }

    private static func numberBadge(_ number: Int) -> NSView {
        let label = NSTextField(labelWithString: "\(number)")
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .systemTeal
        label.translatesAutoresizingMaskIntoConstraints = false
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.layer?.backgroundColor = NSColor.systemTeal.withAlphaComponent(0.16).cgColor
        badge.addSubview(label)
        badge.setAccessibilityElement(false)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 20),
            badge.heightAnchor.constraint(equalToConstant: 20),
            label.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
        ])
        return badge
    }

    private static func gestureDetail(_ action: GestureAction) -> String {
        switch action {
        case .convert: return "把刚打的拼音或英文草稿一键转成中文；再按一次换一种说法"
        case .menu: return "对选中的文字（或光标所在的句子）进行转换、润色、解释或翻译"
        case .dictate: return "按住说话，松开后把语音转成文字输入"
        }
    }

    private static func shortcutDetail(_ action: ShortcutAction) -> String? {
        switch action {
        case .toggleEnglish: return "在中文与英文之间切换"
        case .commit: return "确认当前高亮的拼音候选词"
        case .acceptSuggestion: return "采用 AI 给出的整句建议"
        case .insertRaw: return "不转换，直接输入打出的字母"
        case .cancel: return "收起展开的候选，或取消拼音、关闭预测"
        case .previousPage: return "往回翻，或收起更多候选"
        case .nextPage: return "展开更多候选，或往后翻"
        case .candidate: return nil
        }
    }

    func show() {
        if !window.isVisible && !window.isMiniaturized {
            pinyin.refresh()
            ai.refresh()
            ai.setActive(tabs.selectedTabViewItem?.view === ai.view || tabs.selectedTabViewItem?.view === ai.dictationView)
            apps.refresh()
            mcp.refresh()
            settings.refresh()
            resetRecording()
        }
        if tabs.selectedTabViewItem?.view === usage { usage.reload() }
        if tabs.selectedTabViewItem?.view === mcp { mcp.refresh() }
        let opening = !window.isVisible
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if opening, let page = tabs.selectedTabViewItem?.view {
            root.layoutSubtreeIfNeeded()
            SettingsLayout.revealPage(page)
        }
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        if let title = tabViewItem?.identifier as? String { updateHeader(for: title) }
        if tabViewItem?.view === usage { usage.reload() }
        if tabViewItem?.view === mcp { mcp.refresh() }
        if tabViewItem?.view === actions { actions.refresh() }
        pinyin.refreshShortcutHints()
        ai.setActive(tabViewItem?.view === ai.view || tabViewItem?.view === ai.dictationView)
        if window.capture != nil { resetRecording() }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard window.isVisible, let page = tabViewItem?.view else { return }
        page.layoutSubtreeIfNeeded()
        SettingsLayout.revealPage(page)
    }

    func windowDidResignKey(_ notification: Notification) {
        if window.capture != nil { resetRecording() }
        sidebarItems.forEach { $0.refresh() }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        sidebarItems.forEach { $0.refresh() }
    }

    func windowWillClose(_ notification: Notification) {
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        ai.setActive(false)
    }

    private func resetRecording() {
        recordingGesture = nil
        window.capture = nil
        refreshButtons()
        status.stringValue = settings.loadError ?? "点击任意键位按钮，按下新组合键即可自动保存。"
    }

    private func styleKeyButton(_ button: NSButton, label: String, recording: Bool = false) {
        button.title = label
        if recording {
            button.bezelColor = .controlAccentColor
            button.contentTintColor = nil
        } else {
            button.bezelColor = nil
            button.contentTintColor = label == ShortcutKey.unbound.label ? .tertiaryLabelColor : nil
        }
    }

    private func refreshButtons() {
        for control in gestureControls {
            let binding = settings.gesture(for: control.action, slot: control.slot)
            styleKeyButton(control.key, label: binding.key.label)
            control.type.selectItem(withTitle: binding.gesture.title)
            control.clear.isEnabled = !binding.key.chord.isEmpty
        }
        let error = CapsLockMapping.shared.errorMessage ?? AppInputModeSession.gestureRegistrationError
        let hideHint = !settings.usesLanguageKey && error == nil
        capsHint.isHidden = hideHint
        capsHintRow.isHidden = hideHint
        capsHint.stringValue = error ??
            "如系统开启了「使用中/英键切换上次使用的拉丁输入法」，请前往「系统设置 → 键盘 → 文字输入 → 编辑」关闭，避免手势冲突。"
        for (action, button) in shortcutButtons {
            styleKeyButton(button, label: settings.label(for: action))
        }
    }

    @objc private func changeGestureType(_ sender: NSPopUpButton) {
        guard gestureControls.indices.contains(sender.tag) else { return }
        let control = gestureControls[sender.tag]
        let allowed = control.action.allowedGestures
        let index = sender.indexOfSelectedItem
        guard allowed.indices.contains(index) else { return }
        let current = settings.gesture(for: control.action, slot: control.slot)
        saveGesture(current.key, for: control.action, slot: control.slot, gesture: allowed[index])
    }

    @objc private func clearGesture(_ sender: NSButton) {
        guard gestureControls.indices.contains(sender.tag) else { return }
        let control = gestureControls[sender.tag]
        let current = settings.gesture(for: control.action, slot: control.slot)
        saveGesture(.unbound, for: control.action, slot: control.slot, gesture: current.gesture)
    }

    private func saveGesture(_ key: ShortcutKey, for action: GestureAction, slot: Int, gesture: ShortcutGesture) {
        do {
            try settings.setGesture(GestureBinding(key: key, gesture: gesture), for: action, slot: slot)
            resetRecording()
        } catch { refreshButtons(); status.stringValue = error.localizedDescription }
    }

    @objc private func recordGesture(_ button: NSButton) {
        guard gestureControls.indices.contains(button.tag) else { return }
        let control = gestureControls[button.tag]
        let title = "\(control.action.title)（按键 \(control.slot + 1)）"
        captureKey(button, title: title, gesture: (control.action, control.slot)) { key in
            let current = self.settings.gesture(for: control.action, slot: control.slot)
            try self.settings.setGesture(GestureBinding(key: key, gesture: current.gesture),
                                         for: control.action, slot: control.slot)
        }
    }

    @objc private func selectGlobe() {
        guard let target = recordingGesture else { return }
        let current = settings.gesture(for: target.action, slot: target.slot)
        saveGesture(.globeKey, for: target.action, slot: target.slot, gesture: current.gesture)
    }

    @objc private func beginRecording(_ button: NSButton) {
        let action = ShortcutAction.all[button.tag]
        captureKey(button, title: action.title) { key in try self.settings.set(key, for: action) }
    }

    private func captureKey(_ button: NSButton, title: String, gesture: (action: GestureAction, slot: Int)? = nil,
                            save: @escaping (ShortcutKey) throws -> Void) {
        let wasRecording = window.capture != nil && button.title == "取消录入"
        refreshButtons()
        if wasRecording {
            resetRecording()
            status.stringValue = "已取消录入，保留原快捷键。"
            return
        }
        recordingGesture = gesture
        styleKeyButton(button, label: "取消录入", recording: true)
        status.stringValue = "请按下「\(title)」的新快捷键…"
        window.capture = { [weak self] event in
            guard let self else { return }
            let isGlobe = event.keyCode == kVK_Function
            if !isGlobe && Self.isSystemShortcut(event) {
                self.status.stringValue = "该快捷键已被系统占用，请更换其他组合或取消录入。"
                return
            }
            let language = event.keyCode == kVK_CapsLock || event.keyCode == kVK_F20
            guard (!language && !isGlobe) || gesture != nil else {
                self.status.stringValue = "请在「快捷手势」中设置中/英键或地球键。"
                return
            }
            let key = language ? ShortcutKey(kVK_F20, "中/英", modifiers: event.modifierFlags) : ShortcutKey(event: event)
            do {
                try save(key)
                self.resetRecording()
                self.status.stringValue = "已将「\(title)」更新为 \(key.label)。"
            } catch {
                self.status.stringValue = error.localizedDescription
            }
        }
    }

    private static func isSystemShortcut(_ event: NSEvent) -> Bool {
        var ref: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&ref) == noErr, let keys = ref?.takeRetainedValue() as? [[String: Any]] else {
            return false
        }
        let masks: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey),
                                                      (.shift, shiftKey), (.command, cmdKey)]
        let flags = masks.reduce(0) { $0 | (event.modifierFlags.contains($1.0) ? $1.1 : 0) }
        return keys.contains {
            $0[kHISymbolicHotKeyEnabled as String] as? Bool == true &&
                $0[kHISymbolicHotKeyCode as String] as? Int == Int(event.keyCode) &&
                $0[kHISymbolicHotKeyModifiers as String] as? Int == flags
        }
    }
}
