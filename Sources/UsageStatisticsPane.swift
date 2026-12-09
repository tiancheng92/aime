import AppKit
import QuartzCore
import UniformTypeIdentifiers

@MainActor
private final class UsageProgressBar: NSView {
    private var ratio: CGFloat = 0
    private var tint: NSColor = .controlAccentColor

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 5) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func update(ratio: CGFloat?, tint: NSColor) {
        self.ratio = max(0, min(1, ratio ?? 0))
        self.tint = tint
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let trackRect = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        let radius = bounds.height / 2
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: radius, yRadius: radius)
        (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.075)).setFill()
        trackPath.fill()

        guard ratio > 0.001 else { return }
        let fillWidth = max(bounds.height, bounds.width * ratio)
        let fillRect = NSRect(x: 0, y: 0, width: min(bounds.width, fillWidth), height: bounds.height)
        let fillPath = NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius)
        tint.withAlphaComponent(dark ? 0.88 : 0.85).setFill()
        fillPath.fill()
    }
}

@MainActor
private final class UsageTrendChartView: NSView {
    enum Metric: Int, CaseIterable {
        case characters
        case tokens
        case cost

        var title: String {
            switch self {
            case .characters: return "字数"
            case .tokens: return "Token"
            case .cost: return "费用"
            }
        }

        var tint: NSColor {
            switch self {
            case .characters: return .systemBlue
            case .tokens: return .systemIndigo
            case .cost: return .systemGreen
            }
        }
    }

    var onSelectDay: ((String) -> Void)?
    private var days = [DailyUsage]() // Chronological (oldest -> newest)
    private var selectedDay: String?
    private var metric = Metric.characters
    private var hoveredIndex: Int?
    private var tracking: NSTrackingArea?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { nil }

    func update(rows: [DailyUsage], selectedDay: String?, metric: Metric) {
        // rows arrive newest-first; show up to 14 most recent days left -> right.
        self.days = Array(rows.prefix(14).reversed())
        self.selectedDay = selectedDay
        self.metric = metric
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let idx = barIndex(at: point)
        if idx != hoveredIndex {
            hoveredIndex = idx
            if let idx, days.indices.contains(idx) {
                let d = days[idx]
                toolTip = "\(d.day)  ·  输入 \(d.characters) 字  ·  总 token \(d.tokenText(d.totalTokens, missing: d.missingTotal))  ·  费用 \(d.costText)"
            } else {
                toolTip = nil
            }
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredIndex != nil {
            hoveredIndex = nil
            toolTip = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let idx = barIndex(at: point), days.indices.contains(idx) else { return }
        onSelectDay?(days[idx].day)
    }

    private func value(for row: DailyUsage) -> Double {
        switch metric {
        case .characters: return Double(row.characters)
        case .tokens: return Double(row.totalTokens)
        case .cost: return Double(row.cnyNanounits + row.usdNanounits) / 1_000_000_000.0
        }
    }

    private func peakLabel(for maxValue: Double) -> String {
        guard maxValue > 0 else { return "0" }
        switch metric {
        case .characters:
            return maxValue >= 10_000 ? String(format: "%.1fw 字", maxValue / 10_000) : "\(Int(maxValue.rounded())) 字"
        case .tokens:
            return maxValue >= 1000 ? String(format: "%.1fk", maxValue / 1000) : "\(Int(maxValue.rounded()))"
        case .cost:
            return String(format: "%.4f", maxValue)
        }
    }

    private func plotRect() -> NSRect {
        NSRect(x: 10, y: 18, width: max(1, bounds.width - 20), height: max(1, bounds.height - 36))
    }

    private func barIndex(at point: NSPoint) -> Int? {
        guard !days.isEmpty else { return nil }
        let plot = plotRect()
        guard point.x >= plot.minX, point.x <= plot.maxX, point.y >= 0, point.y <= bounds.height else { return nil }
        let slot = plot.width / CGFloat(days.count)
        let idx = Int((point.x - plot.minX) / slot)
        return days.indices.contains(idx) ? idx : nil
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let bg = NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8)
        (dark ? NSColor.white.withAlphaComponent(0.03) : NSColor.black.withAlphaComponent(0.022)).setFill()
        bg.fill()
        (dark ? NSColor.white.withAlphaComponent(0.08) : NSColor.black.withAlphaComponent(0.055)).setStroke()
        bg.lineWidth = 0.5
        bg.stroke()

        guard !days.isEmpty else {
            let text = "暂无统计趋势" as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
            let size = text.size(withAttributes: attrs)
            text.draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2), withAttributes: attrs)
            return
        }

        let plot = plotRect()
        let values = days.map(value(for:))
        let maxValue = values.max() ?? 0
        let nonZero = values.filter { $0 > 0 }
        let avgValue = nonZero.isEmpty ? 0 : nonZero.reduce(0, +) / Double(nonZero.count)

        // Subtle gridlines (top & mid & base)
        let gridColor = dark ? NSColor.white.withAlphaComponent(0.07) : NSColor.black.withAlphaComponent(0.06)
        gridColor.setStroke()
        for frac in [CGFloat(0), 0.5, 1.0] {
            let y = floor(plot.minY + plot.height * frac) + 0.5
            let line = NSBezierPath()
            line.move(to: NSPoint(x: plot.minX, y: y))
            line.line(to: NSPoint(x: plot.maxX, y: y))
            line.lineWidth = 0.5
            if frac < 1.0 { line.setLineDash([2, 3], count: 2, phase: 0) }
            line.stroke()
        }

        // Dashed average reference line
        if maxValue > 0, avgValue > 0, days.count > 1 {
            let avgY = floor(plot.maxY - CGFloat(avgValue / maxValue) * (plot.height - 2)) + 0.5
            let avgLine = NSBezierPath()
            avgLine.move(to: NSPoint(x: plot.minX, y: avgY))
            avgLine.line(to: NSPoint(x: plot.maxX, y: avgY))
            avgLine.lineWidth = 0.8
            avgLine.setLineDash([3, 3], count: 2, phase: 0)
            metric.tint.withAlphaComponent(dark ? 0.35 : 0.30).setStroke()
            avgLine.stroke()
        }

        // Peak & average captions top-left / top-right
        let peakAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium),
            .foregroundColor: NSColor.tertiaryLabelColor
        ]
        if avgValue > 0, days.count > 1 {
            let avgText = ("日均 " + peakLabel(for: avgValue)) as NSString
            avgText.draw(at: NSPoint(x: plot.minX, y: 2), withAttributes: peakAttrs)
        }
        let peak = ("峰值 " + peakLabel(for: maxValue)) as NSString
        let peakSize = peak.size(withAttributes: peakAttrs)
        peak.draw(at: NSPoint(x: plot.maxX - peakSize.width, y: 2), withAttributes: peakAttrs)

        let slot = plot.width / CGFloat(days.count)
        let barWidth = min(24, max(7, slot * 0.58))
        let todayDay = days.last?.day

        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        let selectedLabelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
            .foregroundColor: metric.tint
        ]

        let step = days.count <= 7 ? 1 : 2
        for (i, row) in days.enumerated() {
            let val = values[i]
            let ratio = maxValue > 0 ? CGFloat(val / maxValue) : 0
            let height = val > 0 ? max(4, ratio * (plot.height - 4)) : 2
            let centerX = plot.minX + slot * (CGFloat(i) + 0.5)
            let rect = NSRect(x: floor(centerX - barWidth / 2),
                              y: plot.maxY - height,
                              width: barWidth,
                              height: height)
            let isSelected = row.day == selectedDay
            let isHovered = i == hoveredIndex

            let radius = min(4.0, barWidth / 2, height / 2)
            let barPath = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
            if val <= 0 {
                (dark ? NSColor.white.withAlphaComponent(0.10) : NSColor.black.withAlphaComponent(0.08)).setFill()
                barPath.fill()
            } else {
                let topAlpha: CGFloat = isSelected ? 0.98 : (isHovered ? 0.72 : (dark ? 0.48 : 0.42))
                let botAlpha: CGFloat = isSelected ? 0.68 : (isHovered ? 0.45 : (dark ? 0.22 : 0.18))
                if let gradient = NSGradient(starting: metric.tint.withAlphaComponent(topAlpha),
                                             ending: metric.tint.withAlphaComponent(botAlpha)) {
                    gradient.draw(in: barPath, angle: 90)
                } else {
                    metric.tint.withAlphaComponent(topAlpha).setFill()
                    barPath.fill()
                }
            }

            if isSelected, val > 0 {
                let valText = peakLabel(for: val) as NSString
                let valAttrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold),
                    .foregroundColor: metric.tint
                ]
                let sz = valText.size(withAttributes: valAttrs)
                let vx = max(plot.minX, min(plot.maxX - sz.width, centerX - sz.width / 2))
                let vy = max(plot.minY - 2, rect.minY - sz.height - 2)
                valText.draw(at: NSPoint(x: vx, y: vy), withAttributes: valAttrs)
            }

            let showTick = isSelected || i == 0 || i == days.count - 1 || (i % step == 0 && i < days.count - 1)
            if showTick {
                let shortLabel: String
                if row.day == todayDay, days.count <= 10 || isSelected {
                    shortLabel = "今"
                } else {
                    shortLabel = String(row.day.suffix(5))
                }
                let ns = shortLabel as NSString
                let attrs = isSelected ? selectedLabelAttrs : labelAttrs
                let sz = ns.size(withAttributes: attrs)
                let tx = max(plot.minX, min(plot.maxX - sz.width, centerX - sz.width / 2))
                ns.draw(at: NSPoint(x: tx, y: plot.maxY + 3), withAttributes: attrs)
            }
        }
    }
}

@MainActor
final class UsageStatisticsPane: NSView, NSTableViewDataSource, NSTableViewDelegate {
    private enum RangeFilter: Int, CaseIterable {
        case today
        case week
        case month
        case all

        var title: String {
            switch self {
            case .today: return "今日"
            case .week: return "近 7 天"
            case .month: return "近 30 天"
            case .all: return "全部"
            }
        }

        var maxDays: Int? {
            switch self {
            case .today: return 1
            case .week: return 7
            case .month: return 30
            case .all: return nil
            }
        }
    }

    private let statistics: UsageStatistics
    private let table = NSTableView()
    private let status = SettingsLayout.caption("")
    private let rangePicker = NSSegmentedControl(labels: RangeFilter.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let chartMetricPicker = NSSegmentedControl(labels: UsageTrendChartView.Metric.allCases.map(\.title), trackingMode: .selectOne, target: nil, action: nil)
    private let chart = UsageTrendChartView()

    // Hero KPI fields (reflect active RangeFilter)
    private let totalCharsValue = NSTextField(labelWithString: "—")
    private let totalCharsSub = SettingsLayout.caption("")
    private let totalReqValue = NSTextField(labelWithString: "—")
    private let totalReqSub = SettingsLayout.caption("")
    private let totalTokensValue = NSTextField(labelWithString: "—")
    private let totalTokensSub = SettingsLayout.caption("")
    private let totalCostValue = NSTextField(labelWithString: "—")
    private let totalCostSub = SettingsLayout.caption("")

    // Selected-day detail fields (keep exact accessibility labels & contracts)
    private var detailTitle = NSTextField(labelWithString: "")
    private let localRate = NSTextField(labelWithString: "")
    private let localBar = UsageProgressBar()
    private let localSub = SettingsLayout.caption("")
    private let serverRate = NSTextField(labelWithString: "")
    private let serverBar = UsageProgressBar()
    private let serverSub = SettingsLayout.caption("")
    private let cost = NSTextField(labelWithString: "")
    private let costSub = SettingsLayout.caption("")

    private var rows = [DailyUsage]()

    init(frame: NSRect, databaseURL: URL = PinyinLexicon.settingsURL) {
        self.statistics = UsageStatistics(databaseURL: databaseURL)
        super.init(frame: frame)
        let column = SettingsLayout.column(in: self, topInset: 12, bottomInset: 12)

        // MARK: - Card 1: Overview KPIs + 14-day interactive trend bar chart
        rangePicker.segmentStyle = .automatic
        rangePicker.controlSize = .small
        rangePicker.selectedSegment = RangeFilter.week.rawValue
        rangePicker.target = self
        rangePicker.action = #selector(rangeChanged)
        rangePicker.setAccessibilityLabel("统计时间范围")

        let exportButton = NSButton(title: "导出图…", target: self, action: #selector(exportChartImage))
        exportButton.bezelStyle = .rounded
        exportButton.controlSize = .small
        exportButton.image = NSImage(systemSymbolName: "square.and.arrow.up", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        exportButton.imagePosition = .imageLeading
        exportButton.setAccessibilityLabel("导出使用统计图片")

        let refresh = NSButton(title: "刷新", target: self, action: #selector(reload))
        refresh.bezelStyle = .rounded
        refresh.controlSize = .small
        refresh.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        refresh.imagePosition = .imageLeading

        let overviewControls = NSStackView(views: [rangePicker, exportButton, refresh])
        overviewControls.alignment = .centerY
        overviewControls.spacing = 6

        let kpiChars = makeHeroTile(title: "输入字数", symbol: "character.cursor.ibeam", tint: .systemBlue, value: totalCharsValue, sub: totalCharsSub)
        let kpiReqs = makeHeroTile(title: "AI 请求", symbol: "sparkles", tint: .systemPurple, value: totalReqValue, sub: totalReqSub)
        let kpiTokens = makeHeroTile(title: "总 Token", symbol: "waveform.path.ecg", tint: .systemIndigo, value: totalTokensValue, sub: totalTokensSub)
        let kpiCost = makeHeroTile(title: "累计费用", symbol: "creditcard.fill", tint: .systemGreen, value: totalCostValue, sub: totalCostSub)
        let heroRow = NSStackView(views: [kpiChars, kpiReqs, kpiTokens, kpiCost])
        heroRow.orientation = .horizontal
        heroRow.alignment = .top
        heroRow.distribution = .fillEqually
        heroRow.spacing = 8

        let chartTitle = SettingsLayout.caption("近 14 天趋势（点击柱条定位对应日期）")
        chartTitle.font = .systemFont(ofSize: 11, weight: .medium)
        chartMetricPicker.segmentStyle = .automatic
        chartMetricPicker.controlSize = .mini
        chartMetricPicker.selectedSegment = UsageTrendChartView.Metric.characters.rawValue
        chartMetricPicker.target = self
        chartMetricPicker.action = #selector(chartMetricChanged)
        chartMetricPicker.setAccessibilityLabel("趋势图指标")
        let chartSpacer = NSView()
        chartSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let chartHeader = NSStackView(views: [chartTitle, chartSpacer, chartMetricPicker])
        chartHeader.alignment = .centerY

        chart.translatesAutoresizingMaskIntoConstraints = false
        chart.heightAnchor.constraint(equalToConstant: 88).isActive = true
        chart.onSelectDay = { [weak self] day in
            guard let self, let index = self.rows.firstIndex(where: { $0.day == day }) else { return }
            self.table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            self.table.scrollRowToVisible(index)
            self.showSelectedDay()
        }

        let chartStack = NSStackView(views: [chartHeader, chart])
        chartStack.orientation = .vertical
        chartStack.alignment = .leading
        chartStack.spacing = 4
        chartHeader.widthAnchor.constraint(equalTo: chartStack.widthAnchor).isActive = true
        chart.widthAnchor.constraint(equalTo: chartStack.widthAnchor).isActive = true

        SettingsLayout.group("使用概览", symbol: "chart.xyaxis.line", in: column,
                             rows: [heroRow, chartStack], separated: false,
                             trailing: overviewControls, spacingAfter: 10)

        // MARK: - Card 2: Selected-day Cache & Cost (with visual progress bars)
        let localTile = makeDetailTile(title: "本地缓存命中率", symbol: "bolt.fill", tint: .systemOrange,
                                       field: localRate, bar: localBar, sub: localSub)
        let serverTile = makeDetailTile(title: "服务端缓存命中率", symbol: "server.rack", tint: .systemBlue,
                                        field: serverRate, bar: serverBar, sub: serverSub)
        let costTile = makeDetailTile(title: "费用", symbol: "creditcard", tint: .systemGreen,
                                      field: cost, bar: nil, sub: costSub, accentValue: true)

        let metricsRow = NSStackView(views: [localTile, serverTile, costTile])
        metricsRow.orientation = .horizontal
        metricsRow.alignment = .top
        metricsRow.distribution = .fillEqually
        metricsRow.spacing = 8
        NSLayoutConstraint.activate([
            localTile.heightAnchor.constraint(equalTo: serverTile.heightAnchor),
            serverTile.heightAnchor.constraint(equalTo: costTile.heightAnchor)
        ])

        let (heading, _) = SettingsLayout.group("缓存与费用", symbol: "gauge.with.dots.needle.67percent",
                                                in: column, rows: [metricsRow], separated: false, spacingAfter: 10)
        detailTitle = heading

        // MARK: - Card 3: Daily Breakdown Table
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        table.setAccessibilityLabel("每日使用统计")
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 23
        table.intercellSpacing = NSSize(width: 6, height: 1)
        for (id, title, width, alignRight) in [
            ("date", "本地日期", 142, false),
            ("characters", "输入字数", 84, true),
            ("input", "输入 token", 94, true),
            ("output", "输出 token", 94, true),
            ("total", "总 token", 94, true),
            ("missing", "用量不全", 74, true)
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
        tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true

        status.maximumNumberOfLines = 1
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let (_, tableBox) = SettingsLayout.group("每日明细", symbol: "list.bullet.rectangle",
                                                 in: column, rows: [tableContainer, status],
                                                 separated: false, spacingAfter: 0)
        tableBox.setContentHuggingPriority(.defaultLow, for: .vertical)
        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    private func makeBadge(symbol: String, tint: NSColor) -> NSView {
        let holder = NSView()
        holder.wantsLayer = true
        holder.layer?.cornerRadius = 5
        holder.layer?.cornerCurve = .continuous
        holder.layer?.backgroundColor = tint.withAlphaComponent(0.13).cgColor
        holder.translatesAutoresizingMaskIntoConstraints = false
        let icon = SettingsLayout.statusBadge(symbol: symbol, tint: tint)
        icon.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(icon)
        NSLayoutConstraint.activate([
            holder.widthAnchor.constraint(equalToConstant: 20),
            holder.heightAnchor.constraint(equalToConstant: 20),
            icon.centerXAnchor.constraint(equalTo: holder.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: holder.centerYAnchor)
        ])
        return holder
    }

    private func makeHeroTile(title: String, symbol: String, tint: NSColor,
                              value: NSTextField, sub: NSTextField) -> SettingsMetricTile {
        let badge = makeBadge(symbol: symbol, tint: tint)
        let label = SettingsLayout.caption(title)
        label.font = .systemFont(ofSize: 11, weight: .medium)
        let header = NSStackView(views: [badge, label])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        value.font = .monospacedDigitSystemFont(ofSize: 16, weight: .semibold)
        value.textColor = .labelColor
        value.lineBreakMode = .byTruncatingTail
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sub.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        sub.textColor = .tertiaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.maximumNumberOfLines = 1
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [header, value, sub])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setCustomSpacing(5, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let tile = SettingsMetricTile()
        tile.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -8)
        ])
        return tile
    }

    private func makeDetailTile(title: String, symbol: String, tint: NSColor,
                                field: NSTextField, bar: UsageProgressBar?, sub: NSTextField,
                                accentValue: Bool = false) -> SettingsMetricTile {
        let badge = makeBadge(symbol: symbol, tint: tint)
        let label = SettingsLayout.caption(title)
        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        let header = NSStackView(views: [badge, label])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        field.font = .monospacedDigitSystemFont(ofSize: 16.5, weight: .semibold)
        field.textColor = accentValue ? tint : .labelColor
        field.alignment = .left
        field.lineBreakMode = .byTruncatingTail
        field.setAccessibilityLabel(title)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sub.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        sub.textColor = .tertiaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.maximumNumberOfLines = 1
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        var arranged: [NSView] = [header, field]
        if let bar {
            bar.translatesAutoresizingMaskIntoConstraints = false
            arranged.append(bar)
        }
        arranged.append(sub)

        let stack = NSStackView(views: arranged)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(5, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let tile = SettingsMetricTile()
        tile.addSubview(stack)
        if let bar {
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: tile.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: tile.trailingAnchor, constant: -11),
            stack.topAnchor.constraint(equalTo: tile.topAnchor, constant: 8),
            stack.bottomAnchor.constraint(equalTo: tile.bottomAnchor, constant: -8)
        ])
        return tile
    }

    @objc func reload() {
        let day = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].day : nil
        do {
            rows = try statistics.days()
            status.stringValue = "仅统计已收到服务端响应的请求（含文字模型与云端听写，取消/失败不计入）；「用量不全」表示响应未含完整 token。"
        } catch {
            rows = []
            status.stringValue = error.localizedDescription
        }
        table.reloadData()
        if !rows.isEmpty {
            let index = rows.firstIndex { $0.day == day } ?? 0
            table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        }
        updateSummary()
        showSelectedDay()
    }

    @objc private func rangeChanged() {
        updateSummary()
    }

    @objc private func chartMetricChanged() {
        updateChart()
    }

    func snapshotPNGData(scale: CGFloat = 2.0) -> Data? {
        layoutSubtreeIfNeeded()
        let size = bounds.size
        guard size.width > 0, size.height > 0 else { return nil }
        let pixW = Int(ceil(size.width * scale))
        let pixH = Int(ceil(size.height * scale))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixW, pixelsHigh: pixH,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor(calibratedWhite: 0.14, alpha: 1.0) : NSColor.windowBackgroundColor).setFill()
        bounds.fill()
        NSGraphicsContext.restoreGraphicsState()
        cacheDisplay(in: bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    @objc private func exportChartImage() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let day = rows.first?.day ?? "stats"
        panel.nameFieldStringValue = "AIME-使用统计-\(day).png"
        panel.prompt = "导出 PNG"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            guard let data = self.snapshotPNGData(scale: 2.0) else {
                self.status.stringValue = "生成统计图片失败。"
                return
            }
            do {
                try data.write(to: url, options: .atomic)
                self.status.stringValue = "已导出高清统计图片：\(url.lastPathComponent)"
            } catch {
                self.status.stringValue = "导出统计图片失败：\(error.localizedDescription)"
            }
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        showSelectedDay()
    }

    private func activeRange() -> RangeFilter {
        RangeFilter(rawValue: rangePicker.selectedSegment) ?? .week
    }

    private func activeChartMetric() -> UsageTrendChartView.Metric {
        UsageTrendChartView.Metric(rawValue: chartMetricPicker.selectedSegment) ?? .characters
    }

    private static func compactCount(_ value: Int) -> String {
        if value >= 1_000_000 { return String(format: "%.2fM", Double(value) / 1_000_000.0) }
        if value >= 10_000 { return String(format: "%.1fk", Double(value) / 1000.0) }
        return NumberFormatter.localizedString(from: NSNumber(value: value), number: .decimal)
    }

    private static func compactCost(_ aggregate: DailyUsage) -> String {
        guard aggregate.requests > 0 else { return "¥0" }
        func format(_ nanounits: Int) -> String {
            let v = Double(nanounits) / 1_000_000_000.0
            if v == 0 { return "0" }
            if v >= 1 { return String(format: "%.2f", v) }
            let s = String(format: "%.4f", v)
            return s.replacingOccurrences(of: #"0+$"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\.$"#, with: "", options: .regularExpression)
        }
        var parts = [String]()
        if aggregate.cnyRequests > 0 { parts.append("¥" + format(aggregate.cnyNanounits)) }
        if aggregate.usdRequests > 0 { parts.append("$" + format(aggregate.usdNanounits)) }
        guard !parts.isEmpty else { return "未知" }
        return parts.joined(separator: " + ") + (aggregate.cnyRequests + aggregate.usdRequests < aggregate.requests ? "（部分）" : "")
    }

    private func updateSummary() {
        let filter = activeRange()
        let subset: ArraySlice<DailyUsage> = filter.maxDays.map { rows.prefix($0) } ?? rows[...]
        guard !subset.isEmpty else {
            totalCharsValue.stringValue = "0"
            totalCharsSub.stringValue = "暂无记录"
            totalReqValue.stringValue = "0"
            totalReqSub.stringValue = "本地复用 0 次"
            totalTokensValue.stringValue = "0"
            totalTokensSub.stringValue = "入 0 · 出 0"
            totalCostValue.stringValue = "¥0"
            totalCostSub.stringValue = filter.title
            updateChart()
            return
        }

        let chars = subset.reduce(0) { $0 + $1.characters }
        let reqs = subset.reduce(0) { $0 + $1.requests }
        let localHits = subset.reduce(0) { $0 + $1.localHits }
        let inTok = subset.reduce(0) { $0 + $1.inputTokens }
        let outTok = subset.reduce(0) { $0 + $1.outputTokens }
        let totTok = subset.reduce(0) { $0 + $1.totalTokens }

        var aggregate = DailyUsage(day: "")
        for r in subset {
            aggregate.requests += r.requests
            aggregate.cnyRequests += r.cnyRequests
            aggregate.usdRequests += r.usdRequests
            aggregate.cnyNanounits += r.cnyNanounits
            aggregate.usdNanounits += r.usdNanounits
        }

        let dayCount = max(1, subset.count)
        totalCharsValue.stringValue = Self.compactCount(chars)
        totalCharsValue.toolTip = "\(filter.title)共输入 \(chars) 字"
        totalCharsSub.stringValue = dayCount > 1 ? "日均 \(Self.compactCount(chars / dayCount)) 字" : "今日输入"

        totalReqValue.stringValue = Self.compactCount(reqs)
        totalReqValue.toolTip = "\(filter.title)网络请求 \(reqs) 次，本地缓存复用 \(localHits) 次"
        totalReqSub.stringValue = "本地复用 \(localHits) 次"

        totalTokensValue.stringValue = Self.compactCount(totTok)
        totalTokensValue.toolTip = "输入 \(inTok) · 输出 \(outTok) · 总计 \(totTok)"
        totalTokensSub.stringValue = "入 \(Self.compactCount(inTok)) · 出 \(Self.compactCount(outTok))"

        totalCostValue.stringValue = Self.compactCost(aggregate)
        totalCostValue.toolTip = "\(filter.title)累计估算费用：\(aggregate.costText)"
        totalCostSub.stringValue = "共 \(dayCount) 天活跃"
        updateChart()
    }

    private func updateChart() {
        let selectedDay = rows.indices.contains(table.selectedRow) ? rows[table.selectedRow].day : nil
        chart.update(rows: rows, selectedDay: selectedDay, metric: activeChartMetric())
    }

    private func showSelectedDay() {
        updateChart()
        guard rows.indices.contains(table.selectedRow) else {
            detailTitle.stringValue = "缓存与费用"
            for field in [localRate, serverRate, cost] { field.stringValue = "—"; field.toolTip = nil }
            localBar.update(ratio: nil, tint: .systemOrange)
            serverBar.update(ratio: nil, tint: .systemBlue)
            localSub.stringValue = "暂无请求"
            serverSub.stringValue = "暂无缓存明细"
            costSub.stringValue = "暂无费用"
            return
        }
        let row = rows[table.selectedRow]
        let dayLabel = table.selectedRow == 0 ? "今天 \(row.day)" : row.day
        detailTitle.stringValue = "\(dayLabel) 缓存与费用"

        localRate.stringValue = row.localCacheText
        localRate.toolTip = "本地复用 \(row.localHits) 次，已响应请求 \(row.trackedRequests) 次。命中率为本地复用次数占两者合计的比例。"
        let localDenom = Double(row.localHits + row.trackedRequests)
        localBar.update(ratio: localDenom > 0 ? CGFloat(Double(row.localHits) / localDenom) : nil, tint: .systemOrange)
        localSub.stringValue = "复用 \(row.localHits) / 响应 \(row.trackedRequests)"

        serverRate.stringValue = row.serverCacheText
        serverRate.toolTip = "已报告缓存明细的 \(row.cacheRequests) 次响应中，\(row.cachedInputTokens) 个输入 token 命中缓存，共 \(row.cacheInputTokens) 个输入 token。"
        serverBar.update(ratio: row.cacheInputTokens > 0 ? CGFloat(Double(row.cachedInputTokens) / Double(row.cacheInputTokens)) : nil, tint: .systemBlue)
        serverSub.stringValue = row.cacheInputTokens > 0
            ? "命中 \(Self.compactCount(row.cachedInputTokens)) / \(Self.compactCount(row.cacheInputTokens))"
            : "无缓存明细"

        cost.stringValue = row.costText
        cost.toolTip = "优先采用接口返回的实际费用，否则按已知模型官方单价估算（仅统计已完成响应的请求）；人民币与美元分别汇总。"
        costSub.stringValue = row.requests > 0
            ? "\(row.requests) 次响应 · \(Self.compactCount(row.totalTokens)) tok"
            : "无网络费用"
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
            field.font = .systemFont(ofSize: 12, weight: row == 0 ? .semibold : .regular)
            field.textColor = row == 0 ? .controlAccentColor : .labelColor
            field.alignment = .left
        } else {
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: id == "total" ? .medium : .regular)
            field.alignment = .right
            if id == "missing" {
                field.textColor = data.incompleteRequests == 0 ? .tertiaryLabelColor : .systemOrange
            }
        }
        field.lineBreakMode = .byTruncatingTail
        field.toolTip = text
        return field
    }
}
