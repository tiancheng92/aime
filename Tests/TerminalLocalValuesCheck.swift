import Foundation
import Darwin

@main
struct TerminalLocalValuesCheck {
    static func main() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent("aime-local-\(UUID())").resolvingSymlinksInPath()
        let previous = files.currentDirectoryPath
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            precondition(files.changeCurrentDirectoryPath(previous))
            try? files.removeItem(at: root)
        }
        let project = root.appendingPathComponent("project")
        try files.createDirectory(at: project.appendingPathComponent("src"), withIntermediateDirectories: true)
        precondition(files.changeCurrentDirectoryPath(project.path))
        let cwd = files.currentDirectoryPath
        func write(_ path: String, _ text: String) throws {
            try text.write(toFile: path, atomically: false, encoding: .utf8)
        }
        func load(_ source: TerminalCompletionRules.Source) -> TerminalCompletionRules.LocalValues {
            TerminalLocalValues.load(source, directory: cwd, pid: getpid())
        }

        try write("file.txt", "")
        try write(".hidden", "")
        try write("bad\nname", "")
        try files.createSymbolicLink(atPath: "link", withDestinationPath: "src")
        precondition(load(.directories).directories == ["src/"])
        precondition(load(.paths).paths == ["file.txt", "src/"])
        precondition(TerminalLocalValues.load(.paths, directory: root.path, pid: getpid()).paths.isEmpty)
        precondition(TerminalLocalValues.load(.paths, directory: cwd, pid: -1).paths.isEmpty)
        precondition(TerminalLocalValues.load(.paths, directory: cwd + "/..", pid: getpid()).paths.isEmpty)
        var snapshot: TerminalLocalValues.Snapshot?
        func filtered(_ source: TerminalCompletionRules.Source) -> TerminalCompletionRules.LocalValues {
            TerminalLocalValues.load(source, directory: cwd, pid: getpid(), snapshot: &snapshot)
        }
        precondition(filtered(.paths).paths == ["file.txt", "src/"] && snapshot != nil)
        precondition(filtered(.directories).directories == ["src/"])
        try files.createDirectory(at: project.appendingPathComponent("test"), withIntermediateDirectories: false)
        precondition(filtered(.directories).directories == ["src/", "test/"])
        try files.removeItem(at: project.appendingPathComponent("test"))
        precondition(filtered(.directories).directories == ["src/"])
        precondition(TerminalLocalValues.load(.paths, directory: cwd, pid: -1, snapshot: &snapshot).paths.isEmpty && snapshot == nil)
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: "/bin/sleep")
        peer.arguments = ["5"]
        peer.currentDirectoryURL = project
        try peer.run()
        let peerFiles = TerminalLocalValues.load(.paths, directory: cwd, pid: peer.processIdentifier)
        peer.terminate()
        peer.waitUntilExit()
        precondition(peerFiles.paths == ["file.txt", "src/"])

        let manifest = #"{"scripts":{"build":"not executed","start:dev":"true","bad\nname":"test","invalid":123}}"#
        try write("package.json", manifest)
        precondition(load(.scripts).scripts == ["build", "start:dev"])
        precondition(filtered(.scripts).scripts == ["build", "start:dev"])
        try write("package.json", manifest.replacingOccurrences(of: "build", with: "serve"))
        precondition(filtered(.scripts).scripts == ["serve", "start:dev"])
        try write("package.json", """
        {"dependencies":{"scripts":{"nested":"ignored"}},"scripts":{
            "null":null,"number":1,"array":["ignored"],"object":{"key":"value"},"flag":true,
            "测试":"ok","empty":"","\\u0062uild:web":"unused"}}
        """)
        precondition(load(.scripts).scripts == ["build:web", "empty", "测试"])
        for invalid in [#"{"scripts":[]}"#, #"{"scripts":false}"#, #"{"nested":{"scripts":{"build":"bad"}}}"#] {
            try write("package.json", invalid)
            precondition(load(.scripts).scripts.isEmpty)
        }
        let many = Dictionary(uniqueKeysWithValues: (0..<700).map { ("run-\($0)", "example") })
        try JSONSerialization.data(withJSONObject: ["scripts": many]).write(to: project.appendingPathComponent("package.json"))
        precondition(load(.scripts).scripts.count == 512)
        try write("package.json", manifest + String(repeating: " ", count: 262144 - manifest.utf8.count))
        precondition(load(.scripts).scripts == ["build", "start:dev"])
        try write("package.json", manifest + String(repeating: " ", count: 262144))
        precondition(load(.scripts).scripts.isEmpty)
        try write("package.json", "{broken")
        precondition(load(.scripts).scripts.isEmpty)
        try files.removeItem(atPath: "package.json")
        try write("../outside.json", manifest)
        try files.createSymbolicLink(atPath: "package.json", withDestinationPath: "../outside.json")
        precondition(load(.scripts).scripts.isEmpty)
        try files.removeItem(atPath: "package.json")
        try files.linkItem(atPath: "../outside.json", toPath: "package.json")
        precondition(load(.scripts).scripts.isEmpty)
        try files.removeItem(atPath: "package.json")
        precondition(mkfifo("package.json", 0o600) == 0)
        precondition(load(.scripts).scripts.isEmpty)

        let heads = ".git/refs/heads"
        let oid = String(repeating: "a", count: 40)
        try files.createDirectory(atPath: heads + "/feature", withIntermediateDirectories: true)
        try write(".git/HEAD", "ref: refs/heads/main\n")
        try write(heads + "/main", oid + "\n")
        try write(heads + "/feature/demo", oid + "\n")
        try write(heads + "/draft.lock", oid + "\n")
        try files.createSymbolicLink(atPath: heads + "/ignored", withDestinationPath: cwd)
        try write(".git/packed-refs", """
        # pack-refs with: peeled
        \(oid) refs/heads/main
        \(oid) refs/heads/feature/packed
        \(oid) refs/remotes/origin/main
        \(oid) refs/tags/version
        malformed refs/heads/untrusted
        """)
        let local = load(.branches)
        precondition(local.branches == ["feature/demo", "feature/packed", "main"])
        let suggestions = TerminalCompletionRules.suggestions(beforeCursor: "git switch fe", afterCursor: "", local: local)
        precondition(suggestions.map(\.value) == ["feature/demo", "feature/packed"])

        // Skip unrelated tags without spending the branch budget. The last
        // SHA-256 record has no final newline and preserves the original name.
        let tags = String(repeating: "\(oid) refs/tags/version\n^\(oid)\n", count: 1600)
        let sha256 = String(repeating: "0A", count: 32)
        let packed = tags + """
        \(oid) refs/heads/main
        \(oid.dropFirst()) refs/heads/short
        \(oid.dropFirst())z refs/heads/invalid
        \(oid) refs/heads/
        \(oid) refs/heads/control\tname
        \(sha256) refs/heads/feature/新功能
        """
        try write(".git/packed-refs", packed)
        precondition(load(.branches).branches == ["feature/demo", "feature/新功能", "main"])
        try write(".git/packed-refs", (0..<600).map { "\(oid) refs/heads/b\($0)\n" }.joined())
        let capped = load(.branches).branches
        precondition(capped.count == 512 && capped.contains("b509") && !capped.contains("b510"))
        try (Data(packed.utf8) + Data([0xff])).write(to: project.appendingPathComponent(".git/packed-refs"))
        precondition(load(.branches).branches == ["feature/demo", "main"])

        precondition(files.changeCurrentDirectoryPath("src"))
        precondition(load(.branches).branches.isEmpty) // Stale cwd after prompt change.
        try files.createSymbolicLink(atPath: ".git", withDestinationPath: "../.git")
        precondition(TerminalLocalValues.load(.branches, directory: files.currentDirectoryPath, pid: getpid()).branches.isEmpty)
        print("Terminal local value checks passed.")
    }
}
