#!/usr/bin/swift
import Foundation
import Darwin

// The installer stops both input methods before moving SQLite, its sidecars and Rime together.
func isDirectory(_ url: URL) throws -> Bool {
    var info = stat()
    guard lstat(url.path, &info) == 0 else {
        if errno == ENOENT { return false }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    guard (info.st_mode & S_IFMT) == S_IFDIR else {
        throw NSError(domain: "AIME", code: 1, userInfo: [NSLocalizedDescriptionKey: "数据路径不是普通目录：\(url.path)"])
    }
    return true
}

do {
    let args = CommandLine.arguments.dropFirst()
    guard args.count == 1, let action = args.first, ["prepare", "rollback"].contains(action) else {
        fputs("用法：migrate-data.swift prepare|rollback\n", stderr)
        exit(2)
    }
    let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    let legacy = support.appendingPathComponent("AI Pinyin")
    let current = support.appendingPathComponent("AIME")
    let (from, to) = action == "prepare" ? (legacy, current) : (current, legacy)
    let hasSource = try isDirectory(from)
    let hasTarget = try isDirectory(to)
    if hasSource && hasTarget {
        fputs("新旧数据目录同时存在，已保留两者，请先核对内容。\n", stderr)
        exit(1)
    }
    if hasSource {
        guard renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        print("moved")
    } else {
        print("unchanged")
    }
} catch {
    fputs("AIME 数据迁移失败：\(error.localizedDescription)\n", stderr)
    exit(1)
}
