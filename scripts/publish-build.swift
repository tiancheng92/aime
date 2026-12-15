import Foundation

func failure(_ message: String) -> NSError {
    NSError(domain: "AIME.Build", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func metadata(_ file: URL) throws -> [String: Any] {
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
    guard let info = plist as? [String: Any],
          info["CFBundleIdentifier"] as? String == "io.github.tiancheng92.inputmethod.aime" else {
        throw failure("应用标识不符：\(file.path)")
    }
    return info
}

// Keep the original XML layout. Only the two version strings should change in Git.
func increment(_ key: String, fields: Int, in xml: inout String) throws {
    let pattern = "<key>\(key)</key>\\s*<string>[0-9]+(?:\\.[0-9]+){\(fields - 1)}</string>"
    guard let entry = xml.range(of: pattern, options: .regularExpression),
          let value = xml.range(of: "[0-9]+(?=</string>)", options: .regularExpression, range: entry),
          let number = Int(xml[value]), number < Int.max else {
        throw failure("Resources/Info.plist 中的 \(key) 格式不正确。")
    }
    xml.replaceSubrange(value, with: String(number + 1))
}

func publish(_ app: URL, to output: URL) throws {
    let dist = output.deletingLastPathComponent()
    let release = dist.resolvingSymlinksInPath().path == URL(fileURLWithPath: "dist").resolvingSymlinksInPath().path
    // Serialize version selection and publication without leaving a lock file.
    let fd = open(dist.path, O_RDONLY)
    guard fd >= 0 else { throw failure("无法打开 \(dist.path)") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX) == 0 else { throw failure("无法锁定 \(dist.path)") }

    var attributes = stat()
    let replacing = lstat(output.path, &attributes) == 0
    if replacing {
        guard attributes.st_mode & S_IFMT == S_IFDIR else { throw failure("构建目标不是普通目录：\(output.path)") }
        _ = try metadata(output.appendingPathComponent("Contents/Info.plist"))
    } else if errno != ENOENT {
        throw failure("无法检查构建目标：\(output.path)")
    }

    let source = URL(fileURLWithPath: "Resources/Info.plist")
    let original = try String(contentsOf: source, encoding: .utf8)
    var xml = original
    if release {
        try increment("CFBundleShortVersionString", fields: 3, in: &xml)
        try increment("CFBundleVersion", fields: 1, in: &xml)
    }
    let plist = app.appendingPathComponent("Contents/Info.plist")
    try xml.write(to: plist, atomically: true, encoding: .utf8)
    let info = try metadata(plist)
    guard let version = info["CFBundleShortVersionString"] as? String,
          let build = info["CFBundleVersion"] as? String else { throw failure("应用缺少版本号。") }

    let sign = Process()
    sign.executableURL = URL(fileURLWithPath: "scripts/sign.sh")
    sign.arguments = [app.path]
    try sign.run()
    sign.waitUntilExit()
    guard sign.terminationStatus == 0 else { throw failure("应用签名或验证失败。") }
    guard try String(contentsOf: source, encoding: .utf8) == original else {
        throw failure("签名期间 Resources/Info.plist 已改变，请重新构建。")
    }

    // Swap in place. The shell removes the staging directory on exit.
    let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
    guard renamex_np(app.path, output.path, flags) == 0 else {
        throw failure("无法发布 \(output.path)：\(String(cString: strerror(errno)))")
    }
    if release {
        do {
            try xml.write(to: source, atomically: true, encoding: .utf8)
        } catch {
            guard renamex_np(output.path, app.path, flags) == 0 else {
                throw failure("版本号写入失败，且无法撤销应用替换：\(error.localizedDescription)")
            }
            throw error
        }
    }
    print("已构建 \(output.path) \(version) (\(build))")
}

do {
    guard CommandLine.arguments.count == 3 else { throw failure("请通过 scripts/build.sh 构建。") }
    try publish(URL(fileURLWithPath: CommandLine.arguments[1]), to: URL(fileURLWithPath: CommandLine.arguments[2]))
} catch {
    fputs("\(error.localizedDescription)\n", stderr)
    exit(1)
}
