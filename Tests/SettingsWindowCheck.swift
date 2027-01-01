import AppKit
import Carbon
import ServiceManagement
import SQLite3
import UniformTypeIdentifiers

@main
@MainActor
enum SettingsWindowCheck {
    static func views(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(views)
    }

    // Text changes selection immediately. While the highlight travels, either
    // the regular or the selected text may be over any part of the gradient.
    private static func checkSelectionContrast(_ preview: SettingsCandidatePreview, face: CAGradientLayer) {
        func luminance(_ color: NSColor) -> CGFloat {
            let rgb = color.usingColorSpace(.sRGB)!
            func linear(_ c: CGFloat) -> CGFloat {
                c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linear(rgb.redComponent) + 0.7152 * linear(rgb.greenComponent) + 0.0722 * linear(rgb.blueComponent)
        }
        let original = preview.appearance
        defer { preview.appearance = original }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            preview.appearance = NSAppearance(named: name)
            preview.effectiveAppearance.performAsCurrentDrawingAppearance {
                for ink in [NSColor.labelColor, CandidateTheme.current.selectionInk] {
                    let text = luminance(ink)
                    let fills = face.backgroundColor.map { [$0] } ?? (face.colors as! [CGColor])
                    for stop in fills {
                        let fill = luminance(NSColor(cgColor: stop)!)
                        precondition((max(text, fill) + 0.05) / (min(text, fill) + 0.05) >= 4.5,
                                     "选中框滑动时，当前词和相邻词都应清晰可读")
                    }
                }
            }
        }
    }

    // performClick bypasses the radio cell's hit testing. Send a press and
    // release through the window so the picture, label and edges all count.
    private static func click(_ button: NSButton, at point: NSPoint) {
        let window = button.window!
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: button.convert(point, to: nil), modifierFlags: [],
                               timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                               context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)!
        }
        let press = event(.leftMouseDown)
        NSApp.postEvent(event(.leftMouseUp), atStart: true)
        window.sendEvent(press)
        if let release = NSApp.nextEvent(matching: .leftMouseUp, until: Date(), inMode: .default, dequeue: true) {
            window.sendEvent(release)
        }
    }

    private static func checkCandidateTheme(_ page: [NSView]) {
        let buttons = page.compactMap { $0 as? ThemeSwatch }
        precondition(buttons.map(\.title) == ["冰蓝光轨", "琥珀点阵", "极光流纱", "量子电路", "霓虹频谱", "素纸淡墨"])
        precondition(buttons.allSatisfy { !$0.visibleRect.isEmpty && $0.isEnabled && $0.accessibilityLabel() == $0.title })
        precondition(buttons.filter { $0.state == .on }.map(\.theme) == [.ice] && CandidateTheme.current == .ice)
        let preview = page.compactMap { $0 as? SettingsCandidatePreview }.first!
        let window = preview.window!
        let emblem = preview.subviews.compactMap { $0 as? CandidateEmblem }.first!
        let fullWidth = preview.intrinsicContentSize.width
        let logoWidth = emblem.frame.width
        let selection = preview.layer!.sublayers!.first { $0.name == "candidate-selection" }!
        let face = selection.sublayers!.first { $0.name == "candidate-key-face" }!
        let rail = selection.sublayers!.first { $0.name == "candidate-light-rail" }!
        let corners = selection.sublayers!.first { $0.name == "candidate-corner-lights" } as! CAShapeLayer
        let iceRim = face.frame.minY
        precondition(iceRim > 0 && iceRim <= 1 && rail.frame.contains(CGPoint(x: selection.bounds.midX, y: 0)))
        var changes = [CandidateTheme]()
        let observer = NotificationCenter.default.addObserver(forName: .candidateThemeChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changes.append(CandidateTheme.current) }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        for expected in [CandidateTheme.amber, .amber, .aurora, .circuit, .spectrum, .graphite, .ice] {
            let button = buttons.first { $0.theme == expected }!
            button.performClick(nil)
            precondition(CandidateTheme.current == expected)
            precondition(buttons.filter { $0.state == .on }.map(\.theme) == [expected])
            precondition(UserDefaults.standard.string(forKey: CandidateTheme.preferenceKey) == expected.rawValue)
            precondition((selection.mask != nil) == (expected == .circuit), "仅电路主题需要切角")
            precondition((corners.path != nil) == (expected == .amber || expected == .circuit))
            precondition(rail.isHidden == (expected == .graphite))
            window.contentView!.layoutSubtreeIfNeeded()
            precondition(emblem.isHidden == (expected == .graphite))
            precondition(preview.intrinsicContentSize.width == fullWidth - (expected == .graphite ? logoWidth : 0))
            switch expected {
            case .graphite:
                precondition(abs(selection.frame.minX - CandidateGrid.horizontalInset) <= 1)
                precondition(selection.position.y == preview.bounds.midY && face.frame.midY == selection.bounds.midY,
                             "素纸淡墨预览的选中底色应上下居中")
                let samples = preview.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                precondition(samples.allSatisfy { $0.frame.midY == preview.bounds.midY })
                precondition(rail.mask == nil && selection.shadowOpacity == 0 && face.sublayers!.allSatisfy(\.isHidden))
            case .ice, .amber:
                precondition(rail.mask == nil && rail.name == "candidate-light-rail")
                precondition(expected == .ice ? face.frame.minY == iceRim : face.frame.minY > iceRim,
                             "切换主题后，预览应立即更新选中词底边")
            case .aurora, .circuit, .spectrum:
                precondition(rail.name == "candidate-" + expected.rawValue && (rail.mask as? CAShapeLayer)?.path != nil,
                             "每款皮肤应使用对应的选词图案")
            }
            checkSelectionContrast(preview, face: face as! CAGradientLayer)
        }
        precondition(changes == [.amber, .aurora, .circuit, .spectrum, .graphite, .ice], "重复选择不应触发刷新")
        for (x, y) in [(0.5, 0.2), (0.5, 0.75), (0.05, 0.5), (0.95, 0.5)] {
            for button in buttons.reversed() {
                click(button, at: NSPoint(x: button.bounds.width * x, y: button.bounds.height * y))
                precondition(CandidateTheme.current == button.theme && buttons.filter { $0.state == .on } == [button],
                             "皮肤卡片的图案、名称和两侧都应能切换主题")
            }
        }
        precondition(window.makeFirstResponder(buttons[0]))
        for (code, value, destination) in [(kVK_LeftArrow, NSLeftArrowFunctionKey, buttons.count - 1), (kVK_RightArrow, NSRightArrowFunctionKey, 0)] {
            let text = String(UnicodeScalar(value)!)
            window.sendEvent(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.numericPad, .function],
                                               timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: text,
                                               charactersIgnoringModifiers: text, isARepeat: false, keyCode: UInt16(code))!)
            precondition(window.firstResponder === buttons[destination] && buttons[destination].state == .on &&
                         CandidateTheme.current == buttons[destination].theme, "左右键应循环选择皮肤并同步移动焦点")
        }
        window.makeFirstResponder(nil)
    }

    static func checkFontInstallHelp() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let pane = PinyinSettingsPane(commandPasteboard: board)
        let alert = pane.fontInstallAlert()
        alert.layout()
        precondition(alert.window.frame.width <= 510, "字体说明超过设置窗口最小宽度")
        let accessory = alert.accessoryView!
        let controls = views(accessory)
        let labels = controls.compactMap { $0 as? NSTextField }
        let command = "brew install --cask aaron-212/tap/font-babelstone-han"
        precondition(alert.informativeText.contains("macOS 未内置") && alert.informativeText.contains("可选"))
        precondition(labels.contains { $0.stringValue == command && $0.isSelectable })
        precondition(labels.contains { $0.stringValue.contains("第三方源 aaron-212/tap") })
        precondition(labels.contains { $0.stringValue.contains("双击") && $0.stringValue.contains("字体册") })
        let download = labels.first { $0.stringValue.contains("下载 BabelStoneHan.ttf") }!
        let target = download.attributedStringValue.attribute(.link, at: 0, effectiveRange: nil) as? URL
        precondition(download.isSelectable && download.allowsEditingTextAttributes &&
                     target?.absoluteString == "https://www.babelstone.co.uk/Fonts/Download/BabelStoneHan.ttf")
        for control in controls where control is NSControl {
            let rect = control.convert(control.bounds, to: accessory)
            precondition(rect.width > 0 && rect.height > 0 && accessory.bounds.contains(rect), "安装说明控件未完整显示")
        }
        let copy = controls.compactMap { $0 as? NSButton }.first { $0.title == "复制安装命令" }!
        copy.performClick(nil)
        precondition(board.string(forType: .string) == command)
        board.clearContents()
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                   windowNumber: alert.window.windowNumber, context: nil, characters: "c",
                                   charactersIgnoringModifiers: "c", isARepeat: false, keyCode: UInt16(kVK_ANSI_C))!
        precondition(alert.window.performKeyEquivalent(with: key) && board.string(forType: .string) == command)
    }

    private final class LoginServiceFixture: LoginSelectionService {
        var status: SMAppService.Status = .notRegistered
        var afterRegistration: SMAppService.Status = .enabled
        var fail = false
        var calls = [String]()

        func register() throws {
            calls.append("register")
            if fail { throw PinyinDataError("模拟注册失败") }
            status = afterRegistration
        }

        func unregister() throws {
            calls.append("unregister")
            if fail { throw PinyinDataError("模拟注销失败") }
            status = .notRegistered
        }
    }

    static func checkLoginSelection() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let bundleURL = root.appendingPathComponent("Fixture.app")
        let contents = bundleURL.appendingPathComponent("Contents")
        let agents = contents.appendingPathComponent("Library/LaunchAgents")
        try fm.createDirectory(at: agents, withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": "io.github.tiancheng92.inputmethod.aime", "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let bundle = Bundle(url: bundleURL)!
        precondition(AppRulesPane.loginAgentPlist(in: bundle) == nil)
        let missing = PinyinSettingsPane(loginService: nil)
        let missingToggle = views(missing.inputView).compactMap { $0 as? NSButton }.first { $0.title == "登录后自动选用 AIME" }!
        precondition(missingToggle.state == .off && !missingToggle.isEnabled)
        let plist = agents.appendingPathComponent("io.github.tiancheng92.inputmethod.aime.select-at-login.plist")
        try PropertyListSerialization.data(fromPropertyList: ["Label": "fixture"], format: .xml, options: 0).write(to: plist)
        precondition(AppRulesPane.loginAgentPlist(in: bundle)?.path == plist.path)
        let service = LoginServiceFixture()
        let pane = PinyinSettingsPane(loginService: service)
        pane.inputView.frame = NSRect(x: 0, y: 0, width: 640, height: 560)
        let controls = views(pane.inputView)
        let buttons = controls.compactMap { $0 as? NSButton }
        let toggle = buttons.first { $0.title == "登录后自动选用 AIME" }!
        let approve = buttons.first { $0.title == "打开登录项设置" }!
        let labels = controls.compactMap { $0 as? NSTextField }
        func has(_ text: String) -> Bool { labels.contains { $0.stringValue.contains(text) } }
        pane.refresh()
        precondition(toggle.state == .off && toggle.isEnabled && approve.isHidden && service.calls.isEmpty)
        toggle.performClick(nil)
        precondition(toggle.state == .on && approve.isHidden && service.calls == ["register"])
        service.fail = true
        toggle.performClick(nil)
        precondition(toggle.state == .on && has("模拟注销失败"))
        service.fail = false
        toggle.performClick(nil)
        precondition(toggle.state == .off && service.status == .notRegistered)
        service.afterRegistration = .requiresApproval
        toggle.performClick(nil)
        precondition(toggle.state == .on && !approve.isHidden && has("等待系统批准"))
        pane.inputView.layoutSubtreeIfNeeded()
        for control in [toggle, approve] {
            let bounds = control.convert(control.bounds, to: pane.inputView)
            precondition(bounds.width > 0 && bounds.height > 0 && pane.inputView.bounds.contains(bounds))
        }
        let recorded = service.calls
        service.status = .enabled
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        precondition(toggle.state == .on && approve.isHidden && service.calls == recorded)
        service.status = .requiresApproval
        pane.refresh()
        toggle.performClick(nil)
        precondition(service.status == .notRegistered && service.calls.last == "unregister")
        service.fail = true
        toggle.performClick(nil)
        precondition(toggle.state == .off && has("模拟注册失败"))
        service.status = .notFound
        pane.refresh()
        precondition(toggle.state == .off && toggle.isEnabled && approve.isHidden && !has("未找到登录项"))
        service.fail = false
        service.afterRegistration = .enabled
        let beforeFirstRegistration = service.calls.count
        toggle.performClick(nil)
        precondition(toggle.state == .on && service.calls.count == beforeFirstRegistration + 1 && service.calls.last == "register")
    }

    static func toggleDomain(_ domain: String, in button: DomainRuleButton) {
        guard let item = button.item(withTitle: domain) else { fatalError("专业词库菜单中缺少 \(domain)") }
        precondition(NSApp.sendAction(item.action!, to: item.target, from: item))
    }

    static func checkBrowserRules(_ pane: AppRulesPane, store: PinyinLexicon) throws {
        let entry = views(pane).compactMap { $0 as? NSButton }.first { $0.title == "浏览器规则…" }!
        entry.performClick(nil)
        let page = views(pane).compactMap { $0 as? BrowserRulesPane }.first!
        pane.layoutSubtreeIfNeeded()
        let controls = views(page)
        func popup(_ label: String) -> NSPopUpButton {
            controls.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == label }!
        }
        func press(_ title: String) { controls.compactMap { $0 as? NSButton }.first { $0.title == title }!.performClick(nil) }
        let address = popup("地址栏输入模式"), kind = popup("网站匹配方式"), mode = popup("网站输入模式")
        let domains = popup("网站专业词库") as! DomainRuleButton
        let choice = store.availableDomains[0]
        precondition(domains.selection == nil && domains.isEnabled)
        let pattern = controls.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "网站匹配内容" }!
        let table = controls.compactMap { $0 as? NSTableView }.first!
        let labels = controls.compactMap { $0 as? NSTextField }
        precondition(labels.contains { ["辅助功能已授权", "辅助功能未授权"].contains($0.stringValue) })
        for control in controls.compactMap({ $0 as? NSButton }) + [pattern as NSView] {
            let rect = control.convert(control.bounds, to: pane)
            precondition(rect.width > 0 && rect.height > 0 && pane.bounds.contains(rect), "浏览器控件超出设置页：\(control) \(rect)")
        }
        precondition(address.titleOfSelectedItem == "跟随应用")
        for (name, expected) in [("中文拼音", AppInputMode.chinese as AppInputMode?), ("英文直输", .english), ("跟随应用", nil)] {
            address.selectItem(withTitle: name)
            precondition(address.sendAction(address.action, to: address.target))
            let saved = try store.browserRules()
            precondition(saved.addressBarMode == expected)
        }
        pattern.stringValue = "example.org"
        toggleDomain(choice.title, in: domains)
        press("添加")
        toggleDomain("停用专业词库", in: domains)
        kind.selectItem(withTitle: "域名正则")
        mode.selectItem(withTitle: "英文")
        pattern.stringValue = "["
        press("添加")
        precondition(table.numberOfRows == 1 && pattern.stringValue == "[" && labels.contains { $0.stringValue.contains("格式有误") })
        pattern.stringValue = #"\.example\.org$"#
        press("添加")
        precondition(table.selectedRow == 1)
        press("上移")
        let ranked = try store.browserRules().sites
        precondition(ranked.map(\.kind) == [.regex, .exact] && ranked.first?.mode == .english && table.selectedRow == 0)
        precondition(ranked.first?.domainIDs == [] && ranked.last?.domainIDs == [choice.rawValue])
        press("下移")
        pattern.stringValue = #"^mirror\."#
        toggleDomain("跟随应用", in: domains)
        press("更新所选")
        let edited = try store.browserRules().sites
        precondition(edited.last?.domainIDs == nil && edited.first?.domainIDs == [choice.rawValue])
        precondition(edited.last?.pattern == pattern.stringValue && edited.first?.kind == .exact)
        press("移除")
        let remaining = try store.browserRules().sites
        precondition(remaining.count == 1 && remaining.first?.pattern == "example.org")
        let remote = [BrowserSiteRule(kind: .exact, pattern: "other.example.org", mode: .english)]
        try store.setBrowserSites(remote)
        pattern.stringValue = "draft.example.org"
        press("更新所选")
        let reloaded = try store.browserRules().sites
        precondition(reloaded == remote && table.selectedRow == -1 && pattern.stringValue == "draft.example.org")
        press("返回")
        precondition(page.superview == nil && !entry.isHiddenOrHasHiddenAncestor)
    }

    private static let zshConfiguration = #"source "$HOME/Library/Input Methods/AIME.app/Contents/Resources/aime-terminal.zsh""#

    static func checkTerminalHelp(_ pane: TerminalSettingsPane, button: NSButton) {
        button.performClick(nil)
        let popover = pane.terminalHelp!
        defer { popover.close() }
        let content = popover.contentViewController!.view
        let controls = views(content)
        let help = controls.compactMap { $0 as? TerminalHelpView }.first!
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        help.pasteboard = board
        let picker = controls.compactMap { $0 as? NSSegmentedControl }.first!
        let fields = controls.compactMap { $0 as? NSTextField }
        let command = fields.first { $0.accessibilityLabel() == "终端配置命令" }!
        let copy = controls.compactMap { $0 as? NSButton }.first { $0.title == "复制 Zsh 配置" }!
        let shells = ["Zsh", "Bash", "fish"]
        let files = ["~/.zshrc", "~/.bashrc", "~/.config/fish/config.fish"]
        precondition(popover.isShown && picker.selectedSegment == 0 && picker.segmentCount == shells.count)
        precondition(command.isSelectable && !command.isEditable && command.lineBreakMode == .byCharWrapping)
        for index in [0, 1, 2, 0] {
            let shell = shells[index]
            precondition(picker.label(forSegment: index) == shell)
            picker.selectedSegment = index
            precondition(picker.sendAction(picker.action, to: picker.target))
            content.layoutSubtreeIfNeeded()
            let notes = fields.map(\.stringValue).joined()
            precondition(notes.contains("手动切换") && notes.contains("可选") && notes.contains("辅助功能"))
            precondition(notes.contains("本机") && notes.contains("停用"))
            precondition(notes.contains("不发送命令或输出") == (shell != "Zsh"))
            precondition(files.filter { notes.contains($0) } == [files[index]])
            precondition((shell == "fish") == notes.contains("fish 4.0"))
            precondition((shell == "Bash") == notes.contains("登录 Shell"))
            precondition((shell == "Bash") == notes.contains("Emacs"))
            let expected: String
            if shell == "Zsh" {
                precondition(notes.contains("补全") && notes.contains("命令"))
                expected = zshConfiguration
            } else {
                let path = "\"$HOME/Library/Input Methods/AIME.app/Contents/Resources/aime-focus.\(shell.lowercased())\""
                expected = shell == "fish" ? "test -r \(path); and source \(path)" : "[[ -r \(path) ]] && source \(path)"
            }
            precondition(command.stringValue == expected && copy.title == "复制 \(shell) 配置")
            for view in [picker as NSView, copy, command] {
                precondition(!view.visibleRect.isEmpty && content.bounds.contains(view.convert(view.bounds, to: content)))
            }
            let needed = command.cell!.cellSize(forBounds: NSRect(x: 0, y: 0, width: command.bounds.width, height: 1000))
            precondition(command.bounds.height >= needed.height, "终端命令没有完整显示")
            copy.performClick(nil)
            precondition(board.string(forType: .string) == expected && copy.title == "已复制")
        }
    }

    static func checkTerminalCompletion(_ pane: TerminalSettingsPane, mode: NSPopUpButton, store: PinyinLexicon) throws {
        let controls = views(pane)
        let toggle = controls.compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "终端补全" }!
        let trigger = controls.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "终端补全触发方式" }!
        let local = controls.compactMap { $0 as? NSSwitch }.first { $0.accessibilityLabel() == "本地项目候选" }!
        let copy = controls.compactMap { $0 as? NSButton }.first { $0.title == "复制 Zsh 配置" }!
        let command = controls.compactMap { $0 as? NSTextField }.first { $0.stringValue == zshConfiguration }!
        precondition(command.isSelectable && !command.isEditable)
        precondition(trigger.itemTitles == ["Tab 触发", "自动触发"])
        func verify(enabled: Bool, local: Bool, trigger: PinyinLexicon.TerminalCompletionTrigger = .tab) throws {
            let saved = try store.terminalCompletionSettings()
            let terminalMode = try store.terminalInputMode()
            precondition(saved.enabled == enabled && saved.localResources == local && saved.trigger == trigger)
            precondition(toggle.state == (enabled ? .on : .off))
            precondition(terminalMode == nil && mode.titleOfSelectedItem == "跟随应用")
        }
        func set(_ control: NSSwitch, _ state: NSControl.StateValue) {
            precondition(control.isEnabled && !control.isHiddenOrHasHiddenAncestor)
            control.state = state
            precondition(control.sendAction(control.action, to: control.target))
        }
        try verify(enabled: false, local: false)
        set(toggle, .on)
        try verify(enabled: true, local: false)

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        pane.pasteboard = board
        // Refresh after disabling completion to check that trigger and local permission persist independently.
        for enabled in [true, false] {
            pane.layoutSubtreeIfNeeded()
            for view in [toggle as NSView, local, trigger, copy, command] {
                precondition(!view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty &&
                             pane.visibleRect.contains(view.convert(view.bounds, to: pane)))
            }
            precondition(trigger.isEnabled && trigger.titleOfSelectedItem == (enabled ? "Tab 触发" : "自动触发"))
            trigger.selectItem(at: enabled ? 1 : 0)
            precondition(trigger.sendAction(trigger.action, to: trigger.target))
            try verify(enabled: enabled, local: !enabled, trigger: enabled ? .automatic : .tab)
            precondition(copy.title == "复制 Zsh 配置")
            copy.performClick(nil)
            precondition(board.string(forType: .string) == zshConfiguration && copy.title == "已复制")
            precondition(local.state == (enabled ? .off : .on))
            set(local, enabled ? .on : .off)
            try verify(enabled: enabled, local: enabled, trigger: enabled ? .automatic : .tab)
            if enabled {
                set(toggle, .off)
                trigger.select(nil)
                precondition(trigger.sendAction(trigger.action, to: trigger.target))
                precondition(trigger.titleOfSelectedItem == "自动触发", "空选择不能覆盖已保存的触发方式")
                pane.refresh()
                try verify(enabled: false, local: true, trigger: .automatic)
            }
        }
    }

    static func checkTerminalSettings(_ pane: TerminalSettingsPane, store: PinyinLexicon) throws {
        let controls = views(pane)
        let terminal = controls.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "内置终端输入模式" }!
        precondition(terminal.itemTitles == ["跟随应用", "中文拼音", "英文直输"] && terminal.titleOfSelectedItem == "跟随应用")
        let terminalHelp = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "内置终端使用说明" }!
        for control in [terminal, terminalHelp] {
            let rect = control.convert(control.bounds, to: pane)
            precondition(control.isEnabled && !rect.isEmpty && pane.visibleRect.contains(rect))
        }
        let hints = controls.compactMap { $0 as? NSTextField }.filter { !$0.isHiddenOrHasHiddenAncestor }
        precondition(hints.contains { $0.stringValue.contains("跟随应用") })
        precondition(hints.contains { $0.stringValue.contains("辅助功能") })
        checkTerminalHelp(pane, button: terminalHelp)
        try checkTerminalCompletion(pane, mode: terminal, store: store)
        for (title, expected) in [("英文直输", AppInputMode.english as AppInputMode?), ("跟随应用", nil), ("中文拼音", .chinese)] {
            terminal.selectItem(withTitle: title)
            precondition(terminal.sendAction(terminal.action, to: terminal.target))
            let saved = try store.terminalInputMode()
            precondition(saved == expected)
        }
        terminal.select(nil)
        precondition(terminal.sendAction(terminal.action, to: terminal.target))
        precondition(terminal.titleOfSelectedItem == "中文拼音", "空选择应恢复终端输入模式")
        pane.refresh()
        let defaultMode = try store.defaultInputMode()
        precondition(terminal.titleOfSelectedItem == "中文拼音" && defaultMode == .english)
    }

    static func checkAppRules(_ pane: AppRulesPane, in window: NSWindow, store: PinyinLexicon) throws {
        try checkLoginSelection()
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let initialRules = try store.appRules()
        precondition(initialRules.isEmpty)
        let defaultMode = views(pane).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "默认输入状态" }!
        precondition(defaultMode.itemTitles == ["中文拼音", "英文直输"] && defaultMode.titleOfSelectedItem == "中文拼音")
        let terminalLabels = ["内置终端输入模式", "内置终端使用说明", "终端补全", "终端补全触发方式", "本地项目候选"]
        precondition(!views(pane).contains { terminalLabels.contains($0.accessibilityLabel() ?? "") },
                     "按应用设置不应重复显示终端控件")
        let add = views(pane).compactMap { $0 as? NSButton }.first { $0.title == "添加应用…" }!
        add.performClick(nil)
        let deadline = Date().addingTimeInterval(3)
        while window.attachedSheet == nil && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        let panel = window.attachedSheet as! NSOpenPanel
        precondition(panel.allowedContentTypes == [.applicationBundle] && !panel.canChooseDirectories && !panel.allowsMultipleSelection)
        panel.cancel(nil)
        let afterCancellation = try store.appRules()
        precondition(afterCancellation.isEmpty)
        defer { try? fm.removeItem(at: directory) }
        func application(_ id: String) throws -> URL {
            let url = directory.appendingPathComponent(id + ".app")
            let contents = url.appendingPathComponent("Contents")
            try fm.createDirectory(at: contents, withIntermediateDirectories: true)
            let info = ["CFBundleName": "同名应用", "CFBundleIdentifier": id, "CFBundlePackageType": "APPL"]
            let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            try data.write(to: contents.appendingPathComponent("Info.plist"))
            return url
        }
        let firstID = "local.aime.fixture.one", secondID = "local.aime.fixture.two"
        let first = try application(firstID)
        try pane.addApplication(at: first)
        try pane.addApplication(at: application(secondID))
        func controls(_ id: String) -> [NSButton] {
            views(pane).compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue == id }
        }
        func selectMode(_ mode: String, for id: String) {
            let chooser = controls(id).compactMap { $0 as? NSPopUpButton }.first!
            chooser.selectItem(withTitle: mode)
            precondition(chooser.sendAction(chooser.action, to: chooser.target))
        }
        let frame = window.frame
        defer { window.setFrame(frame, display: false) }
        window.setContentSize(window.contentMinSize)
        window.contentView?.layoutSubtreeIfNeeded()
        for control in [add, defaultMode] + controls(firstID) + controls(secondID) {
            let rect = control.convert(control.bounds, to: pane)
            precondition(control.isEnabled && rect.width > 0 && rect.height > 0 && pane.visibleRect.contains(rect))
        }
        let defaults = try store.appRules()
        precondition(defaults.count == 2 && defaults.allSatisfy { $0.name == "同名应用" && $0.mode == .chinese })
        let domains = views(pane).compactMap { $0 as? DomainRuleButton }.first { $0.identifier?.rawValue == "app-domains." + firstID }!
        let choices = Array(store.availableDomains.prefix(2))
        precondition(domains.isEnabled && domains.selection == nil && pane.visibleRect.contains(domains.convert(domains.bounds, to: pane)))
        for choice in choices { toggleDomain(choice.title, in: domains) }
        let chosen = try store.appDomainIDs(for: firstID)
        precondition(chosen == Set(choices.map(\.rawValue)) && domains.selection == chosen)
        precondition(choices.allSatisfy { domains.item(withTitle: $0.title)?.state == .on })
        toggleDomain("停用专业词库", in: domains)
        let disabled = try store.appDomainIDs(for: firstID)
        precondition(disabled == [])
        toggleDomain("跟随全局", in: domains)
        let inherited = try store.appDomainIDs(for: firstID)
        precondition(inherited == nil)
        precondition(!views(pane).compactMap { $0 as? NSButton }.contains { $0.title.contains("预测") },
                     "上屏预测应由拼音页统一设置")
        selectMode("英文", for: firstID)
        try pane.addApplication(at: first)
        selectMode("英文", for: secondID)
        selectMode("中文", for: secondID)
        let modes = try Dictionary(uniqueKeysWithValues: store.appRules().map { ($0.bundleID, $0.mode) })
        precondition(modes == [firstID: .english, secondID: .chinese], "同名应用互相覆盖或重复添加覆盖了模式")
        for (mode, title) in [(AppInputMode.english, "英文直输"), (.chinese, "中文拼音"), (.english, "英文直输")] {
            defaultMode.selectItem(withTitle: title)
            precondition(defaultMode.sendAction(defaultMode.action, to: defaultMode.target))
            let saved = try store.defaultInputMode()
            let explicit = try Dictionary(uniqueKeysWithValues: store.appRules().map { ($0.bundleID, $0.mode) })
            precondition(saved == mode && explicit == modes, "修改默认状态影响了独立应用设置")
        }
        let thirdID = "local.aime.fixture.three"
        try pane.addApplication(at: application(thirdID))
        let newRule = try store.appRules().first { $0.bundleID == thirdID }
        precondition(newRule?.mode == .english, "新应用未预选当前默认状态")
        controls(thirdID).first { $0.title == "移除" }!.performClick(nil)
        controls(secondID).first { $0.title == "移除" }!.performClick(nil)
        let remaining = try store.appRules()
        precondition(remaining == [AppInputRule(bundleID: firstID, name: "同名应用", mode: .english)] && controls(secondID).isEmpty)
        try checkBrowserRules(pane, store: store)
        precondition(defaultMode.titleOfSelectedItem == "英文直输")
    }

    @MainActor
    private final class TextCatalogFixture {
        var calls: [(String, String)] = []
        var held: CheckedContinuation<[String], Never>?

        func fetch(_ endpoint: AIEndpoint, _ key: String) async throws -> [String] {
            precondition(!key.isEmpty, "不能匿名查询文本模型")
            calls.append((endpoint.baseURL, key))
            switch key {
            case "slow-key": return await withCheckedContinuation { held = $0 }
            case "rejected-key" where calls.filter({ $0.1 == key }).count == 1: throw AIError("模拟模型目录鉴权失败")
            case "fixture-deepseek": return ["deep-model", "test-deepSeek"]
            default: return ["compatible-model", "test-compatible"]
            }
        }
    }

    private static func waitForUI(_ message: String, _ ready: () -> Bool) {
        let limit = Date().addingTimeInterval(4)
        while !ready() && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        precondition(ready(), message)
    }

    private static func edit(_ field: NSTextField, _ value: String) {
        field.stringValue = value
        field.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: field))
    }

    private static func checkSuggestionMigration() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("legacy.sqlite3")
        var db: OpaquePointer?
        precondition(sqlite3_open(url.path, &db) == SQLITE_OK)
        precondition(sqlite3_exec(db, """
            CREATE TABLE app_input_rules(bundle_id TEXT PRIMARY KEY COLLATE NOCASE,name TEXT NOT NULL,mode TEXT NOT NULL,
                                         prediction_disabled INTEGER NOT NULL DEFAULT 0);
            INSERT INTO app_input_rules VALUES('example.legacy','旧应用','english',1);
            CREATE TABLE pinyin_preferences(name TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO pinyin_preferences VALUES('prediction_count','7');
            CREATE TRIGGER pinyin_preferences_revision_v1_INSERT AFTER INSERT ON pinyin_preferences
            WHEN NEW.name='prediction_count' BEGIN UPDATE pinyin_cache_versions SET settings=settings+1; END;
            CREATE TRIGGER pinyin_preferences_revision_v1_UPDATE AFTER UPDATE ON pinyin_preferences
            WHEN NEW.name='prediction_count' BEGIN UPDATE pinyin_cache_versions SET settings=settings+1; END;
            """, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(db)
        let store = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        let rules = try store.appRules()
        precondition(rules == [AppInputRule(bundleID: "example.legacy", name: "旧应用", mode: .english)])
        let initial = try store.candidateSettings()
        precondition(!initial.predictionEnabled, "旧配置未保存全局预测偏好时应默认关闭")
        precondition(initial.inlinePredictionEnabled && initial.predictionCount == 7)
        let writer = try PinyinLexicon(url: url, domainDatabaseURL: nil)
        for enabled in [false, true] {
            try writer.setInlinePredictionEnabled(enabled)
            var expected = initial
            expected.inlinePredictionEnabled = enabled
            let updated = try store.candidateSettings()
            precondition(updated == expected, "旧库行内预测开关应跨连接生效并保留其它设置")
        }
        precondition(initial.followupCorrectionEnabled, "旧配置未保存后文纠错偏好时应默认开启")
        for invalid in [0, 21] {
            do { try store.setPredictionCount(invalid); preconditionFailure("越界预测数量被保存") }
            catch is PinyinDataError {}
        }
        var data = try JSONSerialization.jsonObject(with: JSONEncoder().encode(AIConfiguration())) as! [String: Any]
        data.removeValue(forKey: "savedSentenceMode")
        for (manual, automatic) in [(true, false), (false, true), (true, true), (false, false)] {
            data["manualEnabled"] = manual
            data["automaticEnabled"] = automatic
            let old = try JSONDecoder().decode(AIConfiguration.self, from: JSONSerialization.data(withJSONObject: data))
            precondition(old.sentenceMode == (manual || automatic ? .cloudOnly : .off))
            precondition(old.manualEnabled == manual && old.automaticEnabled == automatic)
        }
        let cloud = AISettings(databaseURL: directory.appendingPathComponent("cloud.sqlite3"))
        let original = try cloud.configuration()
        precondition(original.sentenceMode == .localFirst)
        var automatic = original
        automatic.manualEnabled = false
        automatic.automaticEnabled = true
        for mode in [SentenceMode.cloudOnly, .cloudFirst] {
            automatic.sentenceMode = mode
            do {
                try cloud.save(automatic, replacing: original, keys: [:])
                preconditionFailure("未选择模型时不应开启「\(mode.title)」的自动建议")
            } catch let error as AIError {
                precondition(error.localizedDescription.contains("选择模型"))
            }
        }
        automatic.sentenceMode = .cloudFirst
        automatic.compatible.model = "test-model"
        automatic.minimumLength = 6
        automatic.delay = 0.8
        try cloud.save(automatic, replacing: original, keys: [:])
        let reloaded = try AISettings(databaseURL: cloud.databaseURL).configuration()
        precondition(reloaded == automatic && reloaded.sentenceMode.allowsLocal && reloaded.sentenceMode.allowsCloud)
    }

    private static func checkSuggestionControls(in root: NSView, aiView: NSView, store: PinyinLexicon) throws {
        let buttons = views(root).compactMap { $0 as? NSButton }
        func menu(_ label: String) -> NSPopUpButton {
            buttons.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == label }!
        }
        func choose(_ popup: NSPopUpButton, _ title: String) {
            popup.selectItem(withTitle: title)
            precondition(popup.sendAction(popup.action, to: popup.target))
        }
        let sentence = menu("整句建议")
        func visibleCount() -> NSPopUpButton? {
            root.layoutSubtreeIfNeeded()
            return views(root).compactMap { $0 as? NSPopUpButton }.first {
                $0.accessibilityLabel() == "预测数量" && !$0.isHiddenOrHasHiddenAncestor
            }
        }
        let correction = buttons.first { $0.title == "智能纠错" }!
        let followup = buttons.first { $0.title == "后文纠错" }!
        let prediction = buttons.first { $0.title == "上屏预测" }!
        let inline = buttons.first { $0.title == "悬浮补全" }!
        let continuous = buttons.first { $0.title == "连续预测" }!
        for control in [sentence, correction, followup, prediction, inline] {
            let rect = control.convert(control.bounds, to: root)
            precondition(!rect.isEmpty && root.visibleRect.contains(rect))
        }
        precondition(sentence.isEnabled && correction.isEnabled && prediction.isEnabled && prediction.state == .off)
        precondition(visibleCount() == nil && !continuous.isEnabled && continuous.state == .on)
        precondition(!inline.isEnabled && inline.state == .on)
        precondition(sentence.itemTitles == ["关闭", "仅本机", "仅云端", "本机优先", "云端优先"] && sentence.titleOfSelectedItem == "本机优先")
        let cloud = views(aiView).compactMap { $0 as? NSButton }
        let manual = cloud.first { $0.title == "允许通过「直接转换」手势请求 AI 候选" }!
        let automatic = cloud.first { $0.title == "达到字数门槛时自动触发 AI 联想" }!
        let fields = views(aiView).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        let threshold = fields.first { $0.accessibilityLabel() == "自动建议的起点" }!
        let delay = fields.first { $0.accessibilityLabel() == "停顿多久再刷新" }!
        for mode in SentenceMode.allCases {
            choose(sentence, mode.title)
            precondition(followup.isEnabled && followup.state == .on)
            let saved = try AISettings(databaseURL: AISettings.shared.databaseURL).configuration()
            precondition(saved.sentenceMode == mode && saved.manualEnabled && !saved.automaticEnabled)
            let automaticCloud = mode == .cloudOnly || mode == .cloudFirst
            precondition(manual.isEnabled == (automaticCloud || mode == .localFirst))
            precondition(automatic.isEnabled == automaticCloud && threshold.isEnabled == automaticCloud && delay.isEnabled == automaticCloud)
        }
        choose(sentence, SentenceMode.localFirst.title)
        let initial = try store.candidateSettings()
        precondition(initial.offlineCorrectionEnabled && !initial.predictionEnabled && initial.continuousPredictionEnabled)
        precondition(initial.followupCorrectionEnabled)
        followup.performClick(nil)
        var expected = initial
        expected.followupCorrectionEnabled = false
        let withoutFollowup = try store.candidateSettings()
        precondition(withoutFollowup == expected && initial.matchesConversionSettings(withoutFollowup))
        let clearHabits = buttons.first { $0.accessibilityLabel() == "清除预测习惯" }!
        try store.recordPredictionHabit(after: "请", next: "查收", weight: 2)
        prediction.performClick(nil)
        precondition(prediction.state == .on && inline.isEnabled && visibleCount() == nil && continuous.isHiddenOrHasHiddenAncestor)
        precondition(views(root).compactMap { $0 as? NSTextField }.contains {
            !$0.isHiddenOrHasHiddenAncestor && $0.stringValue.contains("Shift + Tab") && $0.stringValue.contains("Esc")
        })
        precondition(!views(root).compactMap { $0 as? NSTextField }.contains {
            !$0.isHiddenOrHasHiddenAncestor && ($0.stringValue == "预测数量" || $0.stringValue.contains("展开预测栏"))
        })
        inline.performClick(nil)
        precondition(!continuous.isHiddenOrHasHiddenAncestor && continuous.isEnabled)
        guard let count = visibleCount() else { preconditionFailure("关闭行内预测后没有恢复预测数量") }
        precondition(count.isEnabled && root.visibleRect.contains(count.convert(count.bounds, to: root)))
        precondition(initial.predictionCount == 3 && count.selectedTag() == 3)
        precondition(PinyinCandidateSettings.predictionCounts == 1...20)
        precondition(count.itemTitles == PinyinCandidateSettings.predictionCounts.map { String($0) })
        precondition(clearHabits.isEnabled && clearHabits.title == "清除 1 条…", "预测习惯按钮未显示条数：\(clearHabits.title)")
        let window = root.window!
        clearHabits.performClick(nil)
        guard let sheet = window.attachedSheet else { preconditionFailure("点击清除预测习惯后没有弹出确认") }
        let confirm = views(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "清除" }!
        confirm.performClick(nil)
        let deadline = Date().addingTimeInterval(2)
        var remaining = try store.predictionHabitCount()
        while (remaining > 0 || window.attachedSheet != nil) && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            remaining = try store.predictionHabitCount()
        }
        precondition(remaining == 0 && window.attachedSheet == nil, "确认后未清除预测习惯")
        precondition(!clearHabits.isEnabled && clearHabits.title == "清除…")
        choose(count, "20")
        inline.performClick(nil)
        precondition(visibleCount() == nil)
        let maximum = try store.candidateSettings()
        precondition(maximum.predictionEnabled && maximum.predictionCount == 20 && maximum.pageSize == initial.pageSize)
        inline.performClick(nil)
        precondition(visibleCount()?.selectedTag() == 20)
        correction.performClick(nil)
        let corrected = try store.candidateSettings()
        precondition(!corrected.offlineCorrectionEnabled && corrected.pinyinCorrectionHintEnabled && corrected.neuralRerankEnabled)
        precondition(!corrected.followupCorrectionEnabled && followup.isEnabled && followup.state == .off)
        followup.performClick(nil)
        let withFollowup = try store.candidateSettings()
        precondition(withFollowup.followupCorrectionEnabled && !withFollowup.offlineCorrectionEnabled && withFollowup.predictionEnabled)
        precondition(!initial.matchesConversionSettings(corrected))
        correction.performClick(nil)
        choose(count, "1")
        continuous.performClick(nil)
        prediction.performClick(nil)
        let disabled = try store.candidateSettings()
        precondition(!disabled.predictionEnabled && !disabled.inlinePredictionEnabled && !disabled.continuousPredictionEnabled)
        precondition(disabled.predictionCount == 1 && initial.matchesConversionSettings(disabled))
        precondition(!inline.isEnabled && !count.isEnabled && !continuous.isEnabled)
        prediction.performClick(nil)
        precondition(count.isEnabled && continuous.isEnabled && continuous.state == .off)
        precondition(inline.isEnabled && inline.state == .off)
        choose(count, "3")
        continuous.performClick(nil)
        inline.performClick(nil)
        prediction.performClick(nil)
        precondition(!count.isEnabled && !continuous.isEnabled)
        let restored = try store.candidateSettings()
        precondition(initial == restored)
    }

    static func checkWindow(resources: URL) throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        try checkSuggestionMigration()
        let catalog = resources.appendingPathComponent("domain-lexicons.sqlite3")
        let lexicon = try PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: catalog)
        let domains = lexicon.availableDomains
        precondition(domains.count > 1, "测试资源须包含多个专业词库")
        let disabledDomain = domains.first { $0.rawValue == "finance" } ?? domains[domains.count / 2]
        let initial = try lexicon.candidateSettings()
        precondition(initial == PinyinCandidateSettings())
        var connection: OpaquePointer?
        precondition(sqlite3_open(PinyinLexicon.settingsURL.path, &connection) == SQLITE_OK)
        let unknown = "INSERT INTO pinyin_preferences(name,value) VALUES('system_dictionary','future-dictionary')"
        precondition(sqlite3_exec(connection, unknown, nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)
        let fallback = try lexicon.selectedDictionary()
        precondition(fallback == .wanxiang)
        try lexicon.setFuzzy("z/zh", enabled: true)
        try lexicon.setFuzzy("s/sh", enabled: true)
        let imported = try lexicon.preview("星桥\txing qiao", syllables: ["xing", "qiao"])
        _ = try lexicon.save(imported)
        let controller = InputController(server: nil, delegate: nil, client: nil)!
        let menu = controller.menu()!
        precondition(menu.items.count == 7 && menu.items[0].title == "设置…" && menu.items[0].isEnabled,
                     "系统菜单的设置入口数量或标题不符")
        precondition(menu.items[1].title == InputController.versionMenuTitle() &&
                     menu.items[1].title.hasPrefix("版本 ") && !menu.items[1].isEnabled,
                     "系统菜单「设置…」下方应实时显示不可点击的版本号")
        let privacy = menu.items[3]
        precondition(privacy.title == "临时隐私模式" && privacy.state == .off && privacy.action != nil)
        precondition(menu.items[4].title == "输入模式自检…" && menu.items[4].action != nil)
        let sample = menu.items[5], diagnostics = menu.items[6]
        precondition(sample.title == "开启性能采样" && diagnostics.title == "查看性能诊断…")
        precondition(!InputPerformance.enabled && InputPerformance.start() == nil)
        let secureInput = IsSecureEventInputEnabled()
        _ = controller.perform(sample.action!, with: sample)
        precondition(InputPerformance.enabled == !secureInput)
        let old = InputPerformance.start()
        precondition((old == nil) == secureInput)
        InputPerformance.end(old, .key)
        _ = controller.perform(diagnostics.action!, with: diagnostics)
        let perf = app.windows.first { $0.title == "AIME 性能诊断" && $0.isVisible }!
        let summary = perf.contentView!.subviews.compactMap { $0 as? NSTextField }.first!
        let expected = secureInput ? "安全输入期间暂停性能诊断" : "IMK 同步处理   1 次"
        precondition(summary.stringValue.contains(expected) && !perf.isKeyWindow)
        var ring = InputPerformance.Samples()
        for i in 0...1000 { ring.add(i == 0 ? 100_000_000 : UInt64(i * 1000)) }
        let totals = ring.summary!
        precondition(totals.n == 1000 && totals.median == 0.5 && totals.p95 == 0.95 && totals.slow == 0)
        _ = controller.perform(sample.action!, with: sample)
        precondition(!InputPerformance.enabled)
        _ = controller.perform(sample.action!, with: sample)
        InputPerformance.end(old, .key)
        precondition(!InputPerformance.snapshot().contains("IMK 同步处理"))
        DictationHistory.shared.add("历史示例")
        _ = controller.perform(privacy.action!, with: privacy)
        let hidden = controller.menu()!
        precondition(hidden.items[3].state == .on && hidden.items.count == 7 && !InputPerformance.enabled)
        _ = controller.perform(hidden.items[4].action!, with: hidden.items[4])
        let report = app.windows.first { $0.title == "AIME 输入模式自检" && $0.isVisible }!
        let status = report.contentView!.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(!report.isKeyWindow && status.frame.height > 80 && status.stringValue.contains("辅助功能")
                     && status.stringValue.contains("解锁恢复") && status.stringValue.contains("临时隐私模式　已开启"))
        _ = controller.perform(privacy.action!, with: privacy)
        precondition(!report.isVisible, "切换隐私模式时应关闭旧的自检快照")
        let restored = controller.menu()!
        precondition(restored.items[3].state == .off && restored.items.last?.title == "历史示例")
        let item = menu.items[0]
        _ = SettingsWindow.shared
        let window = app.windows.first { $0.title == "AIME 设置" }!
        let tabs = views(window.contentView!).compactMap { $0 as? NSTabView }.first!
        precondition(!tabs.bounds.isEmpty && tabs.selectedTabViewItem?.view?.bounds.size == tabs.contentRect.size,
                     "首次显示前，首页应已获得标签容器的实际尺寸")
        _ = controller.perform(item.action!, with: item)

        func settingsWindows() -> [NSWindow] {
            app.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) }
        }
        defer { window.close() }
        precondition(!window.styleMask.contains(.resizable), "设置窗口应禁止变更大小")
        precondition(window.standardWindowButton(.zoomButton)?.isEnabled == false, "设置窗口应禁止最大化")
        precondition(window.collectionBehavior.contains(.fullScreenNone), "设置窗口应禁止全屏最大化")
        func checkSingleWindow() {
            precondition(settingsWindows().count == 1 && settingsWindows().first === window,
                         "设置入口打开了另一个窗口")
        }
        precondition(window.title == "AIME 设置")
        func checkFirstClick() {
            let controls = views(window.contentView!)
            let search = controls.compactMap { $0 as? NSSearchField }.first { $0.accessibilityLabel() == "搜索设置" }!
            precondition(search.currentEditor() != nil && window.firstResponder === search.currentEditor(),
                         "打开设置后应直接建立搜索框焦点")
            for title in ["快捷键", "通用"] {
                let button = controls.compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == "sidebar." + title }!
                click(button, at: NSPoint(x: button.bounds.midX, y: button.bounds.midY))
                precondition(tabs.selectedTabViewItem?.label == title && search.currentEditor() == nil,
                             "未点搜索框时，侧栏第一次点击应能切换到\(title)")
            }
        }
        checkFirstClick()
        SettingsWindow.shared.show()
        checkSingleWindow()
        precondition(tabs.tabViewItems.map(\.label) == ["通用", "拼音", "词库", "按应用设置", "终端", "快捷键", "AI 服务", "AI 功能", "语音输入", "MCP 接入", "使用统计"])
        precondition(window.toolbar == nil && window.contentLayoutRect.width >= 960, "设置窗口应改用侧边栏并放大")

        try checkSettingsNavigation(window, tabs: tabs)
        let oldButtons = ["AI 服务…", "拼音与词库…", "快捷键设置…"]
        let fixedFrame = window.frame
        for item in tabs.tabViewItems {
            tabs.selectTabViewItem(item)
            window.contentView?.layoutSubtreeIfNeeded()
            checkSingleWindow()
            let page = views(item.view!)
            precondition(SettingsWindow.shared.selectedSidebarTitle == item.label, "侧边栏未跟随选中页：\(item.label)")
            precondition(window.frame.size == fixedFrame.size, "设置页「\(item.label)」内容过高，撑大了窗口：\(window.frame.size)")
            for scroll in item.view!.subviews.compactMap({ $0 as? NSScrollView }) {
                let document = scroll.documentView?.bounds.height ?? 0
                precondition(document <= scroll.contentView.bounds.height + 1,
                             "设置页「\(item.label)」需要滚动：内容 \(document)，可见 \(scroll.contentView.bounds.height)")
            }
            for group in page.compactMap({ $0 as? NSBox }).filter({ $0.boxType == .custom }) {
                for row in group.contentView?.subviews.compactMap({ $0 as? NSStackView }).first?.arrangedSubviews ?? [] {
                    precondition(group.bounds.contains(row.convert(row.bounds, to: group)), "设置分组没有容纳控件：\(item.label)")
                }
            }
            let buttons = page.compactMap { $0 as? NSButton }
            precondition(!buttons.contains { oldButtons.contains($0.title) }, "设置页仍有跳转到其他设置窗口的按钮")
            switch item.label {
            case "通用":
                checkCandidateTheme(page)
                let realToggle = buttons.first { $0.title == "登录后自动选用 AIME" }!
                precondition(!realToggle.isEnabled, "测试可执行文件不应提供真实登录项注册")
                precondition(page.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("辅助功能") || $0.stringValue.contains("已授权") || $0.stringValue.contains("未授权") })
                precondition(!buttons.contains { $0.title.contains("括号") }, "设置页不应再有括号自动补全开关")
                let fontHelp = buttons.first { $0.title == "生僻字字体…" }!
                let size = buttons.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "每页候选数" }!
                fontHelp.performClick(nil)
                let sheet = window.attachedSheet!
                let sheetControls = views(sheet.contentView!)
                precondition(sheetControls.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("BabelStone Han") })
                let close = sheetControls.compactMap { $0 as? NSButton }.first { $0.title == "关闭" }!
                close.performClick(nil)
                checkFontInstallHelp()
                precondition(size.itemTitles == (1...9).map(String.init) && size.selectedTag() == 5)
                for count in [1, 9, 5] {
                    size.selectItem(withTag: count)
                    precondition(size.sendAction(size.action, to: size.target))
                    let saved = try lexicon.candidatePageSize()
                    precondition(saved == count)
                    window.contentView?.layoutSubtreeIfNeeded()
                    let preview = page.compactMap { $0 as? SettingsCandidatePreview }.first!
                    let samples = preview.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
                    precondition(samples.count == count && preview.bounds.height == 42)
                    precondition(samples.allSatisfy { preview.bounds.contains($0.frame) }, "预览中的候选词被截断")
                    let last = samples.last!
                    let point = last.convert(NSPoint(x: last.bounds.midX, y: last.bounds.midY), to: nil)
                    let event = NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [],
                                                   timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                                   eventNumber: 1, clickCount: 0, pressure: 0)!
                    preview.mouseMoved(with: event)
                    precondition(last.isAccessibilitySelected())
                    preview.mouseExited(with: event)
                    precondition(samples[0].isAccessibilitySelected())
                }
            case "拼音":
                let aiView = tabs.tabViewItems.first { $0.label == "AI 服务" }!.view!
                try checkSuggestionControls(in: item.view!, aiView: aiView, store: lexicon)
                let groups = ["z/zh", "c/ch", "s/sh", "n/l", "f/h", "f/hu", "an/ang", "en/eng", "in/ing", "ian/iang", "uan/uang"]
                precondition(PinyinLexicon.groups == groups)
                let root = item.view!
                let naturalRank = buttons.first { $0.title == "允许高频模糊词置顶" }!
                let neuralRerank = buttons.first { $0.title == "上下文神经重排" }!
                let correctionHint = buttons.first { $0.title == "拼错时提示正确拼音" }!
                let scheme = buttons.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "输入方案" }!
                for control in [scheme as NSView, correctionHint, neuralRerank, naturalRank] {
                    let rect = control.convert(control.bounds, to: root)
                    precondition(rect.width > 0 && rect.height > 0 && root.visibleRect.contains(rect), "拼音设置不可见")
                }
                precondition(correctionHint.isEnabled && correctionHint.state == .on)
                for expected in [false, true] {
                    correctionHint.performClick(nil)
                    let saved = try lexicon.candidateSettings()
                    precondition(saved.pinyinCorrectionHintEnabled == expected)
                }
                precondition(neuralRerank.isEnabled && neuralRerank.state == .on)
                for expected in [false, true] {
                    neuralRerank.performClick(nil)
                    let saved = try lexicon.candidateSettings()
                    precondition(saved.neuralRerankEnabled == expected)
                }
                precondition(naturalRank.isEnabled && naturalRank.state == .off)
                for expected in [true, false] {
                    naturalRank.performClick(nil)
                    let saved = try lexicon.candidateSettings()
                    precondition(saved.fuzzyNaturalRank == expected)
                }
                for (index, group) in groups.enumerated() {
                    let box = buttons.first { $0.title == group }!
                    let rect = box.convert(box.bounds, to: root)
                    precondition(box.isEnabled && rect.width > 0 && rect.height > 0 && root.visibleRect.contains(rect),
                                 "模糊音选项不可见：\(group)")
                    precondition(box.state == ([0, 2].contains(index) ? .on : .off), "旧开关或新组默认值有误")
                    box.performClick(nil)
                    let mask = try lexicon.fuzzyMask()
                    precondition(((mask >> index) & 1 == 1) == (box.state == .on), "设置未存入对应音组")
                }
            case "词库":
                let fuzzyMask = try lexicon.fuzzyMask()
                let emoji = buttons.first { $0.title == "Emoji 词库" }!
                precondition(emoji.isEnabled && emoji.state == .off)
                for expected in [true, false] {
                    emoji.performClick(nil)
                    let saved = try lexicon.candidateSettings()
                    precondition(saved.emojiEnabled == expected)
                }
                precondition(buttons.contains { $0.title.contains("导入") && $0.isEnabled })
                let root = item.view!
                let menus = buttons.compactMap { $0 as? NSPopUpButton }
                let chooser = menus.first { $0.accessibilityLabel() == "系统词库" }!
                let learningCount = page.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == "自动收词所需上屏次数" }!
                let importer = buttons.first { $0.title.contains("导入") }!
                let manager = buttons.first { $0.title == "管理词库…" }!
                for control in [chooser as NSView, emoji, manager, importer, learningCount] {
                    let rect = control.convert(control.bounds, to: root)
                    precondition(rect.width > 0 && rect.height > 0 && root.visibleRect.contains(rect), "词库设置不可见")
                }
                precondition(chooser.itemTitles == ["万象拼音（中英文词库）"] && chooser.indexOfSelectedItem == 0)
                let boxes = domains.map { domain in buttons.first { $0.identifier?.rawValue == "domain." + domain.rawValue }! }
                var enabledDomains: Set<PinyinDomain> = []
                for (domain, box) in zip(domains, boxes) {
                    let rect = box.convert(box.bounds, to: root)
                    precondition(box.state == .off && box.isEnabled && box.title == domain.title &&
                                 rect.width > 0 && rect.height > 0 && root.visibleRect.contains(rect),
                                 "专业词库「\(domain.title)」未在页面中完整显示")
                    box.performClick(nil)
                    enabledDomains.insert(domain)
                    let saved = try lexicon.candidateSettings()
                    precondition(saved == PinyinCandidateSettings(dictionary: .wanxiang, fuzzyMask: fuzzyMask, domains: enabledDomains))
                }
                precondition(page.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "已启用 \(domains.count) 个" },
                             "专业词库未显示已启用数量")
                let disabledBox = boxes[domains.firstIndex(of: disabledDomain)!]
                disabledBox.performClick(nil)
                enabledDomains.remove(disabledDomain)
                chooser.selectItem(withTitle: PinyinDictionary.wanxiang.title)
                precondition(chooser.sendAction(chooser.action, to: chooser.target))
                let afterChoose = try lexicon.candidateSettings()
                precondition(afterChoose == PinyinCandidateSettings(dictionary: .wanxiang, fuzzyMask: fuzzyMask, domains: enabledDomains),
                             "选择系统词库后专业词库或模糊音设置有误")
                let reopened = try PinyinLexicon(url: PinyinLexicon.settingsURL, domainDatabaseURL: catalog)
                precondition(learningCount.stringValue == "3" && learningCount.isEditable)
                for input in ["6", "0"] {
                    learningCount.stringValue = input
                    precondition(learningCount.sendAction(learningCount.action, to: learningCount.target))
                    let saved = try reopened.learningThreshold()
                    precondition(saved == 6 && learningCount.stringValue == "6")
                }
                let groupCount = PinyinLexicon.groups.count
                let settings = try reopened.candidateSettings()
                let words = try reopened.words(for: "xingqiao", limit: 10)
                precondition(settings.dictionary == .wanxiang && settings.domains == enabledDomains &&
                             settings.fuzzyMask == ((1 << groupCount) - 1) ^ 5 && words.contains("星桥"))
                try checkPersonalLexiconPane(in: root, openButton: manager, window: window, store: reopened)
            case "语音输入":
                precondition(page.compactMap { $0 as? NSPopUpButton }.contains { $0.accessibilityLabel() == "听写识别来源" })
                precondition(page.compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("按住快捷键") })
            case "按应用设置":
                try checkAppRules(item.view as! AppRulesPane, in: window, store: lexicon)
            case "终端":
                try checkTerminalSettings(item.view as! TerminalSettingsPane, store: lexicon)
            case "MCP 接入":
                let board = NSPasteboard.withUniqueName()
                defer { board.releaseGlobally() }
                let fixture = MCPSettingsPane(frame: NSRect(x: 0, y: 0, width: 720, height: 620),
                                              databaseURL: PinyinLexicon.settingsURL,
                                              domainDatabaseURL: catalog,
                                              executablePath: "/Users/test/Library/Input Methods/AIME.app/Contents/MacOS/AIME",
                                              pasteboard: board)
                fixture.layoutSubtreeIfNeeded()
                let controls = views(fixture)
                let wordCount = try lexicon.personalWords().count
                precondition(controls.compactMap { $0 as? NSTextField }.contains {
                    $0.stringValue.contains("个人词库 \(wordCount) 条")
                }, "MCP 状态只应统计已收录的个人词条")
                let picker = controls.compactMap { $0 as? NSSegmentedControl }.first!
                precondition(picker.segmentCount == 4 && picker.label(forSegment: 0) == "Claude Code" &&
                             picker.label(forSegment: 1) == "Codex")
                let copyCLI = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "复制客户端注册命令" }!
                let copyConfig = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "复制客户端配置文件内容" }!
                let copyPrompt = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "复制词库生成示例提示词" }!
                let health = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "自检 MCP 服务" }!
                copyCLI.performClick(nil)
                precondition(board.string(forType: .string)?.contains("claude mcp add aime") == true)
                copyConfig.performClick(nil)
                precondition(board.string(forType: .string)?.contains("\"mcpServers\"") == true)
                fixture.selectClient(.codex)
                copyCLI.performClick(nil)
                precondition(board.string(forType: .string)?.contains("codex mcp add aime --env CODEX_MCP_PROTOCOL_VERSION=2026-07-28 -- ") == true)
                copyConfig.performClick(nil)
                precondition(board.string(forType: .string)?.contains("[mcp_servers.aime]") == true)
                precondition(board.string(forType: .string)?.contains(#"cwd = "/""#) == true)
                precondition(board.string(forType: .string)?.contains(#"env = { CODEX_MCP_PROTOCOL_VERSION = "2026-07-28" }"#) == true)
                fixture.selectClient(.cursor)
                copyConfig.performClick(nil)
                precondition(board.string(forType: .string)?.contains("--mcp") == true)
                copyPrompt.performClick(nil)
                precondition(board.string(forType: .string)?.contains("暗黑破坏神4") == true)
                health.performClick(nil)
                precondition(controls.compactMap { $0 as? NSTextField }.contains {
                    $0.stringValue.contains("MCP 自检通过（协议 2026-07-28，已就绪 6 个工具）")
                })
            case "使用统计":
                let table = page.compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "每日使用统计" }!
                precondition(table.numberOfRows >= 1 && table.tableColumns.map(\.title) == [
                    "本地日期", "输入字数", "AI 请求", "输入 token", "输出 token", "总 token", "费用"
                ])
                let stats = UsageStatistics(databaseURL: PinyinLexicon.settingsURL)
                let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
                stats.recordRequest(input: 20, output: 4, total: nil, cachedInput: 5, estimatedCNY: 0.00012)
                stats.recordLocalHit()
                stats.recordRequest(input: 10, output: 2, total: nil, at: yesterday)
                let refresh = buttons.first { $0.title == "刷新" }!
                refresh.performClick(nil)
                let newest = try stats.days()[0]
                precondition(newest.inputTokens >= 20 && newest.outputTokens >= 4 && newest.totalTokens >= 24)
                let usage = item.view as! UsageStatisticsPane
                let overview = page.compactMap { $0 as? NSStackView }.first {
                    $0.arrangedSubviews.count == 4 && $0.arrangedSubviews.allSatisfy { $0 is SettingsTintedTile }
                }!
                func checkOverviewHeight() {
                    window.contentView?.layoutSubtreeIfNeeded()
                    let first = overview.arrangedSubviews[0].frame
                    precondition(first.height > 0 && overview.arrangedSubviews.allSatisfy {
                        $0.frame.minY == first.minY && $0.frame.maxY == first.maxY
                    }, "使用概览的四张卡片应上下对齐")
                }
                checkOverviewHeight()
                let cells = table.tableColumns.map { column in
                    (usage.tableView(table, viewFor: column, row: 0) as! NSTextField).stringValue
                }
                precondition(cells == ["今天 " + newest.day, String(newest.characters), String(newest.requests),
                                       newest.tokenText(newest.inputTokens, missing: newest.missingInput),
                                       newest.tokenText(newest.outputTokens, missing: newest.missingOutput),
                                       newest.tokenText(newest.totalTokens, missing: newest.missingTotal),
                                       newest.costText])
                func metric(_ label: String) -> NSTextField {
                    page.compactMap { $0 as? NSTextField }.first { $0.accessibilityLabel() == label }!
                }
                let localRate = metric("本地缓存命中率"), serverRate = metric("服务端缓存命中率"), cost = metric("费用")
                window.contentView?.layoutSubtreeIfNeeded()
                precondition(table.rect(ofColumn: table.numberOfColumns - 1).maxX <= table.visibleRect.maxX,
                             "默认窗口需要横向滚动才能看完全日统计")
                precondition(table.selectedRow == 0 && localRate.stringValue == newest.localCacheText &&
                             serverRate.stringValue == newest.serverCacheText && cost.stringValue == newest.costText)
                precondition(localRate.toolTip?.contains("本地复用 1 次") == true &&
                             serverRate.toolTip?.contains("5 个输入 token 命中缓存") == true)
                for field in [localRate, serverRate, cost] {
                    let rect = field.convert(field.bounds, to: usage)
                    precondition(rect.width > 0 && rect.height > 0 && usage.bounds.contains(rect), "默认窗口未显示缓存或费用")
                }
                table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                precondition(serverRate.stringValue == "未知" && cost.stringValue == "未知")
                stats.recordRequest(input: 8, output: 1, total: nil, cachedInput: 8, estimatedUSD: 0.003, at: yesterday)
                stats.recordRequest(input: 4, output: 1, total: 5, estimatedCNY: 0.002, at: yesterday)
                refresh.performClick(nil)
                checkOverviewHeight()
                let amount = views(overview).compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("¥") }!
                precondition(amount.stringValue.contains("\n$") && amount.bounds.height >= amount.intrinsicContentSize.height,
                             "概览卡片等高时，两种币种的累计费用都应完整显示")
                let historical = try stats.days()[1]
                precondition(table.selectedRow == 1 && serverRate.stringValue == historical.serverCacheText &&
                             cost.stringValue == historical.costText && cost.stringValue.contains("$"))
                // Two currencies on one day are shown on separate lines, in a taller row.
                precondition(historical.costText.contains("\n") && !historical.costText.contains("+")
                             && usage.tableView(table, heightOfRow: 1) > table.rowHeight, "多币种费用未分行显示")
                let selectedCell = table.view(atColumn: 0, row: 1, makeIfNecessary: true)!
                usage.reload()
                precondition(table.selectedRow == 1 && table.view(atColumn: 0, row: 1, makeIfNecessary: false) === selectedCell,
                             "没有新增统计时应保留当前日期和已显示的单元格")
                let dayDetails = buttons.first { $0.accessibilityLabel() == "查看当天使用详情" }!
                dayDetails.performClick(nil)
                let detailText = views(usage.lastPopover!.contentViewController!.view).compactMap { ($0 as? NSTextField)?.stringValue }
                precondition(detailText.contains { $0.hasPrefix("¥") } && detailText.contains { $0.hasPrefix("$") },
                             "当天详情未分币种列出费用：\(detailText)")
                usage.lastPopover?.close()
                let helpButton = buttons.first { $0.accessibilityLabel() == "查看统计说明" }!
                helpButton.performClick(nil)
                precondition(views(usage.lastPopover!.contentViewController!.view).compactMap { $0 as? NSTextField }
                    .contains { $0.stringValue.contains("≥") }, "统计说明未解释「≥」")
                usage.lastPopover?.close()
                let exportBtn = buttons.first { $0.accessibilityLabel() == "导出使用统计图片" }!
                precondition(exportBtn.isEnabled)
                let snapshot = usage.snapshotPNGData(scale: 1.0)
                precondition(snapshot != nil && snapshot!.prefix(4).elementsEqual([0x89, 0x50, 0x4E, 0x47]),
                             "使用统计导出图不是有效的 PNG 数据")
            case "快捷键":
                precondition(page.compactMap { $0 as? NSTextField }.contains { $0.stringValue == "中英文切换" })
                let labels = page.compactMap { ($0 as? NSTextField)?.stringValue }
                for obsolete in ["开始普通话听写", "结束录音", "确认听写文字", "取消听写", "打开 AI 动作菜单", "AI 动作"] {
                    precondition(!labels.contains(obsolete), "已废弃文案不应再出现：\(obsolete)")
                }
                precondition(labels.contains("接受 AI 建议"), "接受 AI 建议应保留在输入与候选分组中")
                let popups = page.compactMap { $0 as? NSPopUpButton }
                let convertType1 = popups.first { $0.accessibilityLabel() == "直接转换／换词第 1 条触发手势" }!
                let menuType1 = popups.first { $0.accessibilityLabel() == "动作菜单第 1 条触发手势" }!
                let menuType2 = popups.first { $0.accessibilityLabel() == "动作菜单第 2 条触发手势" }!
                let completionTypes = popups.filter { $0.accessibilityLabel()?.hasPrefix("联想补全第") == true }
                precondition(completionTypes.count == 2 && completionTypes.allSatisfy {
                    $0.itemTitles == ["单按", "双按"] && $0.isEnabled
                })
                let dictateType1 = popups.first { $0.accessibilityLabel() == "听写第 1 条触发手势" }!
                let dictateType2 = popups.first { $0.accessibilityLabel() == "听写第 2 条触发手势" }!
                precondition(convertType1.itemTitles == ["单按", "双按"] && convertType1.isEnabled)
                precondition(menuType1.itemTitles == ["单按", "双按"] && menuType1.isEnabled)
                precondition(menuType2.itemTitles == ["单按", "双按"] && menuType2.isEnabled)
                precondition(dictateType1.itemTitles == ["长按"] && !dictateType1.isEnabled)
                precondition(dictateType2.itemTitles == ["长按"] && !dictateType2.isEnabled)

                let dictate = buttons.first { $0.accessibilityLabel() == "更改听写第 1 条手势键位" }!
                let clear = buttons.first { $0.accessibilityLabel() == "清除听写第 1 条手势绑定" }!
                let useGlobe = buttons.first { $0.title == "使用地球键" }!
                func press(_ type: NSEvent.EventType, _ code: Int, _ flags: NSEvent.ModifierFlags) {
                    let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: 0,
                                                windowNumber: window.windowNumber, context: nil, characters: "",
                                                charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
                    window.sendEvent(event)
                }
                let primary = buttons.first { $0.accessibilityLabel() == "更改联想补全第 1 条手势键位" }!
                let secondary = buttons.first { $0.accessibilityLabel() == "更改联想补全第 2 条手势键位" }!
                precondition(primary.title == "⇧Tab" && secondary.title == "未绑定")
                secondary.performClick(nil)
                press(.flagsChanged, kVK_Shift, .shift)
                precondition(secondary.title == "取消录入")
                press(.keyDown, kVK_F17, .shift)
                press(.flagsChanged, kVK_Shift, [])
                precondition(ShortcutSettings.shared.gesture(for: .completion, slot: 1).key.chord
                             == ShortcutKey(kVK_F17, "F17", modifiers: .shift).chord)
                secondary.performClick(nil)
                press(.flagsChanged, kVK_RightShift, .shift)
                press(.flagsChanged, kVK_RightShift, [])
                precondition(primary.title == "⇧Tab" && secondary.title == "Shift")
                precondition(ShortcutSettings.shared.gesture(for: .completion, slot: 1) == .init(key: .shift, gesture: .double))
                secondary.performClick(nil)
                press(.keyDown, kVK_F17, .control)
                let binding = ShortcutSettings.shared.gesture(for: .completion, slot: 1)
                precondition(binding.gesture == .double && binding.key.chord == ShortcutKey(kVK_F17, "F17", modifiers: .control).chord)
                buttons.first { $0.accessibilityLabel() == "清除联想补全第 2 条手势绑定" }!.performClick(nil)
                precondition(secondary.title == "未绑定" && primary.title == "⇧Tab")
                clear.performClick(nil)
                dictate.performClick(nil)
                press(.flagsChanged, kVK_Function, .function)
                press(.keyDown, kVK_ANSI_A, .function)
                press(.flagsChanged, kVK_Function, [])
                precondition(dictate.title == "取消录入" && ShortcutSettings.shared.gesture(for: .dictate, slot: 0).key == .unbound)
                press(.flagsChanged, kVK_Function, .function)
                precondition(dictate.title == "取消录入")
                press(.flagsChanged, kVK_Function, [])
                precondition(dictate.title == ShortcutKey.globeKey.label && useGlobe.isHidden)
                clear.performClick(nil)
                dictate.performClick(nil)
                precondition(!useGlobe.isHidden)
                useGlobe.performClick(nil)
                precondition(ShortcutSettings.shared.gesture(for: .dictate, slot: 0) == .init(key: .globeKey, gesture: .hold))
                let scroll = page.compactMap { $0 as? NSScrollView }.first!
                let list = scroll.documentView!
                let first = buttons.first { $0.accessibilityLabel() == "更改选取当前候选快捷键" }!
                let removed = ["触发 AI 联想", "收起 AI 联想", "确认润色替换", "取消润色预览", "打开 AI 动作菜单"]
                for title in removed {
                    precondition(!buttons.contains { $0.accessibilityLabel() == "更改\(title)快捷键" })
                }
                let last = buttons.first { $0.accessibilityLabel() == "更改选取第 9 个候选快捷键" }!
                func checkVisible(_ button: NSButton) {
                    let row = button.convert(button.bounds, to: list)
                    precondition(row.height > 0 && scroll.documentVisibleRect.contains(row),
                                 "键位不可见：button=\(row), visible=\(scroll.documentVisibleRect), document=\(list.bounds)")
                }
                for button in buttons where button.accessibilityLabel()?.hasPrefix("更改") == true {
                    checkVisible(button)
                }
                checkVisible(first)
                checkVisible(last)
                let original = last.title
                last.performClick(nil)
                precondition(last.title == "取消录入")
                tabs.selectTabViewItem(withIdentifier: "AI 服务")
                let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                           windowNumber: window.windowNumber, context: nil, characters: "\u{f715}",
                                           charactersIgnoringModifiers: "\u{f715}", isARepeat: false, keyCode: UInt16(kVK_F18))!
                window.sendEvent(key)
                precondition(last.title == original && ShortcutSettings.shared.label(for: .candidate(9)) == original,
                             "切页后快捷键录入仍在处理按键")
            case "AI 功能":
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: folder) }
                let store = AIActionStore(databaseURL: folder.appendingPathComponent("actions.sqlite3"))
                let pane = AIActionsPane(store: store)
                let appView = item.view!
                item.view = pane
                defer { item.view = appView }
                window.contentView?.layoutSubtreeIfNeeded()
                func control(_ id: String) -> NSView? { views(pane).first { $0.identifier?.rawValue == id } }
                let polish = control("action.polish") as! NSButton
                precondition(polish.state == .on && (control("action.custom.0") as! NSButton).state == .off,
                             "默认应开启润色、解释、翻译，自定义功能默认关闭")
                polish.performClick(nil)
                precondition(!store.load().isEnabled(.polish), "关闭润色应立即保存")
                (control("edit.custom.1") as! NSButton).performClick(nil)
                let name = control("customName") as! NSTextField
                let editButton = control("edit.custom.1") as! NSButton
                name.stringValue = "总结"
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: name)
                pane.refresh()
                precondition(control("edit.custom.1") === editButton && (control("action.custom.1") as! NSButton).title == "总结" &&
                             (control("customSlot") as! NSPopUpButton).titleOfSelectedItem == "总结",
                             "修改名称和重复刷新应保留其它控件，即时更新菜单和当前编辑项")
                let prompt = control("customPrompt") as! NSTextView
                window.makeFirstResponder(prompt)
                prompt.insertText("用一句话总结 ", replacementRange: NSRange(location: 0, length: 0))
                (control("insert.文本") as! NSButton).performClick(nil)
                (control("action.custom.1") as! NSButton).performClick(nil)
                (control("up.custom.1") as! NSButton).performClick(nil)
                let saved = store.load()
                precondition(saved.custom[1].prompt == "用一句话总结 {{文本}}" && saved.title(of: .custom(1)) == "总结"
                             && saved.menu == [.explain, .translate, .custom(1)] && saved.entries[3].item == .custom(1),
                             "自定义功能的名称、提示词、开关或顺序未保存：\(saved.menu)")
                precondition((control("customSlot") as! NSPopUpButton).indexOfSelectedItem == 1, "编辑按钮未切换到对应功能")
            case "AI 服务":
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: folder) }
                let settings = AISettings(databaseURL: folder.appendingPathComponent("ai.sqlite3"))
                let original = try settings.configuration()
                var initial = original
                initial.compatible = AIEndpoint(baseURL: "https://old.invalid/v1", model: "retired-model")
                try settings.save(initial, replacing: original, keys: [.compatible: "saved-key"])
                let catalog = TextCatalogFixture()
                let pane = AISettingsPane(settings: settings, fetchModels: catalog.fetch)
                let appView = item.view!
                item.view = pane.view
                defer { pane.setActive(false); item.view = appView }
                pane.refresh()
                pane.setActive(true)
                let speechItem = tabs.tabViewItems.first { $0.label == "语音输入" }!
                let speechView = speechItem.view!
                speechItem.view = pane.dictationView
                defer { speechItem.view = speechView }
                let page = views(pane.view) + views(pane.dictationView)
                let buttons = page.compactMap { $0 as? NSButton }
                let providers = page.compactMap { $0 as? NSTabView }.first!
                let source = page.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "听写识别来源" }!
                precondition(!buttons.contains { $0.title.contains("保存") }, "设置页应统一为自动保存，不应保留独立保存按钮")
                precondition(source.itemTitles == DictationProvider.allCases.map(\.title) && source.titleOfSelectedItem == "Apple 设备端")
                precondition(providers.tabViewItems.map(\.label) == AIProvider.allCases.map(\.title))
                func modelMenu(_ entry: NSTabViewItem) -> NSPopUpButton {
                    views(entry.view!).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "文本模型" }!
                }
                let compatible = providers.tabViewItems[0]
                let model = modelMenu(compatible)
                waitForUI("保存的 Key 没有自动读取模型目录") { model.itemTitles.contains("test-compatible") }
                precondition(catalog.calls.first?.0 == initial.compatible.baseURL && catalog.calls.first?.1 == "saved-key")
                precondition(model.titleOfSelectedItem == "retired-model", "更新目录覆盖了既有模型")
                let connectFields = views(compatible.view!).compactMap { $0 as? NSTextField }
                let address = connectFields.first { $0.placeholderString == "接口基础地址" }!
                let password = connectFields.compactMap { $0 as? NSSecureTextField }.first!
                // Verify Cmd+A / Cmd+C / Cmd+V work in Settings text fields without a main menu.
                let board = NSPasteboard.general
                let priorPasteboard = board.string(forType: .string)
                defer {
                    board.clearContents()
                    if let priorPasteboard { board.setString(priorPasteboard, forType: .string) }
                }
                func cmdKey(_ ch: String, code: UInt16) -> NSEvent {
                    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                     windowNumber: window.windowNumber, context: nil, characters: ch,
                                     charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
                }
                precondition(window.makeFirstResponder(address))
                precondition(window.performKeyEquivalent(with: cmdKey("a", code: UInt16(kVK_ANSI_A))))
                precondition(window.performKeyEquivalent(with: cmdKey("c", code: UInt16(kVK_ANSI_C))))
                precondition(board.string(forType: .string) == initial.compatible.baseURL, "设置输入框 Command+C 复制失败")
                board.clearContents()
                board.setString("https://pasted.invalid/v1", forType: .string)
                precondition(window.performKeyEquivalent(with: cmdKey("a", code: UInt16(kVK_ANSI_A))))
                precondition(window.performKeyEquivalent(with: cmdKey("v", code: UInt16(kVK_ANSI_V))))
                precondition(address.stringValue == "https://pasted.invalid/v1", "设置输入框 Command+V 粘贴失败")
                address.stringValue = initial.compatible.baseURL
                let grid = views(compatible.view!).compactMap { $0 as? NSGridView }.first!
                let rowLabels = (0..<grid.numberOfRows).compactMap { (grid.cell(atColumnIndex: 0, rowIndex: $0).contentView as? NSTextField)?.stringValue }
                precondition(rowLabels == ["接口地址", "API Key", "模型名称"])
                precondition(password.stringValue.isEmpty)
                edit(address, "https://new.invalid/v1")
                RunLoop.current.run(until: Date().addingTimeInterval(0.7))
                precondition(!catalog.calls.contains { $0.0 == address.stringValue }, "换地址后沿用了旧服务的 Key")
                edit(password, "rejected-key")
                waitForUI("鉴权失败没有反馈") {
                    connectFields.contains { $0.stringValue.contains("模拟模型目录鉴权失败") }
                }
                let retry = views(compatible.view!).compactMap { $0 as? NSButton }.first { $0.title == "重试" }!
                precondition(!retry.isHidden && !model.isEnabled)
                retry.performClick(nil)
                waitForUI("重试后未显示模型选择") { model.isEnabled && retry.isHidden }
                edit(password, "slow-key")
                waitForUI("没有为新 Key 发起查询") { catalog.held != nil }
                edit(password, "new-key")
                waitForUI("更新 Key 后没有自动更新目录") {
                    catalog.calls.contains { $0 == (address.stringValue, "new-key") } && model.itemTitles.contains("test-compatible")
                }
                catalog.held!.resume(returning: ["stale-model"])
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
                precondition(!model.itemTitles.contains("stale-model"), "迟到的旧目录覆盖了新目录")
                edit(address, "https://another.invalid/v1")
                precondition(password.stringValue.isEmpty, "未保存的 Key 随地址跨站复用")
                edit(password, "another-key")
                waitForUI("新地址未使用重新输入的 Key 获取模型") {
                    catalog.calls.contains { $0 == (address.stringValue, "another-key") } && model.isEnabled
                }
                model.selectItem(withTitle: "test-compatible")
                precondition(model.sendAction(model.action, to: model.target))

                let deepEntry = providers.tabViewItems[1]
                providers.selectTabViewItem(deepEntry)
                let deepModel = modelMenu(deepEntry)
                precondition(!deepModel.itemTitles.contains("test-compatible"), "两个服务共享了模型列表")
                let deepPassword = views(deepEntry.view!).compactMap { $0 as? NSSecureTextField }.first!
                edit(deepPassword, "fixture-deepseek")
                waitForUI("DeepSeek 未使用其独立 Key 读取目录") { deepModel.itemTitles.contains("test-deepSeek") }
                deepModel.selectItem(withTitle: "test-deepSeek")
                precondition(deepModel.sendAction(deepModel.action, to: deepModel.target))
                let saved = try settings.configuration()
                for provider in AIProvider.allCases {
                    precondition(saved[provider].model == "test-" + provider.rawValue, "AI 服务设置未独立保存")
                }
                precondition(saved.provider == .deepSeek)
                let oldBlob = try JSONEncoder().encode(saved)
                precondition(!String(decoding: oldBlob, as: UTF8.self).contains("savedDictationProvider"))
                let migrated = try JSONDecoder().decode(AIConfiguration.self, from: oldBlob)
                precondition(migrated.dictationProvider == .apple && migrated == saved)
                var legacyJSON = try JSONSerialization.jsonObject(with: oldBlob) as! [String: Any]
                legacyJSON["savedDictationProvider"] = "deepSeek"
                legacyJSON.removeValue(forKey: "savedDeepSeekDictation")
                let previousCloud = try JSONDecoder().decode(AIConfiguration.self, from: JSONSerialization.data(withJSONObject: legacyJSON))
                precondition(previousCloud.dictationProvider == .cloud && previousCloud.deepSeekDictationEnabled)
                var previousCompatible = previousCloud
                previousCompatible.provider = .compatible
                precondition(previousCompatible.dictationProvider == .apple && previousCompatible.dictationRoute == .apple)
                source.selectItem(withTitle: "大模型")
                _ = source.sendAction(source.action, to: source.target)
                let deepSeekSpeech = buttons.first { $0.title == "启用 DeepSeek 语音识别" }!
                precondition(deepSeekSpeech.state == .off && !deepSeekSpeech.isHidden)
                let fallback = try settings.configuration()
                precondition(fallback.dictationRoute == .apple && fallback.dictationProvider == .cloud)
                let deepSeekFields = views(providers.selectedTabViewItem!.view!)
                let key = deepSeekFields.compactMap { $0 as? NSSecureTextField }.first!
                key.stringValue = "fixture-deepseek"
                deepSeekSpeech.performClick(nil)
                let deep = try settings.configuration()
                let deepKey = try settings.deepSeekDictationKey(in: deep)
                precondition(deep.dictationRoute == .deepSeek && deepKey == "fixture-deepseek")
                var proxy = deep
                proxy.deepSeek.baseURL = "https://proxy.invalid/v1"
                precondition(proxy.dictationRoute == .apple)
                do {
                    _ = try settings.deepSeekDictationKey(in: proxy)
                    preconditionFailure("不能将第三方代理 Key 发送给官方听写接口")
                } catch is AIError {}
                providers.selectTabViewItem(withIdentifier: AIProvider.compatible.rawValue)
                let fields = views(providers.selectedTabViewItem!.view!).compactMap { $0 as? NSTextField }
                precondition(deepSeekSpeech.isHidden && page.compactMap { $0 as? NSTextField }.contains {
                    $0.stringValue.contains("https://openrouter.ai/api/v1")
                })
                edit(fields.first { $0.placeholderString == "接口基础地址" }!, "https://openrouter.ai/api/v1")
                edit(fields.compactMap { $0 as? NSSecureTextField }.first!, "fixture-openrouter")
                waitForUI("OpenRouter 未切换到新地址和 Key") {
                    catalog.calls.contains { $0 == ("https://openrouter.ai/api/v1", "fixture-openrouter") } &&
                        model.itemTitles.contains("test-compatible")
                }
                model.selectItem(withTitle: "test-compatible")
                precondition(model.sendAction(model.action, to: model.target))
                let noModel = try settings.configuration()
                precondition(noModel.dictationRoute == .apple)
                let modelField = page.compactMap { $0 as? NSComboBox }.first { $0.accessibilityLabel() == "OpenRouter 转写模型" }!
                precondition(!modelField.isHiddenOrHasHiddenAncestor && modelField.isEditable)
                modelField.stringValue = "vendor/transcriber"
                precondition(modelField.sendAction(modelField.action, to: modelField.target))
                let disk = AISettings(databaseURL: settings.databaseURL)
                let cloud = try disk.configuration()
                let routerKey = try disk.openRouterDictationKey(in: cloud)
                precondition(cloud.dictationRoute == .openRouter("vendor/transcriber") && routerKey == "fixture-openrouter")
                precondition(cloud.deepSeek == deep.deepSeek && cloud.compatible.model == "test-compatible")
                let help = page.compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("发给 OpenRouter 的 vendor/transcriber") }!
                let statusLabel = views(pane.view).compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("已自动保存") }!
                let statusRect = statusLabel.convert(statusLabel.bounds, to: item.view!)
                precondition(!statusRect.isEmpty && item.view!.bounds.contains(statusRect), "自动保存状态栏应固定显示在底部")
                tabs.selectTabViewItem(speechItem)
                window.contentView?.layoutSubtreeIfNeeded()
                let scroll = views(pane.dictationView).compactMap { $0 as? NSScrollView }.first!
                for control in [source as NSView, modelField, help] {
                    let frame = control.convert(control.bounds, to: scroll.documentView)
                    precondition(!frame.isEmpty && scroll.documentVisibleRect.insetBy(dx: -1, dy: -1).contains(frame),
                                 "语音输入页无需滚动即可看到听写设置")
                }
                let speechStatus = views(pane.dictationView).compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("已自动保存") }
                precondition(speechStatus != nil, "语音输入页应同步显示自动保存状态")
                tabs.selectTabViewItem(item)
                var invalid = cloud
                invalid.openRouterDictationModel = "bad\r\nmodel"
                precondition(invalid.dictationRoute == .apple)
                invalid = cloud
                invalid.compatible.baseURL = "https://proxy.invalid/v1"
                precondition(invalid.dictationRoute == .apple)
                do {
                    _ = try disk.openRouterDictationKey(in: invalid)
                    preconditionFailure("不能将第三方代理 Key 发送给 OpenRouter")
                } catch is AIError {}
                source.selectItem(withTitle: "Apple 设备端")
                precondition(source.sendAction(source.action, to: source.target))
                let local = try settings.configuration()
                precondition(local.dictationRoute == .apple && local.openRouterDictationModel == cloud.openRouterDictationModel)
            default: preconditionFailure("未知设置页")
            }
        }
        try lexicon.setCandidatePageSize(4)
        try lexicon.setEmojiEnabled(true)
        try lexicon.setFollowupCorrectionEnabled(false)
        try lexicon.setPredictionEnabled(true)
        try lexicon.setPredictionCount(20)
        window.close()
        precondition(settingsWindows().isEmpty)
        SettingsWindow.shared.show()
        checkSingleWindow()
        checkFirstClick()
        let input = tabs.tabViewItems.first { $0.label == "通用" }!
        let inputs = views(input.view!).compactMap { $0 as? NSPopUpButton }
        precondition(inputs.first { $0.accessibilityLabel() == "每页候选数" }?.selectedTag() == 4)
        let typing = tabs.tabViewItems.first { $0.label == "拼音" }!
        let typingButtons = views(typing.view!).compactMap { $0 as? NSButton }
        let predictionCount = typingButtons.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "预测数量" }
        precondition(typingButtons.first { $0.title == "后文纠错" }?.state == .off)
        precondition(typingButtons.first { $0.title == "上屏预测" }?.state == .on)
        precondition(typingButtons.first { $0.title == "连续预测" }?.isHiddenOrHasHiddenAncestor == true)
        precondition(typingButtons.first { $0.title == "悬浮补全" }?.state == .on)
        precondition(predictionCount?.isHiddenOrHasHiddenAncestor != false)
        let pinyin = tabs.tabViewItems.first { $0.label == "词库" }!
        tabs.selectTabViewItem(pinyin)
        let menus = views(pinyin.view!).compactMap { $0 as? NSPopUpButton }
        precondition(menus.first { $0.accessibilityLabel() == "系统词库" }?.titleOfSelectedItem == PinyinDictionary.wanxiang.title)
        let fields = views(pinyin.view!).compactMap { $0 as? NSTextField }
        precondition(fields.first { $0.accessibilityLabel() == "自动收词所需上屏次数" }?.stringValue == "6")
        let apps = tabs.tabViewItems.first { $0.label == "按应用设置" }!
        let appMenus = views(apps.view!).compactMap { $0 as? NSPopUpButton }
        let mode = appMenus.first { $0.identifier?.rawValue == "local.aime.fixture.one" }
        precondition(mode?.titleOfSelectedItem == "英文")
        precondition(appMenus.first { $0.accessibilityLabel() == "默认输入状态" }?.titleOfSelectedItem == "英文直输")
        let terminal = tabs.tabViewItems.first { $0.label == "终端" }!
        let terminalMenus = views(terminal.view!).compactMap { $0 as? NSPopUpButton }
        precondition(terminalMenus.first { $0.accessibilityLabel() == "内置终端输入模式" }?.titleOfSelectedItem == "中文拼音")
        let restoredButtons = views(pinyin.view!).compactMap { $0 as? NSButton }
        precondition(restoredButtons.first { $0.title == "Emoji 词库" }?.state == .on)
        for domain in domains {
            let box = restoredButtons.first { $0.identifier?.rawValue == "domain." + domain.rawValue }!
            precondition(box.state == (domain == disabledDomain ? .off : .on))
        }
        print("统一设置窗口已通过词库、模糊音、候选数、应用规则、终端设置、双服务认证模型选择与重试、听写识别来源与密钥校验、快捷键录入及关闭重开测试。")
    }

    private static func checkSettingsNavigation(_ window: NSWindow, tabs: NSTabView) throws {
        let root = window.contentView!
        let controls = views(root)
        let search = controls.compactMap { $0 as? NSSearchField }.first { $0.accessibilityLabel() == "搜索设置" }!
        let navigation = controls.compactMap { $0 as? NSButton }.filter { $0.identifier?.rawValue.hasPrefix("sidebar.") == true }
        let originalAppearance = window.appearance
        let inactive = navigation.first { $0.accessibilityLabel() == "拼音" }!
        let icon = inactive.subviews.compactMap { $0 as? NSImageView }.first { !$0.isHidden }!
        for name in [NSAppearance.Name.darkAqua, .aqua, .darkAqua] {
            window.appearance = NSAppearance(named: name)
            root.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            window.effectiveAppearance.performAsCurrentDrawingAppearance {
                let brightness = icon.contentTintColor!.usingColorSpace(.sRGB)!.brightnessComponent
                precondition(name == .darkAqua ? brightness > 0.55 : brightness < 0.54,
                             "已打开的设置窗口切换深浅外观后，侧栏图标仍应清晰")
            }
        }
        window.appearance = originalAppearance
        func results(_ query: String) -> [String] {
            search.stringValue = query
            NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: search)
            root.layoutSubtreeIfNeeded()
            let rows = navigation.filter { !$0.isHidden }
            for row in rows {
                for x: CGFloat in [16, 49, 125] {
                    let point = row.convert(NSPoint(x: x, y: row.bounds.midY), to: root)
                    precondition(root.hitTest(point) === row, "点击侧栏图标、标题或空白处都应切页")
                }
            }
            if let first = rows.first, let last = rows.last {
                let top = first.convert(first.bounds, to: root).midY
                let bottom = last.convert(last.bounds, to: root).midY
                precondition(abs(top - bottom) <= CGFloat(rows.count - 1) * 90, "隐藏的搜索结果不应占位")
            }
            return rows.compactMap { $0.accessibilityLabel() }
        }
        let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: "f",
                                    charactersIgnoringModifiers: "f", isARepeat: false, keyCode: UInt16(kVK_ANSI_F))!
        let up = #selector(NSResponder.moveUp(_:)), down = #selector(NSResponder.moveDown(_:))
        let accept = #selector(NSResponder.insertNewline(_:)), cancel = #selector(NSResponder.cancelOperation(_:))
        func command(_ selector: Selector) -> Bool {
            let editor = search.currentEditor() as! NSTextView
            return SettingsWindow.shared.control(search, textView: editor, doCommandBy: selector)
        }
        precondition(window.performKeyEquivalent(with: find))
        let editor = search.currentEditor() as! NSTextView
        precondition(Set(results("   ")) == Set(tabs.tabViewItems.map(\.label)) && !command(up) && !command(down))
        editor.setMarkedText("ting", selectedRange: NSRange(location: 4, length: 0),
                             replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        precondition(editor.hasMarkedText() && [up, down, accept, cancel].allSatisfy { !command($0) },
                     "搜索框组字期间应让输入法处理方向键、回车和 Esc")
        editor.unmarkText()
        precondition(navigation.count == tabs.numberOfTabViewItems && results("模糊音") == ["拼音"])
        precondition(results("候选框主题 冰蓝") == ["通用"])
        for term in ["终端补全", "本地项目候选", "Shell", "Zsh", "Bash", "fish"] {
            precondition(results(term) == ["终端"], "「\(term)」应只匹配独立终端页")
        }
        precondition(results("浏览器 地址栏") == ["按应用设置"])
        for theme in CandidateTheme.allCases { precondition(results("皮肤 " + theme.title) == ["通用"]) }
        precondition(results("api key") == ["AI 服务"] && results("快捷键 反查") == ["快捷键"])
        precondition(results("联想补全 双按") == ["快捷键"])
        precondition(results("不存在的功能").isEmpty && tabs.selectedTabViewItem?.label == "通用")
        _ = command(accept)
        precondition(tabs.selectedTabViewItem?.label == "通用" && search.stringValue == "不存在的功能")
        precondition(command(cancel))
        precondition(search.stringValue.isEmpty && navigation.allSatisfy { !$0.isHidden })
        precondition(window.performKeyEquivalent(with: find))
        precondition(results("终端补全") == ["终端"] && command(accept))
        precondition(tabs.selectedTabViewItem?.view is TerminalSettingsPane && search.stringValue.isEmpty)
        precondition(window.performKeyEquivalent(with: find))
        precondition(results("上屏预测") == ["拼音"])
        precondition(results("行内预测") == ["拼音"])
        precondition(results("悬浮补全") == ["拼音"])
        precondition(SettingsWindow.shared.control(search, textView: search.currentEditor() as! NSTextView,
                                                  doCommandBy: #selector(NSResponder.insertNewline(_:))))
        precondition(tabs.selectedTabViewItem?.label == "拼音" && search.stringValue.isEmpty)
        precondition(window.performKeyEquivalent(with: find))
        precondition(Set(results("听写")) == ["快捷键", "语音输入"] && command(down))
        precondition(tabs.selectedTabViewItem?.label == "拼音" && SettingsWindow.shared.selectedSidebarTitle == "拼音",
                     "预选搜索结果不能提前切页")
        precondition(command(cancel) && search.stringValue.isEmpty && tabs.selectedTabViewItem?.label == "拼音")
        precondition(window.performKeyEquivalent(with: find))
        precondition(results("听写").count == 2 && command(down) && command(accept))
        precondition(tabs.selectedTabViewItem?.label == "语音输入" && search.stringValue.isEmpty)
        precondition(window.performKeyEquivalent(with: find))
        precondition(results("听写").count == 2 && command(down) && command(down) && command(accept))
        precondition(tabs.selectedTabViewItem?.label == "快捷键" && search.stringValue.isEmpty, "从最后一项向下应循环到第一项")
        precondition(window.performKeyEquivalent(with: find))
        precondition(Set(results("模型")) == ["AI 服务", "语音输入"] && command(up) && command(accept))
        precondition(tabs.selectedTabViewItem?.label == "语音输入", "从第一项向上应循环到最后一项")
        precondition(window.performKeyEquivalent(with: find))
        precondition(results("听写").count == 2 && command(down))
        precondition(results("模型").count == 2 && command(accept))
        precondition(tabs.selectedTabViewItem?.label == "AI 服务", "改变搜索词后应重新预选第一项")
        for destination in ["快捷键", "拼音", "AI 功能", "语音输入"] {
            tabs.selectTabViewItem(withIdentifier: "通用")
            root.layoutSubtreeIfNeeded()
            let link = views(tabs.selectedTabViewItem!.view!).compactMap { $0 as? NSButton }
                .first { $0.identifier?.rawValue == destination }!
            precondition(link.accessibilityLabel()?.contains(destination) == true && link.toolTip?.contains(destination) == true,
                         "快捷入口的辅助功能名称和提示应包含目标页名")
            precondition(!link.bounds.isEmpty && root.hitTest(link.convert(NSPoint(x: 18, y: 16), to: root)) === link)
            link.performClick(nil)
            precondition(tabs.selectedTabViewItem?.label == destination && SettingsWindow.shared.selectedSidebarTitle == destination)
        }
        tabs.selectTabViewItem(withIdentifier: "通用")
        let trial = controls.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "打开试打窗口" }!
        trial.performClick(nil)
        guard let editorWindow = NSApp.windows.first(where: { $0.isVisible && $0.firstResponder is TrialTextView }) else {
            preconditionFailure("试打按钮应打开现有的本机试打窗口")
        }
        editorWindow.close()
        window.makeKeyAndOrderFront(nil)
    }

    private static func checkPersonalLexiconPane(in root: NSView, openButton: NSButton, window: NSWindow, store: PinyinLexicon) throws {
        var db: OpaquePointer?
        precondition(sqlite3_open(PinyinLexicon.settingsURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "INSERT OR REPLACE INTO pinyin_word_confirmations(code,term,confirmations) VALUES('anheihe','暗黑核',2)", nil, nil, nil) == SQLITE_OK)

        openButton.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        guard let pane = views(root).compactMap({ $0 as? PersonalLexiconPane }).first else {
            fatalError("点击管理词库未打开个人词库管理页")
        }
        let all = views(pane)
        let buttons = all.compactMap { $0 as? NSButton }
        let fields = all.compactMap { $0 as? NSTextField }
        let table = all.compactMap { $0 as? NSTableView }.first { $0.accessibilityLabel() == "个人词库列表" }!
        let search = all.compactMap { $0 as? NSSearchField }.first { $0.accessibilityLabel() == "搜索个人词库" }!
        let switcher = all.compactMap { $0 as? NSSegmentedControl }.first!
        let termField = fields.first { $0.accessibilityLabel() == "个人词条文本" }!
        let codeField = fields.first { $0.accessibilityLabel() == "个人词条拼音" }!
        let usesField = fields.first { $0.accessibilityLabel() == "个人词条权重" }!
        let addBtn = buttons.first { $0.title == "添加" }!
        let updateBtn = buttons.first { $0.title == "更新所选" }!
        let boostBtn = buttons.first { $0.title == "权重 +1" }!
        let deleteBtn = buttons.first { $0.title == "删除" }!
        let backBtn = buttons.first { $0.title == "返回" }!

        for control in [switcher as NSView, search, termField, codeField, usesField, addBtn, updateBtn, boostBtn, deleteBtn, backBtn] {
            let rect = control.convert(control.bounds, to: pane)
            precondition(rect.width > 0 && rect.height > 0 && pane.bounds.contains(rect),
                         "个人词库管理控件未完整显示：\(control) rect=\(rect) pane=\(pane.bounds)")
        }
        precondition(table.numberOfRows >= 1, "已导入的星桥个人词未显示在列表中")

        // Add a new personal word
        termField.stringValue = "乔丹之石"
        codeField.stringValue = "qiao dan zhi shi"
        usesField.stringValue = "2"
        addBtn.performClick(nil)
        let added = try store.personalWords(matching: "乔丹之石")
        precondition(added.count == 1 && added[0].code == "qiaodanzhishi" && added[0].uses == 2)
        precondition(table.selectedRow >= 0)

        let sources = all.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "个人词来源" }!
        let review = all.compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == "词库整理建议" }!
        let archives = buttons.first { $0.title == "备份与恢复…" }!
        for menu in [sources, review, archives] {
            let rect = menu.convert(menu.bounds, to: pane)
            precondition(rect.width > 0 && pane.bounds.contains(rect))
        }
        sources.selectItem(withTitle: "手动")
        precondition(sources.sendAction(sources.action, to: sources.target))
        precondition(table.numberOfRows == 1)
        sources.selectItem(at: 0)
        precondition(sources.sendAction(sources.action, to: sources.target))
        review.selectItem(withTitle: "90 天未用")
        precondition(review.sendAction(review.action, to: review.target) && table.numberOfRows == 0)
        review.selectItem(at: 0)
        precondition(review.sendAction(review.action, to: review.target))
        let entries = try store.personalWords()
        table.selectRowIndexes(IndexSet(integer: entries.firstIndex { $0.term == "乔丹之石" }!), byExtendingSelection: false)

        // Boost weight
        boostBtn.performClick(nil)
        let boosted = try store.personalWords(matching: "乔丹之石")
        precondition(boosted.first?.uses == 3)

        // Update selected word
        termField.stringValue = "乔丹之石改"
        usesField.stringValue = "5"
        updateBtn.performClick(nil)
        let updated = try store.personalWords(matching: "乔丹之石改")
        let updatedSub = try store.personalWords(matching: "乔丹之石")
        precondition(updated.first?.uses == 5)
        precondition(updatedSub.count == 1)

        // Search filter
        search.stringValue = "qiaodanzhishi"
        pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        precondition(table.numberOfRows == 1)
        search.stringValue = ""
        pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))

        // Delete the added word
        let allWords = try store.personalWords()
        let idx = allWords.firstIndex { $0.term == "乔丹之石改" }!
        table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
        deleteBtn.performClick(nil)
        let afterDelete = try store.personalWords(matching: "乔丹之石改")
        precondition(afterDelete.isEmpty)

        // Switch to pending words and promote
        switcher.selectedSegment = 1
        precondition(switcher.sendAction(switcher.action, to: switcher.target))
        precondition(table.numberOfRows == 1)
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        let promoteBtn = buttons.first { $0.title == "立即收录" }!
        promoteBtn.performClick(nil)
        precondition(table.numberOfRows == 0)
        let promoted = try store.personalWords(matching: "暗黑核")
        precondition(promoted.count == 1)
        switcher.selectedSegment = 0
        precondition(switcher.sendAction(switcher.action, to: switcher.target))
        search.stringValue = "暗黑核"
        pane.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: search))
        precondition(table.numberOfRows == 1, "切回已收录列表后应立即显示刚刚收录的词条")
        try store.deletePersonalWord(code: "anheihe", term: "暗黑核")

        // Navigate back to Pinyin tab
        backBtn.performClick(nil)
        window.contentView?.layoutSubtreeIfNeeded()
        precondition(views(root).compactMap({ $0 as? PersonalLexiconPane }).isEmpty, "返回后个人词库管理页未移除")
        precondition(views(root).compactMap({ $0 as? NSButton }).contains { $0.title == "管理词库…" && !$0.isHidden })
    }

    static func main() throws {
        let fm = FileManager.default
        if CommandLine.arguments.dropFirst().first == "--isolated" {
            let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            precondition(support.resolvingSymlinksInPath().standardizedFileURL.path ==
                         root.appendingPathComponent("Library/Application Support").resolvingSymlinksInPath().standardizedFileURL.path)
            try checkWindow(resources: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true))
            return
        }
        precondition(CommandLine.arguments.count == 2, "请指定 Rime 资源目录")
        let resources = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let directory = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: directory) }
        let child = Process()
        // The settings menu uses Bundle.main to locate its shipped catalog.
        let executable = directory.appendingPathComponent("SettingsWindowCheck")
        try fm.copyItem(at: URL(fileURLWithPath: CommandLine.arguments[0]), to: executable)
        let bundledResources = directory.appendingPathComponent("Rime", isDirectory: true)
        try fm.createDirectory(at: bundledResources, withIntermediateDirectories: false)
        try fm.createSymbolicLink(at: bundledResources.appendingPathComponent("domain-lexicons.sqlite3"),
                                  withDestinationURL: resources.appendingPathComponent("domain-lexicons.sqlite3"))
        child.executableURL = executable
        child.arguments = ["--isolated", directory.path, resources.path]
        var environment = ProcessInfo.processInfo.environment
        environment["CFFIXED_USER_HOME"] = directory.path
        child.environment = environment
        try child.run()
        child.waitUntilExit()
        precondition(child.terminationStatus == 0, "隔离设置窗口测试失败")
    }
}
