import Foundation

#if AIME_COMPLETION_AUDIT
/// All local names and argument rows are fixtures. No live shell or directory lookup.
enum CompletionCases {
    private typealias Rules = TerminalCompletionRules
    private typealias Item = Rules.Item

    // Test-only filtering oracle. Keep the earlier grapheme and byte semantics
    // independent of the Rust filter while using the actual packaged rules.
    private static let allowed = CharacterSet.letters.union(.decimalDigits)
        .union(CharacterSet(charactersIn: "-._/:=+,"))
    private static func safe(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy(allowed.contains) && !text.contains("://")
    }

    private static func referenceItems(_ before: String, _ after: String, _ local: Rules.LocalValues) -> [Item] {
        guard let parsed = Rules.rawMatch(before, after) else { return [] }
        let tail = before.hasSuffix(" ") ? "" : String(after.prefix { $0 != " " })
        let typed = parsed.prefix.utf8.count + tail.utf8.count
        var result = [Item]()
        var seen = Set<String>()
        func include(_ value: String, _ detail: String) {
            guard value.utf8.count > typed, value.utf8.starts(with: parsed.prefix.utf8) else { return }
            if !tail.isEmpty {
                let separator = (value.hasPrefix("-") && value.hasSuffix("=") && !tail.hasSuffix("=")) ||
                    (value.hasSuffix("/") && !tail.hasSuffix("/"))
                let name = value.utf8.dropLast(separator ? 1 : 0)
                guard name.count > typed, name.suffix(tail.utf8.count).elementsEqual(tail.utf8) else { return }
            }
            if seen.insert(value).inserted { result.append(.init(value: value, detail: detail)) }
        }
        let names: [String], detail: String
        switch parsed.source {
        case .branches: names = local.branches; detail = "本地分支"
        case .scripts: names = local.scripts; detail = "项目脚本"
        case .directories: names = local.directories; detail = "目录"
        case .paths: names = local.paths; detail = "本地路径"
        case nil: names = []; detail = ""
        }
        for name in names {
            guard !name.isEmpty, name.utf8.count <= 255, safe(name), !name.contains("="),
                  parsed.allowDash || !name.hasPrefix("-") else { continue }
            include(parsed.source == .directories && !name.hasSuffix("/") ? name + "/" : name, detail)
            if result.count == 64 { break }
        }
        for item in parsed.rows { include(item.value, item.detail) }
        return result
    }

    private static func referenceSuffix(_ item: Item, _ before: String, _ after: String,
                                        _ local: Rules.LocalValues) -> String? {
        guard after.isEmpty || (!before.isEmpty && !before.hasSuffix(" ") && safe(after)),
              let parsed = Rules.rawMatch(before, after),
              referenceItems(before, after, local).contains(item) else { return nil }
        let suffix = String(decoding: item.value.utf8.dropFirst(parsed.prefix.utf8.count), as: UTF8.self)
        return suffix.isEmpty ? nil : suffix
    }

    // M11 filtered the option page before merging, but looked up the selected
    // row in the original, unfiltered ARGS array when accepting it.
    private static func swiftMerge(_ catalog: [Item], _ arguments: [Item], _ optionsOnly: Bool) -> [Item] {
        func key(_ value: String) -> String {
            value.hasPrefix("--") && value.hasSuffix("=") ? String(value.dropLast()) : value
        }
        var seen = Set(catalog.map { key($0.value) })
        return catalog + arguments.filter {
            (!optionsOnly || $0.value.hasPrefix("-")) && seen.insert(key($0.value)).inserted
        }
    }

    // Swift equality alone would miss a change to the retained Unicode spelling.
    private static func identical(_ a: [Item], _ b: [Item]) -> Bool {
        a.elementsEqual(b) {
            $0.value.utf8.elementsEqual($1.value.utf8) && $0.detail.utf8.elementsEqual($1.detail.utf8)
        }
    }

    @discardableResult
    static func verify() -> Int {
        var count = 0
        func checkMenu(_ catalog: [Item], _ arguments: [Item]) {
            for optionsOnly in [false, true] {
                count += 1
                let expected = swiftMerge(catalog, arguments, optionsOnly)
                let menu = Rules.merged(catalog, with: arguments, optionsOnly: optionsOnly)
                precondition(identical(menu.items, expected), "Merge mismatch \(count)")
                precondition(menu.argumentPosition(at: -1, in: arguments) == nil)
                precondition(menu.argumentPosition(at: expected.count, in: arguments) == nil)
                for (i, item) in expected.enumerated() {
                    let original = arguments.firstIndex(of: item).map { $0 + 1 }
                    precondition(menu.argumentPosition(at: i, in: arguments) == original,
                                 "ARGS position mismatch \(count) row \(i)")
                }
            }
        }
        func rows(_ names: [String], _ detail: String) -> [Item] {
            names.enumerated().map { Item(value: $0.element, detail: detail + String($0.offset)) }
        }
        var catalog = rows(["--flag=", "-f", "--other", "--flag", "plain"], "目录")
        catalog += rows((0..<60).map { "--opt-\($0)=" }, "选项")
        var arguments = rows(["plain", "--flag", "-f=", "--other=", "--new=", "--new", "-f", "--flag==",
                              "--", "--=", "-", "-=", "plain=", "path/", "path", "--other"], "动态")
        arguments[6] = catalog[1]
        arguments.append(arguments[4])
        arguments += rows((0..<46).map { "--opt-\(($0 * 31) % 73)" }, "参数")
        arguments += rows(["--last", "--overflow"], "边界")
        for n in [0, 1, 7, 8, 31, 32, 33, 64] {
            for m in [0, 1, 4, 5, 7, 8, 31, 32, 33, 63, 64, 65] {
                checkMenu(Array(catalog.prefix(n)), Array(arguments.prefix(m)))
            }
        }
        let unicode = rows(["cafe\u{301}", "café", "--é=", "--e\u{301}", "中文目录/", "目录", "🐈",
                            "--中文=", "--中文", "Ａ", "A", "K", "K", "-\u{301}x"], "拼写")
        checkMenu([], unicode)
        checkMenu([unicode[1], unicode[3]], unicode.reversed())
        checkMenu(rows(["K", "--é="], "静态"), unicode + unicode)

        func check(_ before: String, _ after: String = "", _ local: Rules.LocalValues = .init()) {
            count += 1
            let expected = referenceItems(before, after, local)
            let request = Rules.Request(beforeCursor: before, afterCursor: after, offerPaths: true)
            let items = request.suggestions(local: local)
            precondition(identical(items, expected), "Suggestions mismatch \(count): \(before) | \(after)")
            // Exercise the production menu with original (unfiltered) ZLE
            // positions. Match both a catalog row and a Unicode alias.
            let dynamic = [Item(value: "nonflag", detail: "动态"),
                           Item(value: "--external", detail: "选项"),
                           Item(value: "--external=", detail: "重复"),
                           Item(value: "cafe\u{301}", detail: "别名"),
                           Item(value: "café", detail: "同名")] + Array(expected.prefix(2))
            for optionsOnly in [false, true] {
                let menu = request.menu(local: local, arguments: dynamic, optionsOnly: optionsOnly)
                let reference = swiftMerge(expected, dynamic, optionsOnly)
                precondition(identical(menu.items, reference), "Packed menu mismatch \(count)")
                for start in stride(from: 0, to: menu.count, by: 7) {
                    let range = start..<min(start + 7, menu.count)
                    precondition(identical(menu.page(range), Array(reference[range])))
                }
                for i in [0, 6, 7, expected.count - 1, expected.count, menu.count - 1] where menu.indices.contains(i) {
                    precondition(menu.argumentPosition(at: i, in: dynamic) == dynamic.firstIndex(of: reference[i]).map { $0 + 1 })
                }
            }
            func suffix(_ item: Item) {
                let reference = referenceSuffix(item, before, after, local)
                let actual = Rules.suffix(for: item, beforeCursor: before, afterCursor: after, local: local)
                precondition(reference?.utf8.map { $0 } == actual?.utf8.map { $0 },
                             "Suffix mismatch \(count): \(before) | \(after), \(item.value)")
            }
            if let first = expected.first {
                suffix(first)
                if expected.count > 1 { suffix(expected.last!) }
                suffix(Item(value: first.value, detail: first.detail + "!"))
            } else {
                suffix(Item(value: "switch", detail: "伪造"))
            }
        }
        let invalid = ["", "a b", "bad;word", "a|b", "a=b", "a\tb", "a\nb", "a\0b", "$HOME", "x://y"]
        let lengths = [254, 255, 256].map { String(repeating: "a", count: $0 - 3) + "界" }
        let local = Rules.LocalValues(
            branches: invalid + ["main", "feature/one", "-feature", "feature/one", "feature/two"],
            scripts: ["build", "build:web", "build:web", "test:unit"],
            directories: invalid + ["中文目录", "中文目录/", "文档/", "cafe\u{301}", "café"] + lengths,
            paths: invalid + ["-README", "src/文件.swift", "src/目录/", "café", "cafe\u{301}"] + lengths)
        for (before, after) in [
            ("git ", ""), ("git sw", "ch"), ("git sw", "itch"), ("git sw", "ch main"),
            ("git sw", "|cat"), ("git switch --d", "ch"), ("git switch ", ""), ("git switch fe", "ture/one"),
            ("bat -", ""), ("bat --lan", "ge"), ("bat --lan", "ge="), ("bat --lan", "guage="),
            ("kubectl get pods --ou", "ut"), ("kubectl get pods --output=js", "n"),
            ("git diff --color=a", ""), ("git status -s --s", ""), ("yarn run bu", ":web"),
            ("cd ", ""), ("cd 中", "录"), ("cd 中", "录/"), ("cd 中", "文目录"), ("cd ca", ""),
            ("git add ", ""), ("git add -- ", ""), ("git add -- src/", ".swift"),
            ("git add -- src/", "录"), ("git add -- ca", ""), ("git add -- a", "界"),
            ("mpv -", ""), ("mpv --", "z"), ("aime-unknown -", "")
        ] { check(before, after, local) }
        for n in [31, 32, 33, 63, 64, 65, 128] {
            let paths = (0..<n).map { "目录/文件-\($0).txt" }
            let values = Rules.LocalValues(paths: invalid + [paths[0]] + paths)
            check("git add -- 目录/", ".txt", values)
            let visible = referenceItems("git add -- 目录/", ".txt", values)
            precondition(visible.map(\.value) == Array(paths.prefix(64)))
        }
        #if AIME_COMPLETION_BENCH
        let roots = Rules.supportedCommands.sorted()
        precondition(roots.count >= 1_052)
        for root in roots {
            check(root + " ")
            check(root + " -")
        }
        #endif
        return count
    }
}
#endif
