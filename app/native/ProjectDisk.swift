import CryptoKit
import Darwin
import Foundation

enum ProjectDisk {
    static let documentLimit = 32 * 1024 * 1024
    static let payloadLimit = documentLimit * 3 / 4 - 1024
    static let originalLimit = 128 * 1024 * 1024
    static let appFormat = "YJ-local-project-1"
    static let projectFormat = "YJ-project-1"
    // A project upgrades when it first references a result and keeps v2 thereafter.
    static let appFormat2 = "YJ-local-project-2"
    static let projectFormat2 = "YJ-project-2"

    static func appFormat(version: Int) -> String { version == 2 ? appFormat2 : appFormat }
    static func projectFormat(version: Int) -> String { version == 2 ? projectFormat2 : projectFormat }
    static func version(of format: String) -> Int { format == appFormat2 || format == projectFormat2 ? 2 : 1 }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func isDigest(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func encode(_ object: Object, format: String) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw Failure("工程内容不是有效的 JSON。")
        }
        let payload = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        guard payload.count <= payloadLimit else {
            throw Failure("工程记录过大，请分成多个工程保存。")
        }
        return try JSONSerialization.data(withJSONObject: [
            "format": format, "sha256": digest(payload), "payload": payload.base64EncodedString()
        ], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func decode(_ bytes: Data, format: String) throws -> Object {
        try decode(bytes, formats: [format]).object
    }

    // Reads the exact outer envelope of any accepted format and reports which one it was.
    static func decode(_ bytes: Data, formats: [String]) throws -> (object: Object, format: String) {
        let invalid = Failure("工程文件损坏或版本不支持，已保留原文件。")
        do {
            try ColorRecipe.checkJSON(bytes, limit: documentLimit)
            guard let wrapper = try JSONSerialization.jsonObject(with: bytes) as? Object,
                  Set(wrapper.keys) == ["format", "sha256", "payload"],
                  let format = wrapper["format"] as? String, formats.contains(format),
                  let encoded = wrapper["payload"] as? String,
                  encoded.utf8.count <= (payloadLimit + 2) / 3 * 4,
                  let payload = Data(base64Encoded: encoded), payload.count <= payloadLimit,
                  payload.base64EncodedString() == encoded,
                  wrapper["sha256"] as? String == digest(payload)
            else { throw invalid }
            try ColorRecipe.checkJSON(payload, limit: payloadLimit)
            guard let object = try JSONSerialization.jsonObject(with: payload) as? Object else { throw invalid }
            return (object, format)
        } catch { throw invalid }
    }

    static func exists(_ url: URL) throws -> Bool {
        try Stage4Data.excludeLegacy(url)
        try Stage4Data.excludeLegacy(url.resolvingSymlinksInPath())
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        guard errno == ENOENT else { throw Failure("无法检查工程位置。") }
        return false
    }

    static func directory(_ url: URL) throws {
        let fd = try LocalFile.openPath(url)
        close(fd)
    }

    static func regular(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
        else { throw Failure("工程文件缺失、不可读，或使用了链接。") }
    }

    static func read(_ url: URL, limit: Int = documentLimit) throws -> Data {
        do { return try LocalFile.readSelected(url, limit: limit) }
        catch { throw Failure("工程文件缺失、损坏、过大或使用了链接。") }
    }

    // Publish only a verified, synced sibling. All operations use the same
    // open directory, and the expected digest guards against stale edits.
    static func write(_ data: Data, to url: URL, replacing expected: String? = nil,
                      beforeCommit: () throws -> Void = {}) throws {
        let parent = url.deletingLastPathComponent()
        let dir = try LocalFile.openPath(parent)
        defer { close(dir) }
        let name = url.lastPathComponent
        try LocalFile.checkComponent(name)
        let temp = ".yj-\(UUID().uuidString).tmp"
        let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("无法创建工程临时文件，请检查磁盘权限和空间。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let created = try LocalFile.info(fd)
        defer {
            try? file.close()
            if let live = try? LocalFile.entry(dir, temp), LocalFile.sameNode(created, live) {
                _ = unlinkat(dir, temp, 0)
            }
        }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        let volume = try LocalFile.volume(dir)
        let (staged, stagedInfo) = try LocalFile.readFile(dir, temp, limit: data.count, within: volume, privateMode: true)
        guard staged == data, LocalFile.sameNode(created, stagedInfo) else { throw Failure("工程写入校验失败。") }
        let conflict = Failure("工程文件已有其他改动，请重新打开或另存。")
        var original: stat?
        if let expected {
            let (current, info) = try LocalFile.readFile(dir, name, limit: documentLimit, within: volume)
            guard digest(current) == expected else { throw conflict }
            original = info
        }
        let liveParent = try LocalFile.openPath(parent)
        defer { close(liveParent) }
        guard try LocalFile.sameNode(LocalFile.info(dir), LocalFile.info(liveParent)),
              let liveStage = try LocalFile.entry(dir, temp), LocalFile.sameFile(stagedInfo, liveStage)
        else { throw conflict }
        if let original {
            guard let live = try LocalFile.entry(dir, name), LocalFile.sameFile(original, live) else { throw conflict }
            try beforeCommit()
            guard renameat(dir, temp, dir, name) == 0 else {
                throw Failure("无法更新工程文件，请检查磁盘权限和空间。")
            }
        } else {
            try beforeCommit()
            try renameExclusive(dir, temp, name)
        }
        _ = fsync(dir)
    }

    static func publish(_ staged: URL, to destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        guard staged.deletingLastPathComponent().path == parent.path else {
            throw Failure("工程临时目录与保存位置不在同一目录。")
        }
        let dir = try LocalFile.openPath(parent)
        defer { close(dir) }
        try LocalFile.checkComponent(staged.lastPathComponent)
        try LocalFile.checkComponent(destination.lastPathComponent)
        let stage = try LocalFile.openChild(dir, staged.lastPathComponent, directory: true, within: LocalFile.volume(dir))
        defer { close(stage) }
        guard let live = try LocalFile.entry(dir, staged.lastPathComponent),
              try LocalFile.sameNode(live, LocalFile.info(stage)) else { throw LocalFile.changed }
        try renameExclusive(dir, staged.lastPathComponent, destination.lastPathComponent)
        _ = fsync(dir)
    }

    private static func renameExclusive(_ dir: Int32, _ staged: String, _ name: String) throws {
        guard renameatx_np(dir, staged, dir, name, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Failure("此处已有同名文件或目录，请换一个名称。") }
            throw Failure("无法保存工程，请检查磁盘权限和空间。")
        }
    }
}
