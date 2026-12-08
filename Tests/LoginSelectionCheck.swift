import Carbon
import Foundation

@main
enum LoginSelectionCheck {
    static func checkUnlock() {
        let mode = "io.github.tiancheng92.inputmethod.aime.main", abc = UnlockSelection.abc, other = "com.apple.keylayout.Dvorak"
        let legacy = "local.ai-ime.inputmethod.AIPinyin.Pinyin"
        func atLock(_ source: String?) -> UnlockSelection {
            var state = UnlockSelection(modeID: mode)
            precondition(!state.observe(source: source, desktopReady: true, sourceChanged: false))
            // loginwindow's layout change may arrive before or after the lock notification.
            precondition(!state.observe(source: abc, desktopReady: false, sourceChanged: true))
            state.lock()
            precondition(!state.observe(source: abc, desktopReady: false, sourceChanged: true))
            return state
        }
        var state = atLock(mode)
        state.unlock()
        precondition(!state.observe(source: abc, desktopReady: false, sourceChanged: false) && state.awaitingDesktop)
        precondition(state.observe(source: abc, desktopReady: true, sourceChanged: false))
        precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false))
        state.unlock()
        precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false))
        // A selected mode can still have no input session in the focused host.
        state = atLock(mode)
        state.unlock()
        precondition(!state.observe(source: mode, desktopReady: true, sourceChanged: true) && state.awaitingDesktop)
        precondition(state.observe(source: mode, desktopReady: true, sourceChanged: false))
        precondition(!state.observe(source: mode, desktopReady: true, sourceChanged: false))
        for (before, after) in [(abc, abc), (other, abc), (legacy, abc), (mode, other), (mode, legacy), (abc, mode), (nil, abc)] as [(String?, String)] {
            state = atLock(before)
            state.unlock()
            precondition(!state.observe(source: after, desktopReady: true, sourceChanged: false))
        }
        for changeAfterNotification in [true, false] {
            state = atLock(mode)
            if changeAfterNotification { state.unlock() }
            precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: true))
            if !changeAfterNotification { state.unlock() }
            precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false))
        }
        state = atLock(mode)
        state.unlock()
        state.expire()
        precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false))
        let login = kCGSessionLoginDoneKey as String, console = kCGSessionOnConsoleKey as String
        let desktop = [login: true, console: true]
        let front = "com.apple.TextEdit"
        precondition(InputSourceSetup.desktopReady(session: desktop, frontmost: front, secureInput: false))
        precondition(!InputSourceSetup.desktopReady(session: desktop, frontmost: front, secureInput: true))
        precondition(!InputSourceSetup.desktopReady(session: desktop, frontmost: "com.apple.loginwindow", secureInput: false))
        precondition(!InputSourceSetup.desktopReady(session: desktop, frontmost: nil, secureInput: false))
        for session in [nil, [console: true], [login: true, console: false], [login: true, console: true, "CGSSessionScreenIsLocked": true]] {
            precondition(!InputSourceSetup.desktopReady(session: session, frontmost: front, secureInput: false))
        }
    }

    static func main() {
        checkUnlock()
        let alreadySelected = InputSourceSetup.selectAtLogin(sessionReady: { true }, isSelected: { true }, selectIfEnabled: {
            fatalError("已选中的输入源不应再次选择")
        }, wait: { fatalError("已选中后不应继续等待") })
        precondition(alreadySelected)

        var waits = 0, attempts = 0
        let readyLater = InputSourceSetup.selectAtLogin(sessionReady: { waits >= 1 }, isSelected: {
            precondition(waits >= 1)
            return waits >= 4
        }, selectIfEnabled: {
            attempts += 1
            return waits >= 2
        }, wait: { waits += 1 })
        precondition(readyLater && waits == 4 && attempts == 2)

        waits = 0
        let disabled = InputSourceSetup.selectAtLogin(sessionReady: { true }, isSelected: { false }, selectIfEnabled: {
            false
        }, wait: { waits += 1 })
        precondition(!disabled && waits == 30)

        waits = 0
        attempts = 0
        let neverConfirmed = InputSourceSetup.selectAtLogin(sessionReady: { true }, isSelected: { false }, selectIfEnabled: {
            attempts += 1
            return true
        }, wait: { waits += 1 })
        precondition(!neverConfirmed && attempts == 1 && waits == 30)
        print("登录选择与解锁恢复通过：桌面安全状态、锁前选用、手动切换、一次性恢复和超时。")
    }
}
