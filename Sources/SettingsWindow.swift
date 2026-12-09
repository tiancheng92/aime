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

@MainActor
final class SettingsWindow: NSObject, NSTabViewDelegate, NSWindowDelegate, NSToolbarDelegate {
    static let shared = SettingsWindow()

    private let window = ShortcutCaptureWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 620),
                                               styleMask: [.titled, .closable, .miniaturizable],
                                               backing: .buffered, defer: false)
    private let pinyin = PinyinSettingsPane()
    private let ai = AISettingsPane()
    private let apps = AppRulesPane(frame: .zero)
    private let mcp = MCPSettingsPane(frame: .zero)
    private let usage = UsageStatisticsPane(frame: .zero)
    private let tabs = NSTabView()
    private let sections = [("输入", "keyboard"), ("拼音与词库", "character.book.closed"),
                            ("按应用设置", "macwindow.on.rectangle"), ("快捷键", "command"),
                            ("AI 服务", "sparkles"), ("MCP 接入", "cpu"), ("使用统计", "chart.bar")]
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
        window.title = "AIME 设置"
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.fullScreenNone]
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        window.contentMinSize = NSSize(width: 720, height: 620)
        window.contentMaxSize = NSSize(width: 720, height: 620)
        window.delegate = self

        tabs.tabViewType = .noTabsNoBorder
        for ((title, _), page) in zip(sections, [pinyin.inputView, pinyin.view, apps, makeShortcutPage(), ai.view, mcp, usage]) {
            let item = NSTabViewItem(identifier: title)
            item.label = title
            item.view = page
            tabs.addTabViewItem(item)
        }
        tabs.delegate = self
        window.contentView = tabs
        let toolbar = NSToolbar(identifier: "AIME.Settings")
        toolbar.displayMode = .iconAndLabel
        toolbar.delegate = self
        window.toolbarStyle = .preference
        window.toolbar = toolbar
        toolbar.selectedItemIdentifier = NSToolbarItem.Identifier(sections[0].0)
        window.center()
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        sections.map { NSToolbarItem.Identifier($0.0) }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier identifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let (title, symbol) = sections.first(where: { $0.0 == identifier.rawValue }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: identifier)
        item.label = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.target = self
        item.action = #selector(selectSection(_:))
        return item
    }

    @objc private func selectSection(_ sender: NSToolbarItem) {
        tabs.selectTabViewItem(withIdentifier: sender.itemIdentifier.rawValue)
    }

    private func makeShortcutPage() -> NSView {
        let page = NSView()
        status.maximumNumberOfLines = 2
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        useGlobe.isHidden = true
        useGlobe.bezelStyle = .rounded
        useGlobe.target = self
        useGlobe.action = #selector(selectGlobe)
        let headerIcon = SettingsLayout.statusBadge(symbol: "keyboard", tint: .secondaryLabelColor)
        let headerSpacer = NSView()
        headerSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let header = NSStackView(views: [headerIcon, status, headerSpacer, useGlobe])
        header.alignment = .centerY
        header.spacing = 8

        let (_, list) = SettingsLayout.scrollableColumn(in: page, header: header)

        var gestureRows = [NSView]()
        for action in GestureAction.allCases {
            var slotRows = [NSView]()
            for slot in 0..<GestureAction.slotCount {
                let tag = gestureControls.count
                let slotLabel = NSTextField(labelWithString: "按键 \(slot + 1)")
                slotLabel.font = .systemFont(ofSize: 11.5)
                slotLabel.textColor = .secondaryLabelColor
                slotLabel.alignment = .right
                slotLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true

                let type = NSPopUpButton()
                type.addItems(withTitles: action.allowedGestures.map(\.title))
                type.isEnabled = action.allowedGestures.count > 1
                type.tag = tag
                type.target = self
                type.action = #selector(changeGestureType(_:))
                type.setAccessibilityLabel("\(action.title)第 \(slot + 1) 条触发手势")
                type.widthAnchor.constraint(equalToConstant: 74).isActive = true

                let key = NSButton(title: "", target: self, action: #selector(recordGesture(_:)))
                key.bezelStyle = .rounded
                key.font = .systemFont(ofSize: 12.5, weight: .medium)
                key.tag = tag
                key.widthAnchor.constraint(equalToConstant: 118).isActive = true
                key.setAccessibilityLabel("更改\(action.title)第 \(slot + 1) 条手势键位")

                let clear = NSButton(title: "清除", target: self, action: #selector(clearGesture(_:)))
                clear.bezelStyle = .rounded
                clear.tag = tag
                clear.setAccessibilityLabel("清除\(action.title)第 \(slot + 1) 条手势绑定")

                gestureControls.append(GestureSlotControls(action: action, slot: slot, type: type, key: key, clear: clear))

                let line = NSStackView(views: [slotLabel, type, key, clear])
                line.alignment = .centerY
                line.spacing = 6
                slotRows.append(line)
            }
            let slotsStack = NSStackView(views: slotRows)
            slotsStack.orientation = .vertical
            slotsStack.alignment = .trailing
            slotsStack.spacing = 6
            let subtitle = action.allowedGestures.count == 1
                ? "仅支持\(action.allowedGestures[0].title)"
                : "支持\(action.allowedGestures.map(\.title).joined(separator: " / "))，最多两条"
            gestureRows.append(SettingsLayout.row(title: action.title, subtitle: subtitle, control: slotsStack))
        }
        SettingsLayout.group("快捷手势", symbol: "hand.tap", in: list, rows: gestureRows, spacingAfter: 8)

        let capsIcon = SettingsLayout.statusBadge(symbol: "info.circle", tint: .secondaryLabelColor)
        capsHint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        capsHintRow.orientation = .horizontal
        capsHintRow.alignment = .top
        capsHintRow.spacing = 6
        capsHintRow.edgeInsets = NSEdgeInsets(top: 2, left: 4, bottom: 2, right: 4)
        capsHintRow.addArrangedSubview(capsIcon)
        capsHintRow.addArrangedSubview(capsHint)
        list.addArrangedSubview(capsHintRow)
        capsHintRow.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        list.setCustomSpacing(14, after: capsHintRow)

        let shortcutGroups: [(String, String, [ShortcutAction])] = [
            ("输入与候选", "keyboard", [.toggleEnglish, .commit, .acceptSuggestion, .insertRaw, .cancel, .previousPage, .nextPage]),
            ("按数字选词", "number.square", (1...9).map(ShortcutAction.candidate))
        ]
        for (groupTitle, symbol, actions) in shortcutGroups {
            let rows: [NSView] = actions.map { action in
                let button = NSButton(title: "", target: self, action: #selector(beginRecording(_:)))
                button.bezelStyle = .rounded
                button.font = .systemFont(ofSize: 12.5, weight: .medium)
                button.tag = ShortcutAction.all.firstIndex(of: action) ?? 0
                button.setAccessibilityLabel("更改\(action.title)快捷键")
                button.widthAnchor.constraint(equalToConstant: 124).isActive = true
                shortcutButtons[action] = button
                return SettingsLayout.row(title: action.title, control: button)
            }
            SettingsLayout.group(groupTitle, symbol: symbol, in: list, rows: rows)
        }
        return page
    }

    func show() {
        if !window.isVisible && !window.isMiniaturized {
            pinyin.refresh()
            ai.refresh()
            ai.setActive(tabs.selectedTabViewItem?.view === ai.view)
            apps.refresh()
            mcp.refresh()
            settings.refresh()
            resetRecording()
        }
        if tabs.selectedTabViewItem?.view === usage { usage.reload() }
        if tabs.selectedTabViewItem?.view === mcp { mcp.refresh() }
        if window.isMiniaturized { window.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func tabView(_ tabView: NSTabView, willSelect tabViewItem: NSTabViewItem?) {
        if window.firstResponder is NSTextView { window.makeFirstResponder(nil) }
        if window.isVisible { SettingsLayout.animateTransition(on: tabs) }
        if let title = tabViewItem?.identifier as? String {
            window.toolbar?.selectedItemIdentifier = NSToolbarItem.Identifier(title)
        }
        if tabViewItem?.view === usage { usage.reload() }
        if tabViewItem?.view === mcp { mcp.refresh() }
        ai.setActive(tabViewItem?.view === ai.view)
        if window.capture != nil { resetRecording() }
    }

    func windowDidResignKey(_ notification: Notification) {
        if window.capture != nil { resetRecording() }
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
