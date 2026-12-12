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

    private lazy var animator = SettingsAnimator(duration: 0.55) { [weak self] progress in
        guard let self else { return }
        ratio = from + (target - from) * SettingsEasing.outCubic(progress)
        needsDisplay = true
    }
    private var from: CGFloat = 0
    private var target: CGFloat = 0

    func update(ratio: CGFloat?, tint: NSColor) {
        let next = max(0, min(1, ratio ?? 0))
        self.tint = tint
        guard next != target else { needsDisplay = true; return }
        from = self.ratio
        target = next
        if window?.isVisible == true { animator.run() } else { self.ratio = next; needsDisplay = true }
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

    /// 0…1 linear progress of the bar growth animation; each bar eases with a slight overshoot.
    private var growth: CGFloat = 1
    private lazy var animator = SettingsAnimator(duration: 0.75) { [weak self] progress in
        self?.growth = progress
        self?.needsDisplay = true
    }

    func update(rows: [DailyUsage], selectedDay: String?, metric: Metric) {
        // rows arrive newest-first; show up to 14 most recent days left -> right.
        let days = Array(rows.prefix(14).reversed())
        let changed = metric != self.metric || days.map(value(for:)) != self.days.map(value(for:))
        self.days = days
        self.selectedDay = selectedDay
        self.metric = metric
        if changed && window?.isVisible == true { animator.run() }
        needsDisplay = true
    }

    private func barGrowth(at index: Int) -> CGFloat {
        guard growth < 1 else { return 1 }
        // Bars start one after another, left to right.
        let delay = CGFloat(index) / CGFloat(max(days.count, 1)) * 0.35
        return SettingsEasing.outBack((growth - delay) / (1 - 0.35))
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
            let height = val > 0 ? max(2, max(4, ratio * (plot.height - 4)) * barGrowth(at: i)) : 2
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
        // A second currency adds a line to the amount. Keep all four tiles
        // as tall as the tallest one, including after a range change.
        NSLayoutConstraint.activate([
            kpiReqs.heightAnchor.constraint(equalTo: kpiChars.heightAnchor),
            kpiTokens.heightAnchor.constraint(equalTo: kpiChars.heightAnchor),
            kpiCost.heightAnchor.constraint(equalTo: kpiChars.heightAnchor),
            totalReqValue.heightAnchor.constraint(equalTo: totalCharsValue.heightAnchor),
            totalTokensValue.heightAnchor.constraint(equalTo: totalCharsValue.heightAnchor),
            totalCostValue.heightAnchor.constraint(equalTo: totalCharsValue.heightAnchor)
        ])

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

        SettingsLayout.group("使用概览", symbol: "chart.xyaxis.line", tint: .systemCyan, in: column,
                             rows: [heroRow, chartStack], separated: false,
                             trailing: overviewControls, spacingAfter: 16)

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

        let (heading, _) = SettingsLayout.group("缓存与费用", symbol: "gauge.with.dots.needle.67percent", tint: .systemOrange,
                                                in: column, rows: [metricsRow], separated: false, spacingAfter: 16)
        detailTitle = heading

        // MARK: - Card 3: Daily Breakdown Table
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        table.setAccessibilityLabel("每日使用统计")
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 1)
        for (id, title, width, alignRight) in [
            ("date", "本地日期", 128, false),
            ("characters", "输入字数", 70, true),
            ("requests", "AI 请求", 58, true),
            ("input", "输入 token", 82, true),
            ("output", "输出 token", 82, true),
            ("total", "总 token", 82, true),
            ("cost", "费用", 108, true)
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
        table.target = self
        table.doubleAction = #selector(showDayDetails)
        scroll.documentView = table
        let tableContainer = SettingsLayout.insetScrollContainer(for: scroll)
        tableContainer.heightAnchor.constraint(greaterThanOrEqualToConstant: 108).isActive = true

        status.maximumNumberOfLines = 1
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let details = NSButton(title: "当天详情", target: self, action: #selector(showDayDetails))
        details.bezelStyle = .rounded
        details.controlSize = .small
        details.setAccessibilityLabel("查看当天使用详情")
        let help = NSButton(title: "统计说明", target: self, action: #selector(showHelp(_:)))
        help.bezelStyle = .rounded
        help.controlSize = .small
        help.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10.5, weight: .semibold))
        help.imagePosition = .imageLeading
        help.setAccessibilityLabel("查看统计说明")
        let tableControls = NSStackView(views: [details, help])
        tableControls.spacing = 6
        let (_, tableBox) = SettingsLayout.group("每日明细", symbol: "list.bullet.rectangle.fill", tint: .systemIndigo,
                                                 in: column, rows: [tableContainer, status],
                                                 separated: false, trailing: tableControls, spacingAfter: 0)
        tableBox.setContentHuggingPriority(.defaultLow, for: .vertical)
        column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12).isActive = true
    }

    required init?(coder: NSCoder) { nil }

    private func makeBadge(symbol: String, tint: NSColor) -> NSView {
        SettingsLayout.badge(SettingsLayout.statusBadge(symbol: symbol, tint: tint), tint: tint)
    }

    private func makeHeroTile(title: String, symbol: String, tint: NSColor,
                              value: NSTextField, sub: NSTextField) -> SettingsTintedTile {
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
        value.usesSingleLineMode = false
        value.maximumNumberOfLines = 2
        value.setContentCompressionResistancePriority(.required, for: .vertical)
        value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sub.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        sub.textColor = .secondaryLabelColor
        sub.lineBreakMode = .byTruncatingTail
        sub.maximumNumberOfLines = 1
        sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let stack = NSStackView(views: [header, value, sub])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        stack.setCustomSpacing(5, after: header)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let tile = SettingsTintedTile(tint: tint)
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
                                accentValue: Bool = false) -> SettingsTintedTile {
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
        // A cost in two currencies shows one per line.
        field.usesSingleLineMode = false
        field.maximumNumberOfLines = 2
        field.setAccessibilityLabel(title)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        sub.font = .monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        sub.textColor = .secondaryLabelColor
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

        let tile = SettingsTintedTile(tint: tint)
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
            status.stringValue = "只统计收到服务端回复的请求。数字前带「≥」表示有回复没报告用量，实际只多不少；双击某一天查看详情。"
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
        return parts.joined(separator: "\n") + (aggregate.costCoverageIsPartial ? "（部分）" : "")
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
        totalCostValue.font = .monospacedDigitSystemFont(ofSize: totalCostValue.stringValue.contains("\n") ? 13 : 16, weight: .semibold)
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
        cost.font = .monospacedDigitSystemFont(ofSize: row.costText.contains("\n") ? 13.5 : 16.5, weight: .semibold)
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
        case "requests": text = String(data.requests)
        case "input": text = data.tokenText(data.inputTokens, missing: data.missingInput)
        case "output": text = data.tokenText(data.outputTokens, missing: data.missingOutput)
        case "total": text = data.tokenText(data.totalTokens, missing: data.missingTotal)
        default: text = data.requests == 0 ? "—" : data.costText
        }
        let field = NSTextField(labelWithString: text)
        if id == "date" {
            field.font = .systemFont(ofSize: 12, weight: row == 0 ? .semibold : .regular)
            field.textColor = row == 0 ? .controlAccentColor : .labelColor
            field.alignment = .left
        } else {
            field.font = .monospacedDigitSystemFont(ofSize: 12, weight: id == "total" ? .medium : .regular)
            field.alignment = .right
            let missing = ["input": data.missingInput, "output": data.missingOutput, "total": data.missingTotal][id ?? ""] ?? 0
            if missing > 0 {
                field.textColor = .systemOrange
                field.toolTip = missing == data.requests
                    ? "这天的 \(missing) 次回复都没有报告这项用量"
                    : "有 \(missing) 次回复没有报告这项用量，实际至少为 \(text.dropFirst())"
            } else if id == "cost" {
                field.textColor = data.requests == 0 ? .tertiaryLabelColor : .systemGreen
                field.maximumNumberOfLines = 2
                field.toolTip = data.costCoverageIsPartial && data.requests > 0
                    ? "有 \(data.requests - data.cnyRequests - data.usdRequests) 次回复无法计算费用，未计入"
                    : "人民币与美元分别汇总"
            } else if id == "requests" {
                field.textColor = data.requests == 0 ? .tertiaryLabelColor : .labelColor
            }
        }
        field.lineBreakMode = .byTruncatingTail
        if field.toolTip == nil { field.toolTip = text }
        return field
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        rows[row].costText.contains("\n") && rows[row].requests > 0 ? 38 : 24
    }

    // MARK: - Popovers

    private func presentPopover(_ content: NSView, relativeTo rect: NSRect, of view: NSView, edge: NSRectEdge) {
        let controller = NSViewController()
        content.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            content.widthAnchor.constraint(equalToConstant: 320)
        ])
        controller.view = container
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !SettingsLayout.reduceMotion
        popover.contentViewController = controller
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
        lastPopover = popover
    }

    /// The most recently shown popover; for checks.
    private(set) var lastPopover: NSPopover?

    private static func popoverLine(_ title: String, _ value: String, tint: NSColor = .labelColor) -> NSView {
        let label = SettingsLayout.caption(title)
        let number = NSTextField(wrappingLabelWithString: value)
        number.font = .monospacedDigitSystemFont(ofSize: 12.5, weight: .medium)
        number.textColor = tint
        number.alignment = .right
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, spacer, number])
        row.alignment = .firstBaseline
        return row
    }

    @objc private func showHelp(_ sender: NSButton) {
        let title = SettingsLayout.heading("这些数字怎么来的")
        let lines = [
            ("chart.bar.fill", NSColor.systemBlue, "只统计收到服务端回复的请求，包括文字模型和云端听写；取消或失败的请求不计入。"),
            ("exclamationmark.triangle.fill", NSColor.systemOrange,
             "有的服务回复时不报告 token 用量。这时数字前会加「≥」，表示实际只多不少；整天都没报告时显示「未知」。云端听写通常按录音时长计费，不算在内。"),
            ("creditcard.fill", NSColor.systemGreen,
             "费用优先用服务返回的实际金额，否则按官方单价估算。人民币和美元分开统计、分行显示，不会换算相加；有请求无法计价时标「（部分）」。"),
            ("bolt.fill", NSColor.systemPurple, "本地缓存命中：同样的内容直接复用之前的结果，不再请求，也不花钱。")
        ]
        let views: [NSView] = [title] + lines.map { SettingsLayout.tip($0.2, symbol: $0.0, tint: $0.1) }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        for view in views.dropFirst() { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        presentPopover(stack, relativeTo: sender.bounds, of: sender, edge: .maxY)
    }

    @objc func showDayDetails() {
        guard rows.indices.contains(table.selectedRow) else { return }
        let index = table.selectedRow
        let row = rows[index]
        let heading = SettingsLayout.heading(index == 0 ? "今天 \(row.day)" : row.day)
        func tokens(_ value: Int, _ missing: Int) -> String { row.tokenText(value, missing: missing) }
        var lines: [NSView] = [
            Self.popoverLine("输入字数", String(row.characters)),
            Self.popoverLine("AI 请求", "\(row.requests) 次"),
            Self.popoverLine("本地复用", "\(row.localHits) 次"),
            SettingsLayout.hairline(),
            Self.popoverLine("输入 token", tokens(row.inputTokens, row.missingInput), tint: row.missingInput > 0 ? .systemOrange : .labelColor),
            Self.popoverLine("输出 token", tokens(row.outputTokens, row.missingOutput), tint: row.missingOutput > 0 ? .systemOrange : .labelColor),
            Self.popoverLine("总 token", tokens(row.totalTokens, row.missingTotal), tint: row.missingTotal > 0 ? .systemOrange : .labelColor),
            SettingsLayout.hairline()
        ]
        func amount(_ nanounits: Int) -> String { NSDecimalNumber(decimal: Decimal(nanounits) / 1_000_000_000).stringValue }
        if row.cnyRequests > 0 { lines.append(Self.popoverLine("人民币（\(row.cnyRequests) 次）", "¥" + amount(row.cnyNanounits), tint: .systemGreen)) }
        if row.usdRequests > 0 { lines.append(Self.popoverLine("美元（\(row.usdRequests) 次）", "$" + amount(row.usdNanounits), tint: .systemGreen)) }
        let unpriced = row.requests - row.cnyRequests - row.usdRequests
        if unpriced > 0 { lines.append(Self.popoverLine("无法计价", "\(unpriced) 次", tint: .secondaryLabelColor)) }
        if row.requests == 0 { lines.append(Self.popoverLine("费用", "无网络费用", tint: .secondaryLabelColor)) }
        if row.incompleteRequests > 0 {
            lines.append(SettingsLayout.tip("这天有 \(row.incompleteRequests) 次回复没有完整报告 token 用量，相关数字是下限。",
                                            symbol: "exclamationmark.triangle.fill", tint: .systemOrange))
        }
        let stack = NSStackView(views: [heading] + lines)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for view in lines { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        table.scrollRowToVisible(index)
        presentPopover(stack, relativeTo: table.rect(ofRow: index), of: table, edge: .maxY)
    }
}
