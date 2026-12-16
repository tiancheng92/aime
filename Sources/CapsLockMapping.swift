import AppKit
@preconcurrency import IOKit.hid
@preconcurrency import IOKit.hidsystem

/// UserKeyMapping belongs to each keyboard. Restore only the Caps Lock entry we replaced.
@MainActor
final class CapsLockMapping {
    // On upgrade the previous bundle may still own a keyboard's Caps Lock mapping.
    static let shared: CapsLockMapping = {
        let mapping = CapsLockMapping(defaults: Bundle.main.bundleIdentifier == "io.github.tiancheng92.inputmethod.aime"
            ? UserDefaults(suiteName: "local.ai-ime.inputmethod.AIPinyin")! : .standard)
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, 0)
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { _, _, _, _ in
            MainActor.assumeIsolated { CapsLockMapping.shared.keyboardsChanged() }
        }, nil)
        IOHIDManagerSetDeviceMatching(manager, [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 6] as CFDictionary)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        mapping.monitor = manager
        return mapping
    }()
    static let source = "HIDKeyboardModifierMappingSrc"
    static let destination = "HIDKeyboardModifierMappingDst"
    static let caps = 0x700000039
    static let f20 = 0x70000006f
    typealias Entry = [String: Any]
    private static let backupKey = "capsLockMappingOriginals"
    private let bootID: String = {
        var name = [CChar](repeating: 0, count: 64)
        var size = name.count
        guard sysctlbyname("kern.bootsessionuuid", &name, &size, nil, 0) == 0 else { return "" }
        return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }()
    struct Keyboard {
        let id: String
        let read: () -> [Entry]?
        let write: ([Entry]) -> Bool
    }

    private let defaults: UserDefaults
    private let keyboards: (@MainActor () -> [Keyboard]?)?
    private var monitor: IOHIDManager?
    private var hid: IOHIDEventSystemClient?
    private var refreshOnTick = false

    init(defaults: UserDefaults = .standard, keyboards: (@MainActor () -> [Keyboard]?)? = nil) {
        self.defaults = defaults
        self.keyboards = keyboards
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake),
                                                          name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func didWake(_ notification: Notification) { keyboardsChanged() }

    private func keyboardsChanged() {
        hid = nil
        // The event service may still be starting when the first keyboard interface appears.
        refreshOnTick = true
        timer?.fireDate = Date(timeIntervalSinceNow: 0.15)
    }

    private func attachedKeyboards() -> [Keyboard]? {
        if let keyboards { return keyboards() }
        let hid = self.hid ?? IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault)
        self.hid = hid
        guard let services = IOHIDEventSystemClientCopyServices(hid) as? [IOHIDServiceClient] else { return nil }
        let key = "UserKeyMapping" as CFString
        return services.compactMap { service in
            guard IOHIDServiceClientConformsTo(service, 1, 6) != 0,
                  let id = IOHIDServiceClientGetRegistryID(service) as? NSNumber else { return nil }
            return Keyboard(id: id.stringValue, read: {
                guard let property = IOHIDServiceClientCopyProperty(service, key) else { return [] }
                return property as? [Entry]
            }, write: { entries in
                IOHIDServiceClientSetProperty(service, key, entries as CFArray)
            })
        }
    }
    private var timer: Timer?
    private var enabled = false
    private var changedElsewhere: Set<String> = []
    private(set) var errorMessage: String?

    static func replacingCaps(in entries: [Entry], with capsEntries: [Entry]) -> [Entry] {
        var retained = entries.filter { ($0[source] as? NSNumber)?.intValue != caps }
        let at = entries.firstIndex { ($0[source] as? NSNumber)?.intValue == caps } ?? retained.count
        retained.insert(contentsOf: capsEntries, at: min(at, retained.count))
        return retained
    }

    func update(enabled: Bool) {
        self.enabled = enabled
        if !enabled { changedElsewhere.removeAll() }
        synchronize()
        if timer == nil && (enabled || defaults.object(forKey: Self.backupKey) != nil) {
            timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if self.refreshOnTick {
                        self.hid = nil
                        self.refreshOnTick = false
                    }
                    self.synchronize()
                }
            }
        }
    }

    isolated deinit { timer?.invalidate() }

    private func synchronize() {
        var backups = defaults.dictionary(forKey: Self.backupKey) as? [String: [Entry]] ?? [:]
        guard enabled || !backups.isEmpty else { timer?.invalidate(); timer = nil; errorMessage = nil; return }
        guard !bootID.isEmpty else { errorMessage = "无法识别本次开机的键盘设备。"; return }
        guard let devices = attachedKeyboards() else {
            hid = nil
            errorMessage = "无法读取键盘映射。"
            return
        }
        var failed = enabled && devices.isEmpty
        @discardableResult func persist() -> Bool {
            if backups.isEmpty { defaults.removeObject(forKey: Self.backupKey) }
            else { defaults.set(backups, forKey: Self.backupKey) }
            return defaults.synchronize()
        }
        for device in devices {
            let identity = bootID + "." + device.id
            guard let entries = device.read() else { failed = true; continue }
            let original = entries.filter { ($0[Self.source] as? NSNumber)?.intValue == Self.caps }
            let isF20 = original.count == 1 && (original[0][Self.destination] as? NSNumber)?.intValue == Self.f20
            if enabled {
                guard !isF20, !changedElsewhere.contains(identity) else { continue }
                if let saved = backups[identity] {
                    // A wake can clear UserKeyMapping or restore the original entry. Respect a new remap.
                    guard original.isEmpty || NSArray(array: original).isEqual(to: saved) else { continue }
                } else {
                    backups[identity] = original
                    guard persist() else {
                        backups.removeValue(forKey: identity)
                        persist()
                        failed = true
                        continue
                    }
                }
                guard let live = device.read() else { failed = true; continue }
                let replacement = [[Self.source: Self.caps, Self.destination: Self.f20]]
                let liveCaps = live.filter { ($0[Self.source] as? NSNumber)?.intValue == Self.caps }
                guard NSArray(array: liveCaps).isEqual(to: original) else {
                    changedElsewhere.insert(identity)
                    backups.removeValue(forKey: identity)
                    persist()
                    continue
                }
                let next = Self.replacingCaps(in: live, with: replacement)
                if !device.write(next) {
                    failed = true
                }
            } else if let saved = backups[identity] {
                if isF20 && !device.write(Self.replacingCaps(in: entries, with: saved)) {
                    failed = true
                    continue
                }
                backups.removeValue(forKey: identity)
                persist()
            }
        }
        // A sleeping keyboard may briefly disappear. Its entry remains recoverable during this boot.
        let expired = backups.keys.filter { !$0.hasPrefix(bootID + ".") }
        if !expired.isEmpty {
            for id in expired { backups.removeValue(forKey: id) }
            persist()
        }
        if failed { hid = nil }
        errorMessage = failed ? "键盘映射未能应用或恢复，请检查系统的输入监控权限。" : nil
    }
}
