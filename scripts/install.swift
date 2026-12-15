import Foundation

let bundleID = "io.github.tiancheng92.inputmethod.aime"
let modeID = "io.github.tiancheng92.inputmethod.aime.main"
let expectedIDs: Set<String> = [bundleID, modeID]
let executablePath = "Contents/MacOS/AIME"

func failure(_ message: String) -> NSError {
    NSError(domain: bundleID, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

#if !AIME_INSTALL_CHECK
import AppKit
import Carbon

let fm = FileManager.default
let directory = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods")
let destination = directory.appendingPathComponent("AIME.app")
let lsregister = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")

func property<T>(_ source: TISInputSource, _ key: CFString) -> T? {
    guard let ptr = TISGetInputSourceProperty(source, key) else { return nil }
    return Unmanaged<AnyObject>.fromOpaque(ptr).takeUnretainedValue() as? T
}

func sources(_ id: String) -> [TISInputSource] {
    let query = [kTISPropertyBundleID as String: id] as CFDictionary
    return TISCreateInputSourceList(query, true)?.takeRetainedValue() as? [TISInputSource] ?? []
}

func sourceID(_ source: TISInputSource) -> String {
    property(source, kTISPropertyInputSourceID) ?? ""
}

func currentID() -> String {
    TISCopyCurrentKeyboardInputSource().map { sourceID($0.takeRetainedValue()) } ?? ""
}

func enabledIDs(_ id: String) -> Set<String> {
    Set(sources(id).filter { property($0, kTISPropertyInputSourceIsEnabled) == true }.map(sourceID))
}

func sourceReady() -> Bool {
    guard expectedIDs.isSubset(of: enabledIDs(bundleID)) else { return false }
    let query: [String: Any] = [
        kTISPropertyBundleID as String: bundleID,
        kTISPropertyInputSourceID as String: modeID,
        kTISPropertyInputSourceIsSelectCapable as String: true
    ]
    // Also check the active list. An enabled mode may not be selectable yet.
    return (TISCreateInputSourceList(query as CFDictionary, false)?.takeRetainedValue() as? [TISInputSource])?.first != nil
}

func sessionLocked() -> Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    return session?["CGSSessionScreenIsLocked"] as? Bool == true
}

func waitUntil(_ done: () -> Bool) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + 5
    while !done(), ProcessInfo.processInfo.systemUptime < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
    }
    return done()
}

func setEnabled(_ id: String, _ desired: Set<String>) throws {
    // macOS can keep a default mode marked enabled after its parent is disabled.
    if !desired.contains(id) {
        guard let parent = sources(id).first(where: { sourceID($0) == id }),
              property(parent, kTISPropertyInputSourceIsEnabled) == true else { return }
        let status = TISDisableInputSource(parent)
        guard status == noErr else { throw failure("停用 \(id) 失败（\(status)）。") }
        return
    }
    let ordered = sources(id).map(sourceID).sorted { $0 == id && $1 != id }
    for name in ordered where desired.contains(name) {
        // Enabling the parent can replace the mode's TIS reference.
        guard let source = sources(id).first(where: { sourceID($0) == name }) else { continue }
        if property(source, kTISPropertyInputSourceIsEnabled) != true {
            let status = TISEnableInputSource(source)
            guard status == noErr else { throw failure("启用 \(sourceID(source)) 失败（\(status)）。") }
        }
    }
    for name in ordered.reversed() where !desired.contains(name) {
        guard let source = sources(id).first(where: { sourceID($0) == name }) else { continue }
        if property(source, kTISPropertyInputSourceIsEnabled) == true {
            let status = TISDisableInputSource(source)
            guard status == noErr else { throw failure("停用 \(sourceID(source)) 失败（\(status)）。") }
        }
    }
}

func select(_ source: TISInputSource) throws {
    let id = sourceID(source)
    guard currentID() != id else { return }
    let code = TISSelectInputSource(source)
    guard code == noErr, waitUntil({ currentID() == id }) else {
        throw failure("无法切换到输入源 \(id)（\(code)）。")
    }
}

func reselect(_ id: String) throws {
    guard !id.isEmpty, currentID() != id else { return }
    let query = [kTISPropertyInputSourceID as String: id] as CFDictionary
    var original: TISInputSource?
    guard waitUntil({
        original = (TISCreateInputSourceList(query, false)?.takeRetainedValue() as? [TISInputSource])?.first
        return original != nil
    }), let original else { throw failure("找不到原输入源 \(id)。") }
    try select(original)
}

func switchToKeyboard() throws {
    let layouts = TISCreateASCIICapableInputSourceList()?.takeRetainedValue() as? [TISInputSource] ?? []
    let keyboards = layouts.filter { property($0, kTISPropertyInputSourceType) as String? == kTISTypeKeyboardLayout as String }
    guard let next = keyboards.first(where: { sourceID($0) == "com.apple.keylayout.ABC" }) ?? keyboards.first else {
        throw failure("未找到可供升级期间临时使用的键盘布局。")
    }
    try select(next)
}

func register(_ app: URL) throws {
    if fm.isExecutableFile(atPath: lsregister.path) { try run(lsregister, ["-f", app.path]) }
    let code = TISRegisterInputSource(app as CFURL)
    guard code == noErr else { throw failure("注册输入源失败（\(code)）。") }
}

@discardableResult
func run(_ executable: URL, _ arguments: [String], capture: Bool = false) throws -> String {
    let tool = Process()
    tool.executableURL = executable
    tool.arguments = arguments
    let output = capture ? Pipe() : nil
    if let output { tool.standardOutput = output }
    try tool.run()
    let data = output?.fileHandleForReading.readDataToEndOfFile()
    tool.waitUntilExit()
    guard tool.terminationStatus == 0 else {
        throw failure("\(executable.lastPathComponent) \(arguments.first ?? "") 执行失败（\(tool.terminationStatus)）。")
    }
    return data.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
}

func verify(_ app: URL, id: String, identity: String) throws {
    let attributes = try fm.attributesOfItem(atPath: app.path)
    guard attributes[.type] as? FileAttributeType == .typeDirectory else {
        throw failure("应用位置不是普通目录：\(app.path)")
    }
    let requirement = "certificate leaf = H\"\(identity)\" and identifier \"\(id)\""
    try run(URL(fileURLWithPath: "/usr/bin/codesign"), ["--verify", "--deep", "--strict", "-R=\(requirement)", app.path])
}

// fileExists also returns false for dangling links. Inspect the directory entry itself.
func exists(_ url: URL) throws -> Bool {
    var info = stat()
    if lstat(url.path, &info) == 0 { return true }
    if errno == ENOENT { return false }
    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}

func processes(at app: URL, id: String) -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
        !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path
    }
}

func allProcesses(id: String) -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: id).filter {
        $0.processIdentifier != getpid()
    }
}

func stop(_ app: URL, id: String, previouslyRunning: [NSRunningApplication] = [], includeOtherLocations: Bool = false) throws {
    let lookup: () -> [NSRunningApplication] = {
        includeOtherLocations ? allProcesses(id: id) : processes(at: app, id: id)
    }
    let running = previouslyRunning + lookup()
    for process in running where !process.isTerminated { _ = process.terminate() }
    guard waitUntil({ running.allSatisfy(\.isTerminated) && lookup().isEmpty }) else {
        throw failure("进程仍在使用 \(app.path)，无法迁移。")
    }
}

/// Refreshes macOS's TextInputMenuAgent (com.apple.tsm.uiserver, KeepAlive=true) so the input menu
/// and TIS cache drop stale handles to the replaced input method bundle.
func refreshTextInputMenuAgent() {
    let agentID = "com.apple.TextInputMenuAgent"
    let existing = NSRunningApplication.runningApplications(withBundleIdentifier: agentID)
    guard !existing.isEmpty else { return }
    let previousPIDs = Set(existing.map(\.processIdentifier))
    for app in existing where !app.isTerminated { _ = app.terminate() }
    _ = waitUntil {
        NSRunningApplication.runningApplications(withBundleIdentifier: agentID)
            .contains { !previousPIDs.contains($0.processIdentifier) && !$0.isTerminated }
    }
}

func atomicMove(_ from: URL, _ to: URL, swap: Bool) throws {
    guard renamex_np(from.path, to.path, UInt32(swap ? RENAME_SWAP : RENAME_EXCL)) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

func registrationPending(registered: Set<String>, enabled: Set<String>, retry: String = "scripts/install.sh") -> String? {
    let required = expectedIDs
    let settings = "「系统设置 → 键盘 → 文本输入 → 编辑 → ＋」"
    if registered.isEmpty {
        return "当前登录会话尚未识别 AIME。请退出 macOS 用户再重新登录，到\(settings)检查并按需添加 AIME，然后重新运行 \(retry)。"
    }
    if !required.isSubset(of: registered) {
        return "当前登录会话只识别了部分 AIME 输入源。请重新登录 macOS，到\(settings)检查 AIME，然后重新运行 \(retry)。"
    }
    if !required.isSubset(of: enabled) {
        return "macOS 已识别 AIME，输入源尚未启用。请在\(settings)添加 AIME，然后重新运行 \(retry)。"
    }
    return nil
}

func prepareInputSource(_ app: URL, retry: String = "scripts/install.sh") throws {
    try register(app)
    // The parent and mode can arrive at different times. Obtain fresh TIS references after registration.
    let appeared = waitUntil({ expectedIDs.isSubset(of: Set(sources(bundleID).map(sourceID))) })
    var enableError: Error?
    if appeared {
        do { try setEnabled(bundleID, expectedIDs.union(enabledIDs(bundleID))) }
        catch { enableError = error }
        if waitUntil({ expectedIDs.isSubset(of: enabledIDs(bundleID)) }) { return }
    }
    if let reason = registrationPending(registered: Set(sources(bundleID).map(sourceID)), enabled: enabledIDs(bundleID), retry: retry) {
        throw failure([reason, enableError?.localizedDescription].compactMap { $0 }.joined(separator: " "))
    }
}

func install(identity: String) throws {
    let source = URL(fileURLWithPath: "dist/AIME.app")
    let upgrading = try exists(destination)
    try verify(source, id: bundleID, identity: identity)
    if upgrading { try verify(destination, id: bundleID, identity: identity) }
    let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
    var removeStage = true
    defer { if removeStage { try? fm.removeItem(at: stage) } }
    let copy = stage.appendingPathComponent("AIME.app")
    let signedResources = "Contents/_CodeSignature/CodeResources"
    let sameBuild = upgrading && [executablePath, signedResources].allSatisfy {
        fm.contentsEqual(atPath: source.appendingPathComponent($0).path,
                         andPath: destination.appendingPathComponent($0).path)
    }
    if sameBuild {
        try prepareInputSource(destination)
        print("已安装相同版本：\(destination.path)（无需重启输入法）")
        return
    }
    try fm.copyItem(at: source, to: copy)
    try verify(copy, id: bundleID, identity: identity)
    try installStaged(copy, upgrading: upgrading, removeStage: &removeStage)
}
#endif

// The login window can hide third-party sources even from the full TIS list.
let lockedSourceMessage = "屏幕已锁定，系统可能暂时隐藏 AIME。请解锁后再检查输入源。"

// Repair only the installed bundle. A newer, untested build may exist in dist.
func repairInputSource(identity: String) throws {
    try verify(destination, id: bundleID, identity: identity)
    if sourceReady() { return }
    guard !sessionLocked() else { throw failure(lockedSourceMessage) }
    try prepareInputSource(destination, retry: "scripts/install.sh --repair-source")
    guard waitUntil(sourceReady) else {
        throw failure("AIME 已启用，但当前登录会话仍无法选择主输入模式。请检查系统键盘设置。")
    }
}

func installStaged(_ copy: URL, upgrading: Bool, removeStage: inout Bool) throws {
    let originalID = currentID()
    let originalEnabled = enabledIDs(bundleID)
    let selected = expectedIDs.contains(originalID)
    let running = processes(at: destination, id: bundleID)
    let executable = destination.appendingPathComponent(executablePath)
    func restartIfNeeded() throws {
        guard !running.isEmpty else { return }
        func isRunning() -> Bool { !processes(at: destination, id: bundleID).isEmpty }
        // Give IMK first chance to start a reselected input method.
        if selected && currentID() == originalID && waitUntil(isRunning) { return }
        guard !isRunning() else { return }
        try run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", destination.path])
        guard waitUntil(isRunning) else { throw failure("未能确认 AIME 后台进程已启动。") }
    }

    // For in-place upgrades, switch away and stop the running server BEFORE swapping the bundle on disk
    // so clients receive a clean deactivateServer and the old Mach port is released before re-registration.
    var moved = false
    var prepared = false
    do {
        if upgrading {
            if selected { try switchToKeyboard() }
            try stop(destination, id: bundleID, previouslyRunning: running, includeOtherLocations: true)
        }
        try atomicMove(copy, destination, swap: upgrading)
        moved = true
        try prepareInputSource(destination)
        prepared = true

        if selected && !upgrading { try switchToKeyboard() }
        try stop(destination, id: bundleID, previouslyRunning: running, includeOtherLocations: true)
        if upgrading {
            try run(executable, ["--refresh-login-registration"])
            // Refresh TextInputMenuAgent so macOS drops cached handles to the replaced bundle, then let IMK
            // spawn AIME on demand with a clean system environment instead of forcing `open -g`.
            refreshTextInputMenuAgent()
        }
        if selected {
            guard let mode = sources(bundleID).first(where: { sourceID($0) == modeID }) else {
                throw failure("找不到新版 AIME 拼音模式。")
            }
            try select(mode)
        }
        // IMK only launches the selected input method. A previously running AIME that is not selected still
        // hosts the global gestures and hotkeys, so start it in the background through LaunchServices.
        if !selected {
            do { try restartIfNeeded() }
            catch { print("提示：未能在后台启动 AIME（\(error.localizedDescription)），切换到 AIME 后会自动启动。") }
        }
        print("已安装到 \(destination.path)")
        if upgrading {
            print("提示：若个别升级前已打开的应用暂未接管输入，切换一次输入法或重启该应用即可；若多款应用异常，注销重登 macOS 即可彻底重置连接。")
        }
    } catch let installError {
        // On first install leave the signed bundle available for manual approval after login.
        guard upgrading || prepared else { throw installError }
        do {
            if moved {
                if expectedIDs.contains(currentID()) { try switchToKeyboard() }
                // On upgrade restore TIS state only after the old bundle is safely back in place.
                if !upgrading && !originalEnabled.contains(bundleID) { try setEnabled(bundleID, []) }
                try stop(destination, id: bundleID, includeOtherLocations: true)
                try atomicMove(destination, copy, swap: upgrading)
            }
            // The old bundle is back. A TIS error must not prevent the other recovery steps.
            var issues = [String]()
            func recover(_ action: () throws -> Void) {
                do { try action() } catch { issues.append(error.localizedDescription) }
            }
            if upgrading && moved {
                recover { try register(destination) }
                recover {
                    if originalEnabled.contains(bundleID) {
                        guard waitUntil({ originalEnabled.isSubset(of: Set(sources(bundleID).map(sourceID))) }) else {
                            throw failure("旧版 AIME 输入源尚未恢复注册。")
                        }
                    }
                    try setEnabled(bundleID, originalEnabled)
                }
                refreshTextInputMenuAgent()
            }
            recover { try reselect(originalID) }
            if upgrading { recover { try restartIfNeeded() } }
            if !issues.isEmpty { throw failure(issues.joined(separator: " ")) }
        } catch {
            removeStage = false
            throw failure("\(installError.localizedDescription) 恢复遇到问题：\(error.localizedDescription)。暂存路径：\(copy.deletingLastPathComponent().path)。")
        }
        throw installError
    }
}

#if !AIME_INSTALL_CHECK
do {
    if CommandLine.arguments.dropFirst() == ["--status"] {
        if try !exists(destination) {
            print("当前用户尚未安装 AIME。")
        } else if sourceReady() {
            print("已启用输入源：\(modeID)" + (currentID() == modeID ? "（当前选中）" : "（可切换）"))
        } else if sessionLocked() {
            print(lockedSourceMessage)
        } else {
            let message = registrationPending(registered: Set(sources(bundleID).map(sourceID)), enabled: enabledIDs(bundleID),
                                              retry: "scripts/install.sh --repair-source")
            print("可先执行 scripts/install.sh --repair-source 修复已安装的 AIME。")
            print(message ?? "AIME 主输入模式暂时不可选。")
        }
        exit(0)
    }
    guard CommandLine.arguments.count == 3, ["--install", "--repair-source"].contains(CommandLine.arguments[1]),
          CommandLine.arguments[2].range(of: "^[A-Fa-f0-9]{40}$", options: .regularExpression) != nil else {
        throw failure("请使用 scripts/install.sh 安装。")
    }
    let repair = CommandLine.arguments[1] == "--repair-source"
    if repair {
        guard try exists(destination) else { throw failure("当前用户尚未安装 AIME，无法修复输入源。") }
    } else {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw failure("无法锁定安装目录，请检查是否有另一个安装正在进行。") }
    defer { close(fd) }
    if repair {
        try repairInputSource(identity: CommandLine.arguments[2])
        print("已确认 AIME 输入源已启用且可切换。")
    } else {
        try install(identity: CommandLine.arguments[2])
    }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
#endif
