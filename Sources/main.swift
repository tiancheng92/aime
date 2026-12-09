import AppKit
import InputMethodKit
import ServiceManagement

if CommandLine.arguments.dropFirst().first == "--mcp" {
    var dbURL = PinyinLexicon.settingsURL
    var domainURL = PinyinLexicon.bundledDomains
    let args = Array(CommandLine.arguments.dropFirst(2))
    var i = 0
    while i < args.count {
        if args[i] == "--db", i + 1 < args.count {
            dbURL = URL(fileURLWithPath: args[i + 1])
            i += 2
        } else if args[i] == "--domains", i + 1 < args.count {
            domainURL = URL(fileURLWithPath: args[i + 1])
            i += 2
        } else {
            i += 1
        }
    }
    let server = MCPServer(databaseURL: dbURL, domainDatabaseURL: domainURL)
    exit(server.runStdio())
}

func loginStatusName(_ status: SMAppService.Status) -> String {
    switch status {
    case .notRegistered: return "notRegistered"
    case .enabled: return "enabled"
    case .requiresApproval: return "requiresApproval"
    case .notFound: return "notFound"
    @unknown default: return "unknown(\(status.rawValue))"
    }
}

let loginActions = ["--login-registration-status", "--refresh-login-registration",
                    "--register-login-selection", "--unregister-login-selection"]
if let action = CommandLine.arguments.dropFirst().first, CommandLine.arguments.count == 2, loginActions.contains(action) {
    Task { @MainActor in
        guard let plist = AppRulesPane.loginAgentPlist(in: .main) else {
            fputs("此应用包中未找到 AIME 登录项。\n", stderr)
            exit(EXIT_FAILURE)
        }
        let service = SMAppService.agent(plistName: plist.lastPathComponent)
        let status = service.status
        print("登录项状态：\(loginStatusName(status))")
        if action == "--login-registration-status" || (action == "--refresh-login-registration" && status != .enabled) {
            exit(EXIT_SUCCESS)
        }
        do {
            if action == "--refresh-login-registration" || action == "--unregister-login-selection" {
                if status == .enabled || status == .requiresApproval {
                    // Wait for launchd to finish with the previous executable before registering again.
                    try await service.unregister()
                }
            }
            let unregistered = service.status == .notRegistered || service.status == .notFound
            if action != "--unregister-login-selection", unregistered {
                try service.register()
            }
            let final = service.status
            print("操作后登录项状态：\(loginStatusName(final))")
            if final == .requiresApproval { print("请在「系统设置 → 通用 → 登录项与扩展」中批准 AIME。") }
            if action == "--unregister-login-selection" {
                exit(final == .notRegistered || final == .notFound ? EXIT_SUCCESS : EXIT_FAILURE)
            }
            exit(final == .enabled || (action == "--register-login-selection" && final == .requiresApproval) ? EXIT_SUCCESS : EXIT_FAILURE)
        } catch {
            let error = error as NSError
            fputs("处理登录项失败（\(error.domain) \(error.code)）：\(error.localizedDescription)。当前状态：\(loginStatusName(service.status))。请在「按应用设置」中检查登录项。\n", stderr)
            exit(EXIT_FAILURE)
        }
    }
    dispatchMain()
}

private let trialOnly = CommandLine.arguments.contains("--trial")

// The installer creates hold before moving the old directory and keeps it through handover or rollback.
private let supportDirectory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
for (path, message) in [("AI Pinyin", "检测到旧版 AI 拼音的数据目录。"),
                        (".AIME-Migration/hold", "AIME 的安装迁移尚未完成。")] {
    var info = stat()
    let found = lstat(supportDirectory.appendingPathComponent(path).path, &info) == 0
    if !found && errno == ENOENT { continue }
    let reason = found ? message : "无法检查旧版数据的迁移状态。"
    let instruction = "请在项目目录运行 scripts/install.sh 完成迁移。若安装脚本正在运行，请等待它结束。"
    fputs(reason + instruction + "\n", stderr)
    if trialOnly || CommandLine.arguments.contains("--show-trial") {
        let alert = NSAlert()
        alert.messageText = reason
        alert.informativeText = instruction
        alert.runModal()
    }
    exit(EXIT_FAILURE)
}

if CommandLine.arguments.dropFirst() == ["--select-at-login"] {
    exit(InputSourceSetup.selectAtLogin() ? EXIT_SUCCESS : EXIT_FAILURE)
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var unlockMonitor: UnlockInputSourceMonitor?
    private var termination: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !trialOnly {
            _ = AppInputModeSession.shared
            signal(SIGTERM, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            termination = source
            unlockMonitor = UnlockInputSourceMonitor(lastInputAt: { InputController.lastInputAt })
        }
        if trialOnly || CommandLine.arguments.contains("--show-trial") { TrialWindow.shared.show() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if !trialOnly { CapsLockMapping.shared.update(enabled: false) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        TrialWindow.shared.show()
        return true
    }
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
application.setActivationPolicy(.accessory)
if trialOnly {
    application.run()
} else {
    guard let identifier = Bundle.main.bundleIdentifier,
          let connection = Bundle.main.object(forInfoDictionaryKey: "InputMethodConnectionName") as? String,
          let server = IMKServer(name: connection, bundleIdentifier: identifier) else {
        fputs("无法启动 AIME 输入服务。\n", stderr)
        exit(1)
    }
    withExtendedLifetime(server) { application.run() }
}
