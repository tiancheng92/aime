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

        // Secure input can last much longer than the previous three-second window.
        state = atLock(mode)
        precondition(state.unlock(at: 10))
        precondition(state.recoveryStatus == "等待桌面就绪")
        precondition(!state.unlock(at: 12) && state.retryDelay(at: 10.1) == 0.1)
        precondition(!state.observe(source: abc, desktopReady: false, sourceChanged: true))
        precondition(state.canContinue(at: 55, lastInputAt: 9) && state.retryDelay(at: 55) == 0.5)
        precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false, targetReady: false))
        precondition(state.awaitingDesktop, "输入源暂不可选时应保留恢复机会")
        precondition(state.observe(source: abc, desktopReady: true, sourceChanged: false))
        let first = state.requestID
        precondition(state.recoveryStatus.contains("正在恢复"))
        precondition(!state.unlock(at: 60) && state.isCurrent(first))
        precondition(!state.canContinue(at: 10 + UnlockSelection.maxWait, lastInputAt: 9))
        precondition(!state.canContinue(at: 56, lastInputAt: 55), "AIME 已收到输入后不能再次选择")
        state.complete(first, restored: false)
        precondition(state.awaitingDesktop && state.retryDelay(at: 56) == 0.25)
        precondition(state.observe(source: abc, desktopReady: true, sourceChanged: false))
        let second = state.requestID
        state.complete(first, restored: true)
        precondition(state.isCurrent(second), "过期回调不能结束新的请求")
        state.complete(second, restored: true)
        precondition(state.recoveryStatus == "已恢复 AIME")
        precondition(!state.restoring && !state.observe(source: mode, desktopReady: true, sourceChanged: false))

        // A successful recovery is the remembered choice for the next lock.
        state.lock()
        state.unlock()
        for _ in 0..<3 {
            precondition(state.observe(source: mode, desktopReady: true, sourceChanged: false))
            precondition(!state.observe(source: mode, desktopReady: true, sourceChanged: false))
            state.complete(state.requestID, restored: false)
        }
        precondition(!state.restoring, "当前应用拒绝恢复时不得持续重试")
        precondition(state.recoveryStatus.contains("未能恢复"))

        state = atLock(mode)
        state.unlock()
        precondition(!state.observe(source: other, desktopReady: false, sourceChanged: true))
        precondition(!state.observe(source: abc, desktopReady: false, sourceChanged: true))
        precondition(!state.observe(source: abc, desktopReady: true, sourceChanged: false),
                     "安全输入期间手动切到其他输入源再回 ABC，应保留用户选择")
        for manual in [abc, other] {
            state = atLock(mode)
            state.unlock()
            precondition(state.observe(source: abc, desktopReady: true, sourceChanged: false))
            let pending = state.requestID
            precondition(!state.observe(source: manual, desktopReady: true, sourceChanged: true))
            state.complete(pending, restored: false)
            precondition(!state.restoring, "手动切换后不能由上一个异步请求重试")
        }
        state = atLock(mode)
        state.unlock()
        precondition(state.observe(source: abc, desktopReady: true, sourceChanged: false))
        let stale = state.requestID
        state.lock()
        state.complete(stale, restored: true)
        precondition(!state.unlock() && !state.restoring, "再次锁屏后应丢弃旧请求")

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
        print("登录选择与解锁恢复通过，覆盖安全输入延迟、手动切换、有限重试、超时和过期回调。")
    }
}
