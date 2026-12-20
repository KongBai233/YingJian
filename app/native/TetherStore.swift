import CryptoKit
import Darwin
import Foundation

struct TetherItem: Codable, Equatable {
    let key: String
    let name: String
    let size: Int64
}

struct TetherReceipt {
    let item: TetherItem
    let url: URL
    let sha256: String
    let duplicate: Bool
}

struct TetherPlan {
    let pending: [TetherItem]
    let received: [TetherReceipt]
    let errors: [String]
}

final class TetherStore {
    private struct Identity: Codable, Hashable {
        let device: Int32
        let inode: UInt64
        let born: Int
        let nanoseconds: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            born = info.st_birthtimespec.tv_sec
            nanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private struct Submission: Codable {
        var target: String
        let temporary: UUID
        let owner: Identity
        var name: String { ".yj-tether-\(temporary.uuidString).tmp" }
    }

    private struct Entry: Codable {
        let item: TetherItem
        var sha256: String?
        var file: String?
        var submission: Submission?
        var reason: String?
    }

    private struct Session: Codable {
        let project: UUID
        let deviceID: String
        let simulated: Bool
        let path: String
        let folderID: Identity
        var generation = UUID()
        let baseline: [String: TetherItem]
        var entries: [Entry] = []

        var key: String { TetherStore.sessionKey(project, deviceID) }
    }

    private struct Ledger {
        var sessions: [String: Session] = [:]
        var revision: String?
    }

    private struct Connection {
        let key: String
        let simulated: Bool
        let generation: UUID
        let folder: URL
        var eligible: Set<String>
    }

    private struct Folder {
        let url: URL
        let fd: Int32
        let identity: Identity
    }

    private let directory: URL
    private let dataRoot: URL
    private var active: Connection?
    private static let format = "YJ-tether-1"
    private static let badRecord = Failure("联机恢复记录已损坏或无法读取，已保留原记录。")
    private static let badFolder = Failure("收片目录不可用。请选择已授权的本机普通目录，且不能使用链接或影简数据目录。")
    private static let disconnected = Failure("相机会话已断开或已更新，请重新连接。")

    init(directory: URL) {
        self.directory = directory
        self.dataRoot = directory.deletingLastPathComponent()
    }

    func hasSession(project: UUID, deviceID: String, simulated: Bool) throws -> Bool {
        try Self.checkDevice(deviceID)
        return try withLock { _ in
            try load(simulated).sessions[Self.sessionKey(project, deviceID)] != nil
        }
    }

    func begin(project: UUID, deviceID: String, simulated: Bool, folder: URL,
               catalog: [TetherItem], resume: Bool) throws -> TetherPlan {
        try Self.checkDevice(deviceID)
        guard active == nil else { throw Failure("请先断开当前联机会话。") }
        let key = Self.sessionKey(project, deviceID)
        let plan: (Session, URL, TetherPlan) = try withLock { storeFD in
            var ledger = try load(simulated)
            let previous = ledger.sessions[key]
            if resume && previous == nil { throw Failure("找不到此工程与相机的联机恢复记录。") }
            if !resume && previous != nil { throw Failure("已有联机记录，请选择重新连接并恢复。") }

            let target = try openFolder(folder)
            defer { close(target.fd) }
            let parents = try ancestors(of: target.fd)
            let other = try load(!simulated)
            guard !other.sessions.values.contains(where: {
                parents.contains($0.folderID) || Self.inside($0.path, target.url.path)
            }) else { throw Failure("模拟联机与真实相机必须使用独立的收片目录。") }

            var (items, ordered, errors) = Self.catalogItems(catalog)
            var session = previous ?? Session(project: project, deviceID: deviceID, simulated: simulated,
                                              path: target.url.path, folderID: target.identity, baseline: items)
            guard session.folderID == target.identity, session.path == target.url.path else {
                throw Failure("收片目录与联机记录不符，或原目录已被替换。请重新选择原目录。")
            }
            var pending = [TetherItem]()
            var received = [TetherReceipt]()
            if resume {
                session.generation = UUID()
                var contents = Set<String>()
                var verified = [String: String]()
                for index in session.entries.indices {
                    var entry = session.entries[index]
                    let current = items.removeValue(forKey: entry.item.key)
                    try reconcile(&entry, in: target)
                    if let name = entry.file, let digest = entry.sha256 {
                        if verified[name] == digest || Self.digest(in: target, name: name, size: entry.item.size) == digest {
                            verified[name] = digest
                            if contents.insert(digest).inserted {
                                received.append(Self.receipt(entry, in: target, name: name, digest: digest, duplicate: false))
                            }
                            if let current, current != entry.item {
                                errors.append("\(entry.item.name) · 相机原件记录已变化，已保留本地成片。")
                            }
                            session.entries[index] = entry
                            continue
                        }
                        errors.append("\(entry.item.name) · 本地收片缺失或内容已变更。")
                        entry.file = nil
                    }
                    if let reason = entry.reason { errors.append("\(entry.item.name) · \(reason)") }
                    if current == entry.item { pending.append(entry.item) }
                    else if current == nil { errors.append("\(entry.item.name) · 相机目录中已找不到可安全重试的原件。") }
                    else { errors.append("\(entry.item.name) · 相机原件记录已变化，无法安全重试。") }
                    session.entries[index] = entry
                }
                for item in ordered where items[item.key] != nil {
                    if let old = session.baseline[item.key] {
                        if old != item { errors.append("\(item.name) · 相机基线记录冲突，已跳过。") }
                        continue
                    }
                    session.entries.append(Entry(item: item))
                    pending.append(item)
                }
            }
            try verify(target)
            try save(session, into: &ledger, storeFD: storeFD)
            return (session, target.url, TetherPlan(pending: pending, received: received, errors: errors))
        }
        active = Connection(key: key, simulated: simulated, generation: plan.0.generation,
                            folder: plan.1, eligible: Set(plan.2.pending.map(\.key)))
        return plan.2
    }

    func enqueue(_ item: TetherItem) throws -> Bool {
        try Self.checkItem(item)
        let inserted = try withSession { session, ledger, storeFD, _ in
            if let known = session.baseline[item.key] ?? session.entries.first(where: { $0.item.key == item.key })?.item {
                guard known == item else { throw Failure("相机原件的编号与文件信息冲突。") }
                return false
            }
            session.entries.append(Entry(item: item))
            try save(session, into: &ledger, storeFD: storeFD)
            return true
        }
        if inserted { active?.eligible.insert(item.key) }
        return inserted
    }

    func commit(_ item: TetherItem, data: Data) throws -> TetherReceipt {
        try Self.checkItem(item)
        guard data.count == item.size else { throw Failure("收到的字节数与相机原件不符，请重新接收。") }
        let digest = ProjectDisk.digest(data)
        let receipt = try withSession { session, ledger, storeFD, connection in
            let index = try entryIndex(item, session: session, connection: connection)
            let target = try openFolder(connection.folder)
            defer { close(target.fd) }
            guard target.identity == session.folderID else { throw Self.badFolder }

            var entry = session.entries[index]
            guard entry.sha256 == nil || entry.sha256 == digest else {
                throw Failure("重新接收的内容与已记录的相机原件指纹不符。")
            }
            try reconcile(&entry, in: target)
            if let name = entry.file {
                session.entries[index] = entry
                try save(session, into: &ledger, storeFD: storeFD)
                return Self.receipt(entry, in: target, name: name, digest: digest, duplicate: true)
            }

            entry.sha256 = digest
            entry.reason = nil
            for existing in session.entries where existing.sha256 == digest {
                guard let name = existing.file,
                      Self.digest(in: target, name: name, size: item.size) == digest else { continue }
                try verify(target)
                entry.file = name
                session.entries[index] = entry
                try save(session, into: &ledger, storeFD: storeFD)
                return Self.receipt(entry, in: target, name: name, digest: digest, duplicate: true)
            }
            return try publish(data, entry: entry, index: index, in: target,
                               session: &session, ledger: &ledger, storeFD: storeFD)
        }
        active?.eligible.remove(item.key)
        return receipt
    }

    func fail(_ item: TetherItem, reason: String) throws {
        try withSession { session, ledger, storeFD, connection in
            let index = try entryIndex(item, session: session, connection: connection)
            let label = String(reason.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            session.entries[index].reason = label.isEmpty ? "接收未完成，请重新连接后重试。" : String(label.prefix(256))
            try save(session, into: &ledger, storeFD: storeFD)
        }
    }

    func disconnect() throws {
        // Every mutation is already durable. Unfinished entries remain in the ledger.
        active = nil
    }

    private func withSession<T>(_ body: (inout Session, inout Ledger, Int32, Connection) throws -> T) throws -> T {
        guard let connection = active else { throw Self.disconnected }
        return try withLock { storeFD in
            var ledger = try load(connection.simulated)
            guard var session = ledger.sessions[connection.key], session.generation == connection.generation else {
                throw Self.disconnected
            }
            return try body(&session, &ledger, storeFD, connection)
        }
    }

    private func entryIndex(_ item: TetherItem, session: Session, connection: Connection) throws -> Int {
        guard connection.eligible.contains(item.key),
              let index = session.entries.firstIndex(where: { $0.item == item }),
              session.entries[index].file == nil else {
            throw Failure("该相机原件不在当前会话的待接收清单。")
        }
        return index
    }

    private func publish(_ bytes: Data, entry original: Entry, index: Int, in folder: Folder,
                         session: inout Session, ledger: inout Ledger, storeFD: Int32) throws -> TetherReceipt {
        guard let digest = original.sha256 else { throw Self.badRecord }
        var entry = original
        try verify(folder)
        // Retain the expected source digest even if creating the output fails.
        session.entries[index] = entry
        try save(session, into: &ledger, storeFD: storeFD)

        var next = (1...10_000).makeIterator()
        func candidate() throws -> String {
            while let number = next.next() {
                let name = Self.candidate(entry.item.name, number: number)
                guard Self.safeName(name) else { throw Failure("相机原件的扩展名过长，无法安全避让同名文件。") }
                var info = stat()
                if fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    guard info.st_mode & S_IFMT == S_IFREG else {
                        throw Failure("收片名与链接或非普通文件冲突，请检查收片目录。")
                    }
                    continue
                }
                guard errno == ENOENT else { throw Self.badFolder }
                return name
            }
            throw Failure("同名收片过多，请调整收片目录后重试。")
        }
        let firstName = try candidate()
        let id = UUID()
        let temporary = ".yj-tether-\(id.uuidString).tmp"
        try verify(folder)
        let fd = openat(folder.fd, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure("无法创建联机临时文件，请检查收片目录权限和磁盘空间。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var st = stat()
        guard fstat(fd, &st) == 0 else { throw Failure("无法确认联机临时文件身份。") }
        let owner = Identity(st)
        defer { try? removeTemporary(temporary, owner: owner, in: folder) }

        // Journal the inode before writing any image bytes. A crash before this
        // point can leave an empty reservation whose ownership cannot be proven.
        var submission = Submission(target: firstName, temporary: id, owner: owner)
        entry.submission = submission
        session.entries[index] = entry
        try save(session, into: &ledger, storeFD: storeFD)

        do {
            try file.write(contentsOf: bytes)
            try file.synchronize()
        } catch {
            throw Failure("联机写入未完成，请检查收片目录权限和磁盘空间。")
        }
        guard Self.digest(in: folder, name: temporary, size: entry.item.size) == digest else {
            throw Failure("联机临时文件回读校验失败，请重新接收。")
        }

        while true {
            try verify(folder)
            guard Self.owns(temporary, owner: owner, in: folder) else {
                throw Failure("联机临时文件已变化，请重新接收。")
            }
            if renameatx_np(folder.fd, temporary, folder.fd, submission.target, UInt32(RENAME_EXCL)) == 0 { break }
            guard errno == EEXIST else { throw Failure("无法发布收片，请检查目录权限和磁盘空间。") }
            var conflict = stat()
            if fstatat(folder.fd, submission.target, &conflict, AT_SYMLINK_NOFOLLOW) == 0,
               conflict.st_mode & S_IFMT != S_IFREG {
                throw Failure("收片名与链接或非普通文件冲突，请检查收片目录。")
            }
            submission.target = try candidate()
            entry.submission = submission
            session.entries[index] = entry
            try save(session, into: &ledger, storeFD: storeFD)
        }

        // If this or the ledger update fails, the stored submission can recover the published file.
        guard fsync(folder.fd) == 0 else { throw Failure("收片已写入，目录同步失败，请重新连接核对。") }
        try verify(folder)
        guard Self.digest(in: folder, name: submission.target, size: entry.item.size) == digest else {
            throw Failure("落盘后的收片已变化，请重新连接核对。")
        }
        entry.file = submission.target
        entry.submission = nil
        session.entries[index] = entry
        try save(session, into: &ledger, storeFD: storeFD)
        return Self.receipt(entry, in: folder, name: submission.target, digest: digest, duplicate: false)
    }

    private func reconcile(_ entry: inout Entry, in folder: Folder) throws {
        guard let submission = entry.submission, let digest = entry.sha256 else { return }
        try verify(folder)
        if Self.digest(in: folder, name: submission.target, size: entry.item.size) == digest {
            guard fsync(folder.fd) == 0 else { throw Failure("无法同步已收照片，请重新连接核对。") }
            entry.file = submission.target
            entry.reason = nil
        }
        try removeTemporary(submission.name, owner: submission.owner, in: folder)
        entry.submission = nil
    }

    private func removeTemporary(_ name: String, owner: Identity, in folder: Folder) throws {
        try verify(folder)
        guard Self.owns(name, owner: owner, in: folder) else { return }
        guard unlinkat(folder.fd, name, 0) == 0 || errno == ENOENT else {
            throw Failure("无法清理本次联机临时文件，请检查收片目录权限。")
        }
    }

    private static func owns(_ name: String, owner: Identity, in folder: Folder) -> Bool {
        var info = stat()
        return fstatat(folder.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 &&
            info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1 && Identity(info) == owner
    }

    private static func digest(in folder: Folder, name: String, size: Int64) -> String? {
        let fd = openat(folder.fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size == size else { return nil }
        var hash = SHA256()
        var remaining = Int(size)
        do {
            while remaining > 0 {
                guard let data = try file.read(upToCount: min(remaining, 1_048_576)), !data.isEmpty else { return nil }
                hash.update(data: data)
                remaining -= data.count
            }
            guard (try file.read(upToCount: 1))?.isEmpty != false else { return nil }
        } catch { return nil }
        var latest = stat()
        guard fstatat(folder.fd, name, &latest, AT_SYMLINK_NOFOLLOW) == 0, Identity(info) == Identity(latest),
              latest.st_size == size, latest.st_nlink == 1,
              latest.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              latest.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              latest.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              latest.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec else { return nil }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func openFolder(_ url: URL) throws -> Folder {
        let path = url.path
        guard url.isFileURL, path.hasPrefix("/"), path != "/", !path.utf8.contains(0),
              !url.pathComponents.contains("..") else { throw Self.badFolder }
        let physical = Self.physical(url)
        let root = Self.physical(dataRoot)
        guard !Self.inside(physical.path, root.path) else { throw Self.badFolder }
        do { try Local.check(physical) } catch { throw Self.badFolder }
        let fd = open(physical.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw Self.badFolder }
        do {
            var info = stat()
            var volume = statfs()
            guard fstat(fd, &info) == 0, fstatfs(fd, &volume) == 0,
                  volume.f_flags & UInt32(MNT_LOCAL) != 0, volume.f_flags & UInt32(MNT_RDONLY) == 0,
                  faccessat(fd, ".", W_OK | X_OK, 0) == 0 else { throw Self.badFolder }
            var rootInfo = stat()
            guard lstat(root.path, &rootInfo) == 0,
                  try !ancestors(of: fd).contains(Identity(rootInfo)) else { throw Self.badFolder }
            return Folder(url: physical, fd: fd, identity: Identity(info))
        } catch {
            close(fd)
            throw error
        }
    }

    private func verify(_ folder: Folder) throws {
        let current = try openFolder(folder.url)
        defer { close(current.fd) }
        guard current.identity == folder.identity else { throw Self.badFolder }
    }

    private func ancestors(of fd: Int32) throws -> Set<Identity> {
        var identities = Set<Identity>()
        var current = dup(fd)
        guard current >= 0 else { throw Self.badFolder }
        defer { close(current) }
        for _ in 0..<1024 {
            var info = stat()
            guard fstat(current, &info) == 0 else { throw Self.badFolder }
            if !identities.insert(Identity(info)).inserted { return identities }
            let parent = openat(current, "..", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard parent >= 0 else { throw Self.badFolder }
            close(current)
            current = parent
        }
        throw Self.badFolder
    }

    private static func physical(_ url: URL) -> URL {
        let path = url.path
        let isSystemAlias = ["/tmp", "/var"].contains { path == $0 || path.hasPrefix($0 + "/") }
        return URL(fileURLWithPath: isSystemAlias ? "/private" + path : path, isDirectory: true)
    }

    private static func inside(_ path: String, _ root: String) -> Bool {
        let child = path.precomposedStringWithCanonicalMapping.lowercased()
        let parent = root.precomposedStringWithCanonicalMapping.lowercased()
        return child == parent || child.hasPrefix(parent + "/")
    }

    private func withLock<T>(_ body: (Int32) throws -> T) throws -> T {
        do { try Stage4Data.validate(dataRoot) }
        catch { throw Failure("联机记录需要本机独立数据目录。") }
        let root = Self.physical(dataRoot)
        let recordDir = Self.physical(directory)
        let rootFD = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard rootFD >= 0 else { throw Self.badRecord }
        defer { close(rootFD) }
        guard mkdirat(rootFD, recordDir.lastPathComponent, 0o700) == 0 || errno == EEXIST else { throw Self.badRecord }
        let storeFD = openat(rootFD, recordDir.lastPathComponent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard storeFD >= 0 else { throw Self.badRecord }
        defer { close(storeFD) }
        let lock = openat(storeFD, "session.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Self.badRecord }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { throw Self.badRecord }
        while flock(lock, LOCK_EX) != 0 {
            guard errno == EINTR else { throw Failure("无法锁定联机记录，请稍后重试。") }
        }
        defer { _ = flock(lock, LOCK_UN) }
        return try body(storeFD)
    }

    private func ledgerFile(_ simulated: Bool) -> URL {
        Self.physical(directory).appendingPathComponent(simulated ? "simulation.json" : "camera.json")
    }

    private func load(_ simulated: Bool) throws -> Ledger {
        let url = ledgerFile(simulated)
        do {
            guard try ProjectDisk.exists(url) else { return Ledger() }
            let bytes = try ProjectDisk.read(url)
            let object = try ProjectDisk.decode(bytes, format: Self.format)
            let sessions = try JSONDecoder().decode([String: Session].self,
                                                    from: JSONSerialization.data(withJSONObject: object))
            for (key, session) in sessions {
                guard session.simulated == simulated, key == session.key, session.path.hasPrefix("/"),
                      !session.path.utf8.contains(0) else { throw Self.badRecord }
                try Self.checkDevice(session.deviceID)
                for (key, item) in session.baseline {
                    guard key == item.key else { throw Self.badRecord }
                    try Self.checkItem(item)
                }
                var keys = Set(session.baseline.keys)
                for entry in session.entries {
                    try Self.checkItem(entry.item)
                    guard keys.insert(entry.item.key).inserted,
                          entry.sha256.map(ProjectDisk.isDigest) ?? true else { throw Self.badRecord }
                    if let name = entry.file {
                        guard Self.safeName(name), entry.sha256 != nil, entry.submission == nil else { throw Self.badRecord }
                    }
                    if let submission = entry.submission {
                        guard Self.safeName(submission.target), entry.sha256 != nil else { throw Self.badRecord }
                    }
                }
            }
            return Ledger(sessions: sessions, revision: ProjectDisk.digest(bytes))
        } catch { throw Self.badRecord }
    }

    private func save(_ session: Session, into ledger: inout Ledger, storeFD: Int32) throws {
        ledger.sessions[session.key] = session
        do {
            let payload = try JSONEncoder().encode(ledger.sessions)
            guard let object = try JSONSerialization.jsonObject(with: payload) as? Object else { throw Self.badRecord }
            let bytes = try ProjectDisk.encode(object, format: Self.format)
            try ProjectDisk.write(bytes, to: ledgerFile(session.simulated), replacing: ledger.revision)
            guard fsync(storeFD) == 0 else { throw Self.badRecord }
            ledger.revision = ProjectDisk.digest(bytes)
        } catch {
            throw Failure("无法保存联机恢复记录，请检查数据目录权限和磁盘空间。")
        }
    }

    private static func sessionKey(_ project: UUID, _ device: String) -> String {
        ProjectDisk.digest(Data((project.uuidString + ":" + device).utf8))
    }

    private static func checkDevice(_ device: String) throws {
        guard ProjectDisk.isDigest(device) else { throw Failure("相机缺少可靠的设备标识。") }
    }

    private static func checkItem(_ item: TetherItem) throws {
        guard ProjectDisk.isDigest(item.key), safeName(item.name),
              (1...Int64(ProjectDisk.originalLimit)).contains(item.size) else {
            throw Failure("相机原件标识、文件名或大小无效。")
        }
    }

    private static func safeName(_ name: String) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !name.hasPrefix(".") &&
            name.decomposedStringWithCanonicalMapping.utf8.count <= 255 &&
            name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
    }

    private static func candidate(_ name: String, number: Int) -> String {
        if number == 1 { return name }
        let suffix = "_\(number)"
        let ext = (name as NSString).pathExtension
        let extensionPart = ext.isEmpty ? "" : "." + ext
        var stem = (name as NSString).deletingPathExtension
        while !stem.isEmpty && (stem + suffix + extensionPart).decomposedStringWithCanonicalMapping.utf8.count > 255 {
            stem.removeLast()
        }
        return stem + suffix + extensionPart
    }

    private static func catalogItems(_ items: [TetherItem]) -> ([String: TetherItem], [TetherItem], [String]) {
        var found = [String: TetherItem]()
        var order = [String]()
        var ambiguous = Set<String>()
        var errors = [String]()
        for item in items {
            guard (try? checkItem(item)) != nil else {
                errors.append("相机目录含有标识、名称或大小无效的原件，已跳过。")
                continue
            }
            if ambiguous.contains(item.key) { continue }
            if let old = found[item.key] {
                if old != item {
                    ambiguous.insert(item.key)
                    found.removeValue(forKey: item.key)
                    errors.append("\(item.name) · 相机目录中存在冲突的原件记录，已跳过。")
                }
                continue
            }
            found[item.key] = item
            order.append(item.key)
        }
        return (found, order.compactMap { found[$0] }, errors)
    }

    private static func receipt(_ entry: Entry, in folder: Folder, name: String,
                                digest: String, duplicate: Bool) -> TetherReceipt {
        TetherReceipt(item: entry.item, url: folder.url.appendingPathComponent(name),
                      sha256: digest, duplicate: duplicate)
    }
}
