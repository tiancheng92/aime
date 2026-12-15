import AppKit
import Carbon

/// Only numbers enter the sample buffers. No timestamps, client identifiers,
/// spellings, context or candidate text survive a measurement.
@MainActor
enum InputPerformance {
    enum Phase: String, CaseIterable {
        case key = "IMK 同步处理", candidates = "候选查询", anchor = "首键取上下文"
        case mark = "标记拼音", layout = "候选窗同步更新", sentence = "本机整句（含排队）"
    }

    struct Samples {
        static let limit = 1_000
        private var next = 0
        private var values: [UInt64] = []
        mutating func add(_ nanoseconds: UInt64) {
            if values.count < Self.limit { values.append(nanoseconds) }
            else { values[next] = nanoseconds }
            next = (next + 1) % Self.limit
        }
        var summary: (n: Int, median: Double, p95: Double, slow: Int)? {
            guard !values.isEmpty else { return nil }
            let v = values.sorted()
            func ms(_ p: Int) -> Double { Double(v[(v.count * p - 1) / 100]) / 1e6 }
            return (v.count, ms(50), ms(95), v.filter { $0 > 16_000_000 }.count)
        }
    }

    private static var rings = [Phase: Samples]()
    private static var generation: UInt64 = 0
    private static var sentenceCancelled = 0
    private(set) static var enabled = false

    struct Stamp {
        fileprivate let generation: UInt64
        fileprivate let start: UInt64
    }

    static func start() -> Stamp? {
        guard enabled, !TemporaryPrivacyMode.enabled, !IsSecureEventInputEnabled() else { return nil }
        return Stamp(generation: generation, start: DispatchTime.now().uptimeNanoseconds)
    }

    static func end(_ stamp: Stamp?, _ phase: Phase, cancelled: Bool = false) {
        guard let stamp, enabled, stamp.generation == generation else { return }
        if cancelled { sentenceCancelled += 1; return }
        rings[phase, default: Samples()].add(DispatchTime.now().uptimeNanoseconds - stamp.start)
    }

    static func setEnabled(_ requested: Bool) {
        generation &+= 1
        rings.removeAll()
        sentenceCancelled = 0
        enabled = requested && !TemporaryPrivacyMode.enabled && !IsSecureEventInputEnabled()
        NeuralReranker.measure(enabled)
    }

    static func snapshot() -> String {
        guard enabled else { return "采样已关闭，未保留数据。可从输入法菜单开启性能采样。" }
        var lines = ["最近每项最多 1,000 次　单位为毫秒"]
        for phase in Phase.allCases {
            guard let s = rings[phase]?.summary else { continue }
            lines.append(phase.rawValue + String(format: "   %d 次   P50 %.3f   P95 %.3f   超过 16 ms %d 次",
                                                s.n, s.median, s.p95, s.slow))
        }
        let stats = NeuralReranker.measurements
        let total = stats.hits + stats.misses
        let ratio = total == 0 ? "暂无样本" : String(format: "%.1f%%", 100 * Double(stats.hits) / Double(total))
        lines += ["本次采样累计　重排缓存命中 \(ratio)（\(stats.hits)/\(total)）",
                  String(format: "编码器调用 %d 次　等待推理锁共 %.3f ms　整句取消 %d 次",
                         stats.calls, Double(stats.waitNS) / 1e6, sentenceCancelled),
                  "不含屏幕显示延迟。关闭采样或进入隐私模式即清空。"]
        return lines.joined(separator: "\n")
    }
}

/// Keep frequently used model weights loaded. Evict derived caches once
/// after inactivity, or in response to system pressure. No per-key timer.
@MainActor
final class InputCacheMaintenance {
    enum Level: Sendable {
        case idle, warning, critical

        init(_ event: DispatchSource.MemoryPressureEvent) {
            self = event.contains(.critical) ? .critical : .warning
        }
    }
    static let shared = InputCacheMaintenance()
    static let trim = Notification.Name("AIMETrimDerivedCaches")
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private var idleCheck: Timer?
    private let delay: TimeInterval = 300

    private init() {
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.release(Level(self.pressure.data))
            }
        }
        pressure.resume()
    }

    func noteActivity() {
        guard idleCheck == nil else { return }
        schedule(delay)
    }

    private func schedule(_ seconds: TimeInterval) {
        let timer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.idleCheck = nil
                let remaining = self.delay - (ProcessInfo.processInfo.systemUptime - InputController.lastInputAt)
                if remaining > 0 { self.schedule(remaining) }
                else { self.release(.idle) }
            }
        }
        timer.tolerance = min(15, seconds / 5)
        idleCheck = timer
    }

    func release(_ level: Level, service: AIService? = nil) {
        if level != .idle {
            CandidateWindow.trimStyles(critical: level == .critical)
            PinyinEngine.trimSharedCaches(critical: level == .critical)
        }
        NotificationCenter.default.post(name: Self.trim, object: level)
        Task.detached(priority: .utility) {
            (service ?? AIService.shared).trimResults()
            NeuralReranker.discardCachedScores()
            InputExpansions.trimReadings()
            await OfflineInput.shared.releaseScratch()
            if level == .critical { await OfflineInput.shared.releaseWordTable() }
        }
    }
}
