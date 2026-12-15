import Foundation

/// Query the catalog only. Shell syntax and paths are inert input strings.
enum TerminalCases {
    @discardableResult
    static func verify() -> Int {
        typealias Rules = TerminalCompletionRules
        var count = 0
        func check(_ left: String, _ right: String = "", _ fallback: String? = nil) {
            count += 1
            let parsed = Rules.rawMatch(left, right)
            let req = Rules.Request(beforeCursor: left, afterCursor: right, offerPaths: true, fallback: fallback)
            let rows = req.suggestions(local: .init())
            precondition(req.source == parsed?.source)
            if right.isEmpty {
                precondition(req.pathKind == Rules.shellPathKind(beforeCursor: left, fallback: fallback))
            }
            guard let parsed else {
                precondition(rows.isEmpty && req.pathKind == (left.isEmpty ? fallback : nil))
                return
            }
            precondition(left.utf8.suffix(parsed.prefix.utf8.count).elementsEqual(parsed.prefix.utf8))
            precondition(Set(rows.map(\.value)).count == rows.count)
            if right.isEmpty {
                var seen = Set<String>()
                let expected = parsed.rows.filter {
                    $0.value.utf8.count > parsed.prefix.utf8.count &&
                        $0.value.utf8.starts(with: parsed.prefix.utf8) && seen.insert($0.value).inserted
                }
                precondition(rows == expected, "Order or description changed at \(left)")
            }
        }
        precondition(Rules.rawMatch("cd 中文", "")?.source == .directories)
        precondition(Rules.rawMatch("git add -- 目录/", "件")?.allowDash == true)
        precondition(Rules.rawMatch("git switch 功", "分支")?.prefix == "功")
        for bad in ["cat 文件|排序", "cat 目录;", "git 🐈", "git diff --color=\u{301} ", "cat \u{301}"] {
            precondition(Rules.rawMatch(bad, "") == nil, bad)
        }
        let roots = Rules.supportedCommands.sorted()
        precondition(roots.count >= 1052)
        for name in roots {
            check(name + " ")
            check(name + " -")
            #if AIME_TERMINAL_BENCH
            check(name + " --")
            check(name + " --he", "lp")
            check(name + " ./src/", "/main", "files")
            check(name + " --unknown-option ", "", "directories")
            #endif
        }
        for line in [
            "git stash pu", "git switch ", "go mod ti", "go test -cov", "xcodebuild -sch", "aws ec",
            "kubectl apply --dry-run=", "kubectl -n test rollout status --", "kubectl patch --type=st",
            "cargo build --color=", "cargo build --offline --", "brew info --cask --", "brew info --formula --",
            "docker compose up --de", "docker compose up -- --", "docker run --name=", "docker build --progress=p",
            "python3 -", "pip3 in", "eza --icons -lA --sort=si", "eza -lA --", "eza -ls --", "eza --sort==",
            "curl --request G", "curl -X PO", "curl --request=GET --", "rg --color=a", "rg --color=auto --",
            "", " ", "\t", "git", " git  ", "git\tstash\tp", "git \n", "git\r\nst", "git\u{a0}st",
            "GIT st", "unknown --", "git | rg --", "git && rg -", "git ; rg --", "git > x", "git # comment",
            "rg 'abc' --", "rg \"abc", "rg a\\ b ", "rg $VAR ", "rg $(value) --", "rg \0foo",
            "curl https://example.org --", "ssh someone@", "中文 --", "git 👩‍💻 ", "rg e\u{301} "
        ] {
            check(line)
            #if AIME_TERMINAL_BENCH
            for i in line.indices { check(String(line[..<i]), String(line[i...])) }
            #endif
        }
        for right in ["ash", " --cask", " -lA", " | rg", "\n", "中文", "  "] {
            check("git st", right)
            check("brew info --", right)
        }
        for line in ["bat ", "bat ./src/ma", "bat -n ../", "bat --paging=never file ", "bat --theme ",
                     "bat --color=", "bat --unknown ", "cat ", "cat /", "cat ../文档/", "cat -", "ls ",
                     "cd ", "unknown ./", "git switch ", "ssh ", "yarn run ", "git | cat "] {
            for fallback in [nil, "files", "directories"] { check(line, "", fallback) }
        }
        for n in [2047, 2048, 2049] {
            check("cat " + String(repeating: "a", count: n - 7) + "界")
            check("git ", String(repeating: "a", count: n))
        }
        for n in [95, 96, 97] {
            check("cat " + String(repeating: "x ", count: n - 1))
            check("cat ", String(repeating: " x", count: n - 1))
        }
        return count
    }
}
