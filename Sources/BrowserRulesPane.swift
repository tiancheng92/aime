import AppKit
import ApplicationServices

@MainActor
final class BrowserRulesPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let store: PinyinLexicon
    private let address = NSPopUpButton()
    private let kind = NSPopUpButton()
    private let mode = NSPopUpButton()
    private let domains: DomainRuleButton
    private let pattern = NSTextField()
    private let table = NSTableView()
    private let status = SettingsLayout.caption("")
    private let accessIcon = SettingsLayout.statusBadge(symbol: "checkmark.circle.fill", tint: .systemGreen)
    private let access = NSTextField(labelWithString: "")
    private lazy var authButton = NSButton(title: "授权辅助功能", target: self, action: #selector(authorize))
    private let back: () -> Void
    private var sites = [BrowserSiteRule]()

    init(store: PinyinLexicon, back: @escaping () -> Void) {
        self.store = store
        domains = DomainRuleButton(choices: store.availableDomains, inherit: "跟随应用")
        self.back = back
        super.init(frame: .zero)
        func button(_ title: String, _ action: Selector, symbol: String? = nil) -> NSButton {
            let control = NSButton(title: title, target: self, action: action)
            control.bezelStyle = .rounded
            if let symbol {
                control.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
                control.imagePosition = .imageLeading
            }
            return control
        }

        let column = SettingsLayout.column(in: self, topInset: 14, bottomInset: 14)

        let heading = SettingsLayout.heading("浏览器规则")
        let top = NSStackView(views: [button("返回", #selector(closePage), symbol: "chevron.left"), heading])
        top.alignment = .centerY
        top.spacing = 10
        column.addArrangedSubview(top)
        column.setCustomSpacing(12, after: top)

        address.setAccessibilityLabel("地址栏输入模式")
        address.addItems(withTitles: ["跟随应用", "中文拼音", "英文直输"])
        address.target = self
        address.action = #selector(saveAddress)
        let addressRow = SettingsLayout.row(title: "地址栏", subtitle: "聚焦浏览器地址栏输入网址或搜索时使用的默认模式。", control: address)
        SettingsLayout.group("地址栏", symbol: "safari.fill", tint: .systemBlue, in: column, rows: [addressRow], spacingAfter: 12)

        let hint = SettingsLayout.caption("按列表从上到下依次匹配，命中第一条规则即生效。")
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for (id, title, width) in [("kind", "匹配方式", 88), ("pattern", "域名或正则表达式", 222), ("mode", "输入模式", 76), ("domains", "专业词库", 125)] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = CGFloat(width)
            col.resizingMask = id == "pattern" ? .autoresizingMask : []
            table.addTableColumn(col)
        }
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 2)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.allowsMultipleSelection = false
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel("网站规则列表")
        scroll.documentView = table
        let tableContainer = SettingsLayout.insetScrollContainer(for: scroll)
        tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 96).isActive = true

        kind.addItems(withTitles: ["精确域名", "域名正则"])
        kind.setAccessibilityLabel("网站匹配方式")
        kind.target = self
        kind.action = #selector(refreshPlaceholder)
        mode.addItems(withTitles: ["中文", "英文"])
        mode.setAccessibilityLabel("网站输入模式")
        refreshPlaceholder()
        pattern.bezelStyle = .roundedBezel
        pattern.setAccessibilityLabel("网站匹配内容")
        pattern.setContentHuggingPriority(.defaultLow, for: .horizontal)
        domains.setAccessibilityLabel("网站专业词库")
        let editor = NSStackView(views: [kind, pattern, mode, domains])
        editor.alignment = .centerY
        editor.spacing = 8

        let actionSpacer = NSView()
        actionSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let actions = NSStackView(views: [button("添加", #selector(appendSite), symbol: "plus"),
                                          button("更新所选", #selector(editSite)),
                                          button("移除", #selector(removeSite)), actionSpacer,
                                          button("上移", #selector(moveSiteUp), symbol: "arrow.up"),
                                          button("下移", #selector(moveSiteDown), symbol: "arrow.down")])
        actions.alignment = .centerY
        actions.spacing = 6
        status.maximumNumberOfLines = 2
        let (_, siteBox) = SettingsLayout.group("网站规则", symbol: "globe", tint: .systemGreen, in: column,
                                                rows: [hint, tableContainer, editor, actions, status],
                                                separated: false, spacingAfter: 12)
        siteBox.setContentHuggingPriority(.defaultLow, for: .vertical)

        authButton.bezelStyle = .rounded
        authButton.bezelColor = .controlAccentColor
        let accessButtons = NSStackView(views: [authButton, button("打开系统设置", #selector(openSettings))])
        accessButtons.alignment = .centerY
        accessButtons.spacing = 6
        let accessLeading = NSStackView(views: [accessIcon, access])
        accessLeading.alignment = .centerY
        accessLeading.spacing = 6
        let accessSpacer = NSView()
        accessSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let permissions = NSStackView(views: [accessLeading, accessSpacer, accessButtons])
        permissions.alignment = .centerY
        SettingsLayout.group("辅助功能权限", symbol: "lock.shield.fill", tint: .systemOrange, in: column, rows: [permissions], spacingAfter: 0)

        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14).isActive = true

        NotificationCenter.default.addObserver(self, selector: #selector(refreshAccess), name: NSApplication.didBecomeActiveNotification, object: nil)
        refreshAccess()
        reload()
    }

    required init?(coder: NSCoder) { nil }
    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func refreshPlaceholder() {
        pattern.placeholderString = kind.indexOfSelectedItem == 0 ? "例如 example.com" : #"例如 (^|\.)example\.com$"#
    }
    @objc private func closePage() { back() }
    @objc private func refreshAccess() {
        let trusted = AXIsProcessTrusted()
        accessIcon.image = NSImage(systemSymbolName: trusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                   accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        accessIcon.contentTintColor = trusted ? .systemGreen : .systemOrange
        access.stringValue = trusted ? "辅助功能已授权" : "辅助功能未授权"
        access.toolTip = "浏览器规则需要辅助功能权限。"
        authButton.isHidden = trusted
    }
    @objc private func authorize() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refreshAccess()
    }
    @objc private func openSettings() {
        if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) {
            status.stringValue = "请打开系统设置中的「隐私与安全性 → 辅助功能」。"
        }
    }
    func reload(select index: Int? = nil) {
        do {
            let saved = try store.browserRules()
            address.selectItem(at: saved.addressBarMode.map { $0 == .english ? 2 : 1 } ?? 0)
            sites = saved.sites
            table.reloadData()
            table.deselectAll(nil)
            if let index, sites.indices.contains(index) {
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                table.scrollRowToVisible(index)
            }
        } catch { status.stringValue = error.localizedDescription }
    }
    func numberOfRows(in tableView: NSTableView) -> Int { sites.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let site = sites[row]
        let value: String
        switch column?.identifier.rawValue {
        case "kind": value = site.kind == .exact ? "精确域名" : "域名正则"
        case "mode": value = site.mode == .english ? "英文" : "中文"
        case "domains": value = domains.summary(for: site.domainIDs)
        default: value = site.pattern
        }
        let label = SettingsLayout.tableLabel(value, in: tableView, column: column)
        switch column?.identifier.rawValue {
        case "kind":
            label.font = .systemFont(ofSize: 12)
            label.textColor = .secondaryLabelColor
        case "mode":
            label.font = .systemFont(ofSize: 12, weight: .medium)
            label.textColor = site.mode == .chinese ? .controlAccentColor : .labelColor
        default:
            label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            label.textColor = .labelColor
        }
        return label
    }
    func tableViewSelectionDidChange(_ notification: Notification) {
        guard sites.indices.contains(table.selectedRow) else { return }
        let rule = sites[table.selectedRow]
        kind.selectItem(at: rule.kind == .exact ? 0 : 1)
        refreshPlaceholder()
        mode.selectItem(at: rule.mode == .english ? 1 : 0)
        pattern.stringValue = rule.pattern
        domains.selection = rule.domainIDs
    }

    @objc private func saveAddress() {
        let choice: AppInputMode? = [nil, .chinese, .english][address.indexOfSelectedItem]
        do {
            try store.setBrowserAddressMode(choice)
            status.stringValue = "已保存地址栏规则。"
        } catch {
            reload()
            status.stringValue = error.localizedDescription
        }
    }
    private var draft: BrowserSiteRule {
        BrowserSiteRule(kind: kind.indexOfSelectedItem == 0 ? .exact : .regex, pattern: pattern.stringValue,
                        mode: mode.indexOfSelectedItem == 1 ? .english : .chinese, domainIDs: domains.selection)
    }
    private func save(_ updated: [BrowserSiteRule], select index: Int?) {
        do {
            try store.setBrowserSites(updated, replacing: sites)
            status.stringValue = "已保存网站规则。"
            reload(select: index)
        } catch {
            let input = draft
            let original = sites
            let selected = table.selectedRow
            reload()
            if original == sites, sites.indices.contains(selected) {
                table.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
            }
            kind.selectItem(at: input.kind == .exact ? 0 : 1)
            refreshPlaceholder()
            mode.selectItem(at: input.mode == .chinese ? 0 : 1)
            pattern.stringValue = input.pattern
            domains.selection = input.domainIDs
            status.stringValue = error.localizedDescription
        }
    }
    private func selected() -> Int? {
        guard sites.indices.contains(table.selectedRow) else {
            status.stringValue = "请先选择一条网站规则。"
            return nil
        }
        return table.selectedRow
    }
    @objc private func appendSite() { save(sites + [draft], select: sites.count) }
    @objc private func editSite() {
        guard let index = selected() else { return }
        var updated = sites
        updated[index] = draft
        save(updated, select: index)
    }
    @objc private func removeSite() {
        guard let index = selected() else { return }
        var updated = sites
        updated.remove(at: index)
        save(updated, select: min(index, updated.count - 1))
    }
    @objc private func moveSiteUp() { move(-1) }
    @objc private func moveSiteDown() { move(1) }
    private func move(_ step: Int) {
        guard let index = selected() else { return }
        guard sites.indices.contains(index + step) else {
            status.stringValue = step < 0 ? "已是第一条规则。" : "已是最后一条规则。"
            return
        }
        var updated = sites
        updated.swapAt(index, index + step)
        save(updated, select: index + step)
    }
}
