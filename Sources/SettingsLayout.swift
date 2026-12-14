import AppKit
import QuartzCore

final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

/// Limit wallpaper tint so the dark sidebar stays neutral beside the content.
final class SettingsBackdrop: NSView {
    let sidebar: Bool

    init(sidebar: Bool) {
        self.sidebar = sidebar
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let top: Int, bottom: Int, alpha: CGFloat
        if dark {
            top = sidebar ? 0x1b1b1d : 0x111112
            bottom = sidebar ? 0x101011 : 0x080809
            alpha = sidebar && !opaque ? 0.97 : 1
        } else {
            top = sidebar ? 0xe9eff7 : 0xfafcff
            bottom = sidebar ? 0xe0e6ef : 0xeff2f7
            alpha = sidebar && !opaque ? 0.92 : 1
        }
        NSGradient(starting: SettingsLayout.rgb(top, alpha), ending: SettingsLayout.rgb(bottom, alpha))?
            .draw(in: bounds, angle: -90)
        guard sidebar, !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast else { return }

        // A small wave of the same dots as the input mark, confined below the navigation.
        let theme = CandidateTheme.current
        let dots = NSBezierPath()
        for column in 0...44 {
            let x = CGFloat(column) * 5
            for row in 0...10 {
                let t = CGFloat(row) / 10
                let wave = sin(x / 37 - t * 2.4)
                let y = 6 + t * 42 + wave * (10 + 13 * t)
                let radius = 0.48 + (1 - t) * 0.56
                dots.appendOval(in: NSRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius))
            }
        }
        let start = theme.accent.withAlphaComponent(dark ? 0.52 : 0.39)
        let end = (dark ? theme.skin.secondary : theme.actionTint).withAlphaComponent(0.04)
        NSGradient(starting: start, ending: end)?.draw(in: dots, angle: 75)
    }
}

final class SettingsCardBox: NSBox {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        boxType = .custom
        titlePosition = .noTitle
        cornerRadius = SettingsLayout.cardRadius
        borderWidth = 0.5
        wantsLayer = true
        layer?.cornerCurve = .continuous
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        fillColor = dark ? SettingsLayout.rgb(0x1b1b1d) : .white
        borderColor = dark ? NSColor.white.withAlphaComponent(contrast ? 0.48 : 0.18)
                           : SettingsLayout.rgb(0x435976, contrast ? 0.50 : 0.25)
        layer?.shadowColor = SettingsLayout.rgb(dark ? 0x000000 : 0x21222a).cgColor
        layer?.shadowOpacity = dark ? 0.28 : 0.075
        layer?.shadowRadius = dark ? 4 : 7
        layer?.shadowOffset = CGSize(width: 0, height: -2)
    }
}

final class SettingsInsetContainer: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 0.5
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateLayer() {
        super.updateLayer()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        layer?.backgroundColor = SettingsLayout.rgb(dark ? 0x121213 : 0xf7f8fa).cgColor
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.12) : SettingsLayout.rgb(0x3e5987, 0.16)).cgColor
    }
}

final class SettingsTintedTile: NSView {
    private let tint: NSColor

    init(tint: NSColor, radius: CGFloat = 9) {
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = radius
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func updateLayer() {
        super.updateLayer()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let color = tint
            layer?.backgroundColor = color.withAlphaComponent(dark ? 0.09 : 0.05).cgColor
            layer?.borderColor = color.withAlphaComponent(dark ? 0.18 : 0.13).cgColor
        }
    }
}

final class SettingsHairlineView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast ? 0.4 : 0.16).setFill()
        NSRect(x: 0, y: floor(bounds.midY), width: bounds.width, height: 0.5).fill()
    }
}

@MainActor
enum SettingsLayout {
    nonisolated static let horizontalInset: CGFloat = 28
    nonisolated static let verticalInset: CGFloat = 22
    nonisolated static let groupSpacing: CGFloat = 22
    nonisolated static let cardRadius: CGFloat = 15
    nonisolated static let cardPaddingH: CGFloat = 18
    nonisolated static let cardPaddingV: CGFloat = 14

    static func rgb(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: alpha)
    }

    static func animateTransition(on view: NSView, duration: CFTimeInterval = 0.16) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        view.wantsLayer = true
        let transition = CATransition()
        transition.type = .fade
        transition.duration = duration
        transition.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        view.layer?.add(transition, forKey: "settings-transition")
    }

    static func column(in page: NSView, topInset: CGFloat = verticalInset, bottomInset: CGFloat = verticalInset) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: page.topAnchor, constant: topInset),
            stack.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: horizontalInset),
            stack.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -horizontalInset),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: page.bottomAnchor, constant: -bottomInset)
        ])
        return stack
    }

    static func scrollableColumn(in page: NSView, header: NSView? = nil, footer: NSView? = nil) -> (NSScrollView, NSStackView) {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        page.addSubview(scroll)

        var topAnchor = page.topAnchor
        var topConstant: CGFloat = 0
        if let header {
            let divider = hairline()
            header.translatesAutoresizingMaskIntoConstraints = false
            divider.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(header)
            page.addSubview(divider)
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: page.topAnchor, constant: 12),
                header.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: horizontalInset),
                header.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -horizontalInset),
                divider.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
                divider.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: page.trailingAnchor)
            ])
            topAnchor = divider.bottomAnchor
            topConstant = 0
        }

        var bottomAnchor = page.bottomAnchor
        var bottomConstant: CGFloat = 0
        if let footer {
            let divider = hairline()
            divider.translatesAutoresizingMaskIntoConstraints = false
            footer.translatesAutoresizingMaskIntoConstraints = false
            page.addSubview(divider)
            page.addSubview(footer)
            NSLayoutConstraint.activate([
                footer.leadingAnchor.constraint(equalTo: page.leadingAnchor, constant: horizontalInset),
                footer.trailingAnchor.constraint(equalTo: page.trailingAnchor, constant: -horizontalInset),
                footer.bottomAnchor.constraint(equalTo: page.bottomAnchor, constant: -12),
                divider.leadingAnchor.constraint(equalTo: page.leadingAnchor),
                divider.trailingAnchor.constraint(equalTo: page.trailingAnchor),
                divider.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -10)
            ])
            bottomAnchor = divider.topAnchor
            bottomConstant = 0
        }

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: topConstant),
            scroll.leadingAnchor.constraint(equalTo: page.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: page.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: bottomConstant)
        ])

        let document = FlippedDocumentView()
        document.translatesAutoresizingMaskIntoConstraints = false
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)
        scroll.documentView = document

        let topPad: CGFloat = header == nil ? verticalInset : 14
        NSLayoutConstraint.activate([
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: topPad),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: horizontalInset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -horizontalInset),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -verticalInset)
        ])
        return (scroll, stack)
    }

    static func insetScrollContainer(for scroll: NSScrollView) -> SettingsInsetContainer {
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        let container = SettingsInsetContainer()
        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 1),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 1),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -1),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -1)
        ])
        return container
    }

    static func presentPopover(_ content: NSView, relativeTo rect: NSRect, of view: NSView, edge: NSRectEdge,
                               width: CGFloat = 320) -> NSPopover {
        let controller = NSViewController()
        content.translatesAutoresizingMaskIntoConstraints = false
        let container = NSView()
        container.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: container.topAnchor, constant: 16),
            content.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16),
            content.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            content.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            content.widthAnchor.constraint(equalToConstant: width)
        ])
        controller.view = container
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !SettingsLayout.reduceMotion
        popover.contentViewController = controller
        popover.show(relativeTo: rect, of: view, preferredEdge: edge)
        return popover
    }

    static func heading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    static func caption(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
        return label
    }

    /// Columns have different typography. Only reuse a label from the same column.
    static func tableLabel(_ text: String, in table: NSTableView, column: NSTableColumn?) -> NSTextField {
        let label: NSTextField
        if let id = column?.identifier, let reused = table.makeView(withIdentifier: id, owner: nil) as? NSTextField {
            label = reused
            label.stringValue = text
        } else {
            label = NSTextField(labelWithString: text)
            label.identifier = column?.identifier
            label.lineBreakMode = .byTruncatingTail
        }
        label.toolTip = text
        return label
    }

    static func separator() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        return line
    }

    static func hairline() -> SettingsHairlineView {
        SettingsHairlineView()
    }

    static func statusBadge(symbol: String, tint: NSColor) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .medium))
        view.contentTintColor = tint
        view.setContentHuggingPriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 14),
            view.heightAnchor.constraint(equalToConstant: 14)
        ])
        return view
    }

    static func badge(_ content: NSView, tint: NSColor, width: CGFloat = 20) -> NSView {
        let tile = SettingsTintedTile(tint: tint, radius: 5)
        tile.translatesAutoresizingMaskIntoConstraints = false
        content.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(content)
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: width),
            tile.heightAnchor.constraint(equalToConstant: 20),
            content.centerXAnchor.constraint(equalTo: tile.centerXAnchor),
            content.centerYAnchor.constraint(equalTo: tile.centerYAnchor)
        ])
        return tile
    }

    static func row(title: String, subtitle: String? = nil, control: NSView) -> NSStackView {
        let leading: NSView
        if let subtitle {
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
            let subLabel = caption(subtitle)
            subLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let textStack = NSStackView(views: [titleLabel, subLabel])
            textStack.orientation = .vertical
            textStack.alignment = .leading
            textStack.spacing = 4
            leading = textStack
        } else {
            let titleLabel = NSTextField(labelWithString: title)
            titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
            leading = titleLabel
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [leading, spacer, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        return row
    }

    @discardableResult
    static func group(_ title: String, symbol: String? = nil, tint: NSColor? = nil, in column: NSStackView, rows: [NSView],
                      separated: Bool = true, trailing: NSView? = nil,
                      rowSpacing: CGFloat = 12, paddingV: CGFloat = cardPaddingV,
                      spacingAfter: CGFloat = groupSpacing) -> (heading: NSTextField, box: NSBox) {
        let titleLabel = heading(title)
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = tint == nil ? 6 : 7
        headerRow.edgeInsets = NSEdgeInsets(top: 0, left: 1, bottom: 1, right: 1)
        if let symbol, let tint {
            headerRow.addArrangedSubview(SettingsIconTile(symbol: symbol, color: tint, size: 18))
        } else if let symbol {
            headerRow.addArrangedSubview(statusBadge(symbol: symbol, tint: .secondaryLabelColor))
        }
        headerRow.addArrangedSubview(titleLabel)
        if let trailing {
            let spacer = NSView()
            spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
            headerRow.addArrangedSubview(spacer)
            headerRow.addArrangedSubview(trailing)
        }
        column.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true

        let box = SettingsCardBox()

        var arranged = [NSView]()
        for (index, row) in rows.enumerated() {
            if separated && index > 0 {
                arranged.append(hairline())
            }
            arranged.append(row)
        }
        let items = NSStackView(views: arranged)
        items.orientation = .vertical
        items.alignment = .leading
        items.spacing = rowSpacing
        items.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(items)
        column.addArrangedSubview(box)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalTo: column.widthAnchor),
            items.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: cardPaddingH),
            items.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -cardPaddingH),
            items.topAnchor.constraint(equalTo: box.topAnchor, constant: paddingV),
            items.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -paddingV)
        ])
        for view in arranged where view is NSStackView || view is NSBox || view is NSScrollView
            || view is SettingsHairlineView || view is SettingsInsetContainer || view is SettingsTipView
            || (view is NSTextField && !(view as! NSTextField).isEditable) {
            view.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
        }
        column.setCustomSpacing(spacingAfter, after: box)
        return (titleLabel, box)
    }
}

/// One side of `SettingsLayout.columns`. The shorter side is stretched to the taller one's height;
/// a spacer kept last absorbs that height instead of whichever card hugs least.
final class SettingsColumnStack: NSStackView {
    private let spacer = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        orientation = .vertical
        alignment = .leading
        spacing = 8
        distribution = .fill
        spacer.setContentHuggingPriority(.init(1), for: .vertical)
        spacer.setContentCompressionResistancePriority(.init(1), for: .vertical)
        super.addArrangedSubview(spacer)
    }

    required init?(coder: NSCoder) { nil }

    override func addArrangedSubview(_ view: NSView) {
        insertArrangedSubview(view, at: arrangedSubviews.firstIndex(of: spacer) ?? arrangedSubviews.count)
    }
}

/// Tinted insets distinguish page titles and links from section headings.
final class SettingsIconTile: NSImageView {
    private let large: Bool

    // Symbol-specific alignment insets would stretch the square tile vertically.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets() }

    init(symbol: String, color: NSColor, size: CGFloat = 20) {
        large = size > 24
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: large ? 19 : 13, weight: .medium))
        imageScaling = .scaleProportionallyDown
        contentTintColor = color
        setAccessibilityElement(false)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size)
        ])
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        if large, let tint = contentTintColor {
            let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 11, yRadius: 11)
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let from = tint.withAlphaComponent(dark ? 0.21 : 0.08)
            let to = tint.withAlphaComponent(dark ? 0.055 : 0.16)
            NSGradient(starting: from, ending: to)?.draw(in: path, angle: isFlipped ? 65 : -65)
            tint.withAlphaComponent(dark ? 0.32 : 0.18).setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
        super.draw(dirtyRect)
    }
}

/// Keep the full guide tile clickable and preserve standard keyboard navigation.
private final class SettingsGuideButton: NSButton {
    private var hovering = false {
        didSet {
            guard hovering != oldValue else { return }
            if window?.isVisible == true { SettingsLayout.animateTransition(on: self, duration: 0.14) }
            needsDisplay = true
        }
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hovering = false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard hovering || isHighlighted else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 13, yRadius: 13)
        CandidateTheme.current.accent.withAlphaComponent(isHighlighted ? 0.13 : 0.045).setFill()
        path.fill()
        CandidateTheme.current.accent.withAlphaComponent(0.4).setStroke()
        path.stroke()
    }
}

/// A lightly tinted callout that explains, in plain words, what a page or feature does.
final class SettingsTipView: NSView {
    private let tint: NSColor
    private(set) var button: NSButton?

    init(symbol: String, tint: NSColor, title: String?, text: String, destination: String? = nil) {
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        let icon: NSView = destination == nil ? SettingsLayout.statusBadge(symbol: symbol, tint: tint)
            : SettingsIconTile(symbol: symbol, color: tint, size: 34)
        let body = SettingsLayout.caption(text)
        body.textColor = .secondaryLabelColor
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var lines: [NSView] = []
        if let title {
            let heading = NSTextField(labelWithString: title)
            heading.font = .systemFont(ofSize: destination == nil ? 12 : 13, weight: .semibold)
            heading.textColor = .labelColor
            lines.append(heading)
        }
        lines.append(body)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        let row = NSStackView(views: [icon, text])
        row.alignment = destination == nil ? .top : .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        if let destination {
            body.font = .systemFont(ofSize: 11.5)
            text.setContentHuggingPriority(.defaultLow, for: .horizontal)
            let spacer = NSView()
            spacer.setContentHuggingPriority(.init(1), for: .horizontal)
            row.addArrangedSubview(spacer)
            row.addArrangedSubview(SettingsLayout.statusBadge(symbol: "chevron.right", tint: .secondaryLabelColor))
            let link = SettingsGuideButton(title: "", target: nil, action: nil)
            link.identifier = NSUserInterfaceItemIdentifier(destination)
            link.isBordered = false
            link.setButtonType(.momentaryLight)
            link.setAccessibilityLabel("从\(title ?? destination)前往\(destination)设置")
            link.toolTip = "前往「\(destination)」"
            link.addTrackingArea(NSTrackingArea(rect: .zero, options: [.activeInKeyWindow, .inVisibleRect, .mouseEnteredAndExited],
                                                 owner: link, userInfo: nil))
            link.translatesAutoresizingMaskIntoConstraints = false
            addSubview(link)
            NSLayoutConstraint.activate([
                link.leadingAnchor.constraint(equalTo: leadingAnchor),
                link.trailingAnchor.constraint(equalTo: trailingAnchor),
                link.topAnchor.constraint(equalTo: topAnchor),
                link.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
            button = link
        }
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14)
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let paper = SettingsLayout.rgb(dark ? 0x1c1c1e : 0xffffff)
            let ink = tint.usingColorSpace(.sRGB) ?? tint
            let link = button != nil
            layer?.cornerRadius = link ? 13 : 9
            layer?.backgroundColor = (link ? paper : paper.blended(withFraction: 0.035, of: ink) ?? paper).cgColor
            let border: NSColor = link ? .labelColor : ink
            layer?.borderColor = border.withAlphaComponent(link ? 0.14 : 0.20).cgColor
        }
    }
}

extension SettingsLayout {
    /// A checkbox with a plain-language explanation underneath, aligned with the checkbox title.
    static func toggleRow(_ box: NSButton, detail: String) -> NSStackView {
        let caption = caption(detail)
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let indented = NSStackView(views: [caption])
        indented.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 0, right: 0)
        let stack = NSStackView(views: [box, indented])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        indented.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return stack
    }

    /// A title and explanation with the control on its own line below; for narrow columns.
    static func stackedRow(title: String, subtitle: String? = nil, control: NSView) -> NSStackView {
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        var views: [NSView] = [titleLabel]
        if let subtitle {
            let sub = caption(subtitle)
            sub.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            views.append(sub)
        }
        views.append(control)
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 4
        stack.setCustomSpacing(9, after: views[views.count - 2])
        for view in views.dropLast() { view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true }
        return stack
    }

    static func tip(_ text: String, title: String? = nil, symbol: String = "lightbulb", tint: NSColor) -> SettingsTipView {
        SettingsTipView(symbol: symbol, tint: tint, title: title, text: text)
    }

    /// Adds a tip that spans the column.
    @discardableResult
    static func addTip(_ text: String, title: String? = nil, symbol: String = "lightbulb", tint: NSColor,
                       to column: NSStackView, spacingAfter: CGFloat = groupSpacing) -> SettingsTipView {
        let view = tip(text, title: title, symbol: symbol, tint: tint)
        column.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.setCustomSpacing(spacingAfter, after: view)
        return view
    }

    /// Splits a column into two equal columns, each usable with `group`.
    static func columns(in column: NSStackView, spacing: CGFloat = 20, spacingAfter: CGFloat = groupSpacing) -> (NSStackView, NSStackView) {
        let left = SettingsColumnStack(), right = SettingsColumnStack()
        let row = NSStackView(views: [left, right])
        row.orientation = .horizontal
        row.alignment = .top
        row.distribution = .fillEqually
        row.spacing = spacing
        column.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true
        column.setCustomSpacing(spacingAfter, after: row)
        return (left, right)
    }
}

/// Non-linear easing curves and a frame-driven animator for views drawn in `draw(_:)`.
enum SettingsEasing {
    static func outCubic(_ t: CGFloat) -> CGFloat { 1 - pow(1 - min(max(t, 0), 1), 3) }

    /// Overshoots slightly before settling, like a soft spring.
    static func outBack(_ t: CGFloat) -> CGFloat {
        let t = min(max(t, 0), 1), c1: CGFloat = 1.45, c3 = c1 + 1
        return 1 + c3 * pow(t - 1, 3) + c1 * pow(t - 1, 2)
    }
}

@MainActor
final class SettingsAnimator {
    private var timer: Timer?
    private var start = Date()
    private let duration: TimeInterval
    private let step: @MainActor (CGFloat) -> Void

    /// `step` receives linear progress 0…1; apply an easing curve to it.
    init(duration: TimeInterval, step: @escaping @MainActor (CGFloat) -> Void) {
        self.duration = duration
        self.step = step
    }

    func run(on view: NSView) {
        stop()
        guard view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { step(1); return }
        start = Date()
        step(0)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self, weak view] timer in
            guard let self else { timer.invalidate(); return }
            MainActor.assumeIsolated {
                // The page can leave the window mid-transition. Finish once so it
                // already shows its final state when the user returns.
                guard let view, view.window?.isVisible == true, !view.isHiddenOrHasHiddenAncestor else {
                    self.stop()
                    self.step(1)
                    return
                }
                self.tick()
            }
        }
    }

    private func tick() {
        let progress = CGFloat(min(1, Date().timeIntervalSince(start) / duration))
        step(progress)
        if progress >= 1 { stop() }
    }

    private func stop() { timer?.invalidate(); timer = nil }
}

extension SettingsLayout {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Signed, short travel leaves the control at its actual hit target throughout.
    /// Replacing the animation keys also handles a change of direction mid-flight.
    static func reveal(_ view: NSView, offset: CGFloat = 6, delay: CFTimeInterval = 0) {
        guard !reduceMotion else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let begin = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = view.superview?.isFlipped == true ? offset : -offset
        move.toValue = 0
        move.duration = 0.27
        move.timingFunction = CAMediaTimingFunction(controlPoints: 0.19, 0.88, 0.25, 1)
        move.beginTime = begin
        move.fillMode = .backwards
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0.18
        fade.toValue = 1
        fade.duration = 0.17
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.beginTime = begin
        fade.fillMode = .backwards
        layer.add(move, forKey: "settings.reveal.move")
        layer.add(fade, forKey: "settings.reveal.fade")
    }

    /// Scales a view from `from` to full size around its centre with a bouncy spring.
    static func pop(_ view: NSView, from scale: CGFloat = 0.94) {
        guard !reduceMotion else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let size = view.bounds.size
        // Layer-backed views anchor at the origin; translate so the scale happens about the centre.
        var start = CATransform3DMakeTranslation(size.width * (1 - scale) / 2, size.height * (1 - scale) / 2, 0)
        start = CATransform3DScale(start, scale, scale, 1)
        let spring = CASpringAnimation(keyPath: "transform")
        spring.fromValue = NSValue(caTransform3D: start)
        spring.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        spring.mass = 1
        spring.stiffness = 320
        spring.damping = 26
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "settings.pop")
    }

    /// Stage by vertical position so a pair of columns moves in sync.
    static func revealPage(_ page: NSView, direction: CGFloat) {
        guard !reduceMotion else { return }
        func blocks(in view: NSView) -> [NSView] {
            if let side = view as? SettingsColumnStack { return side.arrangedSubviews.flatMap(blocks) }
            if let row = view as? NSStackView, row.arrangedSubviews.contains(where: { $0 is SettingsColumnStack }) {
                return row.arrangedSubviews.flatMap(blocks)
            }
            return view.isHidden || view.bounds.height < 1 ? [] : [view]
        }
        // The page column is the outermost vertical stack (inside a scroll view's document when scrollable).
        var queue = [page]
        var column: NSStackView?
        while !queue.isEmpty {
            let view = queue.removeFirst()
            if let stack = view as? NSStackView, stack.orientation == .vertical, stack.arrangedSubviews.count > 1 {
                column = stack
                break
            }
            queue += view.subviews.filter { !$0.isHidden }
        }
        let offset = 9 * direction
        guard let column else { reveal(page, offset: offset); return }
        let height = max(1, page.bounds.height)
        for view in column.arrangedSubviews.flatMap(blocks) where !view.visibleRect.isEmpty {
            let frame = view.convert(view.bounds, to: page)
            let top = page.isFlipped ? frame.minY : height - frame.maxY
            let distance = direction > 0 ? top : height - top - frame.height
            reveal(view, offset: offset, delay: 0.065 * min(1, max(0, distance / height)))
        }
    }
}

extension SettingsLayout {
    /// Briefly tints a view's background, fading out with an ease-out curve; marks what just changed.
    static func flash(_ view: NSView, tint: NSColor) {
        guard !reduceMotion else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.cornerRadius = 6
        let fade = CABasicAnimation(keyPath: "backgroundColor")
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            fade.fromValue = tint.withAlphaComponent(0.22).cgColor
            fade.toValue = tint.withAlphaComponent(0).cgColor
        }
        fade.duration = 0.9
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.3, 1.0)
        layer.add(fade, forKey: "settings.flash")
    }
}
