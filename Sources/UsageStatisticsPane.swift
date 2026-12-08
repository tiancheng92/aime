import AppKit

@MainActor
final class UsageStatisticsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private let statistics = UsageStatistics(databaseURL: PinyinLexicon.settingsURL)
    private let table = NSTableView()
    private let status = SettingsLayout.caption("")
    private var detailTitle = NSTextField(labelWithString: "")
    private let localRate = NSTextField(labelWithString: "")
    private let serverRate = NSTextField(labelWithString: "")
    private let cost = NSTextField(labelWithString: "")
    private var rows = [DailyUsage]()

    override init(frame: NSRect) {
        super.init(frame: frame)
        let column = SettingsLayout.column(in: self, bottomInset: 16)

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        table.setAccessibilityLabel("每日使用统计")
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 2)
        for (id, title, width, alignRight) in [
            ("date", "本地日期", 132, false),
            ("characters", "输入字数", 74, true),
            ("input", "输入 token", 84, true),
            ("output", "输出 token", 84, true),
            ("total", "总 token", 82, true),
            ("missing", "用量不全", 72, true)
        ] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = CGFloat(width)
            col.headerCell.alignment = alignRight ? .right : .left
            table.addTableColumn(col)
        }
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsEmptySelection = false
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        let tableContainer = SettingsLayout.insetScrollContainer(for: scroll)
        tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 210).isActive = true

        let refresh = NSButton(title: "刷新", target: self, action: #selector(reload))
        refresh.bezelStyle = .rounded
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        refresh.imagePosition = .imageLeading
        let (_, tableBox) = SettingsLayout.group("每日用量", symbol: "chart.bar", in: column, rows: [status, tableContainer], separated: false, trailing: refresh)
        tableBox.setContentHuggingPriority(.defaultLow, for: .vertical)

        func makeMetricTile(title: String, symbol: String, field: NSTextField, accent: Bool = false) -> SettingsMetricTile {
            let icon = SettingsLayout.statusBadge(symbol: symbol, tint: accent ? .controlAccentColor : .secondaryLabelColor)
            let label = SettingsLayout.caption(title)
            label.font = .systemFont(ofSize: 11.5, weight: .medium)
            let header = NSStackView(views: [icon, label])
            header.orientation = .horizontal
            header.alignment = .centerY
            header.spacing = 5

            field.font = .monospacedDigitSystemFont(ofSize: 17, weight: .semibold)
            field.textColor = accent ? .controlAccentColor : .labelColor
            field.alignment = .left
            field.lineBreakMode = .byTruncatingTail
            field.setAccessibilityLabel(title)
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

            let stack = NSStackView(views: [header, field])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false

            let tile = SettingsMetricTile()
            tile.addSubview(stack)
            NSLayoutConstraint.activate([
                stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 12),
                stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -12),
                stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 10),
                stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -10)
            ])
            return tile
        }

        let localCol = makeMetricTile(title: "本地缓存命中率", symbol: "bolt.fill", field: localRate)
        let serverCol = makeMetricTile(title: "服务端缓存命中率", symbol: "server.rack", field: serverRate)
        let costCol = makeMetricTile(title: "费用", symbol: "creditcard", field: cost, accent: true)

        let metricsRow = NSStackView(views: [localCol, serverCol, costCol])
        metricsRow.orientation = .horizontal
        metricsRow.alignment = .centerY
        metricsRow.spacing = 10
        NSLayoutConstraint.activate([
            localCol.widthAnchor.constraint(equalTo: serverCol.widthAnchor),
            serverCol.widthAnchor.constraint(equalTo: costCol.widthAnchor)
        ])

        let (heading, _) = SettingsLayout.group("缓存与费用", symbol: "gauge.with.dots.needle.67percent", in: column, rows: [metricsRow], separated: false, spacingAfter: 0)
        detailTitle = heading
        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    @objc func reload() {
        let day = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].day : nil
        do {
            rows = try statistics.days()
            status.stringValue = "仅统计已收到服务端响应的请求（含文字模型与云端听写，中途取消或网络失败不计入）；「用量不全」表示响应未含完整 token。"
        } catch {
            rows = []
            status.stringValue = error.localizedDescription
        }
        table.reloadData()
        if !rows.isEmpty {
            let index = rows.firstIndex { $0.day == day } ?? 0
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        showSelectedDay()
    }

    func tableViewSelectionDidChange(_ notification: Notification) { showSelectedDay() }

    private func showSelectedDay() {
        guard rows.indices.contains(table.selectedRow) else {
            detailTitle.stringValue = "缓存与费用"
            for field in [localRate, serverRate, cost] { field.stringValue = "—"; field.toolTip = nil }
            return
        }
        let row = rows[table.selectedRow]
        detailTitle.stringValue = "\(row.day) 缓存与费用"
        localRate.stringValue = row.localCacheText
        localRate.toolTip = "本地复用 \(row.localHits) 次，已响应请求 \(row.trackedRequests) 次。命中率为本地复用次数占两者合计的比例。"
        serverRate.stringValue = row.serverCacheText
        serverRate.toolTip = "已报告缓存明细的 \(row.cacheRequests) 次响应中，\(row.cachedInputTokens) 个输入 token 命中缓存，共 \(row.cacheInputTokens) 个输入 token。"
        cost.stringValue = row.costText
        cost.toolTip = "优先采用接口返回的实际费用，否则按已知模型官方单价估算（仅统计已完成响应的请求）；人民币与美元分别汇总。"
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }
    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let data = rows[row]
        let id = column?.identifier.rawValue
        let text: String
        switch id {
        case "date": text = row == 0 ? "今天 " + data.day : data.day
        case "characters": text = String(data.characters)
        case "input": text = data.tokenText(data.inputTokens, missing: data.missingInput)
        case "output": text = data.tokenText(data.outputTokens, missing: data.missingOutput)
        case "total": text = data.tokenText(data.totalTokens, missing: data.missingTotal)
        default: text = String(data.incompleteRequests)
        }
        let field = NSTextField(labelWithString: text)
        if id == "date" {
            field.font = .systemFont(ofSize: 12.5, weight: row == 0 ? .medium : .regular)
            field.alignment = .left
        } else {
            field.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
            field.alignment = .right
            if id == "missing", data.incompleteRequests == 0 {
                field.textColor = .tertiaryLabelColor
            }
        }
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = text
        return field
    }
}
