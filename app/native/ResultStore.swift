import CryptoKit
import Darwin
import Foundation

// YJ-raster-1: immutable, uncompressed premultiplied sRGB RGBA8 or 0/255 mask rasters.
// The file name is always the SHA-256 of the complete bytes, header included.
enum ResultRaster {
    static let headerBytes = 32
    static let maxBytes = 320_000_032
    static let maxSide = 65_500
    static let maxArea = 80_000_000
    private static let magic = Array("YJ-raster-1".utf8)

    struct Info: Equatable {
        let channels: Int
        let width: Int
        let height: Int

        var bytes: Int { ResultRaster.headerBytes + width * height * channels }
        var object: Object { ["bytes": bytes, "channels": channels, "height": height, "width": width] }
    }

    static let invalid = AIError("ASSET_INVALID", "结果资产格式无效、缺失或已损坏，请使用经典算法重新处理该步骤。")

    // Parse and bound the fixed header before touching any body byte.
    static func header(_ head: Data) throws -> Info {
        let h = [UInt8](head.prefix(headerBytes))
        guard h.count == headerBytes, Array(h[0..<11]) == magic, h[13] == 0, h[14] == 0, h[15] == 0,
              (h[11] == 4 && h[12] == 1) || (h[11] == 1 && h[12] == 0)
        else { throw invalid }
        func be32(_ at: Int) -> Int { (0..<4).reduce(0) { $0 << 8 | Int(h[at + $1]) } }
        let width = be32(16), height = be32(20)
        var body: UInt64 = 0
        for i in 24..<32 { body = body << 8 | UInt64(h[i]) }
        guard (1...maxSide).contains(width), (1...maxSide).contains(height) else { throw invalid }
        let (area, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, area <= maxArea, body == UInt64(area * Int(h[11])) else { throw invalid }
        let info = Info(channels: Int(h[11]), width: width, height: height)
        guard info.bytes <= maxBytes else { throw invalid }
        return info
    }

    static func validate(_ bytes: Data) throws -> Info {
        let info = try header(bytes)
        guard bytes.count == info.bytes else { throw invalid }
        let ok = bytes.withUnsafeBytes { raw -> Bool in
            let p = raw.bindMemory(to: UInt8.self)
            if info.channels == 1 {
                for i in headerBytes..<p.count where p[i] != 0 && p[i] != 255 { return false }
                return true
            }
            var i = headerBytes
            while i < p.count {
                let a = p[i + 3]
                if p[i] > a || p[i + 1] > a || p[i + 2] > a { return false }
                i += 4
            }
            return true
        }
        guard ok else { throw invalid }
        return info
    }

    static func info(_ raw: Any?) -> Info? {
        guard let object = raw as? Object, Set(object.keys) == ["bytes", "channels", "height", "width"],
              let channels = integer(object["channels"]), let width = integer(object["width"]),
              let height = integer(object["height"]), let bytes = integer(object["bytes"]),
              [1, 4].contains(channels), (1...maxSide).contains(width), (1...maxSide).contains(height),
              width * height <= maxArea else { return nil }
        let info = Info(channels: channels, width: width, height: height)
        return info.bytes == bytes && bytes <= maxBytes ? info : nil
    }

    static func integer(_ raw: Any?) -> Int? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return nil }
        let value = n.doubleValue
        guard value.isFinite, value == value.rounded(), abs(value) <= 9_007_199_254_740_991 else { return nil }
        return Int(value)
    }
}

// Closed schema of pro.localResult. Everything is checked before any filtering can launder it.
enum ResultReference {
    static let invalid = AIError("ASSET_INVALID", "工程中的本地处理结果引用无效，已拒绝。")

    static func isReferenceKey(_ key: String) -> Bool {
        key.precomposedStringWithCompatibilityMapping.lowercased().filter { $0.isLetter || $0.isNumber } == "localresult"
    }

    static func check(_ raw: Any?, origin: String?) throws -> [String: ResultRaster.Info] {
        guard let reference = raw as? Object, origin == nil || reference["originDigest"] as? String == origin else {
            throw invalid
        }
        var assets = [String: ResultRaster.Info]()
        for (digest, value) in try LocalResult.validate(reference) {
            guard ProjectDisk.isDigest(digest), let info = ResultRaster.info(value) else { throw invalid }
            assets[digest] = info
        }
        return assets
    }

    static func isV2(_ reference: Object) -> Bool {
        ResultRaster.integer(reference["version"]) == 2
    }

    /// The schema bounds the lock metadata. The store also checks its actual raster,
    /// including the nonempty-mask condition, even when a replay only needs pixels.
    static func lock(_ reference: Object, assets: [String: ResultRaster.Info],
                     read: (String, ResultRaster.Info) throws -> Data) throws -> Data {
        guard let key = reference["lockAsset"] else { return Data() }
        guard let digest = key as? String, let info = assets[digest], info.channels == 1,
              info.width == ResultRaster.integer(reference["width"]),
              info.height == ResultRaster.integer(reference["height"]) else { throw invalid }
        let bytes = try read(digest, info)
        guard bytes.count == info.bytes, bytes.dropFirst(ResultRaster.headerBytes).contains(255) else {
            throw invalid
        }
        return Data(bytes.dropFirst(ResultRaster.headerBytes))
    }

    static func preserves(_ prior: Data, in next: Data, check: LocalCheck = {}) throws -> Bool {
        if prior.isEmpty || prior == next { return true }
        guard prior.count == next.count else { return false }
        return try prior.withUnsafeBytes { (old: UnsafeRawBufferPointer) in
            try next.withUnsafeBytes { (new: UnsafeRawBufferPointer) in
                for offset in 0..<old.count {
                    if offset.isMultiple(of: 65_536) { try check() }
                    if old[offset] == 255 && new[offset] != 255 { return false }
                }
                return true
            }
        }
    }
}

// Content-addressed raster library at <parent>/results/<digest>. The private data root is
// strict (0700/0600). A portable package is only required to be a local, link-free tree.
final class ResultStore {
    let parent: URL
    private let strict: Bool
    private static let missing = AIError("ASSET_INVALID", "结果资产缺失，无法读取。请恢复该工程的结果库或使用经典算法重新处理。")
    private static let damaged = AIError("ASSET_INVALID", "结果资产已损坏或与工程记录不符，请使用经典算法重新处理该步骤。")

    init(parent: URL, strict: Bool) {
        self.parent = parent
        self.strict = strict
    }

    private func translate<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as AIError where ["MISSING", "UNSAFE", "CHANGED", "LIMIT", "INVALID"].contains(error.code) {
            throw error.code == "MISSING" ? Self.missing : Self.damaged
        }
    }

    private func openResults(create: Bool) throws -> Int32? {
        let root = try LocalFile.openPath(parent)
        defer { close(root) }
        if try LocalFile.entry(root, "results") == nil {
            guard create else { return nil }
            guard mkdirat(root, "results", 0o700) == 0 || errno == EEXIST else { throw LocalFile.storage }
        }
        let fd = try LocalFile.openChild(root, "results", directory: true, within: LocalFile.volume(root))
        do {
            let st = try LocalFile.info(fd)
            guard !strict || (st.st_uid == geteuid() && st.st_mode & 0o777 == 0o700) else { throw Self.damaged }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func checkDirectory(_ dir: Int32) throws {
        guard let live = try openResults(create: false) else { throw Self.missing }
        defer { close(live) }
        guard try LocalFile.sameNode(LocalFile.info(dir), LocalFile.info(live)) else { throw Self.damaged }
    }

    func verify(_ digest: String, _ info: ResultRaster.Info, check: () throws -> Void = {}) throws {
        _ = try read(digest, info, check: check)
    }

    func read(_ digest: String, _ info: ResultRaster.Info, check: () throws -> Void = {}) throws -> Data {
        guard ProjectDisk.isDigest(digest) else { throw Self.damaged }
        return try translate {
            guard let dir = try openResults(create: false) else { throw Self.missing }
            defer { close(dir) }
            guard try LocalFile.entry(dir, digest) != nil else { throw Self.missing }
            let (bytes, _) = try LocalFile.readFile(dir, digest, limit: info.bytes,
                                                    within: LocalFile.volume(dir), privateMode: strict,
                                                    checking: check)
            guard bytes.count == info.bytes, ProjectDisk.digest(bytes) == digest,
                  try ResultRaster.validate(bytes) == info else { throw Self.damaged }
            try checkDirectory(dir)
            return bytes
        }
    }

    struct Addition {
        fileprivate let digest: String
        fileprivate let directory: stat
        fileprivate let file: stat
    }

    @discardableResult
    func put(_ digest: String, _ bytes: Data) throws -> Bool {
        try add(digest, bytes) != nil
    }

    /// Captures the identity of each exclusive publication for rollback under the project lock.
    func add(_ digest: String, _ bytes: Data, check: LocalCheck = {}) throws -> Addition? {
        guard ProjectDisk.digest(bytes) == digest else { throw Self.damaged }
        let info = try ResultRaster.validate(bytes)
        return try translate {
            guard let dir = try openResults(create: true) else { throw LocalFile.storage }
            defer { close(dir) }
            let directory = try LocalFile.info(dir)
            if try LocalFile.entry(dir, digest) != nil {
                let (existing, _) = try LocalFile.readFile(dir, digest, limit: info.bytes,
                                                          within: LocalFile.volume(dir), privateMode: strict,
                                                          checking: check)
                guard existing == bytes else { throw Self.damaged }
                try checkDirectory(dir)
                return nil
            }
            let temp = ".yj-\(UUID().uuidString).tmp"
            let fd = openat(dir, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw LocalFile.storage }
            let created = try LocalFile.info(fd)
            defer {
                close(fd)
                if let live = try? LocalFile.entry(dir, temp), LocalFile.sameNode(created, live) {
                    _ = unlinkat(dir, temp, 0)
                }
            }
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    try check()
                    let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), min(1_048_576, raw.count - offset))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw LocalFile.storage }
                    offset += n
                }
            }
            guard fsync(fd) == 0 else { throw LocalFile.storage }
            let (staged, verified) = try LocalFile.readFile(dir, temp, limit: info.bytes,
                                                            privateMode: true, checking: check)
            guard staged == bytes, LocalFile.sameNode(created, verified) else { throw LocalFile.storage }
            try checkDirectory(dir)
            try check()
            guard let live = try LocalFile.entry(dir, temp), LocalFile.sameFile(verified, live) else {
                throw Self.damaged
            }
            let status = renameatx_np(dir, temp, dir, digest, UInt32(RENAME_EXCL))
            if status != 0 {
                guard errno == EEXIST, let same = try? LocalFile.readFile(dir, digest, limit: info.bytes,
                                                                        privateMode: strict).0,
                      same == bytes else { throw LocalFile.storage }
                try checkDirectory(dir)
                return nil
            }
            _ = fsync(dir)
            return Addition(digest: digest, directory: directory, file: created)
        }
    }

    func discard(_ addition: Addition) {
        guard let dir = try? openResults(create: false) else { return }
        defer { close(dir) }
        guard let directory = try? LocalFile.info(dir), LocalFile.sameNode(addition.directory, directory),
              let live = try? LocalFile.entry(dir, addition.digest), live.st_nlink == 1,
              LocalFile.sameNode(addition.file, live) else { return }
        if unlinkat(dir, addition.digest, 0) == 0 { _ = fsync(dir) }
    }
}
