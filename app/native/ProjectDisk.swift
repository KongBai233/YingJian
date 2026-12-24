import CryptoKit
import Darwin
import Foundation

enum ProjectDisk {
    static let documentLimit = 32 * 1024 * 1024
    static let payloadLimit = documentLimit * 3 / 4 - 1024
    static let originalLimit = 128 * 1024 * 1024
    static let appFormat = "YJ-local-project-1"
    static let projectFormat = "YJ-project-1"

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
        let invalid = Failure("工程文件损坏或版本不支持，已保留原文件。")
        do {
            try ColorRecipe.checkJSON(bytes, limit: documentLimit)
            guard let wrapper = try JSONSerialization.jsonObject(with: bytes) as? Object,
                  Set(wrapper.keys) == ["format", "sha256", "payload"],
                  wrapper["format"] as? String == format,
                  let encoded = wrapper["payload"] as? String,
                  encoded.utf8.count <= (payloadLimit + 2) / 3 * 4,
                  let payload = Data(base64Encoded: encoded), payload.count <= payloadLimit,
                  payload.base64EncodedString() == encoded,
                  wrapper["sha256"] as? String == digest(payload)
            else { throw invalid }
            try ColorRecipe.checkJSON(payload, limit: payloadLimit)
            guard let object = try JSONSerialization.jsonObject(with: payload) as? Object else { throw invalid }
            return object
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
        try Stage4Data.excludeLegacy(url)
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              url.resolvingSymlinksInPath().path == url.path
        else { throw Failure("工程目录必须是本机普通目录，且不能经过符号链接。") }
        try Local.check(url)
    }

    static func regular(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1
        else { throw Failure("工程文件缺失、不可读，或使用了链接。") }
    }

    static func read(_ url: URL, limit: Int = documentLimit) throws -> Data {
        try directory(url.deletingLastPathComponent())
        try regular(url)
        return try Local.read(url, limit: limit)
    }

    // Publish only a verified, synced sibling. The expected digest prevents overwriting
    // a file edited or replaced since we opened it.
    static func write(_ data: Data, to url: URL, replacing expected: String? = nil) throws {
        let parent = url.deletingLastPathComponent()
        try directory(parent)
        let temp = parent.appendingPathComponent(".yj-\(UUID().uuidString).tmp")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure("无法创建工程临时文件，请检查磁盘权限和空间。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? file.close()
            _ = unlink(temp.path)
        }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard try read(temp, limit: data.count) == data else { throw Failure("工程写入校验失败。") }
        if let expected {
            guard try digest(read(url)) == expected else {
                throw Failure("工程文件已有其他改动，请重新打开或另存。")
            }
            guard rename(temp.path, url.path) == 0 else {
                throw Failure("无法更新工程文件，请检查磁盘权限和空间。")
            }
        } else {
            try publish(temp, to: url)
        }
    }

    static func publish(_ staged: URL, to destination: URL) throws {
        try directory(destination.deletingLastPathComponent())
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw Failure("此处已有同名文件或目录，请换一个名称。") }
            throw Failure("无法保存工程，请检查磁盘权限和空间。")
        }
    }
}
