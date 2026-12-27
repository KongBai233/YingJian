import CryptoKit
import Darwin
import Foundation

// Offline, local-only model package manager. A package is accepted only when its manifest is
// byte-identical to a trusted manifest and every listed file matches the trusted length and
// SHA-256. Nothing is downloaded, executed, or taken from the user's chosen folder afterwards.
final class ModelStore {
    private let home: URL
    private let forcedSupport: Bool?
    private static let version = "1.0.0"
    private static let manifestLimit = 4096
    private static let fileLimit = 13_954_944
    private static let busy = AIError("BUSY", "模型正在导入、卸载或使用，请稍后重试。")
    private static let invalid = AIError("MODEL_INVALID", "模型包与受信清单不符、不完整或含有不允许的内容，已拒绝。")
    private static let missing = AIError("MODEL_MISSING", "尚未安装此本地模型。")
    private static let damaged = AIError("MODEL_INVALID", "已安装的模型副本损坏，请先卸载后重新导入。")
    private static let storage = AIError("STORAGE", "无法读写本机模型库，请检查磁盘空间和目录权限。")

    // `supported` only lets native tests exercise the unsupported-device report. Production leaves it nil.
    init(home: URL, supported: Bool? = nil) { self.home = home; forcedSupport = supported }
#if PICKLE_MODELSTORE_TESTING
    // Compiled only into the isolated native test binary (-D PICKLE_MODELSTORE_TESTING).
    // The production app build contains no hook and no way to reach it.
    var beforePublishForTesting: (() throws -> Void)?
#endif

    private enum ReadState {
        case source
        case privateStaging
        case sealedStaging
        case sealedInstalled
    }

    private static func immutable(_ st: stat) -> Bool { st.st_flags & UInt32(UF_IMMUTABLE) != 0 }

    private struct Spec {
        let id: String
        let task: String
        let manifest: Data
        let files: [(path: String, bytes: Int, sha256: String)]
        let notice: String
        let publisher: String
        let license: String
        let use: String

        var total: Int { files.reduce(0) { $0 + $1.bytes } }
        var directories: Set<String> {
            var result = Set<String>()
            for file in files {
                var parts = file.path.split(separator: "/").map(String.init)
                parts.removeLast()
                for index in parts.indices { result.insert(parts[0...index].joined(separator: "/")) }
            }
            return result
        }
        var expectedFiles: [String: Int] {
            var result = ["manifest.json": manifest.count]
            for file in files { result[file.path] = file.bytes }
            return result
        }
    }

    private func spec(_ id: String) throws -> Spec {
        guard TrustedModels.ids.contains(id), let manifest = try? TrustedModels.manifest(id: id),
              manifest.count <= Self.manifestLimit,
              let object = try? JSONSerialization.jsonObject(with: manifest) as? Object,
              object["modelId"] as? String == id, object["modelVersion"] as? String == Self.version,
              let task = object["task"] as? String, let raw = object["files"] as? [Object],
              let rights = object["rights"] as? Object, let origin = object["origin"] as? Object,
              let notice = rights["notice"] as? String, let license = rights["weightsSpdx"] as? String,
              let use = rights["use"] as? String, let publisher = origin["publisher"] as? String
        else { throw Self.invalid }
        var seen = Set<String>()
        var files = [(path: String, bytes: Int, sha256: String)]()
        for item in raw {
            guard let path = item["path"] as? String, let bytes = ResultRaster.integer(item["bytes"]),
                  let sha = item["sha256"] as? String, ProjectDisk.isDigest(sha), (1...Self.fileLimit).contains(bytes),
                  Self.cleanPath(path), seen.insert(path).inserted else { throw Self.invalid }
            files.append((path, bytes, sha))
        }
        guard files.count == 5, !seen.contains("manifest.json") else { throw Self.invalid }
        return Spec(id: id, task: task, manifest: manifest, files: files, notice: notice,
                    publisher: publisher, license: license, use: use)
    }

    private static func cleanPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty, path.utf8.count <= 200, !path.utf8.contains(0), !path.contains("\\"),
              (2...6).contains(parts.count) || parts.count == 1 else { return false }
        return parts.allSatisfy { part in
            !part.isEmpty && part != "." && part != ".." && !part.hasPrefix(".") && part.utf8.count <= 120
        }
    }

    private static var supported: Bool {
        #if arch(arm64)
        return ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 13
        #else
        return false
        #endif
    }

    private func row(_ spec: Spec, status: String) -> Object {
        ["modelId": spec.id, "modelVersion": Self.version, "task": spec.task, "status": status,
         "bytes": spec.total, "notice": spec.notice, "publisher": spec.publisher,
         "license": spec.license, "use": spec.use]
    }

    // MARK: locking

    // Exclusive for install and remove, shared for list and archive. Contention is reported
    // as BUSY instead of blocking the photo queue.
    private func withLock<T>(exclusive: Bool, _ body: (Int32) throws -> T) throws -> T {
        try Stage4Data.validate(home)
        let root = try LocalFile.openPath(home)
        defer { close(root) }
        let fd = openat(root, "models.lock", O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.storage }
        defer { close(fd) }
        let st = try LocalFile.info(fd)
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_uid == geteuid(),
              st.st_mode & 0o777 == 0o600 else { throw LocalFile.unsafe }
        while flock(fd, (exclusive ? LOCK_EX : LOCK_SH) | LOCK_NB) != 0 {
            if errno == EINTR { continue }
            throw errno == EWOULDBLOCK ? Self.busy : Self.storage
        }
        defer { _ = flock(fd, LOCK_UN) }
        guard let live = try LocalFile.entry(root, "models.lock"), LocalFile.sameNode(st, live) else {
            throw LocalFile.changed
        }
        return try body(root)
    }

    // MARK: directory helpers

    private func names(_ fd: Int32) throws -> [String] {
        // A separate open gets its own directory cursor. dup shares the cursor
        // and makes the second identity scan start at end-of-directory.
        let copy = openat(fd, ".", LocalFile.dirFlags)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw Self.storage
        }
        defer { closedir(dir) }
        var result = [String]()
        while true {
            // readdir returns nil both at end-of-directory and on error. Clear errno first and
            // check it immediately so a failed read is never mistaken for a complete scan.
            errno = 0
            guard let entry = readdir(dir) else {
                let code = errno
                guard code == 0 else { throw Self.storage }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if name != "." && name != ".." { result.append(name) }
            guard result.count <= 256 else { throw Self.invalid }
        }
        return result
    }

    /// Removes our own private tree without ever following a link. Sealed files/directories have
    /// UF_IMMUTABLE cleared and owner permissions restored only after the node and owner are verified.
    private func removeTree(_ parent: Int32, _ name: String, directories: Set<String>,
                            prefix: String = "", allowUnknown: Bool = false) throws {
        let volume = try LocalFile.volume(parent)
        guard let st = try LocalFile.entry(parent, name) else { return }
        let path = prefix.isEmpty ? name : prefix + "/" + name
        guard st.st_uid == geteuid() else { throw LocalFile.unsafe }
        if st.st_mode & S_IFMT == S_IFDIR {
            guard allowUnknown || prefix.isEmpty || directories.contains(path) else { throw Self.damaged }
            let fd = try LocalFile.openChild(parent, name, directory: true, within: volume)
            defer { close(fd) }
            let now = try LocalFile.info(fd)
            guard LocalFile.sameNode(st, now), now.st_uid == geteuid() else { throw LocalFile.unsafe }
            if Self.immutable(now) {
                guard fchflags(fd, now.st_flags & ~UInt32(UF_IMMUTABLE)) == 0 else { throw Self.storage }
            }
            guard fchmod(fd, 0o700) == 0 else { throw Self.storage }
            for child in try names(fd) {
                try removeTree(fd, child, directories: directories, prefix: prefix.isEmpty ? "." : path, allowUnknown: allowUnknown)
            }
            guard let live = try LocalFile.entry(parent, name), LocalFile.sameNode(now, live),
                  unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw Self.storage }
        } else if st.st_mode & S_IFMT == S_IFREG {
            let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Self.storage }
            do {
                let now = try LocalFile.info(fd)
                guard LocalFile.sameNode(st, now), now.st_uid == geteuid(), now.st_mode & S_IFMT == S_IFREG else {
                    throw LocalFile.unsafe
                }
                if Self.immutable(now) {
                    guard fchflags(fd, now.st_flags & ~UInt32(UF_IMMUTABLE)) == 0 else { throw Self.storage }
                }
                guard fchmod(fd, 0o600) == 0 else { throw Self.storage }
            } catch {
                close(fd)
                throw error
            }
            close(fd)
            guard let live = try LocalFile.entry(parent, name), LocalFile.sameNode(st, live),
                  unlinkat(parent, name, 0) == 0 else { throw Self.storage }
        } else {
            // Symlinks and other non-regular entries are unlinked without following them.
            guard let live = try LocalFile.entry(parent, name), LocalFile.sameNode(st, live),
                  unlinkat(parent, name, 0) == 0 else { throw Self.storage }
        }
    }

    private func cleanOrphans(_ modelsFD: Int32) throws {
        let directories = Set(try TrustedModels.ids.flatMap { id in
            try spec(id).directories.map { "./" + $0 }
        })
        for name in try names(modelsFD) where name.hasPrefix(".stage-") {
            let suffix = String(name.dropFirst(7))
            guard let id = UUID(uuidString: suffix), id.uuidString == suffix else { continue }
            try removeTree(modelsFD, name, directories: directories, allowUnknown: true)
        }
    }

    /// Opens an existing private managed directory, never creating or following anything.
    /// `models` and `<id>` stay 0700; installed `1.0.0` packages must be sealed (0500 + immutable).
    private func openManaged(_ parent: Int32, _ name: String, sealed: Bool = false) throws -> Int32? {
        guard try LocalFile.entry(parent, name) != nil else { return nil }
        let fd = try LocalFile.openChild(parent, name, directory: true, within: LocalFile.volume(parent))
        do {
            let st = try LocalFile.info(fd)
            guard st.st_uid == geteuid(), st.st_mode & 0o777 == (sealed ? 0o500 : 0o700),
                  !sealed || Self.immutable(st) else { throw LocalFile.unsafe }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    // MARK: package reading

    /// Reads and fully verifies one package tree from a directory descriptor.
    /// Returns the exact load body: UInt32BE manifest length, manifest, then the five files.
    private func readPackage(_ root: Int32, _ spec: Spec, state: ReadState, check: () throws -> Void) throws -> Data {
        let volume = try LocalFile.volume(root)
        let rootInfo = try LocalFile.info(root)
        let expectedFiles = spec.expectedFiles
        let expectedDirs = spec.directories

        func rootValid(_ info: stat) -> Bool {
            switch state {
            case .source:
                return true
            case .privateStaging:
                return info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
            case .sealedStaging:
                return info.st_uid == geteuid() && info.st_mode & 0o777 == 0o500
            case .sealedInstalled:
                return info.st_uid == geteuid() && info.st_mode & 0o777 == 0o500 && Self.immutable(info)
            }
        }
        guard rootValid(rootInfo) else { throw Self.invalid }

        func scan() throws -> [String] {
            var found = [String]()
            var seenFiles = Set<String>(), seenDirs = Set<String>()
            func walk(_ fd: Int32, _ prefix: String, _ depth: Int) throws {
                guard depth <= 6 else { throw Self.invalid }
                for name in try names(fd).sorted() {
                    try check()
                    let path = prefix.isEmpty ? name : prefix + "/" + name
                    guard !name.hasPrefix("."), let st = try LocalFile.entry(fd, name) else { throw Self.invalid }
                    switch st.st_mode & S_IFMT {
                    case S_IFDIR:
                        guard expectedDirs.contains(path), seenDirs.insert(path).inserted else { throw Self.invalid }
                        switch state {
                        case .source:
                            break
                        case .privateStaging:
                            guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else { throw Self.invalid }
                        case .sealedStaging, .sealedInstalled:
                            guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o500, Self.immutable(st) else {
                                throw Self.invalid
                            }
                        }
                        let child = try LocalFile.openChild(fd, name, directory: true, within: volume)
                        defer { close(child) }
                        guard LocalFile.sameNode(st, try LocalFile.info(child)) else { throw LocalFile.changed }
                        found.append("D|\(path)|\(st.st_ino)")
                        try walk(child, path, depth + 1)
                    case S_IFREG:
                        // Regular files only: no executable bit, no extra hard links, no scripts or libraries.
                        guard let size = expectedFiles[path], seenFiles.insert(path).inserted, st.st_nlink == 1,
                              Int(st.st_size) == size, st.st_mode & 0o111 == 0 else { throw Self.invalid }
                        switch state {
                        case .source:
                            break
                        case .privateStaging:
                            guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o600 else { throw Self.invalid }
                        case .sealedStaging, .sealedInstalled:
                            guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o400, Self.immutable(st) else {
                                throw Self.invalid
                            }
                        }
                        found.append("F|\(path)|\(st.st_ino)|\(st.st_size)|\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec)|\(st.st_ctimespec.tv_sec).\(st.st_ctimespec.tv_nsec)")
                    default:
                        throw Self.invalid
                    }
                }
            }
            try walk(root, "", 0)
            guard seenFiles == Set(expectedFiles.keys), seenDirs == expectedDirs else { throw Self.invalid }
            return found
        }

        let before = try scan()
        let privateMode: Bool
        if case .privateStaging = state { privateMode = true } else { privateMode = false }

        func read(_ path: String, _ size: Int, _ sha: String?) throws -> Data {
            let parts = path.split(separator: "/").map(String.init)
            var fds = [Int32]()
            defer { fds.forEach { close($0) } }
            var current = root
            for part in parts.dropLast() {
                let next = try LocalFile.openChild(current, part, directory: true, within: volume)
                fds.append(next)
                current = next
            }
            let (bytes, _) = try LocalFile.readFile(current, parts[parts.count - 1], limit: size, within: volume,
                                                    privateMode: privateMode, checking: check)
            guard bytes.count == size, sha == nil || ProjectDisk.digest(bytes) == sha else { throw Self.invalid }
            return bytes
        }

        let manifest = try read("manifest.json", spec.manifest.count, nil)
        guard manifest == spec.manifest else { throw Self.invalid }
        var body = Data()
        var length = UInt32(manifest.count).bigEndian
        withUnsafeBytes(of: &length) { body.append(contentsOf: $0) }
        body.append(manifest)
        for file in spec.files { body.append(try read(file.path, file.bytes, file.sha256)) }
        try check()
        // The tree and the root must be exactly what was first inspected.
        let endRoot = try LocalFile.info(root)
        guard try scan() == before, LocalFile.sameNode(rootInfo, endRoot), rootValid(endRoot) else { throw LocalFile.changed }
        return body
    }

    // MARK: public API

    func list() throws -> [Object] {
        try withLock(exclusive: false) { root in
            try TrustedModels.ids.map { id in
                let spec = try self.spec(id)
                guard Self.supported else { return row(spec, status: "unsupported") }
                do {
                    guard let models = try openManaged(root, "models") else { return row(spec, status: "missing") }
                    defer { close(models) }
                    guard let dir = try openManaged(models, id) else { return row(spec, status: "missing") }
                    defer { close(dir) }
                    guard let package = try openManaged(dir, Self.version, sealed: true) else { return row(spec, status: "missing") }
                    defer { close(package) }
                    _ = try readPackage(package, spec, state: .sealedInstalled, check: {})
                    return row(spec, status: "installed")
                } catch {
                    return row(spec, status: "invalid")
                }
            }
        }
    }

    func archive(id: String, version: String, check: LocalCheck) throws -> Data {
        guard version == Self.version, TrustedModels.ids.contains(id) else { throw AIError.invalid }
        let spec = try self.spec(id)
        return try withLock(exclusive: false) { root in
            guard Self.supported else { throw AIError("UNSUPPORTED", "此 Mac 不支持本地模型，请使用经典算法。") }
            do {
                guard let models = try openManaged(root, "models") else { throw Self.missing }
                defer { close(models) }
                guard let dir = try openManaged(models, id) else { throw Self.missing }
                defer { close(dir) }
                guard let package = try openManaged(dir, version, sealed: true) else { throw Self.missing }
                defer { close(package) }
                let body = try readPackage(package, spec, state: .sealedInstalled, check: check)
                _ = try TrustedModels.validate(archive: body, id: id)
                return body
            } catch let error as AIError where ["CANCELLED", "STALE", "BUSY", "MODEL_MISSING"].contains(error.code) {
                throw error
            } catch { throw Self.damaged }
        }
    }

    func install(from url: URL, check: LocalCheck, probe: (String, Data) throws -> Void) throws -> Object {
        try check()
        guard Self.supported else { throw AIError("UNSUPPORTED", "此 Mac 不支持本地模型，请使用经典算法。") }
        guard url.isFileURL, !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) else {
            throw Self.invalid
        }
        do { try Stage4Data.excludeLegacy(url) } catch { throw Self.invalid }
        let physical = Stage4Data.physical(url)
        let managed = Stage4Data.physical(home)
        guard !LocalFile.encloses(managed, physical), !LocalFile.encloses(physical, managed) else { throw Self.invalid }
        return try withLock(exclusive: true) { root in
            let source: Int32
            do { source = try LocalFile.openPath(URL(fileURLWithPath: physical, isDirectory: true)) }
            catch { throw Self.invalid }
            defer { close(source) }
            _ = try LocalFile.volume(source)
            let manifest: Data
            do { manifest = try LocalFile.readFile(source, "manifest.json", limit: Self.manifestLimit,
                                                   within: LocalFile.volume(source), checking: check).0 }
            catch let error as AIError where error.code == "CANCELLED" || error.code == "STALE" { throw error }
            catch { throw Self.invalid }
            guard let id = TrustedModels.ids.first(where: { (try? TrustedModels.manifest(id: $0)) == manifest }) else {
                throw Self.invalid
            }
            let spec = try self.spec(id)
            let archive: Data
            do { archive = try readPackage(source, spec, state: .source, check: check) }
            catch let error as AIError where ["CANCELLED", "STALE", "BUSY", "STORAGE"].contains(error.code) { throw error }
            catch { throw Self.invalid }
            do {
                let reopened = try LocalFile.openPath(url)
                defer { close(reopened) }
                guard try LocalFile.sameNode(LocalFile.info(source), LocalFile.info(reopened)) else { throw Self.invalid }
                _ = try TrustedModels.validate(archive: archive, id: id)
            } catch { throw Self.invalid }

            let modelsFD = try LocalFile.privateDirectory(root, "models")
            defer { close(modelsFD) }
            try cleanOrphans(modelsFD)
            // Same trusted content that is already installed is an idempotent success.
            if let dir = try openManaged(modelsFD, id) {
                defer { close(dir) }
                let package: Int32?
                do { package = try openManaged(dir, Self.version, sealed: true) }
                catch { throw Self.damaged }
                if let package = package {
                    defer { close(package) }
                    let installed: Data
                    do { installed = try readPackage(package, spec, state: .sealedInstalled, check: check) }
                    catch let error as AIError where ["CANCELLED", "STALE", "BUSY"].contains(error.code) { throw error }
                    catch { throw Self.damaged }
                    guard installed == archive else { throw Self.damaged }
                    return row(spec, status: "installed")
                }
                guard try names(dir).isEmpty else { throw Self.damaged }
            }

            let stageName = ".stage-\(UUID().uuidString)"
            guard mkdirat(modelsFD, stageName, 0o700) == 0,
                  let stage = try openManaged(modelsFD, stageName) else { throw Self.storage }
            let stageInfo = try LocalFile.info(stage)
            let stageDirectories = Set(spec.directories.map { "./" + $0 })
            var published = false
            defer {
                close(stage)
                if !published, let live = try? LocalFile.entry(modelsFD, stageName), LocalFile.sameNode(stageInfo, live) {
                    try? removeTree(modelsFD, stageName, directories: stageDirectories, allowUnknown: true)
                }
            }
            try write(archive, spec: spec, into: stage)
            try check()
            guard try readPackage(stage, spec, state: .privateStaging, check: check) == archive else { throw Self.invalid }
            do { try probe(id, archive) }
            catch let error as AIError { throw error }
            catch { throw Self.invalid }
            // The probe only sees the in-memory archive. Seal the staged tree and strictly re-read it
            // after the probe returns; tampering before this point is refused here.
            do {
                try sealAndVerifyStage(stage, stageInfo, models: modelsFD, stageName: stageName,
                                       spec: spec, archive: archive, check: check)
            } catch let error as AIError where ["CANCELLED", "STALE", "BUSY", "STORAGE"].contains(error.code) {
                throw error
            } catch { throw Self.invalid }
            let dirExisted = try LocalFile.entry(modelsFD, id) != nil
            let dir = try LocalFile.privateDirectory(modelsFD, id)
            let dirInfo = try LocalFile.info(dir)
            defer {
                close(dir)
                if !published, !dirExisted, let live = try? LocalFile.entry(modelsFD, id),
                   LocalFile.sameNode(dirInfo, live) {
                    _ = unlinkat(modelsFD, id, AT_REMOVEDIR)
                }
            }
            do {
                guard LocalFile.sameNode(stageInfo, try LocalFile.info(stage)),
                      let live = try LocalFile.entry(modelsFD, stageName), LocalFile.sameNode(stageInfo, live),
                      LocalFile.sameNode(dirInfo, try LocalFile.info(dir)),
                      let liveDir = try LocalFile.entry(modelsFD, id), LocalFile.sameNode(dirInfo, liveDir) else {
                    throw Self.storage
                }
            } catch let error as AIError where ["CANCELLED", "STALE", "BUSY", "STORAGE"].contains(error.code) {
                throw error
            } catch { throw Self.invalid }
            try check()
            // Atomic rename, post-publish verification under the exclusive lock, and rollback on any
            // inconsistency are shared with the batch path.
            try commitSealedStage(stage: stage, stageInfo: stageInfo, models: modelsFD, dir: dir,
                                  dirInfo: dirInfo, id: id, spec: spec, archive: archive,
                                  stageName: stageName, directories: stageDirectories, dirExisted: dirExisted)
            published = true
            return row(spec, status: "installed")
        }
    }

    private func write(_ archive: Data, spec: Spec, into stage: Int32) throws {
        func put(_ path: String, _ bytes: Data) throws {
            let parts = path.split(separator: "/").map(String.init)
            var fds = [Int32]()
            defer { fds.forEach { close($0) } }
            var current = stage
            for part in parts.dropLast() {
                let next = try LocalFile.privateDirectory(current, part)
                fds.append(next)
                current = next
            }
            let fd = openat(current, parts[parts.count - 1], O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Self.storage }
            defer { close(fd) }
            try bytes.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Self.storage }
                    offset += n
                }
            }
            guard fsync(fd) == 0 else { throw Self.storage }
        }
        var offset = 4 + spec.manifest.count
        try put("manifest.json", spec.manifest)
        for file in spec.files {
            try put(file.path, archive.subdata(in: archive.startIndex + offset..<archive.startIndex + offset + file.bytes))
            offset += file.bytes
        }
        func sync(_ fd: Int32) throws {
            for name in try names(fd) {
                guard let st = try LocalFile.entry(fd, name), st.st_mode & S_IFMT == S_IFDIR else { continue }
                let child = try LocalFile.openChild(fd, name, directory: true)
                defer { close(child) }
                try sync(child)
            }
            guard fsync(fd) == 0 else { throw Self.storage }
        }
        try sync(stage)
    }

    // MARK: sealing and publication

    /// Bottom-up kernel immutability for a private staged tree. No links are followed and every node
    /// must still be the exact same owner-owned node inspected. Only the top stage stays non-immutable
    /// (but mode 0500) until after the rename, so its own flag never blocks the move.
    private func sealStagedTree(_ stage: Int32, _ stageInfo: stat) throws {
        let volume = try LocalFile.volume(stage)
        func seal(_ fd: Int32, _ expected: stat, depth: Int) throws {
            guard depth <= 7 else { throw Self.invalid }
            let current = try LocalFile.info(fd)
            guard LocalFile.sameNode(expected, current), current.st_uid == geteuid(),
                  current.st_mode & S_IFMT == S_IFDIR else { throw Self.invalid }
            for name in try names(fd).sorted() {
                guard let entry = try LocalFile.entry(fd, name), entry.st_uid == geteuid() else { throw Self.invalid }
                switch entry.st_mode & S_IFMT {
                case S_IFDIR:
                    let child = try LocalFile.openChild(fd, name, directory: true, within: volume)
                    defer { close(child) }
                    let info = try LocalFile.info(child)
                    guard LocalFile.sameNode(entry, info), info.st_uid == geteuid() else { throw Self.invalid }
                    try seal(child, entry, depth: depth + 1)
                    guard fchmod(child, 0o500) == 0, fchflags(child, UInt32(UF_IMMUTABLE)) == 0 else {
                        throw Self.storage
                    }
                case S_IFREG:
                    let child = try LocalFile.openChild(fd, name, directory: false, within: volume)
                    defer { close(child) }
                    let info = try LocalFile.info(child)
                    guard LocalFile.sameNode(entry, info), info.st_uid == geteuid(), info.st_nlink == 1 else {
                        throw Self.invalid
                    }
                    guard fchmod(child, 0o400) == 0, fchflags(child, UInt32(UF_IMMUTABLE)) == 0 else {
                        throw Self.storage
                    }
                default:
                    throw Self.invalid
                }
            }
            let after = try LocalFile.info(fd)
            guard LocalFile.sameNode(expected, after) else { throw Self.invalid }
        }
        let top = try LocalFile.info(stage)
        guard LocalFile.sameNode(stageInfo, top), top.st_uid == geteuid(), top.st_mode & S_IFMT == S_IFDIR else {
            throw Self.invalid
        }
        try seal(stage, stageInfo, depth: 0)
        guard fchmod(stage, 0o500) == 0 else { throw Self.storage }
    }

    private func sealAndVerifyStage(_ stage: Int32, _ stageInfo: stat, models: Int32, stageName: String,
                                    spec: Spec, archive: Data, check: LocalCheck) throws {
        try sealStagedTree(stage, stageInfo)
        guard try readPackage(stage, spec, state: .sealedStaging, check: check) == archive else { throw Self.invalid }
        guard LocalFile.sameNode(stageInfo, try LocalFile.info(stage)),
              let live = try LocalFile.entry(models, stageName), LocalFile.sameNode(stageInfo, live) else {
            throw Self.storage
        }
    }

    /// Atomically renames a sealed stage into the managed namespace, then verifies the live published
    /// tree under the still-held exclusive lock. Any failure after the rename is rolled back before
    /// returning a storage error, so no caller can observe an unverified copy.
    private func commitSealedStage(stage: Int32, stageInfo: stat, models: Int32, dir: Int32, dirInfo: stat,
                                   id: String, spec: Spec, archive: Data, stageName: String,
                                   directories: Set<String>, dirExisted: Bool) throws {
        var renamed = false
        do {
            guard LocalFile.sameNode(stageInfo, try LocalFile.info(stage)),
                  let live = try LocalFile.entry(models, stageName), LocalFile.sameNode(stageInfo, live),
                  LocalFile.sameNode(dirInfo, try LocalFile.info(dir)),
                  let liveDir = try LocalFile.entry(models, id), LocalFile.sameNode(dirInfo, liveDir) else {
                throw Self.storage
            }
#if PICKLE_MODELSTORE_TESTING
            if let hook = beforePublishForTesting { try hook() }
#endif
            guard LocalFile.sameNode(stageInfo, try LocalFile.info(stage)),
                  let stillLive = try LocalFile.entry(models, stageName), LocalFile.sameNode(stageInfo, stillLive),
                  LocalFile.sameNode(dirInfo, try LocalFile.info(dir)),
                  let stillDir = try LocalFile.entry(models, id), LocalFile.sameNode(dirInfo, stillDir) else {
                throw Self.storage
            }
            // macOS requires write permission on a moved directory itself. The top stage mode is
            // opened to 0700 only for renameatx_np; children remain immutable, and any top-level or
            // content change in this short window is caught by the locked re-read immediately below.
            guard fchmod(stage, 0o700) == 0,
                  renameatx_np(models, stageName, dir, Self.version, UInt32(RENAME_EXCL)) == 0 else {
                throw Self.storage
            }
            renamed = true
            // Seal the published top directory while still holding the exclusive lock.
            let top = try LocalFile.info(stage)
            guard LocalFile.sameNode(stageInfo, top), top.st_uid == geteuid(),
                  fchmod(stage, 0o500) == 0, fchflags(stage, UInt32(UF_IMMUTABLE)) == 0 else {
                throw Self.storage
            }
            guard let livePublished = try openManaged(dir, Self.version, sealed: true) else { throw Self.storage }
            defer { close(livePublished) }
            let publishedInfo = try LocalFile.info(livePublished)
            guard LocalFile.sameNode(stageInfo, publishedInfo),
                  try readPackage(livePublished, spec, state: .sealedInstalled, check: {}) == archive,
                  fsync(livePublished) == 0, fsync(dir) == 0, fsync(models) == 0 else {
                throw Self.storage
            }
            return
        } catch {
            if renamed {
                try? rollbackPublished(models: models, dir: dir, dirInfo: dirInfo, id: id,
                                        directories: directories, dirExisted: dirExisted,
                                        stage: stage, stageInfo: stageInfo)
            }
            throw Self.storage
        }
    }

    private func rollbackPublished(models: Int32, dir: Int32, dirInfo: stat, id: String,
                                   directories: Set<String>, dirExisted: Bool,
                                   stage: Int32, stageInfo: stat) throws {
        let top = try LocalFile.info(stage)
        guard LocalFile.sameNode(stageInfo, top), top.st_uid == geteuid(), top.st_mode & S_IFMT == S_IFDIR else {
            throw Self.storage
        }
        if Self.immutable(top) {
            guard fchflags(stage, top.st_flags & ~UInt32(UF_IMMUTABLE)) == 0 else { throw Self.storage }
        }
        guard fchmod(stage, 0o700) == 0 else { throw Self.storage }
        guard LocalFile.sameNode(dirInfo, try LocalFile.info(dir)),
              let liveDir = try LocalFile.entry(models, id), LocalFile.sameNode(dirInfo, liveDir) else {
            throw Self.storage
        }
        let trash = ".stage-\(UUID().uuidString)"
        guard renameat(dir, Self.version, models, trash) == 0 else { throw Self.storage }
        try removeTree(models, trash, directories: directories, allowUnknown: true)
        if !dirExisted, let live = try LocalFile.entry(models, id), LocalFile.sameNode(dirInfo, live),
           try names(dir).isEmpty {
            guard unlinkat(models, id, AT_REMOVEDIR) == 0 else { throw Self.storage }
        }
        _ = fsync(models)
    }

    func remove(id: String, version: String) throws {
        guard version == Self.version, TrustedModels.ids.contains(id) else { throw AIError.invalid }
        try withLock(exclusive: true) { root in
            guard let modelsFD = try openManaged(root, "models") else { return }
            defer { close(modelsFD) }
            try cleanOrphans(modelsFD)
            guard let dir = try openManaged(modelsFD, id) else { return }
            defer { close(dir) }
            if let top = try LocalFile.entry(dir, version) {
                guard top.st_uid == geteuid(), top.st_mode & S_IFMT == S_IFDIR else { throw Self.damaged }
                let fd = try LocalFile.openChild(dir, version, directory: true, within: LocalFile.volume(dir))
                do {
                    let now = try LocalFile.info(fd)
                    guard LocalFile.sameNode(top, now), now.st_uid == geteuid() else { throw LocalFile.unsafe }
                    if Self.immutable(now) {
                        guard fchflags(fd, now.st_flags & ~UInt32(UF_IMMUTABLE)) == 0 else { throw Self.storage }
                    }
                    guard fchmod(fd, 0o700) == 0 else { throw Self.storage }
                    guard let live = try LocalFile.entry(dir, version), LocalFile.sameNode(top, live) else {
                        throw LocalFile.changed
                    }
                } catch {
                    close(fd)
                    throw error
                }
                close(fd)
                // Rename first: the model leaves the managed namespace atomically, then the
                // private copy is unsealed/reclaimed without ever following a link.
                let trash = ".stage-\(UUID().uuidString)"
                guard renameat(dir, version, modelsFD, trash) == 0 else { throw Self.storage }
                try removeTree(modelsFD, trash, directories: Set(try spec(id).directories.map { "./" + $0 }),
                               allowUnknown: true)
            }
            // Only a directory that is now empty is removed. Unknown entries are never walked.
            if try names(dir).isEmpty { _ = unlinkat(modelsFD, id, AT_REMOVEDIR) }
            _ = fsync(modelsFD)
        }
    }
}

// MARK: batch import (contract 8-B2 section 1)

private struct BatchFault: Error { let reason: LocalImportReason }
private struct BatchStop: Error { let code: String }

// Reports are built from enums only. No path, file name, digest or raw error leaves this file.
extension ModelStore: LocalModelBatchInstalling {
    private static let scanLimit = 256
    private static let stopCodes: Set<String> = ["CANCELLED", "STALE", "BUSY", "TIMEOUT", "ISOLATION"]

    private struct Candidate {
        let name: String?          // nil: the selected folder itself
        let node: stat
        var modelId: String?
        var spec: Spec?
        var result: LocalImportItem.Result?
        var reason: LocalImportReason?
    }

    private var platformSupported: Bool { forcedSupport ?? Self.supported }

    /// Maps any error to either a per-package failure or a global stop.
    private static func fault(_ error: Error, otherwise: LocalImportReason,
                              unsafe: LocalImportReason = .restricted) -> Error {
        if error is BatchFault || error is BatchStop { return error }
        guard let e = error as? AIError else { return BatchFault(reason: otherwise) }
        if stopCodes.contains(e.code) { return BatchStop(code: e.code) }
        switch e.code {
        case "STORAGE": return BatchFault(reason: .storage)
        case "UNSAFE": return BatchFault(reason: unsafe)
        case "MISSING": return BatchFault(reason: .missingFiles)
        default: return BatchFault(reason: otherwise)
        }
    }

    private func probeFault(_ error: Error) -> Error {
        if error is BatchFault || error is BatchStop { return error }
        if let e = error as? AIError {
            if Self.stopCodes.contains(e.code) { return BatchStop(code: e.code) }
            if e.code == "STORAGE" { return BatchFault(reason: .storage) }
        }
        return BatchFault(reason: .selfTest)
    }

    /// Names of the direct entries, nil when there are more than `limit`. Own cursor, never follows anything.
    private func entries(_ fd: Int32, limit: Int) throws -> [String]? {
        let copy = openat(fd, ".", LocalFile.dirFlags)
        guard copy >= 0, let dir = fdopendir(copy) else {
            if copy >= 0 { close(copy) }
            throw Self.storage
        }
        defer { closedir(dir) }
        var result = [String]()
        while true {
            // Nil from readdir means end-of-directory only when errno is still zero. An I/O error
            // must stop discovery as STORAGE, never look like an empty or shorter complete scan.
            errno = 0
            guard let entry = readdir(dir) else {
                let code = errno
                guard code == 0 else { throw Self.storage }
                break
            }
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            guard name != ".", name != ".." else { continue }
            result.append(name)
            if result.count > limit { return nil }
        }
        return result
    }

    /// Classifies a source package that readPackage refused. Link or unreadable beats extra content,
    /// extra content beats missing items, missing items beat changed content.
    private func diagnose(_ root: Int32, _ spec: Spec, volume: String, check: LocalCheck) throws -> LocalImportReason {
        var restricted = false, structure = false, missing = false, mismatch = false
        let sizes = spec.expectedFiles, directories = spec.directories
        var digests = [String: String]()
        for file in spec.files { digests[file.path] = file.sha256 }
        var seenFiles = Set<String>(), seenDirs = Set<String>()

        func walk(_ fd: Int32, _ prefix: String, _ depth: Int) throws {
            guard depth <= 6, let list = try entries(fd, limit: Self.scanLimit) else { structure = true; return }
            for name in list.sorted() {
                try check()
                let path = prefix.isEmpty ? name : prefix + "/" + name
                guard let st = try LocalFile.entry(fd, name) else { structure = true; continue }
                if sizes[path] != nil { seenFiles.insert(path) }
                if directories.contains(path) { seenDirs.insert(path) }
                switch st.st_mode & S_IFMT {
                case S_IFLNK:
                    restricted = true
                case S_IFDIR:
                    guard directories.contains(path) else { structure = true; continue }
                    do {
                        let child = try LocalFile.openChild(fd, name, directory: true, within: volume)
                        defer { close(child) }
                        try walk(child, path, depth + 1)
                    } catch let error as AIError where error.code == "UNSAFE" { restricted = true }
                case S_IFREG:
                    guard let size = sizes[path] else { structure = true; continue }
                    guard st.st_nlink == 1 else { restricted = true; continue }
                    guard st.st_mode & 0o111 == 0 else { structure = true; continue }
                    guard Int(st.st_size) == size else { mismatch = true; continue }
                    do {
                        let bytes = try LocalFile.readFile(fd, name, limit: size, within: volume, checking: check).0
                        let same = path == "manifest.json" ? bytes == spec.manifest : ProjectDisk.digest(bytes) == digests[path]
                        if !same { mismatch = true }
                    } catch let error as AIError {
                        if Self.stopCodes.contains(error.code) || error.code == "STORAGE" { throw error }
                        if error.code == "UNSAFE" { restricted = true } else { mismatch = true }
                    }
                default:
                    structure = true
                }
            }
        }
        try walk(root, "", 0)
        if seenFiles != Set(sizes.keys) || seenDirs != directories { missing = true }
        if restricted { return .restricted }
        if structure { return .structure }
        if missing { return .missingFiles }
        _ = mismatch
        return .mismatch
    }

    func installBatch(from url: URL, check: LocalCheck, probe: (String, Data) throws -> Void) throws -> LocalImportBatch {
        try check()
        let restricted = LocalImportBatch(items: [], interrupted: false, errorCode: "MODEL_INVALID", reason: .restricted)
        guard url.isFileURL, !url.pathComponents.contains(where: { $0.lowercased().hasSuffix(".app") }) else { return restricted }
        do { try Stage4Data.excludeLegacy(url) } catch { return restricted }
        let physical = Stage4Data.physical(url)
        let managed = Stage4Data.physical(home)
        guard !LocalFile.encloses(managed, physical), !LocalFile.encloses(physical, managed) else { return restricted }
        do {
            return try withLock(exclusive: true) { root in
                try self.runBatch(root, physical: physical, check: check, probe: probe)
            }
        } catch let error as AIError where Self.stopCodes.contains(error.code) {
            throw error
        } catch {
            return LocalImportBatch(items: [], interrupted: false, errorCode: "STORAGE", reason: .storage)
        }
    }

    private func runBatch(_ root: Int32, physical: String, check: LocalCheck,
                          probe: (String, Data) throws -> Void) throws -> LocalImportBatch {
        let restricted = LocalImportBatch(items: [], interrupted: false, errorCode: "MODEL_INVALID", reason: .restricted)
        let rootURL = URL(fileURLWithPath: physical, isDirectory: true)
        let source: Int32, volume: String, sourceInfo: stat, sourcePath: String
        do {
            source = try LocalFile.openPath(rootURL)
        } catch { return restricted }
        defer { close(source) }
        do {
            volume = try LocalFile.volume(source)
            sourceInfo = try LocalFile.info(source)
            sourcePath = try LocalFile.path(source)
            try LocalFile.checkFlags(source, sourceInfo)
        } catch { return restricted }

        func rootStable() -> Bool {
            guard let again = try? LocalFile.openPath(rootURL) else { return false }
            defer { close(again) }
            guard let now = try? LocalFile.info(again) else { return false }
            return LocalFile.sameNode(sourceInfo, now)
        }
        guard rootStable() else { return restricted }

        // 1. Discover candidates. A manifest.json entry in the selected folder means single package, never a scan.
        var cands = [Candidate]()
        var stopped: String?
        func finish() -> LocalImportBatch {
            let items = cands.enumerated().map { offset, c -> LocalImportItem in
                let result = c.result ?? .unprocessed
                return LocalImportItem(modelId: c.modelId, candidateIndex: offset + 1, result: result,
                                       reason: result == .failed ? (c.reason ?? .storage) : nil)
            }
            return LocalImportBatch(items: items, interrupted: stopped != nil, errorCode: stopped, reason: nil)
        }
        do {
            if try LocalFile.entry(source, "manifest.json") != nil {
                cands.append(Candidate(name: nil, node: sourceInfo, modelId: nil, spec: nil, result: nil, reason: nil))
            } else {
                guard let list = try entries(source, limit: Self.scanLimit) else {
                    return LocalImportBatch(items: [], interrupted: false, errorCode: "LIMIT", reason: .scanLimit)
                }
                for name in list.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                    do { try check() }
                    catch let error as AIError where Self.stopCodes.contains(error.code) {
                        // Already-discovered candidates stay in the report; unscanned names are never invented.
                        guard !cands.isEmpty else { throw error }
                        stopped = error.code
                        return finish()
                    }
                    guard let st = try LocalFile.entry(source, name), st.st_mode & S_IFMT == S_IFDIR,
                          !name.lowercased().hasSuffix(".app") else { continue }
                    // The selected root is not the only path guarded by the legacy-folder rule:
                    // every direct child directory must pass the same folded component check before opening.
                    let candidateURL = URL(fileURLWithPath: sourcePath, isDirectory: true).appendingPathComponent(name, isDirectory: true)
                    do {
                        try Stage4Data.excludeLegacy(candidateURL)
                    } catch {
                        cands.append(Candidate(name: name, node: st, modelId: nil, spec: nil, result: .failed, reason: .restricted))
                        continue
                    }
                    var candidate = Candidate(name: name, node: st, modelId: nil, spec: nil, result: nil, reason: nil)
                    do {
                        let child = try LocalFile.openChild(source, name, directory: true, within: volume)
                        defer { close(child) }
                        guard LocalFile.sameNode(st, try LocalFile.info(child)) else { throw LocalFile.changed }
                        let actual = try LocalFile.path(child)
                        guard actual == sourcePath + "/" + name,
                              try LocalFile.volume(child) == volume else { throw LocalFile.changed }
                        try Stage4Data.excludeLegacy(URL(fileURLWithPath: actual, isDirectory: true))
                        guard try LocalFile.entry(child, "manifest.json") != nil else { continue }
                    } catch let error as AIError where Self.stopCodes.contains(error.code) {
                        throw error
                    } catch {
                        // Cannot tell whether it holds a package: report it, never pretend the folder is empty.
                        candidate.result = .failed
                        candidate.reason = .restricted
                    }
                    cands.append(candidate)
                }
            }
        } catch let error as AIError where Self.stopCodes.contains(error.code) {
            guard !cands.isEmpty else { throw error }
            stopped = error.code
            return finish()
        } catch let error as AIError where error.code == "STORAGE" {
            throw error
        } catch { return restricted }
        if stopped != nil { return finish() }
        guard !cands.isEmpty else { return LocalImportBatch(items: [], interrupted: false, errorCode: nil, reason: nil) }

        func withCandidate<T>(_ c: Candidate, _ body: (Int32) throws -> T) throws -> T {
            guard let name = c.name else { return try body(source) }
            let fd = try LocalFile.openChild(source, name, directory: true, within: volume)
            defer { close(fd) }
            guard LocalFile.sameNode(c.node, try LocalFile.info(fd)) else { throw LocalFile.changed }
            return try body(fd)
        }
        func stable(_ c: Candidate) throws {
            guard rootStable() else { throw LocalFile.changed }
            if let name = c.name {
                guard let live = try LocalFile.entry(source, name), LocalFile.sameNode(c.node, live) else { throw LocalFile.changed }
            }
        }
        func mark(_ i: Int, _ error: Error, otherwise: LocalImportReason) -> String? {
            switch Self.fault(error, otherwise: otherwise) {
            case let fault as BatchFault:
                cands[i].result = .failed
                cands[i].reason = fault.reason
                return nil
            case let stop as BatchStop:
                return stop.code
            default:
                cands[i].result = .failed
                cands[i].reason = otherwise
                return nil
            }
        }

        // 2. Identify every candidate from its manifest bytes before anything is written. Folder names are never used.
        identify: for i in cands.indices where cands[i].result == nil {
            do {
                try check()
                let c = cands[i]
                let manifest: Data = try withCandidate(c) { (fd: Int32) throws -> Data in
                    guard let st = try LocalFile.entry(fd, "manifest.json") else { throw LocalFile.missing }
                    switch st.st_mode & S_IFMT {
                    case S_IFREG: break
                    case S_IFLNK: throw LocalFile.unsafe
                    default: throw BatchFault(reason: .structure)
                    }
                    do { return try LocalFile.readFile(fd, "manifest.json", limit: Self.manifestLimit, within: volume, checking: check).0 }
                    catch let error as AIError where ["LIMIT", "INVALID"].contains(error.code) { throw BatchFault(reason: .untrusted) }
                }
                guard let id = TrustedModels.ids.first(where: { (try? TrustedModels.manifest(id: $0)) == manifest }),
                      let spec = try? self.spec(id) else { throw BatchFault(reason: .untrusted) }
                cands[i].modelId = id
                cands[i].spec = spec
            } catch {
                if let code = mark(i, error, otherwise: .mismatch) { stopped = code; break identify }
            }
        }
        if stopped != nil { return finish() }
        var groups = [String: [Int]]()
        for (i, c) in cands.enumerated() where c.result == nil { if let id = c.modelId { groups[id, default: []].append(i) } }
        for (_, group) in groups where group.count > 1 {
            for i in group { cands[i].result = .failed; cands[i].reason = .duplicate }
        }

        // 3. One package at a time: verify the source, compare the managed copy, stage, probe, publish.
        var modelsFD: Int32 = -1
        defer { if modelsFD >= 0 { close(modelsFD) } }
        func modelsDirectory() throws -> Int32 {
            if modelsFD >= 0 { return modelsFD }
            do {
                let fd = try LocalFile.privateDirectory(root, "models")
                do { try cleanOrphans(fd) } catch { close(fd); throw error }
                modelsFD = fd
                return fd
            } catch { throw Self.fault(error, otherwise: .managedInvalid, unsafe: .managedInvalid) }
        }

        func process(_ i: Int) throws {
            try check()
            let c = cands[i]
            guard let id = c.modelId, let spec = c.spec else { throw BatchFault(reason: .untrusted) }
            let archive: Data
            do {
                archive = try withCandidate(c) { (fd: Int32) throws -> Data in
                    do { return try readPackage(fd, spec, state: .source, check: check) }
                    catch let error as AIError where Self.stopCodes.contains(error.code) || error.code == "STORAGE" { throw error }
                    catch { throw BatchFault(reason: try diagnose(fd, spec, volume: volume, check: check)) }
                }
                try stable(c)
                _ = try TrustedModels.validate(archive: archive, id: id)
            } catch { throw Self.fault(error, otherwise: .mismatch) }
            guard platformSupported else { throw BatchFault(reason: .unsupported) }

            let models = try modelsDirectory()
            do {
                if let dir = try openManaged(models, id) {
                    defer { close(dir) }
                    if let package = try openManaged(dir, Self.version, sealed: true) {
                        defer { close(package) }
                        let installed: Data
                        do { installed = try readPackage(package, spec, state: .sealedInstalled, check: check) }
                        catch let error as AIError where Self.stopCodes.contains(error.code) || error.code == "STORAGE" { throw error }
                        catch { throw BatchFault(reason: .managedInvalid) }
                        guard installed == archive else { throw BatchFault(reason: .managedInvalid) }
                        cands[i].result = .skipped
                        return
                    }
                    guard try names(dir).isEmpty else { throw BatchFault(reason: .managedInvalid) }
                }
            } catch { throw Self.fault(error, otherwise: .managedInvalid, unsafe: .managedInvalid) }

            let stageName = ".stage-\(UUID().uuidString)"
            var stage: Int32 = -1
            var stageInfo = stat()
            do {
                guard mkdirat(models, stageName, 0o700) == 0, let fd = try openManaged(models, stageName) else { throw Self.storage }
                stage = fd
                stageInfo = try LocalFile.info(fd)
            } catch { throw Self.fault(error, otherwise: .storage, unsafe: .storage) }
            let stageDirectories = Set(spec.directories.map { "./" + $0 })
            var published = false
            defer {
                close(stage)
                if !published, let live = try? LocalFile.entry(models, stageName), LocalFile.sameNode(stageInfo, live) {
                    try? removeTree(models, stageName, directories: stageDirectories, allowUnknown: true)
                }
            }
            do {
                try write(archive, spec: spec, into: stage)
                try check()
                guard try readPackage(stage, spec, state: .privateStaging, check: check) == archive else { throw Self.storage }
            } catch { throw Self.fault(error, otherwise: .storage, unsafe: .storage) }
            do { try probe(id, archive) } catch { throw probeFault(error) }
            // The probe only sees the in-memory archive. Seal the staged tree and strictly re-read it
            // after the probe returns; tampering before this point is refused here.
            do {
                try sealAndVerifyStage(stage, stageInfo, models: models, stageName: stageName,
                                       spec: spec, archive: archive, check: check)
            } catch { throw Self.fault(error, otherwise: .storage, unsafe: .storage) }
            do {
                let dirExisted = try LocalFile.entry(models, id) != nil
                let dir = try LocalFile.privateDirectory(models, id)
                let dirInfo = try LocalFile.info(dir)
                defer {
                    close(dir)
                    if !published, !dirExisted, let live = try? LocalFile.entry(models, id),
                       LocalFile.sameNode(dirInfo, live) {
                        _ = unlinkat(models, id, AT_REMOVEDIR)
                    }
                }
                guard LocalFile.sameNode(stageInfo, try LocalFile.info(stage)),
                      let live = try LocalFile.entry(models, stageName), LocalFile.sameNode(stageInfo, live),
                      LocalFile.sameNode(dirInfo, try LocalFile.info(dir)),
                      let liveDir = try LocalFile.entry(models, id), LocalFile.sameNode(dirInfo, liveDir) else {
                    throw Self.storage
                }
                try check()
                try commitSealedStage(stage: stage, stageInfo: stageInfo, models: models, dir: dir,
                                      dirInfo: dirInfo, id: id, spec: spec, archive: archive,
                                      stageName: stageName, directories: stageDirectories, dirExisted: dirExisted)
                published = true
            } catch { throw Self.fault(error, otherwise: .storage, unsafe: .storage) }
            // Published. Nothing after this line may turn the success into a failure.
            cands[i].result = .installed
        }

        run: for i in cands.indices where cands[i].result == nil {
            do { try process(i) }
            catch { if let code = mark(i, error, otherwise: .storage) { stopped = code; break run } }
        }
        return finish()
    }
}
