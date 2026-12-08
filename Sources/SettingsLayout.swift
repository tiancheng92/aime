import AppKit
import QuartzCore

final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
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
        fillColor = dark ? NSColor.white.withAlphaComponent(0.052) : NSColor.white.withAlphaComponent(0.76)
        borderColor = dark ? NSColor.white.withAlphaComponent(0.12) : NSColor.black.withAlphaComponent(0.08)
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = dark ? 0 : 0.045
        layer?.shadowRadius = 4
        layer?.shadowOffset = CGSize(width: 0, height: -1)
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
        layer?.backgroundColor = (dark ? NSColor.black.withAlphaComponent(0.22) : NSColor.textBackgroundColor.withAlphaComponent(0.88)).cgColor
        layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.11) : NSColor.black.withAlphaComponent(0.085)).cgColor
    }
}

final class SettingsMetricTile: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 9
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
            layer?.backgroundColor = (dark ? NSColor.white.withAlphaComponent(0.035) : NSColor.black.withAlphaComponent(0.024)).cgColor
            layer?.borderColor = (dark ? NSColor.white.withAlphaComponent(0.09) : NSColor.black.withAlphaComponent(0.06)).cgColor
        }
    }
}

final class SettingsHairlineView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 1) }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.withAlphaComponent(0.48).setFill()
        NSRect(x: 0, y: floor(bounds.midY), width: bounds.width, height: 0.5).fill()
    }
}

@MainActor
enum SettingsLayout {
    nonisolated static let horizontalInset: CGFloat = 24
    nonisolated static let verticalInset: CGFloat = 18
    nonisolated static let groupSpacing: CGFloat = 15
    nonisolated static let cardRadius: CGFloat = 11
    nonisolated static let cardPaddingH: CGFloat = 16
    nonisolated static let cardPaddingV: CGFloat = 10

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
        stack.spacing = 6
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
        stack.spacing = 6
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

    static func heading(_ title: String) -> NSTextField {
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12.5, weight: .semibold)
        label.textColor = .labelColor
        return label
    }

    static func caption(_ text: String) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .secondaryLabelColor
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
            textStack.spacing = 2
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
    static func group(_ title: String, symbol: String? = nil, in column: NSStackView, rows: [NSView],
                      separated: Bool = true, trailing: NSView? = nil,
                      rowSpacing: CGFloat = 9, paddingV: CGFloat = cardPaddingV,
                      spacingAfter: CGFloat = groupSpacing) -> (heading: NSTextField, box: NSBox) {
        let titleLabel = heading(title)
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 1, right: 2)
        if let symbol {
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
            || view is SettingsHairlineView || view is SettingsInsetContainer
            || (view is NSTextField && !(view as! NSTextField).isEditable) {
            view.widthAnchor.constraint(equalTo: items.widthAnchor).isActive = true
        }
        column.setCustomSpacing(spacingAfter, after: box)
        return (titleLabel, box)
    }
}
