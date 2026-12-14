import AppKit
import UniformTypeIdentifiers

@MainActor
final class PersonalLexiconPane: NSView, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    private enum Section: Int { case saved = 0, pending = 1 }

    private let store: PinyinLexicon
    private let back: () -> Void
    private let sectionSwitch = NSSegmentedControl()
    private let searchField = NSSearchField()
    private let table = NSTableView()
    private let termField = NSTextField()
    private let codeField = NSTextField()
    private let usesField = NSTextField()
    private let savedControls = NSStackView()
    private let pendingControls = NSStackView()
    private let summaryLabel = SettingsLayout.caption("")
    private let status = SettingsLayout.caption("")
    private var savedEntries = [PersonalWordEntry]()
    private var pendingEntries = [PendingWordEntry]()
    private var learningThreshold = 3
    private var section: Section = .saved

    init(store: PinyinLexicon, back: @escaping () -> Void) {
        self.store = store
        self.back = back
        super.init(frame: .zero)

        func makeButton(_ title: String, _ action: Selector, symbol: String? = nil) -> NSButton {
            let button = NSButton(title: title, target: self, action: action)
            button.bezelStyle = .rounded
            if let symbol {
                button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
                button.imagePosition = .imageLeading
            }
            return button
        }

        let column = SettingsLayout.column(in: self, topInset: 14, bottomInset: 14)

        let topSpacer = NSView()
        topSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        topSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let top = NSStackView(views: [
            makeButton("返回", #selector(closePage), symbol: "chevron.left"),
            SettingsLayout.heading("个人词库管理"),
            topSpacer,
            makeButton("导出词库…", #selector(exportWords), symbol: "square.and.arrow.up")
        ])
        top.alignment = .centerY
        top.spacing = 10
        column.addArrangedSubview(top)
        top.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.setCustomSpacing(12, after: top)

        sectionSwitch.segmentCount = 2
        sectionSwitch.trackingMode = .selectOne
        sectionSwitch.segmentStyle = .rounded
        sectionSwitch.setLabel("已收录词条", forSegment: 0)
        sectionSwitch.setLabel("学习中", forSegment: 1)
        sectionSwitch.selectedSegment = 0
        sectionSwitch.target = self
        sectionSwitch.action = #selector(changeSection)

        searchField.placeholderString = "搜索词条或拼音…"
        searchField.setAccessibilityLabel("搜索个人词库")
        searchField.delegate = self
        searchField.widthAnchor.constraint(equalToConstant: 200).isActive = true

        let toolbarSpacer = NSView()
        toolbarSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        toolbarSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let toolbar = NSStackView(views: [sectionSwitch, toolbarSpacer, searchField])
        toolbar.alignment = .centerY
        toolbar.spacing = 8

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        for (id, title, width, right) in [
            ("term", "词条", 180, false),
            ("code", "拼音编码", 220, false),
            ("count", "使用次数", 96, true)
        ] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = CGFloat(width)
            col.headerCell.alignment = right ? .right : .left
            col.resizingMask = id == "code" ? .autoresizingMask : []
            table.addTableColumn(col)
        }
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 2)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.allowsMultipleSelection = false
        table.delegate = self
        table.dataSource = self
        table.setAccessibilityLabel("个人词库列表")
        scroll.documentView = table
        let tableContainer = SettingsLayout.insetScrollContainer(for: scroll)
        tableContainer.setContentHuggingPriority(.defaultLow, for: .vertical)
        tableContainer.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        termField.bezelStyle = .roundedBezel
        termField.placeholderString = "词条（如 乔丹之石）"
        termField.setAccessibilityLabel("个人词条文本")
        termField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        termField.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true

        codeField.bezelStyle = .roundedBezel
        codeField.placeholderString = "拼音（如 qiaodanzhishi）"
        codeField.setAccessibilityLabel("个人词条拼音")
        codeField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        codeField.widthAnchor.constraint(greaterThanOrEqualToConstant: 140).isActive = true

        usesField.bezelStyle = .roundedBezel
        usesField.placeholderString = "权重"
        usesField.stringValue = "0"
        usesField.alignment = .right
        usesField.setAccessibilityLabel("个人词条权重")
        usesField.widthAnchor.constraint(equalToConstant: 58).isActive = true

        let editorRow = NSStackView(views: [termField, codeField, usesField])
        editorRow.alignment = .centerY
        editorRow.spacing = 8
        termField.widthAnchor.constraint(equalTo: codeField.widthAnchor, multiplier: 0.85).isActive = true

        let savedSpacer = NSView()
        savedSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        savedSpacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let savedButtons = NSStackView(views: [
            makeButton("添加", #selector(addWord), symbol: "plus"),
            makeButton("更新所选", #selector(updateWord)),
            makeButton("删除", #selector(deleteWord)),
            savedSpacer,
            makeButton("权重 +1", #selector(boostWord), symbol: "arrow.up")
        ])
        savedButtons.alignment = .centerY
        savedButtons.spacing = 6

        savedControls.orientation = .vertical
        savedControls.alignment = .leading
        savedControls.spacing = 8
        savedControls.addArrangedSubview(editorRow)
        savedControls.addArrangedSubview(savedButtons)
        editorRow.widthAnchor.constraint(equalTo: savedControls.widthAnchor).isActive = true
        savedButtons.widthAnchor.constraint(equalTo: savedControls.widthAnchor).isActive = true

        let pendingHint = SettingsLayout.caption("分段拼出新词达到自动收词门槛后会自动转入「已收录词条」，也可手动立即收录。")
        let pendingSpacer = NSView()
        pendingSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let promoteButton = makeButton("立即收录", #selector(promotePending), symbol: "checkmark")
        promoteButton.bezelColor = .controlAccentColor
        let pendingButtons = NSStackView(views: [
            promoteButton,
            makeButton("移除", #selector(deletePending)),
            pendingSpacer,
            makeButton("刷新", #selector(reloadAction), symbol: "arrow.clockwise")
        ])
        pendingButtons.alignment = .centerY
        pendingButtons.spacing = 6

        pendingControls.orientation = .vertical
        pendingControls.alignment = .leading
        pendingControls.spacing = 8
        pendingControls.addArrangedSubview(pendingHint)
        pendingControls.addArrangedSubview(pendingButtons)
        pendingHint.widthAnchor.constraint(equalTo: pendingControls.widthAnchor).isActive = true
        pendingButtons.widthAnchor.constraint(equalTo: pendingControls.widthAnchor).isActive = true
        pendingControls.isHidden = true

        status.maximumNumberOfLines = 2

        let (_, box) = SettingsLayout.group("词条列表", symbol: "list.bullet.rectangle.fill", tint: .systemGreen, in: column,
                                            rows: [toolbar, summaryLabel, tableContainer, savedControls, pendingControls, status],
                                            separated: false, rowSpacing: 8, spacingAfter: 0)
        box.setContentHuggingPriority(.defaultLow, for: .vertical)
        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14).isActive = true

        reload()
    }

    required init?(coder: NSCoder) { nil }

    @objc private func closePage() { back() }

    @objc private func changeSection() {
        section = Section(rawValue: sectionSwitch.selectedSegment) ?? .saved
        savedControls.isHidden = section != .saved
        pendingControls.isHidden = section != .pending
        table.tableColumn(withIdentifier: .init("count"))?.title = section == .saved ? "使用次数" : "累计确认"
        status.stringValue = ""
        reload()
    }

    func controlTextDidChange(_ obj: Notification) {
        if obj.object as? NSSearchField === searchField {
            reload()
        }
    }

    @objc private func reloadAction() {
        status.stringValue = ""
        reload()
    }

    func reload(selectingTerm: String? = nil, code: String? = nil) {
        let query = PinyinLexicon.cleanedTerm(searchField.stringValue)
        do {
            // Switching sections always reloads, so only read and retain the visible list.
            switch section {
            case .saved:
                pendingEntries = []
                savedEntries = try store.personalWords(matching: query)
                summaryLabel.stringValue = "共 \(savedEntries.count) 条已收录个人词条（按使用次数从高到低排序，优先于系统词库显示）。"
            case .pending:
                savedEntries = []
                learningThreshold = try store.learningThreshold()
                pendingEntries = try store.pendingWords(matching: query)
                summaryLabel.stringValue = "共 \(pendingEntries.count) 条学习中的候选新词（当前自动收词门槛：\(learningThreshold) 次）。"
            }
        } catch {
            savedEntries = []
            pendingEntries = []
            status.stringValue = error.localizedDescription
        }
        table.reloadData()
        table.deselectAll(nil)
        if section == .saved, let selectingTerm, let code,
           let idx = savedEntries.firstIndex(where: { $0.term == selectingTerm && $0.code == code }) {
            table.selectRowIndexes(IndexSet(integer: idx), byExtendingSelection: false)
            table.scrollRowToVisible(idx)
        }
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        section == .saved ? savedEntries.count : pendingEntries.count
    }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = column?.identifier.rawValue
        let text: String
        switch section {
        case .saved:
            let entry = savedEntries[row]
            switch id {
            case "term": text = entry.term
            case "code": text = entry.code
            default: text = String(entry.uses)
            }
        case .pending:
            let entry = pendingEntries[row]
            switch id {
            case "term": text = entry.term
            case "code": text = entry.code
            default: text = "\(entry.confirmations) / \(learningThreshold)"
            }
        }
        let field = SettingsLayout.tableLabel(text, in: tableView, column: column)
        switch id {
        case "code":
            field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            field.textColor = .secondaryLabelColor
        case "count":
            field.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            field.alignment = .right
        default:
            field.font = .systemFont(ofSize: 13, weight: .medium)
        }
        return field
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard section == .saved, savedEntries.indices.contains(table.selectedRow) else { return }
        let entry = savedEntries[table.selectedRow]
        termField.stringValue = entry.term
        codeField.stringValue = entry.code
        usesField.stringValue = String(entry.uses)
    }

    private func parsedUses() throws -> Int {
        let raw = usesField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return 0 }
        guard let value = Int(raw), value >= 0 else {
            throw PinyinDataError("权重必须为非负整数。")
        }
        return value
    }

    @objc private func addWord() {
        do {
            let uses = try parsedUses()
            let term = PinyinLexicon.cleanedTerm(termField.stringValue)
            let code = codeField.stringValue
            try store.upsertPersonalWord(code: code, term: term, uses: uses)
            let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().replacingOccurrences(of: "ü", with: "v")
                .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "'", with: "")
            status.stringValue = "已保存词条「\(term)」，下次输入即可生效。"
            reload(selectingTerm: term, code: normalized)
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func updateWord() {
        guard savedEntries.indices.contains(table.selectedRow) else {
            status.stringValue = "请先在列表中选择一条词条。"
            return
        }
        let original = savedEntries[table.selectedRow]
        do {
            let uses = try parsedUses()
            let term = PinyinLexicon.cleanedTerm(termField.stringValue)
            let code = codeField.stringValue
            try store.upsertPersonalWord(code: code, term: term, uses: uses, replacing: original)
            let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased().replacingOccurrences(of: "ü", with: "v")
                .replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "'", with: "")
            status.stringValue = "已更新「\(term)」（权重 \(uses)）。"
            reload(selectingTerm: term, code: normalized)
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func boostWord() {
        guard savedEntries.indices.contains(table.selectedRow) else {
            status.stringValue = "请先在列表中选择一条词条。"
            return
        }
        let entry = savedEntries[table.selectedRow]
        do {
            let nextUses = entry.uses + 1
            try store.upsertPersonalWord(code: entry.code, term: entry.term, uses: nextUses)
            usesField.stringValue = String(nextUses)
            status.stringValue = "已将「\(entry.term)」的权重提升至 \(nextUses)。"
            reload(selectingTerm: entry.term, code: entry.code)
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func deleteWord() {
        guard savedEntries.indices.contains(table.selectedRow) else {
            status.stringValue = "请先在列表中选择要删除的词条。"
            return
        }
        let entry = savedEntries[table.selectedRow]
        do {
            try store.deletePersonalWord(code: entry.code, term: entry.term)
            status.stringValue = "已删除「\(entry.term)」。"
            reload()
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func promotePending() {
        guard pendingEntries.indices.contains(table.selectedRow) else {
            status.stringValue = "请先选择一条学习中的候选词。"
            return
        }
        let entry = pendingEntries[table.selectedRow]
        do {
            try store.promotePendingWord(code: entry.code, term: entry.term)
            status.stringValue = "已将「\(entry.term)」收录到个人词库。"
            reload()
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func deletePending() {
        guard pendingEntries.indices.contains(table.selectedRow) else {
            status.stringValue = "请先选择一条学习中的候选词。"
            return
        }
        let entry = pendingEntries[table.selectedRow]
        do {
            try store.deletePendingWord(code: entry.code, term: entry.term)
            status.stringValue = "已移除「\(entry.term)」。"
            reload()
        } catch {
            status.stringValue = error.localizedDescription
        }
    }

    @objc private func exportWords() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "aime-personal-lexicon.txt"
        panel.allowedContentTypes = [.plainText]
        panel.prompt = "导出词库"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            do {
                let content = try self.store.exportPersonalWordsTSV()
                try content.write(to: url, atomically: true, encoding: .utf8)
                let lines = content.split(separator: "\n").count
                self.status.stringValue = "已导出 \(lines) 条个人词条。"
            } catch {
                self.status.stringValue = error.localizedDescription
            }
        }
    }
}
