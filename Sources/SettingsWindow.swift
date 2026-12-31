import AppKit
import Carbon
import QuartzCore

private final class ShortcutCaptureWindow: NSWindow {
    var capture: ((NSEvent) -> Void)? { didSet { globe = GlobeKeyState(); shift = ShiftTapState() } }
    private var globe = GlobeKeyState()
    private var shift = ShiftTapState()
    weak var settingsSearch: NSSearchField?

    override var canBecomeKey: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if capture == nil, event.type == .keyDown {
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let key = event.charactersIgnoringModifiers?.lowercased()
            let action: Selector?
            if flags == .command {
                switch key {
                case "f":
                    guard let settingsSearch, attachedSheet == nil else { return false }
                    settingsSearch.selectText(nil)
                    return true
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
        let tappedShift = shift.consume(event) == .tap
        if ![.flagsChanged, .keyDown, .keyUp].contains(event.type) {
            super.sendEvent(event)
        } else if edge == .released {
            capture(event)
        } else if edge != nil || globe.isDown || event.keyCode == kVK_Function {
            return
        } else if tappedShift || (event.type == .flagsChanged && event.keyCode == kVK_CapsLock) {
            capture(event)
        } else if event.type == .keyDown {
            if !event.isARepeat { capture(event) }
        } else {
            super.sendEvent(event)
        }
    }
}

/// Only editable shortcuts use keycaps. The surrounding actions keep their native bezels.
private final class SettingsKeyButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let recording = bezelColor != nil
        let unbound = title == ShortcutKey.unbound.label
        let down = isHighlighted
        let shape = bounds.insetBy(dx: 0.5, dy: max(0.5, (bounds.height - 24) / 2))
        let face = NSBezierPath(roundedRect: shape.insetBy(dx: 0, dy: 0.75).offsetBy(dx: 0,
            dy: down ? 0 : (isFlipped ? -0.75 : 0.75)), xRadius: 6, yRadius: 6)
        let base = NSBezierPath(roundedRect: shape, xRadius: 6, yRadius: 6)
        SettingsLayout.rgb(dark ? 0x09090a : 0xb4c0d2, unbound ? 0.42 : 1).setFill()
        base.fill()
        if recording {
            NSColor.controlAccentColor.setFill()
            face.fill()
        } else if unbound {
            SettingsLayout.rgb(dark ? 0x282829 : 0xeff3f9).setFill()
            face.fill()
        } else {
            let from = SettingsLayout.rgb(dark ? 0x48484a : 0xffffff)
            let to = SettingsLayout.rgb(dark ? 0x2c2c2e : 0xe8eef8)
            NSGradient(starting: from, ending: to)?.draw(in: face, angle: isFlipped ? 90 : -90)
        }
        NSColor.labelColor.withAlphaComponent(0.14).setStroke()
        face.lineWidth = 0.5
        face.stroke()
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        let ink: NSColor = recording ? .white : (unbound || !isEnabled ? .secondaryLabelColor : .labelColor)
        let value = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: 12.5), .foregroundColor: ink, .paragraphStyle: style
        ])
        let height = ceil(value.size().height)
        value.draw(in: NSRect(x: 3, y: round(face.bounds.midY - height / 2), width: max(0, bounds.width - 6), height: height))
    }
}

/// A single selection plate follows the active row without moving the controls.
/// Filtering repositions it synchronously so a collapsed row can't leave a ghost.
private final class SettingsSelection: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
        isHidden = true
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func follow(_ row: NSView?, animated: Bool) {
        guard let row, !row.isHidden, row.window != nil, let superview else {
            isHidden = true
            layer?.removeAnimation(forKey: "sidebar.travel")
            return
        }
        let previous = layer?.presentation()?.position.y ?? layer?.position.y
        let slide = animated && !isHidden && !SettingsLayout.reduceMotion
        let destination = row.convert(row.bounds, to: superview)
        if frame.size != destination.size { needsDisplay = true }
        frame = destination
        isHidden = false
        guard let layer else { return }
        layer.removeAnimation(forKey: "sidebar.travel")
        guard slide, let previous, abs(previous - layer.position.y) > 0.5 else { return }
        let travel = CABasicAnimation(keyPath: "position.y")
        travel.fromValue = previous
        travel.toValue = layer.position.y
        travel.duration = 0.19 + min(0.10, abs(previous - layer.position.y) / 3000)
        travel.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.84, 0.23, 1)
        layer.add(travel, forKey: "sidebar.travel")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = CandidateTheme.current
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let plate = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let tint = theme.accent
        if dark {
            NSGradient(starting: tint.withAlphaComponent(0.16), ending: theme.skin.secondary.withAlphaComponent(0.07))?
                .draw(in: plate, angle: 0)
        } else {
            NSColor.white.setFill()
            plate.fill()
            tint.withAlphaComponent(0.045).setFill()
            plate.fill()
        }
        tint.withAlphaComponent(contrast ? 0.75 : dark ? 0.30 : 0.24).setStroke()
        plate.lineWidth = contrast ? 1.5 : 0.65
        plate.stroke()
        if dark {
            let glow = NSShadow()
            glow.shadowColor = tint.withAlphaComponent(0.75)
            glow.shadowOffset = .zero
            glow.shadowBlurRadius = 6
            glow.set()
        }
        tint.setFill()
        NSBezierPath(roundedRect: NSRect(x: 3, y: bounds.midY - 9, width: 3, height: 18),
                     xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// The trial shortcut stays a native button for keyboard and accessibility actions.
private final class SettingsTrialButton: NSButton {
    private var hovering = false
    override var intrinsicContentSize: NSSize { NSSize(width: 86, height: 34) }

    override func mouseEntered(with event: NSEvent) { setHover(true) }
    override func mouseExited(with event: NSEvent) { setHover(false) }
    func setHover(_ value: Bool) {
        guard hovering != value else { return }
        hovering = value
        SettingsLayout.animateTransition(on: self, duration: 0.13)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let theme = CandidateTheme.current
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let face = bounds.insetBy(dx: 1, dy: 1).offsetBy(dx: 0, dy: isHighlighted ? (isFlipped ? 1 : -1) : 0)
        let path = NSBezierPath(roundedRect: face, xRadius: 10, yRadius: 10)
        let color = dark ? theme.accent : theme.actionTint
        if dark {
            let end = theme.skin.secondary.withAlphaComponent(hovering ? 0.26 : 0.16)
            NSGradient(starting: color.withAlphaComponent(hovering ? 0.26 : 0.14), ending: end)?.draw(in: path, angle: 0)
        } else {
            (hovering ? theme.accent : color).setFill()
            path.fill()
        }
        if isHighlighted {
            NSColor.black.withAlphaComponent(0.16).setFill()
            path.fill()
        }
        color.withAlphaComponent(hovering || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 1 : 0.44).setStroke()
        path.lineWidth = 0.8
        path.stroke()
        let label = NSAttributedString(string: title, attributes: [
            .font: font ?? NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: dark ? theme.accent : NSColor.white
        ])
        let size = label.size()
        let x = floor(face.midX - (22 + size.width) / 2)
        let icon = NSRect(x: x - 1, y: face.midY - 6, width: 18, height: 12)
        image?.draw(in: icon, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        label.draw(at: NSPoint(x: x + 22, y: floor(face.midY - size.height / 2)))
    }
}

/// Navigation and search use the same rows. The search cursor never changes
/// the active page until the user presses Return.
private final class SettingsSidebarItem: NSButton {
    var isCurrent = false {
        didSet {
            guard isCurrent != oldValue else { return }
            if window?.isVisible == true { SettingsLayout.animateTransition(on: self, duration: 0.13) }
            refresh()
        }
    }
    var isResult = false { didSet { if isResult != oldValue { refresh() } } }
    private var hovering = false {
        didSet {
            guard hovering != oldValue, !isCurrent, !isResult else { return }
            SettingsLayout.animateTransition(on: self, duration: 0.11)
            needsDisplay = true
        }
    }
    private let label: NSTextField
    private let icon = NSImageView()
    private let returnKey = NSImageView()

    init(title: String, symbol: String, target: AnyObject, action: Selector) {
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
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        returnKey.image = NSImage(systemSymbolName: "return", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        for view in [label, icon, returnKey] {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            returnKey.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            returnKey.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                       owner: self, userInfo: nil))
        refresh()
    }

    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    func clearHover() { hovering = false }

    func refresh() {
        if window?.isKeyWindow != true || isHidden { hovering = false }
        let emphasis = isCurrent || isResult
        let accent = CandidateTheme.current.accent
        // The window can change appearance before the application's drawing context does.
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        icon.contentTintColor = emphasis ? accent : SettingsLayout.rgb(dark ? 0xbcbcc1 : 0x515d70)
        label.textColor = emphasis ? accent : .labelColor
        label.font = .systemFont(ofSize: 13.5, weight: emphasis ? .semibold : .regular)
        returnKey.contentTintColor = accent
        returnKey.isHidden = !isResult
        setAccessibilityValue(isResult ? "回车打开" : (isCurrent ? "已选中" : nil))
        setAccessibilitySelected(isCurrent)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isResult || isHighlighted || (hovering && !isCurrent) else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        let tint = CandidateTheme.current.accent
        if isResult {
            tint.withAlphaComponent(0.09).setFill()
            path.fill()
            tint.withAlphaComponent(0.62).setStroke()
            path.stroke()
        } else {
            tint.withAlphaComponent(isHighlighted ? 0.14 : 0.065).setFill()
            path.fill()
        }
    }
}

private final class SettingsSearchField: NSSearchField {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard stringValue.isEmpty, currentEditor() == nil else { return }
        let cap = NSRect(x: bounds.maxX - 36, y: bounds.midY - 9, width: 29, height: 18)
        NSColor.labelColor.withAlphaComponent(0.065).setFill()
        NSBezierPath(roundedRect: cap, xRadius: 5, yRadius: 5).fill()
        let hint = "⌘F" as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor
        ]
        let size = hint.size(withAttributes: attrs)
        hint.draw(at: NSPoint(x: round(cap.midX - size.width / 2), y: floor(bounds.midY - size.height / 2)),
                  withAttributes: attrs)
    }
}

@MainActor
final class SettingsWindow: NSObject, NSTabViewDelegate, NSWindowDelegate, NSSearchFieldDelegate {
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
    private let terminal = TerminalSettingsPane(frame: .zero)
    private let mcp = MCPSettingsPane(frame: .zero)
    private let usage = UsageStatisticsPane(frame: .zero)
    private let tabs = NSTabView()

    private struct Section {
        let title: String
        let symbol: String
        let color: NSColor
        let summary: String
        let group: String
        let keywords: String

        // Search only built-in descriptions. Never index field contents, API keys or custom prompts.
        func matches(_ words: [String]) -> Bool {
            let text = [title, summary, keywords].joined(separator: " ").replacingOccurrences(of: " ", with: "")
            return words.allSatisfy { text.localizedStandardContains($0) }
        }
    }

    private let sections = [
        Section(title: "通用", symbol: "slider.horizontal.3", color: .systemBlue,
                summary: "选择并预览候选框主题，管理登录选项和辅助功能权限。", group: "输入",
                keywords: "皮肤 亮色 暗色 外观 每页候选数 生僻字 字体 方块 开机启动 系统集成 授权 " +
                    CandidateTheme.allCases.map(\.title).joined(separator: " ")),
        Section(title: "拼音", symbol: "keyboard", color: .systemBlue,
                summary: "选择输入方案，调整整句建议、纠错、上屏预测和模糊音。", group: "输入",
                keywords: "全拼 双拼 小鹤 微软 搜狗 本机 云端 智能纠错 后文纠错 拼错 读音 神经重排 悬浮补全 文中 文末 Shift+Tab 行内预测 灰字 连续预测 下词 预测数量 预测习惯 声母 韵母"),
        Section(title: "词库", symbol: "character.book.closed", color: .systemOrange,
                summary: "选择基础词库，管理个人常用词和专业术语。", group: "输入",
                keywords: "系统词库 万象 Emoji 表情 个人词库 专业词库 自动收词 新词 管理词库 导入 UTF-8"),
        Section(title: "按应用设置", symbol: "macwindow", color: .systemGreen,
                summary: "为应用、浏览器地址栏和网站设置默认输入模式。", group: "输入",
                keywords: "英文 中文 规则 例外 浏览器 地址栏 网站 域名 正则 Chrome Safari App"),
        Section(title: "终端", symbol: "terminal", color: .systemTeal,
                summary: "设置终端输入模式、命令补全和 Shell 集成。", group: "输入",
                keywords: "内置终端 英文直输 中文拼音 跟随应用 终端补全 补全设置 触发方式 Tab 触发 自动触发 本地项目候选 参数 路径 命令行 terminal Zsh Bash fish Shell 焦点上报 辅助功能"),
        Section(title: "快捷键", symbol: "command", color: .systemIndigo,
                summary: "设置中英文切换、选词、联想补全、AI 动作和听写手势。", group: "输入",
                keywords: "键位 单按 双按 单击 双击 长按 地球键 Fn Caps Lock 按键 反查 重新组字 数字 翻页 直接转换 换词 触发联想 Shift+Tab"),
        Section(title: "AI 服务", symbol: "sparkles", color: .systemPurple,
                summary: "连接云端模型，配置整句建议的触发方式和翻译语言。", group: "智能辅助",
                keywords: "模型名称 接口地址 API Key 密钥 DeepSeek OpenAI OpenRouter 手动 自动建议 脱敏 隐私"),
        Section(title: "AI 功能", symbol: "wand.and.stars", color: .systemPink,
                summary: "调整动作菜单的顺序，编辑自定义功能和提示词。", group: "智能辅助",
                keywords: "润色 解释 翻译 替换原文 变量 Prompt"),
        Section(title: "语音输入", symbol: "mic", color: .systemRed,
                summary: "选择听写识别方式。按住快捷键说话，松开后输入文字。", group: "智能辅助",
                keywords: "麦克风 录音 转写模型 Apple 设备端 大模型 DeepSeek OpenRouter 最近听写"),
        Section(title: "MCP 接入", symbol: "point.3.connected.trianglepath.dotted", color: .systemTeal,
                summary: "连接 AI 工具，批量整理和导入个人词库。", group: "工具与统计",
                keywords: "Claude Code Cursor Codex Agent 命令 JSON 服务入口 自检"),
        Section(title: "使用统计", symbol: "chart.bar", color: .systemCyan,
                summary: "查看输入字数、AI 请求、缓存命中率和费用趋势。", group: "工具与统计",
                keywords: "调用 消耗 花费 金额 明细 导出 Token 成本")
    ]
    private var sidebarItems: [SettingsSidebarItem] = []
    private var groupHeaders = [String: NSView]()
    private let search = SettingsSearchField()
    private let selection = SettingsSelection()
    private let wash = SettingsBackdrop(sidebar: true)
    private let trial = SettingsTrialButton(title: "试打", target: nil, action: nil)
    private var pageDirection: CGFloat = 1
    private var searchResult: SettingsSidebarItem? {
        didSet {
            guard oldValue !== searchResult else { return }
            oldValue?.isResult = false
            searchResult?.isResult = true
        }
    }
    private let noMatches = SettingsLayout.caption("没有匹配的设置")
    private let searchHint = SettingsLayout.caption("↑↓ 选择    ↩ 打开    Esc 取消")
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
        pinyin.openSettings = { [weak self] in self?.select($0) }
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
        // AppKit selects and sizes the first page as soon as it is added.
        root = makeShell()
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        let pages: [NSView] = [pinyin.inputView, pinyin.view, pinyin.dictionaryView, apps, terminal, makeShortcutPage(),
                               ai.view, actions, ai.dictationView, mcp, usage]
        for (section, page) in zip(sections, pages) {
            let item = NSTabViewItem(identifier: section.title)
            item.label = section.title
            item.view = page
            tabs.addTabViewItem(item)
        }
        tabs.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(changeTheme),
                                               name: .candidateThemeChanged, object: nil)
        select(sections[0].title)
        window.center()
    }

    @objc private func changeTheme() {
        if window.isVisible {
            for view in [selection, wash, trial] { SettingsLayout.animateTransition(on: view, duration: 0.22) }
        }
        sidebarItems.forEach { $0.refresh() }
        wash.needsDisplay = true
        selection.needsDisplay = true
        trial.needsDisplay = true
    }

    private func makeShell() -> NSView {
        let root = NSView()
        let sidebar = NSVisualEffectView()
        sidebar.material = .sidebar
        sidebar.blendingMode = .behindWindow
        sidebar.state = .followsWindowActiveState
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(sidebar)
        sidebar.addSubview(wash)
        sidebar.addSubview(selection)
        let canvas = SettingsBackdrop(sidebar: false)
        root.addSubview(canvas)
        let mark = NSImageView()
        mark.imageScaling = .scaleProportionallyDown
        mark.image = Bundle.main.url(forResource: "AIME", withExtension: "icns")
            .flatMap { NSImage(contentsOf: $0) } ?? NSApp.applicationIconImage
        mark.setAccessibilityElement(false)
        let name = NSTextField(labelWithString: "AIME")
        name.font = .systemFont(ofSize: 21, weight: .bold)
        let version = SettingsLayout.caption(InputController.versionMenuTitle())
        let brand = NSStackView(views: [name, version])
        brand.orientation = .vertical
        brand.alignment = .leading
        brand.spacing = 0
        let identity = NSStackView(views: [mark, brand])
        identity.alignment = .centerY
        identity.spacing = 9
        identity.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(identity)
        search.placeholderString = "搜索设置"
        search.controlSize = .large
        search.font = .systemFont(ofSize: 13)
        search.setAccessibilityLabel("搜索设置")
        search.toolTip = "搜索设置（⌘F）"
        search.sendsSearchStringImmediately = true
        search.delegate = self
        search.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(search)
        window.settingsSearch = search

        let list = NSStackView()
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 4
        // Collapse non-matches completely, including each section's margins.
        list.detachesHiddenViews = true
        list.translatesAutoresizingMaskIntoConstraints = false
        sidebar.addSubview(list)
        let listInset: CGFloat = 10
        let rowWidth = Self.sidebarWidth - 2 * listInset
        var group: String?
        for section in sections {
            if section.group != group {
                group = section.group
                let heading = NSTextField(labelWithString: section.group)
                heading.font = .systemFont(ofSize: 11, weight: .semibold)
                heading.textColor = .secondaryLabelColor
                let line = SettingsLayout.hairline()
                let wrapper = NSStackView(views: [heading, line])
                wrapper.spacing = 9
                wrapper.alignment = .centerY
                wrapper.edgeInsets = NSEdgeInsets(top: list.arrangedSubviews.isEmpty ? 0 : 15, left: 12, bottom: 3, right: 12)
                wrapper.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
                groupHeaders[section.group] = wrapper
                list.addArrangedSubview(wrapper)
            }
            let item = SettingsSidebarItem(title: section.title, symbol: section.symbol,
                                           target: self, action: #selector(selectSidebarItem(_:)))
            list.addArrangedSubview(item)
            item.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
            sidebarItems.append(item)
        }
        for message in [noMatches, searchHint] {
            message.alignment = .center
            message.widthAnchor.constraint(equalToConstant: rowWidth).isActive = true
            list.addArrangedSubview(message)
            message.isHidden = true
        }
        window.initialFirstResponder = search

        let divider = NSBox()
        divider.boxType = .separator
        divider.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(divider)

        pageTitle.font = .systemFont(ofSize: 21, weight: .bold)
        pageSummary.font = .systemFont(ofSize: 12)
        pageSummary.textColor = .secondaryLabelColor
        pageSummary.maximumNumberOfLines = 2
        pageSummary.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pageIcon.translatesAutoresizingMaskIntoConstraints = false
        let titles = NSStackView(views: [pageTitle, pageSummary])
        titles.orientation = .vertical
        titles.alignment = .leading
        titles.spacing = 2
        trial.target = self
        trial.action = #selector(openTrial)
        trial.isBordered = false
        trial.font = .systemFont(ofSize: 13, weight: .semibold)
        trial.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                             owner: trial, userInfo: nil))
        trial.image = NSImage(systemSymbolName: "keyboard", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white]))
        trial.toolTip = "在试打窗口体验当前输入设置"
        trial.setAccessibilityLabel("打开试打窗口")
        let header = NSStackView(views: [pageIcon, titles, NSView(), trial])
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
            wash.topAnchor.constraint(equalTo: sidebar.topAnchor),
            wash.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            wash.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            wash.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            canvas.topAnchor.constraint(equalTo: root.topAnchor),
            canvas.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            canvas.leadingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            canvas.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            mark.widthAnchor.constraint(equalToConstant: 44),
            mark.heightAnchor.constraint(equalToConstant: 44),
            identity.topAnchor.constraint(equalTo: sidebar.topAnchor, constant: 44),
            identity.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 15),
            identity.trailingAnchor.constraint(lessThanOrEqualTo: sidebar.trailingAnchor, constant: -12),
            search.topAnchor.constraint(equalTo: identity.bottomAnchor, constant: 14),
            search.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: 14),
            search.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -14),
            list.topAnchor.constraint(equalTo: search.bottomAnchor, constant: 22),
            list.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor, constant: listInset),
            list.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor, constant: -listInset),
            pageIcon.widthAnchor.constraint(equalToConstant: 38),
            pageIcon.heightAnchor.constraint(equalToConstant: 38),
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

    @objc private func openTrial() { TrialWindow.shared.show() }

    private func filterSidebar() {
        let words = search.stringValue.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var groups = Set<String>()
        for (section, item) in zip(sections, sidebarItems) {
            let matches = words.isEmpty || section.matches(words)
            item.isHidden = !matches
            if matches { groups.insert(section.group) }
        }
        for (group, heading) in groupHeaders { heading.isHidden = !groups.contains(group) }
        noMatches.isHidden = !groups.isEmpty
        searchHint.isHidden = words.isEmpty || groups.isEmpty
        searchResult = words.isEmpty ? nil : sidebarItems.first { !$0.isHidden }
        root.layoutSubtreeIfNeeded()
        selection.follow(words.isEmpty ? sidebarItems.first { $0.isCurrent } : nil, animated: false)
    }

    func controlTextDidBeginEditing(_ notification: Notification) {
        guard notification.object as? NSSearchField === search else { return }
        if window.capture != nil { resetRecording() }
        search.needsDisplay = true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if notification.object as? NSSearchField === search { search.needsDisplay = true }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSSearchField === search { filterSidebar() }
    }

    private func endSearch() {
        if !search.stringValue.isEmpty {
            search.stringValue = ""
            filterSidebar()
        }
        if search.currentEditor() != nil { window.makeFirstResponder(nil) }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard control === search, !textView.hasMarkedText() else { return false }
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            let matches = sidebarItems.filter { !$0.isHidden }
            guard let index = matches.firstIndex(where: { $0 === searchResult }) else { return false }
            let step = commandSelector == #selector(NSResponder.moveDown(_:)) ? 1 : -1
            searchResult = matches[(index + step + matches.count) % matches.count]
        case #selector(NSResponder.insertNewline(_:)):
            if let searchResult { selectSidebarItem(searchResult) }
        case #selector(NSResponder.cancelOperation(_:)):
            endSearch()
        default: return false
        }
        return true
    }

    private func select(_ title: String) {
        endSearch()
        if tabs.selectedTabViewItem?.identifier as? String != title {
            tabs.selectTabViewItem(withIdentifier: title)
        } else if pageTitle.stringValue != title {
            updateHeader(for: title)
        }
    }

    private func updateHeader(for title: String) {
        guard let section = sections.first(where: { $0.title == title }) else { return }
        let active = sidebarItems.first { $0.accessibilityLabel() == title }
        for item in sidebarItems { item.isCurrent = item === active }
        selection.follow(searchResult == nil ? active : nil, animated: window.isVisible)
        pageIcon.subviews.forEach { $0.removeFromSuperview() }
        let tile = SettingsIconTile(symbol: section.symbol, color: section.color, size: 38)
        pageIcon.addSubview(tile)
        NSLayoutConstraint.activate([
            tile.centerXAnchor.constraint(equalTo: pageIcon.centerXAnchor),
            tile.centerYAnchor.constraint(equalTo: pageIcon.centerYAnchor)
        ])
        pageTitle.stringValue = section.title
        pageSummary.stringValue = section.summary
        guard window.isVisible else { return }
        root.layoutSubtreeIfNeeded()
        SettingsLayout.pop(tile, from: 0.82)
        SettingsLayout.reveal(pageTitle, offset: 6 * pageDirection)
        SettingsLayout.reveal(pageSummary, offset: 6 * pageDirection, delay: 0.018)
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
            let title = NSTextField(labelWithString: action.title)
            title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
            let detail = SettingsLayout.caption(Self.gestureDetail(action))
            detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let heading = NSStackView(views: [title, detail])
            heading.alignment = .firstBaseline
            var lines: [NSView] = [heading]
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

                let key = SettingsKeyButton(title: "", target: self, action: #selector(recordGesture(_:)))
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
            block.spacing = 4
            heading.widthAnchor.constraint(equalTo: block.widthAnchor).isActive = true
            gestureRows.append(block)
        }
        SettingsLayout.group("快捷手势", symbol: "hand.tap.fill", tint: .systemIndigo, in: left, rows: gestureRows, rowSpacing: 6, spacingAfter: 8)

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
            let button = SettingsKeyButton(title: "", target: self, action: #selector(beginRecording(_:)))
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
        SettingsLayout.group("输入与候选", symbol: "keyboard", tint: .systemBlue, in: right, rows: inputRows, rowSpacing: 7)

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
            SettingsLayout.caption("以下按键用于普通拼音候选。按预测词或标点前的数字 1–9 上屏。"), grid
        ], separated: false, rowSpacing: 11)
        return page
    }

    private static func numberBadge(_ number: Int) -> NSView {
        let label = NSTextField(labelWithString: "\(number)")
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        label.textColor = .systemTeal
        let badge = SettingsLayout.badge(label, tint: .systemTeal)
        badge.setAccessibilityElement(false)
        return badge
    }

    private static func gestureDetail(_ action: GestureAction) -> String {
        switch action {
        case .convert: return "拼音或英文转中文，再按换词。"
        case .menu: return "转换、润色、解释或翻译选区或当前句。"
        case .dictate: return "按住说话，松开输入文字。"
        case .reconvert: return "重拼选中的中文，Esc 恢复原文。"
        case .reopenCommit: return "恢复按键和分段，Esc 保留原词。"
        case .completion: return "在中文模式下调出悬浮补全。"
        }
    }

    private static func shortcutDetail(_ action: ShortcutAction) -> String? {
        switch action {
        case .toggleEnglish: return "在中文与英文之间切换"
        case .commit: return "确认当前高亮的拼音候选词"
        case .acceptSuggestion: return "接受联想补全、整句建议或后文纠错"
        case .insertRaw: return "不转换，直接输入打出的字母"
        case .cancel: return "收起候选、取消拼音或关闭预测"
        case .previousPage: return "往回翻，或收起更多候选"
        case .nextPage: return "展开更多候选，或往后翻"
        case .candidate: return nil
        }
    }

    func show() {
        let selected = tabs.selectedTabViewItem?.view
        if !window.isVisible && !window.isMiniaturized {
            settings.refresh()
            pinyin.refresh()
            ai.refresh()
            ai.setActive(selected === ai.view || selected === ai.dictationView)
            apps.refresh()
            resetRecording()
        }
        if selected === usage { usage.reload() }
        if selected === terminal { terminal.refresh() }
        if selected === mcp { mcp.refresh() }
        let opening = !window.isVisible
        if window.isMiniaturized { window.deminiaturize(nil) }
        // The input method can be denied activation while it has no visible window.
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if opening, let page = tabs.selectedTabViewItem?.view {
            root.layoutSubtreeIfNeeded()
            selection.follow(sidebarItems.first { $0.isCurrent }, animated: false)
            SettingsLayout.reveal(pageIcon, offset: 7)
            SettingsLayout.reveal(pageTitle, offset: 7)
            SettingsLayout.reveal(pageSummary, offset: 7, delay: 0.02)
            SettingsLayout.revealPage(page, direction: 1)
        }
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        if let item = tabViewItem, let current = tabView.selectedTabViewItem {
            pageDirection = tabView.indexOfTabViewItem(item) < tabView.indexOfTabViewItem(current) ? -1 : 1
        }
        if let title = tabViewItem?.identifier as? String { updateHeader(for: title) }
        if tabViewItem?.view === usage { usage.reload() }
        if tabViewItem?.view === terminal { terminal.refresh() }
        if tabViewItem?.view === mcp { mcp.refresh() }
        if tabViewItem?.view === actions { actions.refresh() }
        if tabViewItem?.view === pinyin.view { pinyin.refreshShortcutHints() }
        ai.setActive(tabViewItem?.view === ai.view || tabViewItem?.view === ai.dictationView)
        if window.capture != nil { resetRecording() }
    }

    func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        guard window.isVisible, let page = tabViewItem?.view else { return }
        page.layoutSubtreeIfNeeded()
        SettingsLayout.revealPage(page, direction: pageDirection)
    }

    func windowDidResignKey(_ notification: Notification) {
        if window.capture != nil { resetRecording() }
        trial.setHover(false)
        sidebarItems.forEach { $0.clearHover() }
    }

    func windowWillClose(_ notification: Notification) {
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        ai.setActive(false)
        endSearch()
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
        ShortcutKey.isSystemShortcut(code: Int(event.keyCode), modifiers: event.modifierFlags)
    }
}
