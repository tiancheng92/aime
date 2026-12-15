import Foundation
import CryptoKit

/// Exercise the foreground path when switching before a background prewarm
/// can finish. Use the shipped read-only lexicon and synthetic personal data.
@main
enum DomainSwitch {
    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: home) }
        let store = try PinyinLexicon(url: home.appendingPathComponent("test.sqlite3"),
                                      domainDatabaseURL: root.appendingPathComponent("domain-lexicons.sqlite3"))
        let all = store.availableDomains.sorted { $0.rawValue < $1.rawValue }
        precondition(all.count >= 2)
        let first = Set(all.prefix(all.count / 2)), second = Set(all).subtracting(first)
        var times = [Double](), names = [[String]]()
        for step in 0..<42 {
            let domains = step.isMultiple(of: 2) ? first : second
            let start = DispatchTime.now().uptimeNanoseconds
            let terms = try store.domainLatinTerms(enabled: domains)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            if step < 2 {
                names.append(terms.sorted())
                print("domain group", step, "cold_ms", ms, "terms", terms.count,
                      "digest", SHA256.hash(data: Data(terms.sorted().joined(separator: "\n").utf8)))
            } else {
                precondition(terms.sorted() == names[step % 2])
                times.append(ms)
            }
        }
        precondition(names[0] != names[1])
        times.sort()
        print("switches", times.count, "p50_ms", times[19], "p95_ms", times[37])
    }
}
