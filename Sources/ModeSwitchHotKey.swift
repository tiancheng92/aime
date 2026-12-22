import AppKit
import Carbon

/// Register the configured IME shortcut only while the caller enables it for the foreground client.
/// Carbon delivers application-target hot-key events on the main event loop.
@MainActor
final class ModeSwitchHotKey {
    struct Target: Equatable {
        let pid: pid_t
        let code: UInt32
        let modifiers: UInt32

        init?(pid: pid_t?, binding: ShortcutKey?, frontPID: pid_t?, requiresCommand: Bool = true) {
            guard let pid, pid > 0, frontPID == pid, let binding else { return nil }
            let parts = binding.chord.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let code = UInt16(parts[0]), let raw = UInt(parts[1]) else { return nil }
            let flags = NSEvent.ModifierFlags(rawValue: raw)
            let allowed: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
            guard (!requiresCommand || flags.contains(.command)), flags.subtracting(allowed).isEmpty else { return nil }
            var mask = flags.contains(.command) ? cmdKey : 0
            if flags.contains(.control) { mask |= controlKey }
            if flags.contains(.option) { mask |= optionKey }
            if flags.contains(.shift) { mask |= shiftKey }
            self.pid = pid
            self.code = UInt32(code)
            modifiers = UInt32(mask)
        }
    }

    struct PressState {
        let id: EventHotKeyID
        private var held = false

        init(id: EventHotKeyID) { self.id = id }

        // nil leaves other Carbon registrations free to handle their own events.
        mutating func shouldToggle(id event: EventHotKeyID, kind: UInt32) -> Bool? {
            guard event.signature == id.signature, event.id == id.id else { return nil }
            switch Int(kind) {
            case kEventHotKeyPressed:
                let first = !held
                held = true
                return first
            case kEventHotKeyReleased:
                held = false
                return false
            default: return nil
            }
        }
    }

    private static var serial: UInt32 = 0
    private let onRelease: ((NSRunningApplication) -> Void)?
    private let onPress: (NSRunningApplication) -> Void
    private let requiresCommand: Bool
    private var target: Target?
    private var lastStatus: OSStatus = noErr
    private var handler: EventHandlerRef?
    private var reference: EventHotKeyRef?
    private var press: PressState?

    init(requiresCommand: Bool = true, onRelease: ((NSRunningApplication) -> Void)? = nil, onPress: @escaping (NSRunningApplication) -> Void) {
        self.requiresCommand = requiresCommand
        self.onRelease = onRelease
        self.onPress = onPress
    }

    isolated deinit {
        if let reference { UnregisterEventHotKey(reference) }
        if let handler { RemoveEventHandler(handler) }
    }

    @discardableResult
    func update(pid: pid_t?, binding: ShortcutKey?) -> OSStatus {
        precondition(Thread.isMainThread)
        let front = NSWorkspace.shared.frontmostApplication
        let next = Target(pid: pid, binding: binding, frontPID: front?.processIdentifier, requiresCommand: requiresCommand)
        // A conflict remains inactive until the configuration or foreground visit changes.
        if next == target, reference == nil || press != nil { return lastStatus }
        target = nil
        press = nil
        if let reference {
            lastStatus = UnregisterEventHotKey(reference)
            guard lastStatus == noErr else { return lastStatus }
            self.reference = nil
        }
        target = next
        lastStatus = noErr
        guard let next else { return noErr }
        if handler == nil {
            let events = [kEventHotKeyPressed, kEventHotKeyReleased].map {
                EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
            }
            lastStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
                guard let event, let context else { return OSStatus(eventNotHandledErr) }
                return MainActor.assumeIsolated {
                    Unmanaged<ModeSwitchHotKey>.fromOpaque(context).takeUnretainedValue().handle(event)
                }
            }, events.count, events, Unmanaged.passUnretained(self).toOpaque(), &handler)
            guard lastStatus == noErr else { return lastStatus }
        }
        Self.serial &+= 1
        let id = EventHotKeyID(signature: 0x41504D53, id: Self.serial) // APMS
        // Share delivery with existing non-exclusive registrations. An exclusive owner keeps priority.
        lastStatus = RegisterEventHotKey(next.code, next.modifiers, id, GetApplicationEventTarget(),
                                         OptionBits(kEventHotKeyNoOptions), &reference)
        if lastStatus == noErr { press = PressState(id: id) }
        return lastStatus
    }

    private func handle(_ event: EventRef) -> OSStatus {
        var id = EventHotKeyID()
        let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                       nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
        guard status == noErr, let toggle = press?.shouldToggle(id: id, kind: GetEventKind(event)),
              let target else { return OSStatus(eventNotHandledErr) }
        guard let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == target.pid else {
            update(pid: nil, binding: nil)
            return noErr
        }
        if toggle { onPress(front) }
        else if GetEventKind(event) == UInt32(kEventHotKeyReleased) { onRelease?(front) }
        return noErr
    }
}

/// Arrow and function keys can carry the Fn flag even when the physical Globe key was never pressed.
struct GlobeKeyState {
    enum Edge { case pressed, released, cancelled }
    enum Input {
        case down(modified: Bool), up, chord

        init?(_ event: NSEvent) {
            let type = event.type
            let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
            switch type {
            case .flagsChanged, .keyDown, .keyUp:
                if event.keyCode == UInt16(kVK_Function) {
                    if type == .keyDown && event.isARepeat { return nil }
                    let down = type == .flagsChanged ? event.modifierFlags.contains(.function) : type == .keyDown
                    self = down ? .down(modified: !modifiers.isEmpty) : .up
                } else if type == .keyDown || (type == .flagsChanged && !modifiers.isEmpty) {
                    self = .chord
                } else { return nil }
            case .systemDefined where event.subtype.rawValue == 8, .leftMouseDown, .rightMouseDown, .otherMouseDown:
                self = .chord
            default: return nil
            }
        }
    }

    private(set) var isDown = false
    private var chord = false
    private var lastTimestamp: TimeInterval = 0

    func isRedundantRelease(_ event: NSEvent) -> Bool {
        guard !isDown, event.type == .flagsChanged || event.type == .keyUp,
              case .up? = Input(event) else { return false }
        return true
    }

    mutating func consume(_ event: NSEvent) -> Edge? {
        guard let input = Input(event) else { return nil }
        return consume(input, at: event.timestamp)
    }

    mutating func consume(_ input: Input, at time: TimeInterval) -> Edge? {
        // The same physical edge can arrive via both IMK and a session tap.
        guard time == 0 || time >= lastTimestamp else { return nil }
        if time > 0 { lastTimestamp = time }
        switch input {
        case .down(let modified):
            guard !isDown else { return nil }
            isDown = true
            chord = modified
            return modified ? nil : .pressed
        case .up:
            guard isDown else { return nil }
            isDown = false
            return chord ? nil : .released
        case .chord:
            guard isDown, !chord else { return nil }
            chord = true
            return .cancelled
        }
    }
}

/// Some editors deliver ordinary IMK key events but handle the Globe modifier themselves.
@MainActor
final class GlobeKeyMonitor {
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    private var generation: UInt = 0
    private var tracking = false
    private let receive: (GlobeKeyState.Input?, TimeInterval) -> Void

    init(receive: @escaping (GlobeKeyState.Input?, TimeInterval) -> Void) { self.receive = receive }

    func update(enabled: Bool) {
        if !enabled { stop(); return }
        guard port == nil, CGPreflightListenEventAccess() else { return }
        let types: [NSEvent.EventType] = [.flagsChanged, .keyDown, .keyUp, .systemDefined, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
                                         eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            MainActor.assumeIsolated {
                let monitor = Unmanaged<GlobeKeyMonitor>.fromOpaque(context).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    monitor.generation &+= 1
                    monitor.tracking = false
                    monitor.deliver(nil, at: 0)
                    if let port = monitor.port { CGEvent.tapEnable(tap: port, enable: true) }
                } else {
                    let keyboard = type == .flagsChanged || type == .keyDown || type == .keyUp
                    let globe = keyboard && event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Function)
                    if (globe || monitor.tracking), let native = NSEvent(cgEvent: event), let input = GlobeKeyState.Input(native) {
                        switch input {
                        case .down: monitor.tracking = true
                        case .up, .chord: monitor.tracking = false
                        }
                        monitor.deliver(input, at: native.timestamp)
                    }
                }
            }
            return Unmanaged.passUnretained(event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return }
        port = tap
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func deliver(_ input: GlobeKeyState.Input?, at time: TimeInterval) {
        // IMK client calls can block. Do not delay other applications inside a session tap.
        let ticket = generation
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == ticket, port != nil else { return }
            receive(input, time)
        }
    }

    func discardPending() {
        generation &+= 1
        tracking = false
    }

    private func stop() {
        guard let port else { return }
        discardPending()
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        source = nil
    }

    isolated deinit { stop() }
}
