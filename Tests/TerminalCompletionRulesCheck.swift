import Foundation

@main
struct TerminalCompletionRulesCheck {
    typealias Rules = TerminalCompletionRules

    static func main() {
        precondition(Rules.native && Rules.completionNative, "The compiled terminal catalog and Rust core are required")
        #if AIME_COMPLETION_AUDIT
        let cases = CompletionCases.verify()
        print("CompletionCases verified \(cases) cases")
        #endif
        let flags = Rules.optionPage(beforeCursor: "bat ")
        let extra = Rules.Item(value: "--runtime", detail: "Available in this shell")
        precondition(flags.contains(.init(value: "--language=", detail: "指定语法高亮语言")))
        precondition(Rules.merging(flags, with: [
            .init(value: "--language", detail: "language"), .init(value: "-l", detail: "language"),
            extra, extra
        ]) == flags + [extra])
        precondition(Rules.merging([], with: [extra]) == [extra])
        let local = Rules.LocalValues(branches: ["main", "feature/one", "feature/two", "feature/one"],
                                      scripts: ["build", "build:web", "start"],
                                      directories: ["docs", "中文目录/", "bad;word"],
                                      paths: ["file.txt", "docs/", "-README", "bad\nname", "a|b"])
        func values(_ text: String, _ after: String = "", local: Rules.LocalValues = .init()) -> [String] {
            let items = Rules.suggestions(beforeCursor: text, afterCursor: after, local: local)
            precondition(items.allSatisfy { !$0.detail.isEmpty && !$0.value.isEmpty })
            precondition(Set(items.map(\.value)).count == items.count)
            return items.map(\.value)
        }
        func source(_ line: String) -> Rules.Source? {
            Rules.localSource(beforeCursor: line, afterCursor: "")
        }

        // Reuse an OPEN parse after ARGS or a local lookup. A path fallback
        // must not turn a branch name, flag value or unsafe word into a file.
        func request(_ before: String, _ after: String = "") -> Rules.Request {
            Rules.Request(beforeCursor: before, afterCursor: after, offerPaths: true, fallback: "files")
        }
        let branchRequest = request("git switch fe", "ture/one")
        precondition(branchRequest.pathKind == nil && branchRequest.source == .branches)
        precondition(branchRequest.suggestions(local: .init()).isEmpty)
        precondition(branchRequest.suggestions(local: local).map(\.value) == ["feature/one"])
        precondition(request("cd 中", "录").pathKind == "directories")
        precondition(request("  bat file").pathKind == "files")
        precondition(request("bat --color=").pathKind == nil)
        precondition(request("bat f", "|cat").pathKind == nil)
        precondition(request("").pathKind == "files")
        precondition(Rules.Request(beforeCursor: "cd ", afterCursor: "").pathKind == nil)

        precondition(values("git").isEmpty && values("git ").contains("switch"))
        precondition(values("git sw") == ["switch"])
        precondition(values("git sw", "ch") == ["switch"])
        precondition(values("git sw", "ch main") == ["switch"])
        for tail in ["itch", "witch", "xyz"] {
            precondition(values("git sw", tail).isEmpty)
        }
        precondition(values("git switch --d", "ch") == ["--detach"])
        precondition(values("kubectl get po") == ["pods"])
        precondition(values("kubectl --context dev get pods --out") == ["--output="])
        precondition(values("kubectl get pods --ou", "ut") == ["--output="])
        precondition(values("kubectl get pods --ou", "ut=") == ["--output="])
        precondition(values("kubectl get pods --").contains("--watch"))
        precondition(values("kubectl get pods --watch --w").isEmpty)
        precondition(!values("kubectl get pods -n dev --").contains("--all-namespaces"))
        precondition(!values("kubectl get pods --", " -A").contains("--namespace="))
        precondition(!values("kubectl get pods --output=yaml --").contains("--output="))
        precondition(values("kubectl get pods -o ").contains("wide"))
        precondition(values("kubectl get pods -n de").isEmpty)
        precondition(values("kubectl get pods -n dev ").contains("--output="))
        precondition(values("kubectl describe services --show") == ["--show-events"])
        precondition(values("kubectl logs app --f") == ["--follow"])
        let line = "kubectl get pods --output=js"
        let formats = values(line)
        precondition(formats.starts(with: ["json", "jsonpath"]))
        precondition(formats == values("kubectl get pods -o js", " -n dev"))
        precondition(values(line, "n -n dev") == ["json", "jsonpath-as-json"])
        precondition(values(line, "on -n dev") == ["jsonpath-as-json"])
        let json = Rules.suggestions(beforeCursor: line, afterCursor: "")[0]
        precondition(Rules.suffix(for: json, beforeCursor: line, afterCursor: "") == "on")
        precondition(Rules.suffix(for: json, beforeCursor: line, afterCursor: " -n dev") == nil)
        precondition(Rules.suffix(for: json, beforeCursor: line + "x", afterCursor: "") == nil)
        precondition(Rules.suffix(for: json, beforeCursor: "git sw", afterCursor: "") == nil)
        let forged = Rules.Item(value: "json\r", detail: json.detail)
        precondition(Rules.suffix(for: forged, beforeCursor: line, afterCursor: "") == nil)

        precondition(values("docker logs --tail ") == ["all"])
        precondition(values("docker container logs --tail=a") == ["all"])
        precondition(values("docker logs --tail 100 --").contains("--follow"))
        precondition(values("git status -s --s").isEmpty)
        precondition(values("git diff --color=a") == ["auto", "always"])
        precondition(values("yarn ru") == ["run"])
        precondition(values("tail -").contains("-n"))
        precondition(values("grep --line") == ["--line-number"])
        for request in ["cd ", "ls ", "git add ", "git checkout ", "git switch ", "yarn run "] {
            precondition(values(request).isEmpty, "Native positional completion: " + request)
        }
        precondition(values("git switch --").contains("--detach"))
        precondition(values("git switch ", local: local) == ["main", "feature/one", "feature/two"])
        precondition(values("git switch fe").isEmpty)
        precondition(source("git switch fe") == .branches && source("git switch -c ") == nil)
        precondition(source("git switch -c fix ") == .branches)
        precondition(source("git -C other switch ") == nil)
        precondition(source("git switch main ") == nil)
        precondition(source("yarn run bu") == .scripts && source("yarn run build ") == nil)
        precondition(source("cd ") == .directories && source("ls -- ") == .paths)
        precondition(source("git add -- ") == .paths && source("git add --") == nil)
        precondition(values("git switch fe", "ture/one -q", local: local) == ["feature/one"])
        precondition(values("yarn run bu", ":web", local: local) == ["build:web"])
        precondition(values("git switch -c ", local: local).isEmpty)
        precondition(!values("git switch --detach --", local: local).contains("--create="))
        precondition(values("yarn run bu", local: local) == ["build", "build:web"])
        precondition(values("cd 中", local: local) == ["中文目录/"])
        precondition(values("cd 中", "录", local: local) == ["中文目录/"])
        precondition(values("cd do", local: local) == ["docs/"])
        precondition(values("git add -- ", local: local) == ["file.txt", "docs/", "-README"])
        let branch = Rules.suggestions(beforeCursor: "git switch fe", afterCursor: "", local: local)[0]
        precondition(Rules.suffix(for: branch, beforeCursor: "git switch fe", afterCursor: "", local: local) == "ature/one")
        precondition(Rules.suffix(for: branch, beforeCursor: "git switch fe", afterCursor: "") == nil)

        for input in [
            "", "   ", "unknown --", "git unknown --", "git -x switch ", "FOO=1 git sw",
            "git sw; ls ", "git status | ls ", "git status\nls ", "git switch $(date) ",
            "cd $HOME/", "kubectl get pods --token=demo --", "kubectl get --password demo --",
            "kubectl get pods -- --", "git switch 'bad", "git fetch https://example.invalid --",
            "yarn run \u{1b}", String(repeating: " ", count: 4096) + "git sw"
        ] {
            precondition(values(input, local: local).isEmpty && source(input) == nil)
        }
        precondition(values(line, " --token=demo").isEmpty)
        precondition(values(line, " | tail").isEmpty)
        print("Terminal completion rule checks passed.")
    }
}
