import Foundation
import Synchronization

@main
struct TerminalShellCheck {
    static func main() throws {
        var state = TerminalShellReports()
        state.connect(5, hosts: [20, 30])
        precondition(!state.receive("IN", from: 5, now: 1))
        precondition(state.receive("READY", from: 5, now: 1))
        precondition(state.direction(for: 20, since: 0, now: 1.01) == nil)
        precondition(state.receive("IN", from: 5, now: 1.02))
        precondition(state.direction(for: 20, since: 1, now: 1.03) == true)
        precondition(state.direction(for: 30, since: 1, now: 1.03) == true)
        precondition(state.direction(for: 40, since: 0, now: 1.03) == nil)
        precondition(state.direction(for: 20, since: 1.02, now: 1.03) == nil)
        precondition(state.direction(for: 20, since: 1, now: 2) == nil)
        state.connect(6, hosts: [20])
        precondition(state.direction(for: 20, since: 1, now: 1.05) == nil)
        precondition(state.receive("OUT", from: 5, now: 1.06))
        precondition(state.direction(for: 20, since: 1, now: 1.07) == false)
        precondition(state.receive("END", from: 5, now: 1.08))
        precondition(state.direction(for: 20, since: 1, now: 1.09) == nil)
        state.close(5)
        precondition(!state.receive("READY", from: 5, now: 1.1))
        precondition(!state.receive("UNKNOWN", from: 6, now: 1.1))
        state.receiveOnce("ENTER", from: 6, now: 1.11)
        state.close(6)
        precondition(state.direction(for: 20, since: 0, now: 1.12) == true)
        precondition(state.direction(for: 30, since: 0, now: 1.12) == nil)
        precondition(state.direction(for: 20, since: 1.11, now: 1.12) == nil)
        precondition(state.direction(for: 20, since: 0, now: 1.32) == nil)
        state.connect(6, hosts: [20])
        state.receiveOnce("LEAVE", from: 6, now: 2.01)
        state.close(6)
        state.connect(6, hosts: [30])
        precondition(state.direction(for: 20, since: 0, now: 2.03) == false)
        precondition(state.direction(for: 30, since: 0, now: 2.03) == nil)
        state.connect(7, hosts: [20])
        precondition(state.receive("READY", from: 7, now: 2.05))
        precondition(state.direction(for: 20, since: 0, now: 2.06) == nil)
        state.close(7)
        // A closed prompt must not resurrect the previous one-shot LEAVE.
        precondition(state.direction(for: 20, since: 0, now: 2.07) == nil)
        checkReconnect()
        checkLogin()
        try checkSocket()
        print("Shell 会话就绪、点击失效、进程隔离、超时、重连和补全分帧通过。")
    }

    static func checkReconnect() {
        var state = TerminalShellReports()
        state.connect(5, hosts: [20, 30])
        precondition(state.receive("READY", from: 5, now: 1))
        precondition(state.receive("IN", from: 5, now: 1.01))
        state.connect(6, hosts: [20])
        precondition(state.receive("READY", from: 6, now: 1.02))
        precondition(state.receive("OUT", from: 6, now: 1.03))
        state.close(6)
        precondition(state.direction(for: 20, since: 0, now: 1.04) == nil)
        precondition(state.direction(for: 30, since: 0, now: 1.04) == true)
        state.connect(6, hosts: [20])
        precondition(!state.receive("IN", from: 6, now: 1.05))
        precondition(state.receive("READY", from: 6, now: 1.06))
        precondition(state.receive("OUT", from: 6, now: 1.07))
        state.close(5)
        precondition(state.direction(for: 20, since: 0, now: 1.08) == false)
        precondition(state.direction(for: 30, since: 0, now: 1.08) == nil)
    }

    static func checkLogin() {
        typealias Record = TerminalShell.ProcessInfoRecord
        let zsh = Record(parent: 11, uid: 501, tty: 23, name: "zsh")
        var processes: [pid_t: Record] = [
            10: zsh,
            11: Record(parent: 12, uid: 0, tty: 23, name: "login"),
            12: Record(parent: 1, uid: 501, tty: -1, name: "terminal")
        ]
        let reporter = Record(parent: 10, uid: 501, tty: 23, name: "aime-focus")
        precondition(TerminalShell.hosts(of: zsh) { processes[$0] } == [12])
        precondition(TerminalShell.hosts(of: reporter) { processes[$0] } == [12])
        for denied in [Record(parent: 12, uid: 502, tty: 23, name: "login"),
                       Record(parent: 12, uid: 0, tty: 24, name: "login"),
                       Record(parent: 12, uid: 0, tty: 23, name: "other")] {
            processes[11] = denied
            precondition(TerminalShell.hosts(of: zsh) { processes[$0] }.isEmpty)
        }
    }

    static func checkSocket() throws {
        let fs = FileManager.default
        let home = URL(fileURLWithPath: "/tmp/aime-\(UUID().uuidString.prefix(16))")
        try fs.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let dir = home.appendingPathComponent("Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell")
        let socket = dir.appendingPathComponent("focus.sock")
        let server = TerminalShell(directory: dir)
        defer { server.shutdown(); try? fs.removeItem(at: home) }
        server.setEnabled(true)
        let limit = Date().addingTimeInterval(2)
        while !fs.fileExists(atPath: socket.path) && Date() < limit { usleep(1000) }
        let metadata = try fs.attributesOfItem(atPath: socket.path)
        precondition(metadata[.posixPermissions] as? Int == 0o600)
        let second = TerminalShell(directory: dir)
        second.setEnabled(true)
        second.shutdown()
        precondition(fs.fileExists(atPath: socket.path))

        let frames = Mutex<[String]>([])
        let completion = TerminalShell(directory: dir) { _, frame in
            if let frame { frames.withLock { $0.append(frame) } }
        }
        defer { completion.shutdown() }
        completion.setEnabled(true, automatic: true)

        // A private child PTY supplies real peer credentials and ancestry.
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        client.arguments = ["-c", """
        import os, pty, socket, subprocess, sys, time
        pid, master = pty.fork()
        if pid:
            sys.exit(os.waitpid(pid, 0)[1] != 0)
        s = socket.socket(socket.AF_UNIX)
        s.connect(sys.argv[1])
        s.sendall(b'REA')
        time.sleep(0.02)
        s.sendall(b'DY\\nIN\\n')
        time.sleep(0.12)
        s.sendall(b'OUT\\n')
        time.sleep(0.12)
        s.close()
        # Launch a real child reporter on the same tty as this simulated shell.
        env = {"HOME": sys.argv[2], "PATH": "/bin:/usr/bin"}
        def report(event):
            result = subprocess.run([sys.argv[3], event], env=env, stdin=subprocess.DEVNULL,
                                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=1)
            assert not result.stdout and not result.stderr
            return result.returncode
        assert report("invalid") != 0
        for event in ("IN", "OUT"):
            assert report(event) == 0
            time.sleep(0.08)
        # Split a 2048-byte line inside its final UTF-8 scalar, coalesce
        # another line, then exceed the limit and reconnect without residue.
        for frame in [b'a' * 2045 + '中'.encode(), b'AGAIN']:
            with socket.socket(socket.AF_UNIX) as c:
                c.settimeout(1)
                c.connect(os.path.join(os.path.dirname(sys.argv[1]), 'completion.sock'))
                assert c.makefile('rb').readline() == b'MODE\\tAUTO\\n'
                c.sendall(frame[:-1])
                time.sleep(0.02)
                c.sendall(frame[-1:] + b'\\nNEXT\\n' + b'b' * 2049)
                assert c.recv(1) == b''
        """, socket.path, home.path, URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("aime-focus").path]
        try client.run()
        var observations = [Bool]()
        let deadline = Date().addingTimeInterval(4)
        while client.isRunning && Date() < deadline {
            if let hit = server.direction(for: getpid(), since: 0), hit != observations.last {
                observations.append(hit)
            }
            usleep(1000)
        }
        if client.isRunning { client.terminate() }
        client.waitUntilExit()
        precondition(client.terminationStatus == 0 && observations == [true, false, true, false],
                     "Shell 测试退出状态 \(client.terminationStatus)，收到的焦点变化 \(observations)")
        precondition(frames.withLock { $0 } == [String(repeating: "a", count: 2045) + "中", "NEXT", "AGAIN", "NEXT"])
        server.shutdown()
        precondition(!fs.fileExists(atPath: socket.path) && server.direction(for: getpid(), since: 0) == nil)
        // A pre-existing regular file is never replaced by the socket.
        try Data([1]).write(to: socket)
        server.setEnabled(true)
        server.shutdown()
        let contents = try Data(contentsOf: socket)
        precondition(contents == Data([1]))
    }
}
