import AppKit

/// A read-only HUD. Selection belongs to the active ZLE session, never the window.
@MainActor
final class TerminalCompletionPanel: NSPanel {
    // Like the candidate title's attributed drawing, preserve the theme's
    // label opacities over the glass instead of boosting their contrast twice.
    private final class Label: NSTextField {
        override var allowsVibrancy: Bool { false }
    }

    private let background = CandidatePopoverView()
    private let emblem = CandidateEmblem(frame: .zero)
    private let grid = CandidateGrid()
    private let fonts = CandidateWindow.makeCandidateFonts()
    private static let maximumRows = 7
    private let rows = (0..<TerminalCompletionPanel.maximumRows).map { _ in Row() }
    private let tabs = TerminalCompletionTabs()
    private let switchHint = Label(labelWithString: "Shift + Tab 切换")
    private let divider = CandidateHairlineView()
    private let footer = Label(labelWithString: "")
    private let counter = Label(labelWithString: "")
    private static let preferredWidth: CGFloat = 464
    private static let minimumWidth: CGFloat = 384
    private static let screenInset: CGFloat = 8
    private static let footerHeight: CGFloat = 26
    private var selected: Int?
    enum Side { case above, below }
    private var lastSide: Side?
    private var lastCaret: NSRect?
    private var destination: NSRect?
    private var caretMotion: CandidateMotion.Resize?
    private var heightMotion: CandidateMotion.Resize?
    private var displayLink: CADisplayLink?
    private var dismissal: UInt64 = 0
    private var isDismissing = false
    var isPresenting: Bool { isVisible && !isDismissing }

    struct Layout {
        let frame: NSRect
        let side: Side
        let start: Int
        let count: Int
    }

    // Pick a side for the menu, not for each individual page. A short
    // filtered list should not jump across the line being edited.
    static func layout(items: Int, index: Int, tabs: Bool, at caret: NSRect, in visible: NSRect,
                       preferred: Side? = nil) -> Layout? {
        guard items > 0, (0..<items).contains(index), caret.minX.isFinite, caret.midY.isFinite,
              (5..<160).contains(caret.height), visible.width >= minimumWidth else { return nil }
        // Keep the two pages the same width as their contents change.
        let width = min(preferredWidth, max(minimumWidth, floor(visible.width) - 2 * screenInset))
        let inset = min(screenInset, floor((visible.width - width) / 2))
        let pitch = CandidateGrid.rowPitch
        let overhead = CandidateGrid.totalHeight(forRows: 1) - pitch + footerHeight + (tabs ? pitch : 0)
        let below = floor(caret.minY - 4) - visible.minY
        let above = visible.maxY - ceil(caret.maxY + 4)
        let desired = overhead + pitch * CGFloat(min(items, maximumRows))
        let side: Side
        if let preferred, (preferred == .above ? above : below) >= desired {
            side = preferred
        } else {
            side = below >= desired || below >= above ? .below : .above
        }
        let available = side == .below ? below : above
        let capacity = min(maximumRows, Int((available - overhead) / pitch))
        guard capacity > 0 else { return nil }
        let start = index / capacity * capacity
        let count = min(capacity, items - start)
        let height = overhead + pitch * CGFloat(count)
        let x = max(visible.minX + inset, min(caret.minX.rounded(), floor(visible.maxX - inset - width)))
        let y = side == .below ? floor(caret.minY - 4) - height : ceil(caret.maxY + 4)
        let frame = NSRect(x: x, y: y, width: width, height: height)
        guard visible.contains(frame), !frame.intersects(caret) else { return nil }
        return Layout(frame: frame, side: side, start: start, count: count)
    }

    @MainActor
    private final class Row {
        // The caret can be rechecked between keystrokes. Only measure the
        // rows whose text, font or column layout changed.
        struct Content: Equatable {
            let item: TerminalCompletionRules.Item
            let selected: Bool
            let paths: Bool
            let shortDetails: Bool
            let width: CGFloat
        }

        let value = Label(labelWithString: "")
        let detail = Label(labelWithString: "")
        var content: Content?
        var keyFrame = NSRect.zero

        func setSelected(_ selected: Bool) {
            value.textColor = selected ? CandidateTheme.current.selectionInk : .labelColor
            detail.textColor = selected ? SuggestionStyle.selectedAnnotation : SuggestionStyle.annotation
        }

        func hide() {
            guard !value.isHidden else { return }
            content = nil
            for label in [value, detail] {
                label.isHidden = true
                label.stringValue = ""
            }
        }
    }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isFloatingPanel = true
        hidesOnDeactivate = false
        animationBehavior = .none
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        contentView = background
        background.depth.configure(enabled: true, reduceMotion: CandidateMotion.reduceMotion, thickRim: true)
        background.addSubview(emblem)
        emblem.isHidden = CandidateEmblem.width == 0
        grid.leadingInset = CandidateEmblem.width + CandidateGrid.horizontalInset
        grid.wantsLayer = true
        grid.clipsToBounds = true
        grid.autoresizesSubviews = false
        grid.layer?.zPosition = CandidateDepth.textPlane
        grid.layer?.insertSublayer(background.depth.grid, at: 0)
        background.addSubview(grid)
        for row in rows {
            row.value.maximumNumberOfLines = 1
            row.detail.maximumNumberOfLines = 1
            row.detail.font = SuggestionStyle.annotationFont
            row.detail.lineBreakMode = .byTruncatingTail
            grid.addSubview(row.value)
            grid.addSubview(row.detail)
        }
        for view in [tabs as NSView, switchHint, footer, counter] {
            view.wantsLayer = true
            view.layer?.zPosition = CandidateDepth.textPlane
            background.addSubview(view)
        }
        divider.wantsLayer = true
        divider.horizontalInset = CandidateGrid.horizontalInset + 2
        divider.layer?.zPosition = CandidateDepth.textPlane
        background.addSubview(divider)
        for label in [switchHint, footer, counter] {
            label.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
            label.textColor = SuggestionStyle.annotation
        }
        switchHint.alignment = .right
        counter.alignment = .right
        NotificationCenter.default.addObserver(self, selector: #selector(refreshAppearance),
                                               name: .candidateThemeChanged, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(refreshAppearance),
                                                         name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                                                         object: nil)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    @objc private func refreshAppearance() {
        background.updateColors()
        let reduced = CandidateMotion.reduceMotion
        background.depth.motionChanged(reduceMotion: reduced)
        emblem.refreshColors()
        let leading = CandidateEmblem.width + CandidateGrid.horizontalInset
        if grid.leadingInset != leading {
            emblem.isHidden = CandidateEmblem.width == 0
            emblem.frame.size.width = CandidateEmblem.width
            grid.leadingInset = leading
            grid.needsDisplay = true
            tabs.frame.origin.x = leading
            if let first = rows.first?.content {
                let target = arrangeRows(rows.compactMap { $0.content?.item }, paths: first.paths)
                background.updateSelectionPill(at: target, expanded: true, animated: false)
            }
        }
        if reduced {
            if isDismissing { dismiss(); return }
            background.setShadow(true)
            stopGeometry()
            if let destination { place(destination) }
            background.layer?.removeAllAnimations()
            background.depth.grid.removeAllAnimations()
        }
        for row in rows {
            if let content = row.content { row.setSelected(content.selected) }
        }
        tabs.refreshAppearance()
    }

    // Resize the viewport, never the glyphs. Rows stay fixed to the top of
    // the flipped grid, between the optional header and the shortcut strip.
    private func place(_ rect: NSRect) {
        let resized = frame.size != rect.size
        if resized {
            setFrame(rect, display: false)
        } else if frame.origin != rect.origin {
            setFrameOrigin(rect.origin)
        }
        let header: CGFloat = tabs.isHidden ? 0 : CandidateGrid.rowPitch
        let height = rect.height - Self.footerHeight - header
        // While closing up, draw separators only between the remaining
        // rows. Keep those rows pinned to the top of the moving viewport.
        // Clip a partially revealed row above the footer hairline.
        let clipInset: CGFloat = heightMotion == nil ? 0 : 4
        let rowsHeight = min(rect.height, destination?.height ?? rect.height) - Self.footerHeight - header - clipInset
        let viewport = NSRect(x: 0, y: rect.height - header - rowsHeight, width: rect.width, height: rowsHeight)
        guard resized || grid.frame != viewport else { return }
        grid.frame = viewport
        grid.needsDisplay = true
        let y = height - CandidateGrid.bottomInset - CandidateGrid.buttonHeight
        let marker = NSRect(x: 0, y: (CandidateGrid.topInset + y) / 2,
                            width: CandidateEmblem.width, height: CandidateGrid.buttonHeight)
        emblem.frame = grid.convert(marker, to: background)
        if !tabs.isHidden {
            let top = rect.height - CandidateGrid.topInset - CandidateGrid.buttonHeight
            tabs.setFrameOrigin(NSPoint(x: grid.leadingInset, y: top))
            switchHint.frame = NSRect(x: rect.width - 150, y: top + 7, width: 136, height: 16)
        }
        background.layoutSubtreeIfNeeded()
        invalidateShadow()
    }

    private func stopGeometry() {
        displayLink?.invalidate()
        displayLink = nil
        heightMotion = nil
        caretMotion = nil
    }

    // Sample both axes on the same refresh. Keep the edge next to the caret
    // stationary even when the menu opens above the current line.
    @objc private func step(_ link: CADisplayLink) {
        guard link === displayLink, var rect = destination else { return }
        let time = link.targetTimestamp
        if let motion = caretMotion {
            // A fractional screen edge may never equal a rounded sample.
            if time < motion.time + motion.duration {
                rect.origin.x = motion.sample(at: time).width.rounded()
            }
            if rect.minX == motion.end { caretMotion = nil }
        }
        if let motion = heightMotion {
            let height = motion.sample(at: time).width.rounded()
            if lastSide == .below { rect.origin.y = rect.maxY - height }
            rect.size.height = height
            if height == motion.end { heightMotion = nil }
        }
        place(rect)
        if heightMotion == nil && caretMotion == nil { stopGeometry() }
    }

    private func move(to layout: Layout, opening: Bool, follow: Bool) {
        let target = layout.frame
        let previous = destination
        destination = target
        guard !CandidateMotion.reduceMotion, opening || follow else {
            stopGeometry()
            place(target)
            return
        }
        let now = CACurrentMediaTime()
        // A queued navigation key can overtake the reveal. Always show its
        // selected row immediately, without waiting to acknowledge the key.
        let minimum = target.height - CGFloat(layout.count - 1 - (selected ?? 0)) * CandidateGrid.rowPitch
        let height = opening ? minimum : max(minimum, frame.height)
        if opening || previous?.height != target.height || height != frame.height {
            let speed = heightMotion?.sample(at: now).velocity ?? 0
            heightMotion = height == target.height ? nil :
                CandidateMotion.Resize(from: height, to: target.height, at: now, velocity: speed)
        }
        if opening {
            caretMotion = nil
        } else if previous?.minX != target.minX {
            caretMotion = frame.minX == target.minX ? nil :
                CandidateMotion.Resize(following: frame.minX, to: target.minX, at: now, previous: caretMotion)
        }
        guard heightMotion != nil || caretMotion != nil else {
            stopGeometry()
            place(target)
            return
        }
        let x = caretMotion == nil ? target.minX : frame.minX
        let y = layout.side == .below ? target.maxY - height : target.minY
        place(NSRect(x: x, y: y, width: target.width, height: height))
        if displayLink == nil {
            let link = background.displayLink(target: self, selector: #selector(step(_:)))
            link.preferredFrameRateRange = CandidateMotion.frameRate
            link.add(to: .main, forMode: .common)
            displayLink = link
        }
    }

    // Highlight just the name and align the descriptions in a separate column.
    private func arrangeRows(_ page: [TerminalCompletionRules.Item], paths: Bool) -> NSRect? {
        let left = grid.leadingInset
        let right = grid.frame.width - CandidateGrid.horizontalInset
        let shortDetails = paths || page.allSatisfy { $0.detail.dropFirst(4).isEmpty }
        let split = shortDetails ? right - 70 : left + floor((right - left) / 2)
        for (i, row) in rows.enumerated() {
            guard i < page.count else { row.hide(); continue }
            let item = page[i]
            let current = selected == i
            let content = Row.Content(item: item, selected: current, paths: paths,
                                      shortDetails: shortDetails, width: right - left)
            let previous = row.content
            guard previous != content else { continue }
            row.content = content
            // Moving the highlight within the page only changes the font and ink.
            if previous == nil {
                row.value.isHidden = false
                row.detail.isHidden = false
            }
            if previous?.item.value != item.value { row.value.stringValue = item.value }
            if previous?.item.detail != item.detail { row.detail.stringValue = item.detail }
            if previous?.paths != paths {
                row.value.lineBreakMode = paths ? .byTruncatingMiddle : .byTruncatingTail
            }
            if previous?.shortDetails != shortDetails {
                row.detail.alignment = shortDetails ? .right : .left
            }
            if previous?.selected != current {
                row.value.font = current ? fonts.first : fonts.other
                row.setSelected(current)
            }
            let y = CandidateGrid.topInset + CandidateGrid.rowPitch * CGFloat(i)
            let mid = y + CandidateGrid.buttonHeight / 2
            let size = row.value.intrinsicContentSize
            let available = (item.detail.isEmpty ? right : split) - left
            // A label's intrinsic width omits the two alignment insets.
            // Give it the column and size just the key face to the text.
            let width = min(available, ceil(size.width) + 18)
            let valueFrame = NSRect(x: left + 7, y: mid - ceil(size.height / 2),
                                    width: available - 14, height: ceil(size.height))
            if row.value.frame != valueFrame { row.value.frame = valueFrame }
            if previous?.shortDetails != shortDetails || previous?.width != content.width {
                row.detail.frame = NSRect(x: split + 6, y: mid - 8, width: right - split - 13, height: 16)
            }
            row.keyFrame = NSRect(x: left, y: y, width: width, height: CandidateGrid.buttonHeight)
        }
        return selected.map { rows[$0].keyFrame }
    }

    func present(_ items: TerminalCompletionRules.Menu, index: Int, selectable: Bool, paths: Bool = false,
                 otherCount: Int = 0, legacy: Bool = false, alternateKey: Bool = false,
                 at caret: NSRect, level: Int) -> Bool {
        let hasTabs = otherCount > 0
        let sameLine = lastCaret.map { abs($0.midY - caret.midY) < caret.height / 2 } ?? false
        guard let visible = NSScreen.screens.first(where: {
            $0.frame.contains(NSPoint(x: caret.minX, y: caret.midY))
        })?.visibleFrame, let layout = Self.layout(items: items.count, index: index, tabs: hasTabs, at: caret,
                                                   in: visible, preferred: sameLine ? lastSide : nil) else { return false }
        let opening = !isPresenting
        let currentFrame = frame
        let follow = sameLine && lastSide == layout.side && currentFrame.width == layout.frame.width
            && visible.contains(currentFrame)
            && abs(currentFrame.minX - layout.frame.minX) <= 96 && !currentFrame.intersects(caret)
        let previous = selected
        let sizeChanged = destination?.size != layout.frame.size
        let nextLevel = NSWindow.Level(rawValue: max(NSWindow.Level.popUpMenu.rawValue, min(level + 1, NSWindow.Level.screenSaver.rawValue)))
        let levelChanged = self.level != nextLevel
        if levelChanged { self.level = nextLevel }
        lastSide = layout.side
        lastCaret = caret
        selected = selectable ? index - layout.start : nil

        let headerChanged = tabs.isHidden == hasTabs
        if headerChanged {
            tabs.isHidden = !hasTabs
            switchHint.isHidden = !hasTabs
        }
        if hasTabs {
            tabs.update(paths: paths ? items.count : otherCount, options: paths ? otherCount : items.count,
                        showingPaths: paths, animated: !opening)
        } else { tabs.reset() }
        // During the reveal a queued arrow key can raise the minimum height.
        if opening || headerChanged || displayLink != nil || currentFrame != layout.frame {
            move(to: layout, opening: opening, follow: follow)
        }
        // A menu can contain thousands of packed rows. Decode this page once
        // for sizing, drawing and the action hint.
        let page = items.page(layout.start..<(layout.start + layout.count))
        let target = arrangeRows(page, paths: paths)
        let hint: String
        if !selectable {
            hint = "仅提示  ·  Tab 使用终端原生补全"
        } else if legacy {
            hint = "⌃X 再按 ,  下一项     ⌃X 再按 \(alternateKey ? ";" : ".")  补入"
        } else {
            let action = paths && page[index - layout.start].value.hasSuffix("/") ? "进入目录" : "补入"
            hint = "Tab / ↓ 下一项    ↑ 上一项    ↩ \(action)    Esc 取消"
        }
        let position = selectable ? "\(index + 1) / \(items.count)" : ""
        if footer.stringValue != hint { footer.stringValue = hint }
        if counter.stringValue != position { counter.stringValue = position }
        let width = layout.frame.width
        if divider.frame.width != width {
            divider.frame = NSRect(x: 0, y: Self.footerHeight + 3, width: width, height: 1)
            footer.frame = NSRect(x: 14, y: 8, width: width - 88, height: 16)
            counter.frame = NSRect(x: width - 78, y: 8, width: 64, height: 16)
        }

        let changedKey = selected != previous || (target != nil && target?.width != background.depth.grid.bounds.width)
        if opening || changedKey {
            background.layoutSubtreeIfNeeded()
            background.updateSelectionPill(at: target, expanded: true, animated: opening || !sizeChanged)
        }
        if opening {
            emblem.signal(entering: true)
            background.appear(caretOffset: caretOffset, resume: isDismissing ? { self.cancelDismissal() } : nil)
        } else if let previous, let selected, previous != selected {
            emblem.signal(towardRight: selected > previous)
        }
        if opening || levelChanged { orderFrontRegardless() }
        return isPresenting
    }

    private var caretOffset: CGFloat { lastSide == .below ? 2.5 : -2.5 }

    private func cancelDismissal() {
        dismissal &+= 1
        isDismissing = false
        background.layer?.removeAnimation(forKey: "dismiss-opacity")
        background.layer?.removeAnimation(forKey: "strip-offset")
    }

    func dismiss(animated: Bool = false) {
        stopGeometry()
        destination = nil
        if animated, isVisible, !CandidateMotion.reduceMotion, let layer = background.layer {
            guard !isDismissing else { return }
            isDismissing = true
            // Suppress the same WindowServer rim as the composition panel.
            background.setShadow(false)
            let token = dismissal
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.isDismissing, self.dismissal == token else { return }
                self.dismiss()
            }
            CandidateMotion.transition(layer, entering: false, caretOffset: caretOffset)
            CATransaction.commit()
            return
        }
        orderOut(nil)
        if isDismissing { cancelDismissal() }
        background.setShadow(true)
        lastSide = nil
        lastCaret = nil
        selected = nil
        tabs.reset()
        emblem.stopSignal()
        background.layer?.removeAllAnimations()
        background.updateSelectionPill(at: nil, expanded: true, animated: false)
        for row in rows { row.hide() }
    }
}
