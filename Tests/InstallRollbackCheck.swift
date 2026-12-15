// cat scripts/install.swift Tests/InstallRollbackCheck.swift | xcrun swift -D AIME_INSTALL_CHECK -
// All system operations are replaced at compile time. No files, apps or input sources are touched.
enum Fault { case stop, move, prepare, activate, rollback, register, disable, select, noIMKLaunch, restart }
let destination = URL(fileURLWithPath: "/mock/AIME.app")
let staged = URL(fileURLWithPath: "/mock/stage/AIME.app")
let keyboard = "mock.keyboard"
var faults = Set<Fault>()
var current = keyboard
var enabled = expectedIDs
var running = true
var newBundle = false
var launches = 0
var repairs = 0
var selectable = true
var locked = false
func sessionLocked() -> Bool { locked }

func verify(_ app: URL, id: String, identity: String) throws {
    precondition(app == destination && id == bundleID)
    if identity != "valid" { throw failure("signature failed") }
}
func sourceReady() -> Bool { expectedIDs.isSubset(of: enabled) && selectable }

func currentID() -> String { current }
func waitUntil(_ done: () -> Bool) -> Bool { done() }
func enabledIDs(_ id: String) -> Set<String> { enabled }
func setEnabled(_ id: String, _ ids: Set<String>) throws {
    if ids.isEmpty && faults.contains(.disable) { throw failure("disable failed") }
    enabled = ids
}
func processes(at app: URL, id: String) -> [Int] { running ? [1] : [] }
func sources(_ id: String) -> [String] { [bundleID, modeID] }
func sourceID(_ source: String) -> String { source }
func switchToKeyboard() throws { current = keyboard }
func refreshTextInputMenuAgent() {}
func select(_ id: String) throws {
    if faults.contains(.select) { throw failure("select failed") }
    current = id
    running = expectedIDs.contains(id) && !faults.contains(.noIMKLaunch)
}
func reselect(_ id: String) throws {
    if current != id { try select(id) }
}
func stop(_ app: URL, id: String, previouslyRunning: [Int] = [], includeOtherLocations: Bool) throws {
    running = false
    if faults.contains(.stop) { throw failure("stop failed") }
}
func atomicMove(_ from: URL, _ to: URL, swap: Bool) throws {
    precondition(!running)
    if faults.contains(newBundle ? .rollback : .move) { throw failure("move failed") }
    newBundle.toggle()
}
func prepareInputSource(_ app: URL, retry: String = "scripts/install.sh") throws {
    if retry == "scripts/install.sh --repair-source" {
        precondition(app == destination)
        repairs += 1
    }
    enabled = expectedIDs
    if faults.contains(.prepare) { throw failure("prepare failed") }
}
func register(_ app: URL) throws {
    precondition(!newBundle)
    if faults.contains(.register) { throw failure("register failed") }
}
func run(_ executable: URL, _ arguments: [String]) throws {
    if arguments == ["--refresh-login-registration"] {
        if faults.contains(.activate) { throw failure("activate failed") }
        return
    }
    precondition(executable.path == "/usr/bin/open" && arguments == ["-g", destination.path] && !newBundle)
    launches += 1
    if faults.contains(.restart) { throw failure("restart failed") }
    running = true
}

@discardableResult
func simulate(_ failures: Set<Fault>, selected: Bool = false, active: Bool = true, wasEnabled: Bool = true,
              upgrading: Bool = true, keepStage: Bool = false) -> String {
    faults = failures
    current = selected ? modeID : keyboard
    enabled = wasEnabled && upgrading ? expectedIDs : []
    running = active
    launches = 0
    newBundle = false
    var removeStage = true
    do {
        try installStaged(staged, upgrading: upgrading, removeStage: &removeStage)
        preconditionFailure("模拟故障应返回安装错误")
    } catch {
        precondition(removeStage != keepStage)
        return error.localizedDescription
    }
}

for fault in [Fault.stop, .move, .prepare, .activate] {
    simulate([fault])
    precondition(!newBundle && enabled == expectedIDs && current == keyboard && running && launches == 1)
    simulate([fault], selected: true)
    precondition(!newBundle && enabled == expectedIDs && current == modeID && running && launches == 0)
    simulate([fault], active: false)
    precondition(!newBundle && !running && launches == 0)
}
let registration = simulate([.prepare, .register], keepStage: true)
precondition(registration.contains("prepare failed") && registration.contains("register failed") && running)
simulate([.prepare], wasEnabled: false)
precondition(!newBundle && enabled.isEmpty && running && launches == 1)
let disable = simulate([.prepare, .disable], wasEnabled: false, keepStage: true)
precondition(!newBundle && disable.contains("disable failed") && running && launches == 1)
simulate([.prepare, .select], selected: true, keepStage: true)
precondition(running && launches == 1 && current == keyboard)
simulate([.prepare, .noIMKLaunch], selected: true)
precondition(running && launches == 1 && current == modeID)
let restart = simulate([.move, .restart], keepStage: true)
precondition(restart.contains("move failed") && restart.contains("restart failed") && !running)
simulate([.prepare, .rollback], keepStage: true)
precondition(newBundle && launches == 0)
simulate([.prepare], active: false, upgrading: false)
precondition(newBundle && launches == 0)
print("安装回滚通过：进程、输入源、恢复失败与首次安装待批准。")

faults = []
enabled = []
current = keyboard
running = true
newBundle = false
do {
    try repairInputSource(identity: "invalid")
    preconditionFailure("签名不匹配时应停止修复")
} catch { precondition(error.localizedDescription == "signature failed") }
precondition(repairs == 0 && enabled.isEmpty)
locked = true
do {
    try repairInputSource(identity: "valid")
    preconditionFailure("锁屏时缺少第三方输入源不应触发重新注册")
} catch { precondition(error.localizedDescription == lockedSourceMessage) }
precondition(repairs == 0 && enabled.isEmpty && current == keyboard && running)
locked = false
try repairInputSource(identity: "valid")
precondition(repairs == 1 && enabled == expectedIDs && current == keyboard && running && !newBundle)
current = modeID
try repairInputSource(identity: "valid")
precondition(repairs == 1 && current == modeID)
selectable = false
do {
    try repairInputSource(identity: "valid")
    preconditionFailure("主模式无法选择时不应报告成功")
} catch { precondition(error.localizedDescription.contains("仍无法选择")) }
precondition(repairs == 2 && current == modeID && running && !newBundle)
print("输入源修复通过，覆盖签名检查、重新启用、重复执行和不可选状态。")
