import AppKit
import Carbon

let fm = FileManager.default
let bundleID = "io.github.tiancheng92.inputmethod.aime"
let modeID = "io.github.tiancheng92.inputmethod.aime.main"
let legacyID = "local.ai-ime.inputmethod.AIPinyin"
let legacyModeID = "local.ai-ime.inputmethod.AIPinyin.Pinyin"
let directory = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Input Methods")
let destination = directory.appendingPathComponent("AIME.app")
let legacy = directory.appendingPathComponent("AI Pinyin.app")
let migration = URL(fileURLWithPath: "scripts/migrate-data.swift")
let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
let staging = support.appendingPathComponent(".AIME-Migration")
let hold = staging.appendingPathComponent("hold")
let previousLoginEnabled = staging.appendingPathComponent("previous-login-enabled")
let backup = staging.appendingPathComponent("previous-input-method")
let parkedContents = backup.appendingPathComponent("InactiveContents")
let oldData = support.appendingPathComponent("AI Pinyin")
let lsregister = URL(fileURLWithPath: "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister")
let launchctl = URL(fileURLWithPath: "/bin/launchctl")
let legacyAgent = "gui/\(getuid())/\(legacyID).select-at-login"

func failure(_ message: String) -> NSError {
    NSError(domain: bundleID, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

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

func expectedIDs(_ id: String) -> Set<String> { id == legacyID ? [legacyID, legacyModeID] : [bundleID, modeID] }

func legacyIsInactive() -> Bool {
    !enabledIDs(legacyID).contains(legacyID) && !expectedIDs(legacyID).contains(currentID())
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
        $0.bundleURL?.standardizedFileURL.path == app.standardizedFileURL.path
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

func oldAgentLoaded() throws -> Bool {
    let tool = Process()
    tool.executableURL = launchctl
    tool.arguments = ["print", legacyAgent]
    tool.standardOutput = FileHandle.nullDevice
    tool.standardError = FileHandle.nullDevice
    try tool.run()
    tool.waitUntilExit()
    if tool.terminationStatus == 0 { return true }
    // launchctl versions report an unknown service as either 3 or 113.
    guard [3, 113].contains(tool.terminationStatus) else { throw failure("无法读取旧登录项状态（\(tool.terminationStatus)）。") }
    return false
}

func prepareStaging() throws {
    if try !exists(staging) {
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    var info = stat()
    guard lstat(staging.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
          info.st_uid == getuid(), info.st_mode & 0o077 == 0 else {
        throw failure("迁移暂存目录不是当前用户的私有目录：\(staging.path)")
    }
}

func holdNewApp() throws {
    try prepareStaging()
    if try !exists(hold) { try Data().write(to: hold, options: .withoutOverwriting) }
}

func releaseNewApp() throws {
    if try exists(hold) { try fm.removeItem(at: hold) }
}

func registrationPending(registered: Set<String>, enabled: Set<String>) -> String? {
    let required = expectedIDs(bundleID)
    let settings = "「系统设置 → 键盘 → 文本输入 → 编辑 → ＋」"
    if registered.isEmpty {
        return "当前登录会话尚未识别 AIME。请退出 macOS 用户再重新登录，到\(settings)检查并按需添加 AIME，然后重新运行 scripts/install.sh。"
    }
    if !required.isSubset(of: registered) {
        return "当前登录会话只识别了部分 AIME 输入源。请重新登录 macOS，到\(settings)检查 AIME，然后重新运行 scripts/install.sh。"
    }
    if !required.isSubset(of: enabled) {
        return "macOS 已识别 AIME，输入源尚未启用。请在\(settings)添加 AIME，然后重新运行 scripts/install.sh。"
    }
    return nil
}

func prepareInputSource(_ app: URL) throws {
    try register(app)
    // The parent and mode can arrive at different times. Obtain fresh TIS references after registration.
    let appeared = waitUntil({ expectedIDs(bundleID).isSubset(of: Set(sources(bundleID).map(sourceID))) })
    var enableError: Error?
    if appeared {
        do { try setEnabled(bundleID, expectedIDs(bundleID)) }
        catch { enableError = error }
        if waitUntil({ expectedIDs(bundleID).isSubset(of: enabledIDs(bundleID)) }) { return }
    }
    if let reason = registrationPending(registered: Set(sources(bundleID).map(sourceID)), enabled: enabledIDs(bundleID)) {
        throw failure([reason, enableError?.localizedDescription].compactMap { $0 }.joined(separator: " "))
    }
}

func restoreLegacyBundle(identity: String) throws {
    let contents = backup.appendingPathComponent("Contents")
    if try exists(parkedContents) { try atomicMove(parkedContents, contents, swap: false) }
    try verify(backup, id: legacyID, identity: identity)
    try atomicMove(backup, legacy, swap: false)
}

func install(identity: String) throws {
    let source = URL(fileURLWithPath: "dist/AIME.app")
    let upgrading = try exists(destination)
    let migrating = try exists(legacy)
    let hasBackup = try exists(backup)
    if hasBackup {
        try prepareStaging()
        guard !migrating else { throw failure("同时发现旧安装和迁移备份，请先核对 \(backup.path)。") }
        if try exists(oldData) {
            // An interrupted handover left the old data in place. Put its signed bundle back first.
            try restoreLegacyBundle(identity: identity)
            try register(legacy)
            try setEnabled(legacyID, expectedIDs(legacyID))
            return try install(identity: identity)
        }
    }
    try verify(source, id: bundleID, identity: identity)
    if upgrading { try verify(destination, id: bundleID, identity: identity) }
    if migrating { try verify(legacy, id: legacyID, identity: identity) }
    let stage = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: directory, create: true)
    var removeStage = true
    defer { if removeStage { try? fm.removeItem(at: stage) } }
    let copy = stage.appendingPathComponent("AIME.app")
    let executablePath = "Contents/MacOS/AIME"
    let signedResources = "Contents/_CodeSignature/CodeResources"
    let sameBuild = upgrading && [executablePath, signedResources].allSatisfy {
        fm.contentsEqual(atPath: source.appendingPathComponent($0).path,
                         andPath: destination.appendingPathComponent($0).path)
    }
    if !sameBuild {
        try fm.copyItem(at: source, to: copy)
        try verify(copy, id: bundleID, identity: identity)
    }
    let originalID = currentID()
    let oldEnabled = enabledIDs(legacyID), newEnabled = enabledIDs(bundleID)
    let selectedEither = expectedIDs(legacyID).union(expectedIDs(bundleID)).contains(originalID)
    let legacyProcesses = processes(at: legacy, id: legacyID)
    let newProcesses = processes(at: destination, id: bundleID)
    let newExecutable = destination.appendingPathComponent(executablePath)
    let guarded = try migrating || hasBackup || exists(oldData)
    if sameBuild && !guarded {
        try prepareInputSource(destination)
        print("已安装相同版本：\(destination.path)（无需重启输入法）")
        return
    }
    if guarded { try holdNewApp() }
    // launchd can lose the old job across the login required to discover a new input source.
    if migrating, try oldAgentLoaded(), try !exists(previousLoginEnabled) {
        try Data().write(to: previousLoginEnabled, options: .withoutOverwriting)
    }
    let oldLogin = try (migrating || hasBackup) && exists(previousLoginEnabled)

    // For in-place upgrades, switch away and stop the running server BEFORE swapping the bundle on disk
    // so clients receive a clean deactivateServer and the old Mach port is released before re-registration.
    var switchedAway = false
    do {
        if upgrading && !sameBuild {
            if selectedEither {
                try switchToKeyboard()
                switchedAway = true
            }
            try stop(destination, id: bundleID, previouslyRunning: newProcesses, includeOtherLocations: true)
        }
        if !sameBuild { try atomicMove(copy, destination, swap: upgrading) }
    } catch {
        // The old bundle is still in place; do not leave the user on the fallback keyboard.
        if switchedAway, let original = sources(bundleID).first(where: { sourceID($0) == originalID }) {
            try? select(original)
        }
        throw error
    }
    // Before macOS approves a new ID it may start the app and expose only its child mode.
    // Keep the signed bundle in place for System Settings. The startup guard prevents writes.
    do {
        try prepareInputSource(destination)
    } catch {
        if upgrading && !sameBuild && !guarded {
            try atomicMove(copy, destination, swap: true)
            try register(destination)
            try setEnabled(bundleID, newEnabled)
            if switchedAway, let original = sources(bundleID).first(where: { sourceID($0) == originalID }) {
                try? select(original)
            }
        }
        throw error
    }

    var parked = false, dataMoved = false, registeredLogin = false
    do {
        if selectedEither && !switchedAway { try switchToKeyboard() }
        if migrating {
            try setEnabled(legacyID, [])
            guard waitUntil(legacyIsInactive) else { throw failure("旧输入法仍已启用或仍是当前输入源。") }
            try atomicMove(legacy, backup, swap: false)
            parked = true
            // Launch Services can follow renames. Make the saved bundle unlaunchable until rollback.
            try atomicMove(backup.appendingPathComponent("Contents"), parkedContents, swap: false)
            try stop(legacy, id: legacyID, previouslyRunning: legacyProcesses)
            try stop(backup, id: legacyID)
        }
        try stop(destination, id: bundleID, previouslyRunning: newProcesses, includeOtherLocations: true)
        let migrationStatus = try run(migration, ["prepare"], capture: true)
        dataMoved = migrationStatus == "moved"
        guard dataMoved || migrationStatus == "unchanged" else { throw failure("无法确认数据迁移状态。") }
        if guarded { try releaseNewApp() }
        if oldLogin {
            let before = try run(newExecutable, ["--login-registration-status"], capture: true)
            registeredLogin = before.hasSuffix("notFound") || before.hasSuffix("notRegistered")
            try run(newExecutable, ["--register-login-selection"])
            try fm.removeItem(at: previousLoginEnabled)
        } else if upgrading && !sameBuild {
            try run(newExecutable, ["--refresh-login-registration"])
        }
        // Refresh TextInputMenuAgent so macOS drops cached handles to the replaced bundle, then let IMK
        // spawn AIME on demand with a clean system environment instead of forcing `open -g`.
        if upgrading || migrating { refreshTextInputMenuAgent() }
        if selectedEither {
            guard let mode = sources(bundleID).first(where: { sourceID($0) == modeID }) else {
                throw failure("找不到新版 AIME 拼音模式。")
            }
            try select(mode)
        }
        // IMK only launches the selected input method. A previously running AIME that is not selected still
        // hosts the global gestures and hotkeys, so start it in the background through LaunchServices.
        if !selectedEither, !newProcesses.isEmpty || !legacyProcesses.isEmpty, processes(at: destination, id: bundleID).isEmpty {
            do { _ = try run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", destination.path]) }
            catch { print("提示：未能在后台启动 AIME（\(error.localizedDescription)），切换到 AIME 后会自动启动。") }
        }
        print("已安装到 \(destination.path)")
        if upgrading && !sameBuild {
            print("提示：若个别升级前已打开的应用暂未接管输入，切换一次输入法或重启该应用即可；若多款应用异常，注销重登 macOS 即可彻底重置连接。")
        }
        if migrating || hasBackup { print("旧包已停用并移入 \(backup.path)。验收后运行 scripts/install.sh --remove-legacy 清理。") }
    } catch let installError {
        do {
            if guarded { try holdNewApp() }
            if expectedIDs(bundleID).contains(currentID()) { try switchToKeyboard() }
            if !newEnabled.contains(bundleID) { try setEnabled(bundleID, []) }
            try stop(destination, id: bundleID, includeOtherLocations: true)
            if registeredLogin { try run(newExecutable, ["--unregister-login-selection"]) }
            if dataMoved { try run(migration, ["rollback"]) }
            if parked { try restoreLegacyBundle(identity: identity) }
            if !sameBuild { try atomicMove(destination, copy, swap: upgrading) }
            if upgrading { try register(destination); try setEnabled(bundleID, newEnabled) }
            if migrating { try register(legacy); try setEnabled(legacyID, oldEnabled) }
            if upgrading || migrating { refreshTextInputMenuAgent() }
            if selectedEither, let original = (sources(legacyID) + sources(bundleID)).first(where: { sourceID($0) == originalID }) {
                try select(original)
            } else {
                // Unselected servers are not relaunched by IMK; bring back whichever one was running.
                if !legacyProcesses.isEmpty, processes(at: legacy, id: legacyID).isEmpty {
                    try run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", legacy.path])
                }
                if !guarded, !newProcesses.isEmpty, processes(at: destination, id: bundleID).isEmpty {
                    try run(URL(fileURLWithPath: "/usr/bin/open"), ["-g", destination.path])
                }
            }
        } catch {
            removeStage = false
            throw failure("\(installError.localizedDescription) 恢复遇到问题：\(error.localizedDescription)。暂存路径：\(stage.path)，旧包备份：\(backup.path)。")
        }
        throw installError
    }
}

func removeLegacy(identity: String) throws {
    guard try !exists(legacy) else { throw failure("旧版仍在输入法目录，请先运行 scripts/install.sh 完成迁移。") }
    guard try exists(backup) else { print("旧应用已经移除。"); return }
    try prepareStaging()
    try verify(destination, id: bundleID, identity: identity)
    guard expectedIDs(bundleID).isSubset(of: enabledIDs(bundleID)), legacyIsInactive(),
          processes(at: legacy, id: legacyID).isEmpty, processes(at: backup, id: legacyID).isEmpty,
          try !exists(oldData), try !exists(hold), try !exists(previousLoginEnabled) else {
        throw failure("请先运行 scripts/install.sh 完成 AIME 输入源、数据与登录项迁移。")
    }
    if try oldAgentLoaded() { try run(launchctl, ["bootout", legacyAgent]) }
    let contents = backup.appendingPathComponent("Contents")
    if try exists(parkedContents) { try atomicMove(parkedContents, contents, swap: false) }
    do {
        try verify(backup, id: legacyID, identity: identity)
        try fm.removeItem(at: backup)
    } catch {
        if try exists(contents) { try atomicMove(contents, parkedContents, swap: false) }
        throw error
    }
    if try fm.contentsOfDirectory(atPath: staging.path).isEmpty { try fm.removeItem(at: staging) }
    print("已移除旧输入法备份。")
}

do {
    if CommandLine.arguments.dropFirst() == ["--status"] {
        if try !exists(destination) {
            print("当前用户尚未安装 AIME。")
        } else {
            let message = registrationPending(registered: Set(sources(bundleID).map(sourceID)), enabled: enabledIDs(bundleID))
            print(message ?? "已启用输入源：\(modeID)")
        }
        exit(0)
    }
    guard CommandLine.arguments.count == 3, ["--install", "--remove-legacy"].contains(CommandLine.arguments[1]),
          CommandLine.arguments[2].range(of: "^[A-Fa-f0-9]{40}$", options: .regularExpression) != nil else {
        throw failure("请使用 scripts/install.sh 安装。")
    }
    try fm.createDirectory(at: directory, withIntermediateDirectories: true)
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw failure("无法锁定安装目录，请检查是否有另一个安装正在进行。") }
    defer { close(fd) }
    if CommandLine.arguments[1] == "--remove-legacy" { try removeLegacy(identity: CommandLine.arguments[2]) }
    else { try install(identity: CommandLine.arguments[2]) }
} catch {
    FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
    exit(1)
}
