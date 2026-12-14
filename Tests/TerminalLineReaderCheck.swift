import Foundation

@main
struct TerminalLineReaderCheck {
    typealias Reader = TerminalLineReader

    static func main() {
        for prompt in ["$ ", "% ", "# ", "❯ ", "╰─❯ ", "➜  ", "dev@mac project % ",
                       "dev@linux:~/src$ ", "[root@host ~]# ", "mac:folder dev$ ",
                       "(venv) dev@mac ~ % ", "~/项目 ❯ ", "dev@host ~> ", "AIME> ", "demo$ ",
                       "~/work/api  ❯ ", "[user@host ~]$ "] {
            let raw = prompt + "git ch "
            precondition(Reader.parse(raw, cursor: nil) == .init(beforeCursor: "git ch ", afterCursor: "", exact: false), prompt)
            precondition(Reader.parse(raw + "\r\n", cursor: raw.utf16.count - 1) ==
                         .init(beforeCursor: "git ch", afterCursor: " ", exact: true))
        }
        let left = "$ git checkout 中文"
        precondition(Reader.parse("AIME> kubectl get pods --output=js", cursor: nil) ==
                     .init(beforeCursor: "kubectl get pods --output=js", afterCursor: "", exact: false))
        precondition(Reader.parse(left + " main", cursor: left.utf16.count) ==
                     .init(beforeCursor: "git checkout 中文", afterCursor: " main", exact: true))
        precondition(Reader.parse("$ abc", cursor: 1) == nil)
        precondition(Reader.parse("$ abc", cursor: 6) == nil)
        precondition(Reader.parse("$ a😀b", cursor: 4) == nil)
        for raw in ["", "$ ", "git ch", "output $ git ch", "> git ch", "$ git ch\n",
                    "$ git ch\n$ git st", "$ git \u{1B}[31m", "$ git\tch", "$ git \u{202e}ch",
                    "Password: ", "$ export PRIVATE_VALUE=test", "$ curl --header 'Authorization: test'",
                    "$ git clone https://u:p@example.invalid/a", "$ tool --api-key hidden",
                    "$ tool --password hidden", "$ echo ghp_fixture", "$ echo " + String(repeating: "a", count: 38)] {
            precondition(Reader.parse(raw, cursor: nil) == nil)
        }
        checkCommandSegments()
        checkRanges()
        print("终端提示符、光标所在命令段、可见范围限制、末行提示和敏感信息过滤通过。")
    }

    static func checkCommandSegments() {
        func exact(_ left: String, _ right: String, before: String, after: String = "") {
            let prefix = "$ " + left
            let row = prefix + right
            precondition(Reader.parse(row, cursor: prefix.utf16.count) ==
                         .init(beforeCursor: before, afterCursor: after, exact: true), row)
        }
        for op in ["|", "|&", "&&", "||", ";"] {
            exact("git ch", op + "echo ok", before: "git ch")
            exact("git ch", "eckout 中文   " + op + "sort", before: "git ch", after: "eckout 中文")
            exact("git ", "   " + op + "sort", before: "git ")
            exact("echo 😀" + op + "git ch", "eckout" + op + "ls", before: "git ch", after: "eckout")
            exact("echo ok " + op + " git ch", " 中文", before: "git ch", after: " 中文")
            if op.count == 2 {
                precondition(Reader.parse("$ git ch" + op + "sort", cursor: "$ git ch".utf16.count + 1) == nil)
            }
        }
        exact(#"echo "a&&b||c;d" | git ch"#, #" && echo 'x|y'"#, before: "git ch")
        exact(#"echo a\;b\&\&c\|\|d;git "#, #"ch || sort |& cat"#, before: "git ", after: "ch")
        for prefix in ["ls | ", "ls|", "ls |&   ", "ls|&", "ls|sort | uniq | ",
                       "ls||", "ls && ", "ls; ", "ls && echo | ", "ls; echo | ", "ls || sort && cat; ",
                       "echo 中文😀|", #"echo 'a|b' | "#, #"echo "a\"|b"| "#,
                       #"echo foo\|bar | "#, #"awk '{print $1}' | "#, #"echo foo\\|"#] {
            let raw = "~/项目 ❯ " + prefix + "git ch "
            precondition(Reader.parse(raw, cursor: nil) ==
                         .init(beforeCursor: "git ch ", afterCursor: "", exact: false), prefix)
            precondition(Reader.parse(raw + "中文\r\n", cursor: raw.utf16.count) ==
                         .init(beforeCursor: "git ch ", afterCursor: "中文", exact: true), prefix)
        }
        let raw = "$ echo 😀|bat --"
        precondition(Reader.parse(raw, cursor: raw.utf16.count) ==
                     .init(beforeCursor: "bat --", afterCursor: "", exact: true))
        precondition(Reader.parse(raw, cursor: "$ echo ".utf16.count + 1) == nil)
        precondition(Reader.parse(raw, cursor: "$ echo 😀|".utf16.count) == nil)
        precondition(Reader.parse(raw + " > out", cursor: raw.utf16.count) == nil)
        precondition(Reader.parse(raw + " --token hidden", cursor: raw.utf16.count) == nil)
        for suffix in [" && cat --password hidden", ";NAME=value", "||ghp_fixture", "|&cat --token hidden",
                       " && echo $(ls; git ch)", " || cat <(echo x | sort)", " ; cat 2>&1", " && cat \u{1B}"] {
            precondition(Reader.parse("$ git ch" + suffix, cursor: "$ git ch".utf16.count) == nil)
        }

        for command in ["|git ch", "ls|", "ls|&  ", "ls| |git ch", "ls|&&git ch", "ls # comment | git ch",
                        "ls &&", "ls || ", "ls;", "ls; ;git ch", "ls;;git ch", "ls & git ch", "ls &&& git ch",
                        "ls|||git ch", "ls || && git ch", "ls&&NAME=value;git ch", "ls;ghp_fixture||git ch",
                        "echo >out | git ch", "cat <file | git ch", "ls 2>&1 | git ch",
                        #"echo "a|git ch""#, "echo 'a|git ch'", #"echo a\|git ch"#,
                        #"echo "a|git ch"#, "echo 'a|git ch", "ls|git ch\\", "ls|git 'ch",
                        "echo $(ls | git ch)", "echo `ls` | git ch", #"echo "$(ls)" |git ch"#,
                        "echo ${x} |git ch", "ls | cat <(echo x) |git ch",
                        "tool --password hidden |git ch", "ls|NAME=value|git ch",
                        "ls|&ghp_fixture|git ch", "echo ghp_fixture|git ch"] {
            let row = "$ " + command
            precondition(Reader.parse(row, cursor: nil) == nil, command)
            precondition(Reader.parse(row, cursor: row.utf16.count) == nil, command)
        }
    }

    static func checkRanges() {
        // Count requests and verify that no previous row or scrollback is fetched.
        let prefix = 40_000, last = "$ git pu", length = prefix + last.utf16.count
        let row = NSRange(location: prefix, length: last.utf16.count)
        var reads = 0
        func read(_ range: NSRange) -> String? {
            reads += 1
            precondition(range == row)
            return last
        }
        func lineAt(_ index: Int) -> Int? { index < prefix ? 700 : 701 }
        for insertion in [701, nil] {
            let result = Reader.extract(caret: prefix + 6, insertionLine: insertion, count: length, visible: row,
                                        lineAt: lineAt, rangeForLine: { $0 == 701 ? row : nil }, text: read)
            precondition(result == .init(beforeCursor: "git ", afterCursor: "pu", exact: true))
        }
        let inferred = Reader.extract(caret: 0, insertionLine: nil, count: length,
                                      visible: NSRange(location: 0, length: length),
                                      lineAt: lineAt, rangeForLine: { _ in nil }, text: read)
        precondition(inferred == .init(beforeCursor: "git pu", afterCursor: "", exact: false))
        precondition(reads == 3)
        var lookups = [Int]()
        let direct = Reader.extract(caret: 0, insertionLine: nil, count: length,
                                    visible: NSRange(location: 0, length: length),
                                    lineAt: { lookups.append($0); return lineAt($0) },
                                    rangeForLine: { $0 == 701 ? row : nil }, text: read)
        precondition(direct == inferred && reads == 4)
        precondition(lookups == [length - 1, prefix, prefix - 1])
        // A stale range spanning multiple rows cannot expand the text read.
        let staleRow = NSRange(location: prefix - 1, length: row.length + 1)
        let fallback = Reader.extract(caret: 0, insertionLine: nil, count: length,
                                      visible: NSRange(location: 0, length: length),
                                      lineAt: lineAt, rangeForLine: { _ in staleRow }, text: read)
        precondition(fallback == inferred && reads == 5)

        func reject(_ caret: Int, _ line: Int?, _ visible: NSRange?, rowRange: NSRange? = nil,
                    lookup: (Int) -> Int? = { _ in nil }) {
            let result = Reader.extract(caret: caret, insertionLine: line, count: length, visible: visible,
                                        lineAt: lookup, rangeForLine: { _ in rowRange },
                                        text: { _ in preconditionFailure("不应查询文字") })
            precondition(result == nil)
        }
        reject(NSNotFound, nil, row)
        reject(0, 0, row, lookup: lineAt)
        reject(0, nil, nil, lookup: lineAt)
        reject(0, nil, row)
        reject(0, nil, NSRange(location: 0, length: length - 10), lookup: lineAt)
        reject(0, nil, NSRange(location: 0, length: length), lookup: { _ in 0 })
        reject(0, nil, NSRange(location: prefix + 1, length: last.utf16.count - 1), lookup: lineAt)
        reject(0, nil, row, rowRange: NSRange(location: prefix + 1, length: row.length - 1), lookup: lineAt)
        reject(prefix + 4, 701, row)
        reject(prefix - 1, 701, row, rowRange: row)
        reject(prefix + 4, 701, row, rowRange: NSRange(location: 0, length: length))
        reject(prefix + 4, 701, NSRange(location: 0, length: prefix), rowRange: row)
        let stale = Reader.extract(caret: prefix + 4, insertionLine: 701, count: length, visible: row,
                                   lineAt: lineAt, rangeForLine: { _ in row }, text: { _ in "$ git " })
        precondition(stale == nil)
    }
}
