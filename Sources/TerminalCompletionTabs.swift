import AppKit
import QuartzCore

/// ZLE owns Shift+Tab. Keep the captions stationary as the key slides under them.
@MainActor
final class TerminalCompletionTabs: NSView {
    private final class Caption: NSTextField {
        override var allowsVibrancy: Bool { false }
    }

    private let track = CAGradientLayer()
    private let selection = CAGradientLayer()
    private let face = CAGradientLayer()
    private let captions = [Caption(labelWithString: ""), Caption(labelWithString: "")]
    private var counts = [0, 0]
    private var selected: Int?

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 176, height: 30))
        wantsLayer = true
        track.name = "terminal-tab-track"
        selection.name = "terminal-tab-selection"
        face.name = "terminal-tab-face"
        for surface in [track, selection, face] {
            surface.cornerCurve = .continuous
            surface.startPoint = CGPoint(x: 0.5, y: 1)
            surface.endPoint = CGPoint(x: 0.5, y: 0)
        }
        layer?.addSublayer(track)
        layer?.addSublayer(selection)
        selection.addSublayer(face)
        track.frame = bounds.insetBy(dx: 0.5, dy: 1)
        track.locations = [0, 0.12, 0.72, 1]
        track.shadowColor = NSColor.white.cgColor
        track.shadowOffset = CGSize(width: 0, height: -0.75)
        track.shadowRadius = 0.4
        selection.isHidden = true
        selection.bounds.size = CGSize(width: 85, height: 25)
        selection.shadowOffset = CGSize(width: 0, height: -1)
        selection.shadowRadius = 1.5
        face.frame = NSRect(x: 0.5, y: 1.5, width: 84, height: 23.5)
        face.locations = [0, 0.12, 0.49, 0.91, 1]
        for (index, caption) in captions.enumerated() {
            caption.frame = NSRect(x: 2 + index * 86, y: 6, width: 86, height: 19)
            caption.alignment = .center
            caption.wantsLayer = true
            caption.layer?.zPosition = 1
            addSubview(caption)
        }
        refreshAppearance()
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    func refreshAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let contrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let skin = CandidateTheme.current.skin
        let flat = CandidateTheme.current == .graphite
        let tint = dark ? skin.light : skin.actionTint
        let colors = (dark ? skin.darkFace : skin.lightFace).map { CandidateSkin.color($0).cgColor }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.cornerRadius = min(14, skin.radius + 2)
        track.colors = flat ? nil : (dark ? [0x010102, 0x0a0a0c, 0x202023, 0x28282b]
                             : [0xbfc3c8, 0xd8dce0, 0xe9ebee, 0xf3f4f6]).map { CandidateSkin.color($0).cgColor }
        track.borderWidth = contrast ? 1 : 0.5
        let border = flat ? tint : (contrast && dark ? NSColor.white : .black)
        track.borderColor = border.withAlphaComponent(contrast ? 0.7 : 0.22).cgColor
        track.shadowOpacity = flat ? 0 : (dark ? 0.18 : 0.95)
        selection.cornerRadius = min(12.5, skin.radius)
        selection.colors = flat ? nil : [tint.withAlphaComponent(0.42).cgColor, tint.withAlphaComponent(0.76).cgColor]
        selection.backgroundColor = flat ? colors.first : nil
        selection.shadowColor = (dark ? NSColor.black : skin.actionTint).cgColor
        selection.shadowOpacity = flat ? 0 : (dark ? 0.82 : 0.25)
        face.cornerRadius = selection.cornerRadius - 0.5
        face.colors = flat ? nil : colors
        face.borderColor = tint.withAlphaComponent(contrast ? 1 : 0.42).cgColor
        face.borderWidth = contrast ? 1 : (flat ? 0 : 0.5)
        CATransaction.commit()
        if CandidateMotion.reduceMotion { selection.removeAnimation(forKey: "tab-slide") }
        updateCaptions()
    }

    private func updateCaptions(previousCounts: [Int]? = nil) {
        guard let selected else { return }
        let theme = CandidateTheme.current
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        for (i, caption) in captions.enumerated() {
            if previousCounts?[i] == counts[i] { continue }
            let active = selected == i
            let title = NSMutableAttributedString(string: i == 0 ? "路径  " : "参数  ", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: active ? .semibold : .regular),
                .foregroundColor: active ? theme.selectionInk : SuggestionStyle.annotation,
                .paragraphStyle: paragraph
            ])
            title.append(NSAttributedString(string: String(counts[i]), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium),
                .foregroundColor: active ? theme.accent : SuggestionStyle.annotation,
                .paragraphStyle: paragraph
            ]))
            caption.attributedStringValue = title
            caption.setAccessibilitySelected(active)
        }
    }

    func update(paths: Int, options: Int, showingPaths: Bool, animated: Bool) {
        let next = showingPaths ? 0 : 1
        let previous = selected
        if selected != next || counts[0] != paths || counts[1] != options {
            let oldCounts = counts
            selected = next
            counts = [paths, options]
            updateCaptions(previousCounts: previous == next ? oldCounts : nil)
        }
        // A cursor recheck or refreshed count must not interrupt a slide.
        guard previous != next else {
            // Reopening during dismissal must not inherit a previous slide.
            if !animated { selection.removeAnimation(forKey: "tab-slide") }
            return
        }
        // Only an in-flight slide needs the presentation value. When a
        // hidden header is reused it can still report the previous menu.
        let from = selection.animation(forKey: "tab-slide") == nil
            ? selection.position.x : (selection.presentation() ?? selection).position.x
        let to = captions[next].frame.midX
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        selection.removeAnimation(forKey: "tab-slide")
        selection.position = CGPoint(x: to, y: bounds.midY)
        selection.isHidden = false
        if previous != nil, animated, !CandidateMotion.reduceMotion, abs(from - to) > 0.5 {
            selection.add(CandidateMotion.selection(keyPath: "position.x", from: from, to: to), forKey: "tab-slide")
        }
        CATransaction.commit()
    }

    func reset() {
        guard selected != nil else { return }
        selection.removeAnimation(forKey: "tab-slide")
        selection.isHidden = true
        selected = nil
    }
}
