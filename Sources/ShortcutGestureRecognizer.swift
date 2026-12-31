import AppKit
import Carbon

/// A Shift press becomes a tap only after release, once we know it wasn't part of a shortcut.
struct ShiftTapState {
    enum Edge { case tap, cancelled }
    private var down: (code: UInt16, time: TimeInterval)?

    mutating func consume(_ event: NSEvent) -> Edge? {
        switch event.type {
        case .flagsChanged where (event.keyCode == kVK_Shift || event.keyCode == kVK_RightShift)
                && event.modifierFlags.isDisjoint(with: [.control, .option, .command, .function]):
            if event.modifierFlags.contains(.shift) {
                if down == nil { down = (event.keyCode, event.timestamp) }
                if down?.code == event.keyCode { return nil }
            } else {
                guard let press = down else { return nil }
                down = nil
                if press.code == event.keyCode, (0...0.3).contains(event.timestamp - press.time) { return .tap }
            }
        case .flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown: break
        default: return nil
        }
        down = nil
        return .cancelled
    }
}

/// One recognizer belongs to one editing session. Switching fields discards its pending actions.
final class ShortcutGestureRecognizer {
    private var shift = ShiftTapState()
    private var held: String?
    private var immediateChord: String?
    private var pending: String?
    private var second = false
    private var holdFired = false
    private var holdTimer: DispatchWorkItem?
    private var singleTimer: DispatchWorkItem?
    private var heldActions: [ShortcutGesture: GestureAction] = [:]
    private var cancelHeldRecording: (() -> Void)?
    private var trigger: ((GestureAction, Bool) -> Void)?

    func consumeShift(_ event: NSEvent) -> Bool {
        switch shift.consume(event) {
        case .tap: return true
        case .cancelled: cancelShift()
        case nil: break
        }
        return false
    }

    func cancelShift() {
        shift = ShiftTapState()
        if pending == ShortcutKey.shift.chord { cancel() }
    }

    func down(_ chord: String, actions: [ShortcutGesture: GestureAction],
              cancelHeldRecording: @escaping () -> Void = {}, trigger: @escaping (GestureAction, Bool) -> Void) {
        guard held != chord else { return }
        let isSecond = pending == chord
        cancel()
        guard !actions.isEmpty else { return }
        // A chord bound exclusively to single-press fires immediately without waiting for key release.
        if actions[.double] == nil, actions[.hold] == nil, let single = actions[.single] {
            immediateChord = chord
            trigger(single, false)
            return
        }
        held = chord
        second = isSecond
        heldActions = actions
        self.trigger = trigger
        self.cancelHeldRecording = cancelHeldRecording
        if let action = actions[.hold] {
            let timer = DispatchWorkItem { [weak self] in
                guard let self, held == chord else { return }
                holdFired = true
                trigger(action, false)
            }
            holdTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: timer)
        }
    }

    @discardableResult
    func up(_ chord: String) -> Bool {
        if immediateChord == chord {
            immediateChord = nil
            return true
        }
        guard held == chord else { return false }
        held = nil
        holdTimer?.cancel()
        holdTimer = nil
        let action = trigger
        let single = heldActions[.single]
        if holdFired {
            if heldActions[.hold] == .dictate { action?(.dictate, true) }
        } else if let double = heldActions[.double] {
            if second { action?(double, false) }
            else {
                pending = chord
                let timer = DispatchWorkItem { [weak self] in
                    guard let self, pending == chord else { return }
                    pending = nil
                    singleTimer = nil
                    if let single { action?(single, false) }
                }
                singleTimer = timer
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: timer)
            }
        } else if let single { action?(single, false) }
        trigger = nil
        cancelHeldRecording = nil
        heldActions = [:]
        holdFired = false
        second = false
        return true
    }

    func releaseKey(code: UInt16) -> Bool {
        if let immediateChord, immediateChord.hasPrefix("\(code):") {
            self.immediateChord = nil
            return true
        }
        guard let held, held.hasPrefix("\(code):") else { return false }
        return up(held)
    }

    func cancel() {
        shift = ShiftTapState()
        guard held != nil || immediateChord != nil || pending != nil else { return }
        let cancelRecording = held != nil && holdFired && heldActions[.hold] == .dictate ? cancelHeldRecording : nil
        holdTimer?.cancel(); holdTimer = nil
        singleTimer?.cancel(); singleTimer = nil
        held = nil; immediateChord = nil; pending = nil; holdFired = false; second = false
        heldActions = [:]; trigger = nil; cancelHeldRecording = nil
        cancelRecording?()
    }
}
