import AppKit

/// 「AI 功能」: which actions the editor action menu shows, their order, and five custom actions.
@MainActor
final class AIActionsPane: NSView, NSTextViewDelegate, NSTextFieldDelegate {
    private let store: AIActionStore
    private var settings: AIActionSettings
    private let list = NSStackView()
    private let slot = NSPopUpButton()
    private let name = NSTextField()
    private let scope = NSPopUpButton()
    private let output = NSPopUpButton()
    private let prompt = NSTextView()
    private let status = SettingsLayout.caption("")
    private var editing = 0

    init(store: AIActionStore = .shared) {
        self.store = store
        settings = store.load()
        super.init(frame: .zero)
        build()
        reloadList()
        loadEditor()
    }

    required init?(coder: NSCoder) { nil }

    /// Reloads from disk; another process may have saved in the meantime.
    func refresh() {
        settings = store.load()
        reloadList()
        loadEditor()
    }

    private static func key(_ item: AIMenuItem) -> String {
        switch item {
        case .polish: return "polish"
        case .explain: return "explain"
        case .translate: return "translate"
        case .custom(let index): return "custom.\(index)"
        }
    }

    private func build() {
        let (_, column) = SettingsLayout.scrollableColumn(in: self)
        SettingsLayout.addTip("在任意输入框选中一段文字（不选就处理光标所在的句子或段落），按动作菜单快捷键，再按功能前面的数字键执行。",
                              title: "动作菜单怎么用", symbol: "hand.point.up.left.fill", tint: .systemPink, to: column)
        let (left, right) = SettingsLayout.columns(in: column)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 9
        SettingsLayout.group("菜单里的功能", symbol: "list.number", tint: .systemPink, in: left, rows: [
            SettingsLayout.caption("勾选的功能会显示在菜单中，按这里的顺序从 2 开始编号；用箭头调整顺序。0 和 1 位置固定。"),
            list
        ], separated: false)

        slot.target = self
        slot.action = #selector(selectSlot)
        slot.identifier = NSUserInterfaceItemIdentifier("customSlot")
        name.placeholderString = "显示在菜单中的名称"
        name.delegate = self
        name.identifier = NSUserInterfaceItemIdentifier("customName")
        name.widthAnchor.constraint(equalToConstant: 170).isActive = true
        scope.addItems(withTitles: ["当前段落", "当前句子"])
        scope.target = self
        scope.action = #selector(changeOptions)
        scope.identifier = NSUserInterfaceItemIdentifier("customScope")
        output.addItems(withTitles: AICustomAction.Output.allCases.map(\.title))
        output.target = self
        output.action = #selector(changeOptions)
        output.identifier = NSUserInterfaceItemIdentifier("customOutput")

        prompt.isRichText = false
        prompt.allowsUndo = true
        prompt.font = .systemFont(ofSize: NSFont.systemFontSize)
        prompt.textContainerInset = NSSize(width: 6, height: 6)
        prompt.isAutomaticQuoteSubstitutionEnabled = false
        prompt.isAutomaticDashSubstitutionEnabled = false
        prompt.isVerticallyResizable = true
        prompt.autoresizingMask = [.width]
        prompt.textContainer?.widthTracksTextView = true
        prompt.delegate = self
        prompt.identifier = NSUserInterfaceItemIdentifier("customPrompt")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = prompt
        let editor = SettingsLayout.insetScrollContainer(for: scroll)
        editor.heightAnchor.constraint(equalToConstant: 112).isActive = true

        let insertLabel = SettingsLayout.caption("插入变量")
        let inserts = NSStackView(views: [insertLabel] + AIPromptVariable.allCases.map { variable in
            let button = NSButton(title: variable.token, target: self, action: #selector(insertVariable(_:)))
            button.bezelStyle = .rounded
            button.controlSize = .small
            button.toolTip = variable.help
            button.identifier = NSUserInterfaceItemIdentifier("insert." + variable.rawValue)
            return button
        })
        inserts.orientation = .horizontal
        inserts.alignment = .centerY
        inserts.spacing = 6
        let variables = AIPromptVariable.allCases.map { $0.token + "：" + $0.help }.joined(separator: "\n")
        SettingsLayout.group("编辑自定义功能", symbol: "pencil.and.outline", tint: .systemOrange, in: right, rows: [
            SettingsLayout.row(title: "正在编辑", control: slot),
            SettingsLayout.row(title: "菜单中的名称", control: name),
            SettingsLayout.row(title: "没选中文字时", subtitle: "处理光标所在的哪部分", control: scope),
            SettingsLayout.row(title: "结果怎么用", subtitle: "替换原文，或弹出来供复制", control: output),
            SettingsLayout.hairline(),
            SettingsLayout.caption("提示词：用一句话告诉 AI 要做什么，例如「把 {{文本}} 改写成礼貌的英文邮件」。没写 {{文本}} 时会自动附在末尾。"),
            inserts,
            editor,
            SettingsLayout.caption(variables),
            SettingsLayout.tip("返回格式由输入法固定，不用在提示词里要求格式；变量的内容发送前都会在本机脱敏。",
                               symbol: "lock.shield.fill", tint: .systemGreen),
            status
        ], separated: false, rowSpacing: 9)
    }

    private func reloadList() {
        list.arrangedSubviews.forEach { $0.removeFromSuperview() }
        func fixed(_ number: String, _ title: String) -> NSView {
            let row = NSStackView(views: [numberLabel(number), NSTextField(labelWithString: title),
                                          SettingsLayout.statusBadge(symbol: "lock.fill", tint: .tertiaryLabelColor)])
            row.orientation = .horizontal
            row.spacing = 8
            (row.arrangedSubviews[1] as? NSTextField)?.textColor = .secondaryLabelColor
            return row
        }
        list.addArrangedSubview(fixed("0", "恢复原文（转换后）"))
        list.addArrangedSubview(fixed("1", "转换"))
        let shown = settings.menu
        for (position, entry) in settings.entries.enumerated() {
            let item = entry.item
            let key = Self.key(item)
            let number = shown.firstIndex(of: item).map { String($0 + 2) } ?? "—"
            let box = NSButton(checkboxWithTitle: settings.title(of: item), target: self, action: #selector(toggle(_:)))
            box.state = entry.enabled ? .on : .off
            box.identifier = NSUserInterfaceItemIdentifier("action." + key)
            var views: [NSView] = [numberLabel(number), box]
            if case .custom(let index) = item, !settings.custom[index].isReady {
                let pending = SettingsLayout.caption("待写提示词")
                pending.textColor = .systemOrange
                pending.toolTip = "还没有提示词，填写后才会显示在菜单中"
                views.append(pending)
            }
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            views.append(spacer)
            if case .custom(let index) = item {
                let edit = NSButton(title: "编辑", target: self, action: #selector(editCustom(_:)))
                edit.bezelStyle = .rounded
                edit.controlSize = .small
                edit.tag = index
                edit.identifier = NSUserInterfaceItemIdentifier("edit." + key)
                views.append(edit)
            }
            for (symbol, offset) in [("chevron.up", -1), ("chevron.down", 1)] {
                let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: offset < 0 ? "上移" : "下移")!,
                                      target: self, action: #selector(move(_:)))
                button.bezelStyle = .rounded
                button.controlSize = .small
                button.tag = offset
                button.identifier = NSUserInterfaceItemIdentifier((offset < 0 ? "up." : "down.") + key)
                button.isEnabled = settings.entries.indices.contains(position + offset)
                views.append(button)
            }
            let row = NSStackView(views: views)
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            list.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
        }
        let selected = editing
        slot.removeAllItems()
        slot.addItems(withTitles: (0..<AIMenuItem.customCount).map { settings.title(of: .custom($0)) })
        // Two unnamed slots never share a title, but keep the selection by index regardless.
        slot.selectItem(at: selected)
    }

    /// The menu number in a small badge; hidden entries show a dash.
    private func numberLabel(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        let shown = text != "—"
        label.textColor = shown ? .systemPink : .tertiaryLabelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        let badge = NSView()
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.layer?.backgroundColor = shown ? NSColor.systemPink.withAlphaComponent(0.14).cgColor : NSColor.clear.cgColor
        badge.addSubview(label)
        NSLayoutConstraint.activate([
            badge.widthAnchor.constraint(equalToConstant: 22),
            badge.heightAnchor.constraint(equalToConstant: 20),
            label.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: badge.centerYAnchor)
        ])
        return badge
    }

    private func loadEditor() {
        let action = settings.custom[editing]
        slot.selectItem(at: editing)
        name.stringValue = action.name
        name.placeholderString = "自定义 \(editing + 1)"
        scope.selectItem(at: action.paragraph ? 0 : 1)
        output.selectItem(at: AICustomAction.Output.allCases.firstIndex(of: action.output) ?? 0)
        if prompt.string != action.prompt { prompt.string = action.prompt }
    }

    private func save(reloading: Bool = true) {
        do {
            try store.save(settings)
            status.stringValue = ""
        } catch {
            status.stringValue = error.localizedDescription
        }
        if reloading { reloadList() }
    }

    private func item(for sender: NSButton) -> AIMenuItem? {
        guard let id = sender.identifier?.rawValue, let key = id.split(separator: ".", maxSplits: 1).last else { return nil }
        return AIMenuItem.all.first { Self.key($0) == key }
    }

    @objc private func toggle(_ sender: NSButton) {
        guard let item = item(for: sender) else { return }
        settings.setEnabled(item, sender.state == .on)
        save()
    }

    @objc private func move(_ sender: NSButton) {
        guard let item = item(for: sender) else { return }
        settings.move(item, by: sender.tag)
        save()
        let id = "action." + Self.key(item)
        if let row = list.arrangedSubviews.first(where: { row in row.subviews.contains { $0.identifier?.rawValue == id } }) {
            SettingsLayout.flash(row, tint: .systemPink)
        }
    }

    @objc private func editCustom(_ sender: NSButton) {
        editing = sender.tag
        loadEditor()
        window?.makeFirstResponder(prompt)
    }

    @objc private func selectSlot() {
        editing = max(0, slot.indexOfSelectedItem)
        loadEditor()
    }

    @objc private func changeOptions() {
        settings.update(editing) { action in
            action.paragraph = scope.indexOfSelectedItem != 1
            action.output = AICustomAction.Output.allCases[max(0, output.indexOfSelectedItem)]
        }
        save(reloading: false)
    }

    @objc private func insertVariable(_ sender: NSButton) {
        window?.makeFirstResponder(prompt)
        prompt.insertText(sender.title, replacementRange: prompt.selectedRange())
        promptChanged()
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === name else { return }
        settings.update(editing) { $0.name = name.stringValue }
        save()
    }

    func textDidChange(_ notification: Notification) { promptChanged() }

    private func promptChanged() {
        let wasReady = settings.custom[editing].isReady
        settings.update(editing) { $0.prompt = prompt.string }
        // Rebuilding the list only matters when the slot becomes shown or hidden.
        save(reloading: wasReady != settings.custom[editing].isReady)
    }
}
