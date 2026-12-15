import Darwin
import Foundation
import Synchronization

/// A report belongs to a particular PTY session, never to all windows of an app
/// with the same bundle ID. Opening a prompt doesn't imply keyboard focus.
struct TerminalShellReports {
    private struct Session {
        let hosts: [pid_t]
        var ready = false
    }

    private var clients: [Int32: Session] = [:]
    private static let lifetime: TimeInterval = 0.2
    // Events arrive on one queue. Closing the newest prompt must never reveal
    // an older session's focus. One-shot Bash/fish reports outlive their fd.
    private var latest: [pid_t: (source: Int32?, focused: Bool, updated: TimeInterval)] = [:]

    mutating func connect(_ id: Int32, hosts: [pid_t]) {
        clients[id] = Session(hosts: hosts)
        for host in hosts { latest[host] = nil }
    }

    mutating func close(_ id: Int32) {
        guard let session = clients.removeValue(forKey: id) else { return }
        for host in session.hosts where latest[host]?.source == id { latest[host] = nil }
    }

    mutating func receiveOnce(_ line: String, from id: Int32, now: TimeInterval) {
        guard let session = clients[id], !session.ready, line == "ENTER" || line == "LEAVE" else { return }
        latest = latest.filter { now - $0.value.updated < Self.lifetime }
        for host in session.hosts { latest[host] = (nil, line == "ENTER", now) }
    }

    mutating func receive(_ line: String, from id: Int32, now: TimeInterval) -> Bool {
        guard let session = clients[id] else { return false }
        switch line {
        case "READY", "END":
            clients[id]?.ready = line == "READY"
            for host in session.hosts { latest[host] = nil }
        case "IN", "OUT":
            guard session.ready else { return false }
            for host in session.hosts { latest[host] = (id, line == "IN", now) }
        default: return false
        }
        return true
    }

    /// A different click, window or prompt invalidates old evidence. If a report
    /// hasn't arrived, use the host's IMK geometry immediately, without waiting.
    func direction(for pid: pid_t, since boundary: TimeInterval, now: TimeInterval) -> Bool? {
        guard let report = latest[pid], report.updated > boundary, report.updated <= now,
              now - report.updated < Self.lifetime else { return nil }
        return report.focused
    }
}

/// Input method side of the optional shell hooks. Peer credentials and
/// process ancestry come from the kernel, never from a shell command.
final class TerminalShell: @unchecked Sendable {
    static let defaultDirectory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/io.github.tiancheng92.inputmethod.aime/Shell")
    static let shared = TerminalShell(directory: defaultDirectory)

    // The sockets never accept each other's protocol. A new prompt gets
    // a fresh identity even if the kernel immediately reuses the descriptor.
    struct Peer: Equatable, Sendable {
        let id: UUID
        let hosts: [pid_t]
        let pid: pid_t
    }
    typealias Receiver = @Sendable (Peer, String?) -> Void
    enum Channel: String { case completion, edit }
    private let channel: Channel?
    private let receiveFrame: Receiver?
    private var peers: [Int32: Peer] = [:]
    private var completionMode: String?

    private let directory: URL
    private var path: String { directory.appendingPathComponent("\(channel?.rawValue ?? "focus").sock").path }
    // Multiple listeners may be enabled in one settings update. Serialize creation
    // of their shared private directory, including application of its mode.
    private static let serviceQueue = DispatchQueue(label: "io.github.tiancheng92.inputmethod.aime.shell", qos: .userInitiated)
    private let queue = TerminalShell.serviceQueue
    private let reports = Mutex(TerminalShellReports())
    // Only touched on queue. The input thread never performs socket I/O or process lookups.
    private var listener: DispatchSourceRead?
    private var directoryFD: Int32 = -1
    private var readers: [Int32: DispatchSourceRead] = [:]
    private static let frameLimit = 2048
    private var scratch = [UInt8](repeating: 0, count: frameLimit + 1)
    private var pending: [Int32: [UInt8]] = [:]
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    init(directory: URL, channel: Channel = .completion, receiveFrame: Receiver? = nil) {
        self.channel = receiveFrame == nil ? nil : channel
        self.directory = directory
        self.receiveFrame = receiveFrame
    }

    private func sendFrame(_ message: String, to fd: Int32) {
        let bytes = Array((message + "\n").utf8)
        let written = bytes.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        if written != bytes.count { disconnect(fd) }
    }

    func reply(_ message: String, to peer: Peer) {
        queue.async { [self] in
            guard let fd = peers.first(where: { $0.value == peer })?.key else { return }
            sendFrame(message, to: fd)
        }
    }

    func setEnabled(_ enabled: Bool, automatic: Bool = false) {
        queue.async { [self] in
            guard enabled else { stop(); return }
            if channel == .completion {
                let mode = automatic ? "MODE\tAUTO" : "MODE\tTAB"
                if completionMode != mode {
                    completionMode = mode
                    for fd in Array(peers.keys) { sendFrame(mode, to: fd) }
                }
            }
            start()
        }
    }

    func shutdown() { queue.sync { stop() } }

    func direction(for pid: pid_t, since boundary: TimeInterval) -> Bool? {
        let timestamp = now
        return reports.withLock { $0.direction(for: pid, since: boundary, now: timestamp) }
    }

    private func start() {
        guard listener == nil else { return }
        var address = sockaddr_un()
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { return }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { return }
        var dir = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { return }
        var info = stat()
        guard fstat(dir, &info) == 0, info.st_uid == getuid(), info.st_mode & 0o077 == 0 else { close(dir); return }
        if let channel {
            let lock = openat(dir, "\(channel.rawValue).lock", O_CREAT | O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
            close(dir)
            guard lock >= 0 else { return }
            dir = lock
            guard fstat(dir, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid()
            else { close(dir); return }
        }
        guard flock(dir, LOCK_EX | LOCK_NB) == 0 else { close(dir); return }
        // Only remove our own stale socket, never a file or another live listener.
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid(),
                  unlink(path) == 0 else { close(dir); return }
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { dest in
            bytes.withUnsafeBytes { dest.copyBytes(from: $0) }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { close(dir); return }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, chmod(path, 0o600) == 0, Self.configure(fd), listen(fd, 16) == 0 else {
            if bound == 0 { unlink(path) }
            close(fd); close(dir)
            return
        }
        directoryFD = dir
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.acceptClient(fd) }
        source.setCancelHandler { close(fd) }
        listener = source
        source.resume()
    }

    private func stop() {
        guard let listener else { return }
        listener.cancel()
        self.listener = nil
        for fd in Array(readers.keys) { disconnect(fd) }
        reports.withLock { $0 = TerminalShellReports() }
        unlink(path)
        close(directoryFD)
        directoryFD = -1
    }

    private static func configure(_ fd: Int32) -> Bool {
        fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 && fcntl(fd, F_SETFL, O_NONBLOCK) == 0
    }

    private func acceptClient(_ listener: Int32) {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        guard readers.count < 64, Self.configure(fd), let peer = Self.peer(of: fd) else {
            close(fd)
            return
        }
        if receiveFrame != nil {
            var on: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout.size(ofValue: on))) == 0
            else { close(fd); return }
            peers[fd] = peer
        } else {
            reports.withLock { $0.connect(fd, hosts: peer.hosts) }
        }
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        reader.setEventHandler { [weak self] in self?.readClient(fd) }
        reader.setCancelHandler { close(fd) }
        readers[fd] = reader
        reader.resume()
        if let completionMode { sendFrame(completionMode, to: fd) }
    }

    private func readClient(_ fd: Int32) {
        let count = read(fd, &scratch, scratch.count)
        if count < 0 && (errno == EAGAIN || errno == EINTR) { return }
        guard count > 0 else { disconnect(fd); return }
        // Take ownership before appending to avoid copying partial frames.
        var buffer = pending.removeValue(forKey: fd) ?? []
        for byte in scratch.prefix(count) {
            if byte == 10 {
                if let receiveFrame, let peer = peers[fd] {
                    guard !buffer.isEmpty, let frame = String(bytes: buffer, encoding: .utf8) else {
                        disconnect(fd)
                        return
                    }
                    receiveFrame(peer, frame)
                    buffer.removeAll(keepingCapacity: true)
                    continue
                }
                let line = String(decoding: buffer, as: UTF8.self)
                let timestamp = now
                if line == "ENTER" || line == "LEAVE" {
                    reports.withLock { $0.receiveOnce(line, from: fd, now: timestamp) }
                    disconnect(fd)
                    return
                }
                guard reports.withLock({ $0.receive(line, from: fd, now: timestamp) }) else {
                    disconnect(fd)
                    return
                }
                buffer.removeAll(keepingCapacity: true)
            } else if receiveFrame != nil ? (buffer.count < Self.frameLimit && (byte == 9 || byte >= 32))
                                               : (buffer.count < 5 && (65...90).contains(byte)) {
                buffer.append(byte)
            } else {
                disconnect(fd)
                return
            }
        }
        pending[fd] = buffer
    }

    private func disconnect(_ fd: Int32) {
        if let peer = peers.removeValue(forKey: fd) { receiveFrame?(peer, nil) }
        reports.withLock { $0.close(fd) }
        readers.removeValue(forKey: fd)?.cancel()
        pending[fd] = nil
    }

    private static func peer(of fd: Int32) -> Peer? {
        var uid: uid_t = 0, gid: gid_t = 0, pid: pid_t = 0
        var length = socklen_t(MemoryLayout<pid_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0 else { return nil }
        guard let shell = process(pid), shell.uid == uid, shell.tty != 0, shell.tty != -1 else { return nil }
        let targets = hosts(of: shell, lookup: process)
        return targets.isEmpty ? nil : Peer(id: UUID(), hosts: targets, pid: pid)
    }

    struct ProcessInfoRecord {
        let parent: pid_t
        let uid: uid_t
        let tty: dev_t
        let name: String
    }

    // proc_pidinfo can deny access to the root-owned login between the PTY
    // and its terminal. Query the kernel for just this PID, including its tty.
    private static func process(_ pid: pid_t) -> ProcessInfoRecord? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard pid > 1, sysctl(&mib, 4, &info, &size, nil, 0) == 0,
              size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return nil }
        let name = withUnsafeBytes(of: info.kp_proc.p_comm) {
            String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
        }
        return ProcessInfoRecord(parent: info.kp_eproc.e_ppid, uid: info.kp_eproc.e_ucred.cr_uid,
                                 tty: info.kp_eproc.e_tdev, name: name)
    }

    static func hosts(of shell: ProcessInfoRecord, lookup: (pid_t) -> ProcessInfoRecord?) -> [pid_t] {
        var targets: [pid_t] = []
        var parent = shell.parent
        // Allow a reporter, a shell and one login on the same PTY. Never
        // attribute a report to login itself or to another user's process.
        var crossedLogin = false
        for _ in 0..<4 {
            guard let info = lookup(parent) else { break }
            if info.uid != shell.uid {
                guard !crossedLogin, targets.isEmpty, info.uid == 0, info.tty == shell.tty,
                      info.name == "login" else { break }
                crossedLogin = true
            } else if info.tty != shell.tty {
                targets.append(parent)
                if targets.count == 2 { break }
            }
            parent = info.parent
        }
        return targets
    }
}
