import Foundation

@main
struct TerminalCatalogCheck {
    typealias Rules = TerminalCompletionRules

    static func main() throws {
        precondition(Rules.native && Rules.completionNative, "The compiled terminal catalog and Rust core are required")
        #if AIME_TERMINAL_AUDIT
        let cases = TerminalCases.verify()
        print("TerminalCases verified \(cases) cases")
        #endif
        func suggestions(_ line: String) -> [Rules.Item] {
            Rules.suggestions(beforeCursor: line, afterCursor: "")
        }
        func values(_ line: String) -> [String] { suggestions(line).map(\.value) }
        let directory = Bundle.main.resourceURL!.appendingPathComponent("TerminalCatalog")
        let list = try String(contentsOf: directory.appendingPathComponent("commands.txt"), encoding: .utf8)
        let roots = list.split(separator: "\n").map(String.init)
        precondition(roots.count >= 1000 && roots == Rules.supportedCommands.sorted())
        for name in roots {
            var input = name + " "
            if suggestions(input).isEmpty { input += "-" }
            guard let first = suggestions(input).first,
                  Rules.suffix(for: first, beforeCursor: input, afterCursor: "") != nil else {
                fatalError("Unusable command: " + name)
            }
        }
        precondition(values("swift bu").contains("build"))
        precondition(values("xcodebuild -sch") == ["-scheme"])
        precondition(values("aws ec").contains("ec2"))
        precondition(values("eza --icons -lA --sort=si") == ["size"])
        precondition(!values("eza --icons -lA --").contains("--long"))
        precondition(values("eza -ls --").isEmpty)
        precondition(values("bat --paging=never --co").contains("--color="))
        for input in ["bat ", "bat ./src/ma", "bat -n ../", "bat --paging=never file ", "cat ", "ls ", "eza --icons -lA "] {
            precondition(Rules.shellPathKind(beforeCursor: input) == "files", input)
        }
        precondition(Rules.shellPathKind(beforeCursor: "cd ../") == "directories")
        for input in ["bat -", "bat --theme ", "bat --color=", "bat --unknown ", "git switch ", "ssh ", "yarn run "] {
            precondition(Rules.shellPathKind(beforeCursor: input) == nil, input)
        }
        precondition(Rules.localSource(beforeCursor: "bat ", afterCursor: "") == nil)
        precondition(Rules.shellPathKind(beforeCursor: "grep ./src", fallback: "files") == "files")
        for text in ["git switch ", "yarn run ", "bat --theme ", "git ", "bat --color="] {
            precondition(Rules.shellPathKind(beforeCursor: text, fallback: "files") == nil, text)
        }
        precondition(Rules.optionPage(beforeCursor: "bat ").first?.value == "--language=")
        precondition(!Rules.optionPage(beforeCursor: "bat -n ").contains { $0.value == "--number" })
        precondition(Rules.optionPage(beforeCursor: "bat ./src/").isEmpty)
        let paths = try String(contentsOf: directory.appendingPathComponent("path-commands.txt"), encoding: .utf8)
        for line in paths.split(separator: "\n") {
            let fields = line.split(separator: "\t")
            precondition(fields.count == 2)
            precondition(Rules.shellPathKind(beforeCursor: String(fields[0]) + " ") == String(fields[1]), String(line))
        }
        let data = try Data(contentsOf: directory.appendingPathComponent("rules.json"))
        let records = try JSONSerialization.jsonObject(with: data) as! [String: [String: [[String: Any]]]]
        var checked = 0
        // Every translated entry must be reachable through the same parser as a real prompt.
        for (path, record) in records {
            for (kind, entries) in record {
                let line = path + (kind == "options" ? " -" : " ")
                let items = suggestions(line)
                precondition(Set(items.map(\.value)).count == items.count, "Duplicate at " + path)
                for entry in entries {
                    let name = (entry["name"] ?? entry["value"]) as! String
                    guard let item = items.first(where: { $0.value == name || $0.value == name + "=" }) else {
                        fatalError("Missing \(path) \(name)")
                    }
                    precondition(item.detail.range(of: "[一-鿿]", options: .regularExpression) != nil, name)
                    if let short = entry["short"] as? String {
                        precondition(items.contains(where: { $0.value == short }), path + " " + short)
                    }
                    if let choices = entry["values"] as? [[String: String]], !choices.isEmpty {
                        let input = path + " " + item.value + (item.value.hasSuffix("=") ? "" : " ")
                        let actual = suggestions(input)
                        precondition(choices.compactMap { $0["value"] } == actual.map(\.value), input)
                        for value in actual {
                            precondition(Rules.suffix(for: value, beforeCursor: input, afterCursor: "") == value.value)
                        }
                    }
                    checked += 1
                }
            }
        }
        precondition(values("git stash pu") == ["push"])
        precondition(values("go mod ti") == ["tidy"])
        precondition(values("go test -cov").contains("-coverprofile"))
        precondition(values("brew ins") == ["install"])
        precondition(!values("brew info --cask --").contains("--formula"))
        precondition(values("cargo build --color=") == ["auto", "always", "never"])
        precondition(values("cargo build --").contains("--offline"))
        precondition(values("curl --req") == ["--request"])
        precondition(values("curl --request G") == ["GET"] && values("curl -X PO") == ["POST"])
        precondition(values("curl --request=G").isEmpty && values("curl --request=GET --").isEmpty)
        precondition(values("docker compose up --de") == ["--detach"])
        precondition(values("docker run --name").contains("--name="))
        precondition(values("docker build --progress=p") == ["plain"])
        precondition(values("helm repo up") == ["update"])
        precondition(values("terraform plan -ou") == ["-out="])
        precondition(values("kubectl apply --dry-run=") == ["client", "server", "none"])
        precondition(values("kubectl rollout status --").contains("--namespace="))
        precondition(values("kubectl -n test rollout status --").contains("--watch"))
        precondition(values("kubectl patch --type=st") == ["strategic"])
        precondition(values("python3 -") == values("python -") && values("pip3 in") == values("pip in"))
        precondition(values("ssh ").isEmpty && values("ssh -").contains("-p"))
        precondition(values("rg --color=a") == ["auto", "always", "ansi"])
        precondition(values("eza --sort=si") == ["size"])
        for line in ["curl https://example.org --", "brew search | rg --", "ssh someone@", "rg 'abc' --",
                     "unknown --", "docker compose up -- --", "cat ", "brew install ", "go test ./... "] {
            precondition(values(line).isEmpty, line)
        }
        print("Terminal catalog passed: \(roots.count) commands, \(checked) imported entries.")
    }
}
