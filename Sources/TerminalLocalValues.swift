import Darwin
import Foundation

/// Bounded, read-only lookups for an opted-in local shell. Run off the input thread.
/// The shell supplies no executable, arguments or paths to follow outside its cwd.
enum TerminalLocalValues {
    typealias Values = TerminalCompletionRules.LocalValues
    private static let flags = O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC
    private static let fileLimit = 256 * 1024
    private static let itemLimit = 512

    static func load(_ source: TerminalCompletionRules.Source, directory: String, pid: pid_t) -> Values {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard pid > 0, directory.hasPrefix("/"), directory.utf8.count < MAXPATHLEN,
              proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return Values() }
        let cwd = info.pvi_cdir.vip_vi.vi_stat
        let device = dev_t(bitPattern: cwd.vst_dev)
        let path = withUnsafeBytes(of: &info.pvi_cdir.vip_path) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
        // Only open the kernel's physical path. A symlinked PWD that cannot be
        // verified is skipped, even when it might point to a legitimate project.
        guard let path, path != "/", path != NSHomeDirectory(),
              path == directory || path == "/private" + directory,
              localDevice(device) else { return Values() }
        let fd = open(path, flags | O_DIRECTORY)
        guard fd >= 0 else { return Values() }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_dev == device, status.st_ino == cwd.vst_ino,
              status.st_flags & UInt32(SF_DATALESS) == 0 else { return Values() }

        var remaining = itemLimit
        switch source {
        case .directories, .paths:
            var names: [String] = []
            entries(fd, remaining: &remaining) { name, isDirectory in
                if isDirectory { names.append(name + "/") }
                else if source == .paths { names.append(name) }
            }
            names.sort()
            return source == .directories ? Values(directories: names) : Values(paths: names)
        case .scripts:
            guard let data = readFile("package.json", in: fd, device: status.st_dev),
                  let manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let scripts = manifest["scripts"] as? [String: Any] else { return Values() }
            let names = scripts.compactMap { key, value in
                value is String && validName(key) ? key : nil
            }
            return Values(scripts: Array(names.sorted().prefix(itemLimit)))
        case .branches:
            return Values(branches: branches(in: fd, device: status.st_dev))
        }
    }

    // Exclude remote mounts before performing any pathname I/O. Use a private
    // mount snapshot because getmntinfo's process-global buffer is not thread safe.
    private static func localDevice(_ device: dev_t) -> Bool {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard let mounts else { return false }
        defer { free(mounts) }
        guard count > 0 else { return false }
        return UnsafeBufferPointer(start: mounts, count: Int(count)).contains {
            $0.f_fsid.val.0 == device && $0.f_flags & UInt32(MNT_LOCAL) != 0
        }
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 &&
            !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    private static func entries(_ fd: Int32, remaining: inout Int, visit: (String, Bool) -> Void) {
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { return }
        guard let stream = fdopendir(copy) else { close(copy); return }
        defer { closedir(stream) }
        while remaining > 0, let entry = readdir(stream) {
            remaining -= 1
            let type = Int32(entry.pointee.d_type)
            guard type == DT_DIR || type == DT_REG else { continue }
            let count = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(count), encoding: .utf8) }
            guard let name, !name.hasPrefix("."), validName(name) else { continue }
            visit(name, type == DT_DIR)
        }
    }

    /// Check the kind before opening (including FIFOs), then re-check the pinned
    /// descriptor. Reject placeholders, links and oversized or changing files.
    private static func readFile(_ name: String, in parent: Int32, device: dev_t) -> Data? {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
              info.st_mode & S_IFMT == S_IFREG, info.st_dev == device, info.st_nlink == 1,
              info.st_flags & UInt32(SF_DATALESS) == 0, info.st_size > 0, info.st_size <= fileLimit else { return nil }
        let fd = openat(parent, name, flags)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var pinned = stat()
        guard fstat(fd, &pinned) == 0, pinned.st_dev == device, pinned.st_ino == info.st_ino,
              pinned.st_mode & S_IFMT == S_IFREG, pinned.st_nlink == 1, pinned.st_size == info.st_size,
              pinned.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        let size = Int(info.st_size)
        // Read into the final buffer with one sentinel byte to detect growth.
        var data = Data(count: size + 1)
        let count = data.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        guard count == size else { return nil }
        data.removeLast()
        return data
    }

    // Only the traditional refs store at this directory. Do not run Git, read
    // repository config, follow gitdir indirection or traverse parent directories.
    private static func branches(in parent: Int32, device: dev_t) -> [String] {
        let git = openat(parent, ".git", flags | O_DIRECTORY)
        guard git >= 0 else { return [] }
        defer { close(git) }
        var status = stat()
        guard fstat(git, &status) == 0, status.st_dev == device,
              status.st_flags & UInt32(SF_DATALESS) == 0 else { return [] }
        var names = Set<String>()
        var budget = itemLimit
        func scan(_ directory: String, prefix: String, depth: Int) {
            guard depth < 8, budget > 0 else { return }
            let fd = openat(git, directory, flags | O_DIRECTORY)
            guard fd >= 0 else { return }
            defer { close(fd) }
            var status = stat()
            guard fstat(fd, &status) == 0, status.st_dev == device,
                  status.st_flags & UInt32(SF_DATALESS) == 0 else { return }
            var children: [String] = []
            entries(fd, remaining: &budget) { name, isDirectory in
                guard !name.hasSuffix(".lock"), validName(prefix + name) else { return }
                if isDirectory { children.append(name) }
                else { names.insert(prefix + name) }
            }
            for child in children { scan(directory + "/" + child, prefix: prefix + child + "/", depth: depth + 1) }
        }
        scan("refs/heads", prefix: "", depth: 0)
        if names.count < itemLimit, let data = readFile("packed-refs", in: git, device: device),
           let packed = String(data: data, encoding: .utf8) {
            for line in packed.split(separator: "\n") {
                if names.count >= itemLimit { break }
                guard let space = line.firstIndex(of: " "), [40, 64].contains(line[..<space].utf8.count),
                      line[..<space].allSatisfy(\.isHexDigit) else { continue }
                let ref = line[line.index(after: space)...]
                let marker = "refs/heads/"
                guard ref.hasPrefix(marker) else { continue }
                let name = String(ref.dropFirst(marker.count))
                if validName(name) { names.insert(name) }
            }
        }
        return names.sorted()
    }
}
