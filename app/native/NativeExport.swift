import Foundation
import CryptoKit
import Darwin

// The same immutable rule is used by direct and resumable exports.
struct ExportNaming {
    let prefix, suffix: String
    let start: Int?
    let digits: Int

    init(_ raw: Any) throws {
        let o = try EditInput.object(raw, ["prefix","suffix","start","digits"], "导出命名")
        func part(_ key: String) throws -> String {
            guard let value = (o[key] ?? "") as? String else { throw Failure("文件前后缀须为文字。") }
            let text = value.precomposedStringWithCanonicalMapping
            guard text.utf8.count <= 48, text != ".", !text.utf8.contains([46,46]),
                  key != "prefix" || text.utf8.first != 46,
                  text.rangeOfCharacter(from: CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/\\:"))) == nil
            else { throw Failure("文件前后缀限 48 字节，不能含路径、连续两点、冒号或控制符，前缀不能以点开头。") }
            return text
        }
        prefix = try part("prefix")
        suffix = try part("suffix")
        start = try o["start"].map { Int(try number($0,0...999999999,"起始序号")) }
        digits = Int(try number(o["digits"] ?? 3,1...9,"序号位数"))
    }

    var fingerprint: Object {
        var result: Object = ["prefix":prefix,"suffix":suffix]
        if let start { result["start"] = start; result["digits"] = digits }
        return result
    }

    static func sourceStem(_ name: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        return stem.isEmpty || stem.utf8.first == 46 ? "照片" + stem : stem
    }

    static func outputStem(_ original: String, rule: ExportNaming?, index: Int) throws -> String {
        try (rule ?? ExportNaming(["suffix":"_edit"])).stem(original,index:index)
    }

    private func stem(_ original: String, index: Int) throws -> String {
        let seq = start.map { "_" + String(format:"%0*d",digits,Int32($0 + index)) } ?? ""
        var base = original.precomposedStringWithCanonicalMapping
        let limit = 220 - prefix.utf8.count - suffix.utf8.count - seq.utf8.count
        while base.utf8.count > limit { base.removeLast() }
        if base.isEmpty { base = "照片" }
        let result = prefix + base + suffix + seq
        guard result.utf8.first != 46, !result.contains("/"), !result.contains("\0")
        else { throw Failure("无法生成安全的文件名，请更改命名规则。") }
        return result
    }
}

// Batch export driven one item at a time by the page.
// <home>/exports/<token>/job.json            authorised folder
// <home>/exports/<token>/receipts/<key>.json  one receipt per (batch, index)
// A receipt names the final file before the exclusive rename, so a crash between
// rename and "done" is recovered by checking that file's hash. Retrying the same
// request never creates a second copy.
final class ExportJobs {
    let directory: URL
    private let projects: ProjectStore?
    private static let keep: TimeInterval = 30 * 24 * 3600
    private static let jobLimit = 4 * 1024 * 1024
    private static let receiptLimit = 64 * 1024

    init(directory: URL, projects: ProjectStore? = nil) {
        self.directory = directory
        self.projects = projects
        prune()
    }

    // MARK: Authorisation

    /// Bind the export authorisation to the current project, optional batch label
    /// and optional per-index photo-id list. Omitted fields stay absent for
    /// backwards compatibility with tokens created before this change.
    func begin(_ folder: URL, project: String? = nil, batch: String? = nil, ids: [String]? = nil) throws -> Object {
        try Self.usableFolder(folder)
        let token = UUID().uuidString
        let job = directory.appendingPathComponent(token, isDirectory: true)
        try Self.privateDirectory(directory)
        try FileManager.default.createDirectory(at: job.appendingPathComponent("receipts"),
                                                withIntermediateDirectories: true)
        var record: Object = ["folder": folder.standardizedFileURL.path,
                              "created": Date().timeIntervalSince1970]
        let effectiveProject = project ?? projects?.activeIdentity.uuidString
        if let effectiveProject, !effectiveProject.isEmpty, effectiveProject.utf8.count <= 64 {
            record["project"] = effectiveProject
        }
        if let batch, !batch.isEmpty, batch.utf8.count <= 200 { record["batch"] = batch }
        if let ids, !ids.isEmpty {
            record["ids"] = ids.map { String($0.prefix(200)) }
        }
        try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys])
            .write(to: job.appendingPathComponent("job.json"), options: .atomic)
        return ["token": token]
    }

    // Read the full job record; callers use it for project/batch/ids validation.
    func jobRecord(for token: String) throws -> Object {
        let job = directory.appendingPathComponent(token, isDirectory: true)
        guard let data = try? Local.read(job.appendingPathComponent("job.json"), limit: Self.jobLimit),
              let record = try? JSONSerialization.jsonObject(with: data) as? Object,
              let path = record["folder"] as? String, path.hasPrefix("/")
        else { throw Failure("导出授权已失效，请重新选择成片目录。") }
        return record
    }

    private static let unavailableFolder = Failure(
        "成片目录不可用或已断开，既有成片不受影响。请重新连接原磁盘或目录，或在「续做」中改选目录后继续。"
    )
    private static let unwritableFolder = Failure(
        "没有成片目录的写入权限，或磁盘为只读。请恢复写入权限，或在「续做」中改选目录。"
    )
    private static let invalidFolder = Failure("成片位置必须是本机磁盘上的普通目录，请重新选择成片目录。")

    private static func folderFailure(errno code: Int32) -> Failure {
        switch code {
        case EACCES, EPERM, EROFS: return unwritableFolder
        case ENOTDIR, ELOOP: return invalidFolder
        default: return unavailableFolder
        }
    }

    private static func isPermissionError(_ error: NSError) -> Bool {
        if error.domain == NSPOSIXErrorDomain {
            return [Int(EACCES), Int(EPERM), Int(EROFS)].contains(error.code)
        }
        if error.domain == NSCocoaErrorDomain,
           [CocoaError.fileReadNoPermission.rawValue, CocoaError.fileWriteNoPermission.rawValue,
            CocoaError.fileWriteVolumeReadOnly.rawValue].contains(error.code) {
            return true
        }
        return (error.userInfo[NSUnderlyingErrorKey] as? NSError).map(isPermissionError) ?? false
    }

    private static func usableFolder(_ folder: URL) throws {
        guard folder.isFileURL else { throw invalidFolder }
        var info = stat()
        guard lstat(folder.path, &info) == 0 else { throw folderFailure(errno: errno) }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw invalidFolder }
        guard access(folder.path, W_OK | X_OK) == 0 else { throw folderFailure(errno: errno) }
        do {
            try Local.check(folder)
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink == false else { throw invalidFolder }
        } catch is Failure {
            throw invalidFolder
        } catch {
            throw isPermissionError(error as NSError) ? unwritableFolder : unavailableFolder
        }
    }

    private static func privateDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("导出记录目录不能是符号链接。")
        }
    }

    // MARK: One item

    func exportOne(_ data: Object, photos: Photos) throws -> Object {
        let invalid = Failure("请求参数不完整或格式有误。")
        guard let token = data["token"] as? String, UUID(uuidString: token)?.uuidString == token,
              let batch = data["batch"] as? String, !batch.isEmpty, batch.utf8.count <= 200,
              let n = data["index"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue >= 0, n.doubleValue <= 1_000_000, n.doubleValue.rounded() == n.doubleValue,
              let item = data["item"] as? Object, let id = item["id"] as? String,
              let name = data["format"] as? String, let format = Format(rawValue: name)
        else { throw invalid }
        let index = n.intValue
        func failed(_ message: String) -> Object { ["files": [String](), "errors": [message]] }

        // A3: the token is bound to the project, batch and id list it was
        // authorised for. Missing identity, cross-project token or out-of-range index are rejected.
        let record: Object
        do { record = try jobRecord(for: token) }
        catch { return failed("导出授权已失效，请重新选择成片目录。") }
        guard let folderPath = record["folder"] as? String, folderPath.hasPrefix("/") else {
            return failed("导出授权已失效，请重新选择成片目录。")
        }
        let folder = URL(fileURLWithPath: folderPath, isDirectory: true)
        if let current = projects?.activeIdentity.uuidString {
            guard let bound = record["project"] as? String, bound == current else {
                return failed("导出授权不属于当前工程或已失效，请重新选择成片目录。")
            }
        }
        if let boundBatch = record["batch"] as? String, boundBatch != batch {
            return failed("导出批次已变更，请重新选择成片目录。")
        }
        if let boundIds = record["ids"] as? [String],
           (index >= boundIds.count || boundIds[index] != id) {
            return failed("导出队列顺序已变更或越界，请重新选择成片目录。")
        }

        guard let source = photos.projectSource(id) else {
            return failed("第 \(index+1) 张 · \(photos.unavailableReason(id))")
        }
        let color = try ExportColor(data)
        let naming = try data["naming"].map(ExportNaming.init)
        let options = try OutputOptions(data)
        if format != .tiff16 && !color.confirmed {
            do {
                if try photos.needs8BitConfirmation(id) { return failed("请明确确认导出 8 位副本，或改用 16 位 TIFF。") }
            } catch { return failed(error.localizedDescription) }
        }
        var requireBg = false
        if let value = data["requireBg"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw invalid }
            requireBg = flag.boolValue
        }
        let rawBg = item["bg"] ?? data["bg"]
        let bgColor = try Pro.parseHexColor(rawBg)
        let bgHex = (rawBg as? String)?.uppercased()
        let legacyRequest: Object = ["sha256": source.sha256.lowercased(), "v": item["v"] ?? NSNull(),
                                     "pro": item["pro"] ?? NSNull(), "format": format.rawValue]
        var request = legacyRequest
        let extended = naming != nil || options.watermark != nil || options.flattenPSD
        // Bind the display name as expanded, before choosing a collision suffix.
        // A relabelled source can have the same id and SHA but a different destination.
        let base = ExportNaming.sourceStem(source.name ?? source.url.lastPathComponent)
        let stem = try ExportNaming.outputStem(base,rule:naming,index:index)
        if extended {
            request["requestVersion"] = 2
            request["filename"] = stem + "." + format.ext
        }
        if let naming { request["naming"] = naming.fingerprint }
        if let mark = options.watermark { request["watermark"] = mark }
        if options.flattenPSD { request["flattenPSD"] = true }
        if color.icc != "srgb" { request["icc"] = color.icc }
        request["bg"] = (bgHex as Any?) ?? NSNull()
        guard JSONSerialization.isValidJSONObject(request) else { throw invalid }
        let fingerprint = try Self.requestDigest(request)
        // 0.2.0 receipts omitted bg. They are equivalent only when no color was chosen.
        // 0.2.0 omitted bg only for the then-supported JPEG/PNG exports.
        // Keep that compatibility boundary explicit so a future format cannot
        // inherit the old request shape and accidentally reuse a TIFF16 receipt.
        let legacyFingerprint = !extended && [.jpeg, .png].contains(format) && bgColor == nil && color.icc == "srgb" ? try Self.requestDigest(legacyRequest) : nil
        let key = hex(SHA256.hash(data: Data("\(batch)\n\(index)".utf8)))
        let receipts = directory.appendingPathComponent(token).appendingPathComponent("receipts")
        let receiptURL = receipts.appendingPathComponent(key + ".json")

        do { try Self.usableFolder(folder) }
        catch { return failed("第 \(index+1) 张 · \(error.localizedDescription)") }

        func render() throws -> Rendered {
            try autoreleasepool {
                try photos.render(item, format: format, bg: bgColor, requireBgForTransparent: requireBg, color:color, options:options)
            }
        }
        // Apply the JPEG transparency rule before returning any earlier, implicitly white result.
        let checkedRender: Rendered?
        do {
            let needsCheck = (item["pro"] as? Object)?["localResult"] != nil || format == .jpeg && bgColor == nil &&
                (requireBg || Pro.isCutoutTransparent(item["pro"]))
            checkedRender = needsCheck ? try render() : nil
        } catch {
            return failed((error as? Failure)?.message ?? "无法读取原片或生成成片。")
        }

        // 1. A finished or interrupted earlier attempt with the same content.
        switch readReceipt(receiptURL) {
        case .corrupt:
            return failed("第 \(index+1) 张 · 导出记录损坏，已阻止重复出片。请删除该批次记录后重新导出。")
        case .parsed(let old):
            guard old["batch"] as? String == batch, old["index"] as? Int == index,
                  let previous = old["request"] as? String,
                  previous == fingerprint || previous == legacyFingerprint else {
                return failed("第 \(index+1) 张 · 本批次该序号已导出过不同内容，请开始新的导出批次。")
            }
            if let path = old["path"] as? String, let sha = old["sha256"] as? String,
               URL(fileURLWithPath:path).standardizedFileURL.deletingLastPathComponent().path == folder.standardizedFileURL.path,
               Self.fileSHA(path) == sha {
                do {
                    try photos.validateReuse(id:id, pro:item["pro"], watermark:options.watermark)
                } catch { return failed("第 \(index+1) 张 · \(error.localizedDescription)") }
                if old["state"] as? String != "done" {
                    try writeReceipt(receiptURL, old.merging(["state": "done"]) { $1 })
                }
                return ["files": [path], "errors": [String](), "reused": true]
            }
            // The earlier copy was removed or changed by someone else: export it again.
        case .none:
            break
        }

        // 2. Render, encode and verify a hidden sibling before choosing a name.
        let out: Rendered
        do { out = try checkedRender ?? render() }
        catch { return failed((error as? Failure)?.message ?? "无法读取原片或生成成片。") }
        let outSHA = hex(SHA256.hash(data: out.data))
        // A retry never owns a previous attempt's file, even with the same job key.
        let temp = folder.appendingPathComponent(".yj-\(UUID().uuidString).tmp")
        do {
            try out.data.write(to: temp, options: .withoutOverwriting)
            defer { Self.removeRegular(temp) }
            try format.verify(temp, expected: out.data, width: out.width, height: out.height, color:color)
            for i in 1...10000 {
                let target = folder.appendingPathComponent(i == 1 ? stem : "\(stem)_\(i)")
                    .appendingPathExtension(format.ext)
                var info = stat()
                if lstat(target.path, &info) == 0 { continue }
                var receipt: Object = ["batch": batch, "index": index, "request": fingerprint,
                                       "path": target.path, "sha256": outSHA, "state": "pending"]
                try writeReceipt(receiptURL, receipt)
                if renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                    receipt["state"] = "done"
                    try? writeReceipt(receiptURL, receipt) // pending + matching hash is also recoverable
                    return ["files": [target.path], "errors": [String]()]
                }
                guard errno == EEXIST else { throw Failure("无法安全保存，请检查磁盘空间、目录权限或改用本机目录。") }
            }
            throw Failure("同名文件过多，请换一个目录。")
        } catch {
            // A volume can disappear or become read-only after the initial check.
            do { try Self.usableFolder(folder) }
            catch { return failed("\(out.name) · \(error.localizedDescription)") }
            let message = (error as? Failure)?.message ?? (Self.isPermissionError(error as NSError)
                ? Self.unwritableFolder.message : "无法写入成片，请检查磁盘空间和目录。")
            return failed("\(out.name) · \(message)")
        }
    }

    private static func requestDigest(_ request: Object) throws -> String {
        hex(SHA256.hash(data: try JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])))
    }

    // MARK: Storage helpers

    // A2: a missing receipt means first attempt. A receipt file that exists but
    // cannot be read or parsed must never fall back to a fresh export.
    private enum ReceiptState {
        case none
        case corrupt
        case parsed(Object)
    }

    private static func isHex64(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    private func readReceipt(_ url: URL) -> ReceiptState {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return errno == ENOENT ? .none : .corrupt }
        guard info.st_mode & S_IFMT == S_IFREG else { return .corrupt }
        guard let data = try? Local.read(url, limit: Self.receiptLimit),
              let object = try? JSONSerialization.jsonObject(with: data) as? Object,
              let batch = object["batch"] as? String, !batch.isEmpty, batch.utf8.count <= 200,
              let index = object["index"] as? NSNumber, CFGetTypeID(index) != CFBooleanGetTypeID(),
              (0...1_000_000).contains(index.doubleValue), index.doubleValue.rounded() == index.doubleValue,
              let request = object["request"] as? String, Self.isHex64(request),
              let sha = object["sha256"] as? String, Self.isHex64(sha),
              let state = object["state"] as? String, state == "pending" || state == "done",
              let path = object["path"] as? String, path.hasPrefix("/")
        else { return .corrupt }
        return .parsed(object)
    }

    private func writeReceipt(_ url: URL, _ receipt: Object) throws {
        let data = try JSONSerialization.data(withJSONObject: receipt, options: [.sortedKeys])
        do { try data.write(to: url, options: .atomic) }
        catch { throw Failure("无法记录导出进度，未写入成片。") }
    }

    static func fileSHA(_ path: String) -> String? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if n < 0 { return nil }
            if n == 0 { break }
            buffer.withUnsafeBytes { hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
        }
        return hex(hasher.finalize())
    }

    private static func removeRegular(_ url: URL) {
        var info = stat()
        if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { unlink(url.path) }
    }

    // Old authorisations and receipts expire after 30 days. Exported photos are never touched.
    private func prune() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return }
        let now = Date().timeIntervalSince1970
        for name in names where UUID(uuidString: name)?.uuidString == name {
            let job = directory.appendingPathComponent(name, isDirectory: true)
            guard let data = try? Local.read(job.appendingPathComponent("job.json"), limit: Self.jobLimit),
                  let record = try? JSONSerialization.jsonObject(with: data) as? Object,
                  let created = record["created"] as? Double, now - created > Self.keep,
                  (try? job.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
            else { continue }
            try? FileManager.default.removeItem(at: job)
        }
    }
}
