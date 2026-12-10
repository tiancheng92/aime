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
    nonisolated static let horizontalInset: CGFloat = 28
    nonisolated static let verticalInset: CGFloat = 22
    nonisolated static let groupSpacing: CGFloat = 22
    nonisolated static let cardRadius: CGFloat = 11
    nonisolated static let cardPaddingH: CGFloat = 18
    nonisolated static let cardPaddingV: CGFloat = 14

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
        headerRow.edgeInsets = NSEdgeInsets(top: 0, left: 4, bottom: 3, right: 2)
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

/// A rounded square filled with a colour and a white SF Symbol, in the style of System Settings.
final class SettingsIconTile: NSView {
    private let color: NSColor
    private let side: CGFloat
    private let gradient = CAGradientLayer()
    private let image = NSImageView()

    init(symbol: String, color: NSColor, size: CGFloat = 20) {
        self.color = color
        side = size
        super.init(frame: NSRect(x: 0, y: 0, width: size, height: size))
        wantsLayer = true
        layer?.cornerRadius = size * 0.26
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        gradient.frame = bounds
        gradient.startPoint = CGPoint(x: 0.5, y: 1)
        gradient.endPoint = CGPoint(x: 0.5, y: 0)
        layer?.addSublayer(gradient)
        image.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size * 0.54, weight: .semibold))
        image.contentTintColor = .white
        image.imageScaling = .scaleProportionallyDown
        image.translatesAutoresizingMaskIntoConstraints = false
        addSubview(image)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalToConstant: size),
            image.centerXAnchor.constraint(equalTo: centerXAnchor),
            image.centerYAnchor.constraint(equalTo: centerYAnchor),
            image.widthAnchor.constraint(equalToConstant: size * 0.78),
            image.heightAnchor.constraint(equalToConstant: size * 0.78)
        ])
        updateColors()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        gradient.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let base = color.usingColorSpace(.sRGB) ?? color
            let top = base.blended(withFraction: 0.22, of: .white) ?? base
            gradient.colors = [top.cgColor, base.cgColor]
        }
    }
}

/// A lightly tinted callout that explains, in plain words, what a page or feature does.
final class SettingsTipView: NSView {
    private let tint: NSColor

    init(symbol: String, tint: NSColor, title: String?, text: String) {
        self.tint = tint
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 9
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 0.5
        let icon = SettingsLayout.statusBadge(symbol: symbol, tint: tint)
        let body = SettingsLayout.caption(text)
        body.textColor = .labelColor.withAlphaComponent(0.78)
        body.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        var lines: [NSView] = []
        if let title {
            let heading = NSTextField(labelWithString: title)
            heading.font = .systemFont(ofSize: 12, weight: .semibold)
            heading.textColor = .labelColor
            lines.append(heading)
        }
        lines.append(body)
        let text = NSStackView(views: lines)
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 4
        let row = NSStackView(views: [icon, text])
        row.alignment = .top
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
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
            layer?.backgroundColor = tint.withAlphaComponent(dark ? 0.14 : 0.075).cgColor
            layer?.borderColor = tint.withAlphaComponent(dark ? 0.3 : 0.2).cgColor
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

    func run() {
        timer?.invalidate()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { step(1); return }
        start = Date()
        step(0)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        let progress = CGFloat(min(1, Date().timeIntervalSince(start) / duration))
        step(progress)
        if progress >= 1 { timer?.invalidate(); timer = nil }
    }

    func stop() { timer?.invalidate(); timer = nil }
}

extension SettingsLayout {
    static var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Springs a view up into place while fading it in. The model layer is untouched, so layout is unaffected.
    static func reveal(_ view: NSView, offset: CGFloat = 14, delay: CFTimeInterval = 0) {
        guard !reduceMotion else { return }
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        let begin = CACurrentMediaTime() + delay
        let move = CASpringAnimation(keyPath: "transform.translation.y")
        // Transforms apply in the superview's coordinates; start below the final position either way.
        move.fromValue = view.superview?.isFlipped == true ? offset : -offset
        move.toValue = 0
        move.mass = 1
        move.stiffness = 260
        move.damping = 22
        move.duration = move.settlingDuration
        move.beginTime = begin
        move.fillMode = .backwards
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.32
        fade.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
        fade.beginTime = begin
        fade.fillMode = .backwards
        layer.add(move, forKey: "settings.reveal.move")
        layer.add(fade, forKey: "settings.reveal.fade")
    }

    /// Scales a view from `from` to full size around its centre with a bouncy spring.
    static func pop(_ view: NSView, from scale: CGFloat = 0.72) {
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
        spring.damping = 14
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "settings.pop")
    }

    /// Reveals the cards and tips of a page one after another, top to bottom.
    static func revealPage(_ page: NSView) {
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
        guard let column else { reveal(page, offset: 8); return }
        let ordered = column.arrangedSubviews.flatMap(blocks).sorted {
            let first = $0.convert($0.bounds, to: nil), second = $1.convert($1.bounds, to: nil)
            return abs(first.maxY - second.maxY) > 1 ? first.maxY > second.maxY : first.minX < second.minX
        }
        for (index, view) in ordered.prefix(14).enumerated() {
            reveal(view, offset: 12, delay: Double(index) * 0.028)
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
