import Foundation
import Darwin
import ImageIO

final class MaterialStore {
    private enum Kind: String, CaseIterable, Codable {
        case recipe, cube, background, reference, sticker

        static func detect(_ name: String, category: String) -> Kind? {
            let ext = (name as NSString).pathExtension.lowercased()
            let detected: Kind
            switch ext {
            case "json": detected = .recipe
            case "cube": detected = .cube
            case "png":
                if category == "sticker" { detected = .sticker }
                else if category == "reference" { detected = .reference }
                else { detected = .background }
            case "jpg", "jpeg":
                if category == "sticker" { return nil }
                detected = category == "reference" ? .reference : .background
            default: return nil
            }
            return category == "auto" || category == detected.rawValue ? detected : nil
        }

        var limit: Int {
            switch self {
            case .recipe: return 24 * 1024 * 1024
            case .cube: return 16 * 1024 * 1024
            case .background, .reference, .sticker: return 32 * 1024 * 1024
            }
        }
    }

    private enum Status: String, Codable { case ready, missing, changed, invalid, unsafe }
    private enum License: String, Codable { case unknown, own, cc0, commercial, noncommercial }

    private struct Node: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let volume: String
        init(_ fd: Int32) throws {
            let info = try LocalFile.info(fd)
            device = info.st_dev
            inode = info.st_ino
            volume = try LocalFile.volume(fd)
        }
    }

    private struct Binding: Codable, Equatable {
        let rootId: UUID
        let path: String
        let node: Node
        let category: String
    }

    private struct Root: Codable {
        var binding: Binding
        var authorization: UUID
        var status: Status
        var id: UUID { binding.rootId }
        var category: String { binding.category }

        var object: Object {
            ["rootId": id.uuidString, "label": MaterialStore.label((binding.path as NSString).lastPathComponent),
             "category": category, "status": status.rawValue]
        }
    }

    private struct Stamp: Codable, Equatable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let mtime: Int
        let mtimeNS: Int
        let ctime: Int
        let ctimeNS: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            mtime = info.st_mtimespec.tv_sec
            mtimeNS = info.st_mtimespec.tv_nsec
            ctime = info.st_ctimespec.tv_sec
            ctimeNS = info.st_ctimespec.tv_nsec
        }
    }

    private struct Item: Codable {
        let id: UUID
        let rootId: UUID
        var version: UUID
        var components: [String]
        let kind: Kind
        let digest: String
        var stamp: Stamp
        var status: Status
        var favorite: Bool
        var license: License
        let width: Int
        let height: Int
        let recipeName: String?

        var label: String { MaterialStore.label(components.last ?? "") }
        var identity: Excluded { Excluded(rootId: rootId, components: components, digest: digest) }

        func object(duplicates: Int) -> Object {
            ["id": id.uuidString, "version": version.uuidString, "kind": kind.rawValue,
             "rootId": rootId.uuidString, "label": label, "status": status.rawValue,
             "favorite": favorite, "license": license.rawValue, "duplicates": status == .ready ? duplicates : 0,
             "width": width, "height": height, "size": stamp.size]
        }
    }

    private struct Excluded: Codable, Hashable {
        let rootId: UUID
        let components: [String]
        let digest: String
    }

    private struct Index: Codable {
        var schema = 1
        var roots = [Root]()
        var entries = [Item]()
        var excluded = [Excluded]()
    }

    private struct Inspection {
        var width = 0
        var height = 0
        var recipeName: String? = nil
        var thumbnail: AIGenPNG? = nil
    }

    private struct Counts { var added = 0; var skipped = 0; var invalid = 0 }

    private static let indexLimit = 16 * 1024 * 1024
    private static let thumbLimit = 256 * 1024
    private static let cacheLimit = 64 * 1024 * 1024
    private static let invalid = AIError("INVALID", "素材参数或文件格式无效。")
    private static let stale = AIError("STALE", "素材版本已失效，请刷新后重试。")
    private static let cancelled = AIError("CANCELLED", "素材扫描已取消。")
    private static let busy = AIError("BUSY", "素材正在处理中，请稍后重试。")
    private let directory: URL
    private let worker = NSLock()
    private let control = NSLock()
    private var activeScan: UUID?
    private var scanCancelled = false

    init(directory: URL) { self.directory = directory }

    func perform(_ op: String, data: Object, urls: [URL]) throws -> Object {
        if op == "materialCancel" {
            try Self.keys(data, ["scanId"])
            guard urls.isEmpty else { throw Self.invalid }
            let scan = try Self.uuid(data["scanId"])
            control.lock()
            defer { control.unlock() }
            guard activeScan == scan else { throw Self.stale }
            scanCancelled = true
            return ["ok": true, "cancelled": true]
        }
        let scan: UUID? = ["materialAdd", "materialRefresh", "materialRelocateRoot"].contains(op)
            ? try Self.uuid(data["scanId"]) : nil
        return try work(scan) {
            try withIndex { fd, index, revision in
                if let scan {
                    return try scanOperation(op, data: data, urls: urls, scan: scan,
                                             fd: fd, index: &index, revision: revision)
                }
                switch op {
                case "materialList":
                    guard urls.isEmpty else { throw Self.invalid }
                    return try list(data, index: index)
                case "materialThumbnail", "materialUpdate":
                    guard urls.isEmpty else { throw Self.invalid }
                    try Self.keys(data, op == "materialUpdate" ? ["id", "version", "kind", "favorite", "license"] :
                        ["id", "version", "kind"])
                    let selection = try selected(data, index)
                    if op == "materialUpdate" {
                        guard let favorite = data["favorite"] as? NSNumber, CFGetTypeID(favorite) == CFBooleanGetTypeID(),
                              let rawLicense = data["license"] as? String, let license = License(rawValue: rawLicense)
                        else { throw Self.invalid }
                        let current = index.entries[selection]
                        // Invalid rows remain manageable without reopening their source.
                        if current.status == .ready {
                            _ = try consume(selection, fd: fd, index: &index, revision: revision)
                        }
                        index.entries[selection].favorite = favorite.boolValue
                        index.entries[selection].license = license
                        try publish(index, fd: fd, revision: revision)
                        return ["ok": true, "item": itemObject(index.entries[selection], index: index)]
                    }
                    let (bytes, inspected) = try consume(selection, fd: fd, index: &index, revision: revision)
                    let thumb = try thumbnail(bytes, inspected: inspected, item: index.entries[selection], fd: fd)
                    return ["ok": true, "thumb": "data:image/png;base64," + thumb.base64EncodedString()]
                case "materialRelocate":
                    try Self.keys(data, ["id", "version", "kind"])
                    return try relocate(try selected(data, index), url: Self.selection(urls),
                                        fd: fd, index: &index, revision: revision)
                case "materialRemove":
                    guard urls.isEmpty else { throw Self.invalid }
                    return try remove(data, fd: fd, index: &index, revision: revision)
                default: throw Self.invalid
                }
            }
        }
    }

    func resolve(id: String, version: String, kind: String) throws -> Data {
        try work(nil) {
            try withIndex { fd, index, revision in
                let selection = try selected(["id": id, "version": version, "kind": kind], index)
                return try consume(selection, fd: fd, index: &index, revision: revision).0
            }
        }
    }

    // The legacy background picker must never bypass material cleaning.
    func checkExternalBackground(_ url: URL) throws {
        let unsafe = AIError("UNSAFE", "无法确认该图片可通过旧入口导入，请从素材中心选择并清洗。")
        try work(nil) {
            do {
                try withIndex { _, index, _ in
                    try Stage4Data.excludeLegacy(url)
                    let parent = url.deletingLastPathComponent()
                    let name = url.lastPathComponent
                    let folder = try LocalFile.openPath(parent) { fd in
                        guard !index.roots.isEmpty else { return }
                        let node = try Node(fd)
                        guard !index.roots.contains(where: { $0.binding.node == node }) else { throw unsafe }
                    }
                    defer { close(folder) }
                    let canonical = try LocalFile.path(folder)
                    guard !index.roots.contains(where: { LocalFile.encloses($0.binding.path, canonical) })
                    else { throw unsafe }
                    let leaf = try LocalFile.openChild(folder, name, directory: false, within: LocalFile.volume(folder))
                    defer { close(leaf) }
                    let again = try LocalFile.openPath(parent)
                    defer { close(again) }
                    guard try LocalFile.sameNode(LocalFile.info(folder), LocalFile.info(again)),
                          try LocalFile.path(again) == canonical,
                          let entry = try LocalFile.entry(again, name),
                          try LocalFile.sameFile(entry, LocalFile.info(leaf)) else { throw unsafe }
                }
            } catch {
                throw unsafe
            }
        }
    }

    private func work<T>(_ scan: UUID?, _ operation: () throws -> T) throws -> T {
        guard worker.try() else { throw Self.busy }
        defer { worker.unlock() }
        if let scan {
            control.lock()
            activeScan = scan
            scanCancelled = false
            control.unlock()
        }
        defer {
            if scan != nil {
                control.lock()
                activeScan = nil
                control.unlock()
            }
        }
        do { return try operation() }
        catch let error as AIError where error.code == "CANCELLED" && scan != nil {
            if let value = ["ok": true, "cancelled": true] as? T { return value }
            throw error
        }
    }

    private func checkpoint() throws {
        control.lock()
        defer { control.unlock() }
        if scanCancelled && activeScan != nil { throw Self.cancelled }
    }

    private func withIndex<T>(_ operation: (Int32, inout Index, String?) throws -> T) throws -> T {
        try Stage4Data.validate(directory)
        let home = try LocalFile.openPath(directory)
        defer { close(home) }
        let fd = try LocalFile.privateDirectory(home, "materials")
        defer { close(fd) }
        return try LocalFile.withLock(fd, ".lock") { fd in
            let bytes = try LocalFile.readOptional(fd, "index.json", limit: Self.indexLimit, privateMode: true)
            var index = Index()
            if let bytes {
                do {
                    index = try Self.decode(Index.self, bytes: bytes, limit: Self.indexLimit)
                    try validate(index, fd: fd)
                } catch {
                    throw LocalFile.storage
                }
            }
            return try operation(fd, &index, bytes.map(ProjectDisk.digest))
        }
    }

    private static func decode<T: Codable>(_ type: T.Type, bytes: Data, limit: Int) throws -> T {
        try ColorRecipe.checkJSON(bytes, limit: limit)
        let source = try JSONSerialization.jsonObject(with: bytes) as? NSDictionary
        let value = try JSONDecoder().decode(type, from: bytes)
        let canonical = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary
        guard let source, let canonical, source.isEqual(canonical) else { throw LocalFile.storage }
        return value
    }

    private func validate(_ index: Index, fd: Int32) throws {
        guard index.schema == 1, index.roots.count <= 32, index.entries.count <= 5000,
              index.excluded.count <= 10_000 else { throw LocalFile.storage }
        var roots = [UUID: Root]()
        for root in index.roots {
            guard roots.updateValue(root, forKey: root.id) == nil, Self.category(root.category),
                  [.ready, .missing, .unsafe].contains(root.status), root.binding.path.utf8.count < MAXPATHLEN,
                  root.binding.path.hasPrefix("/"), try authorized(root, fd: fd) else { throw LocalFile.storage }
        }
        var ids = Set<UUID>()
        var identities = Set<Excluded>()
        for item in index.entries {
            try Self.checkComponents(item.components)
            guard ids.insert(item.id).inserted, identities.insert(item.identity).inserted,
                  let root = roots[item.rootId], Kind.detect(item.components.last ?? "", category: root.category) == item.kind,
                  ProjectDisk.isDigest(item.digest), (1...Int64(item.kind.limit)).contains(item.stamp.size),
                  (0...8192).contains(item.width), (0...8192).contains(item.height),
                  (item.width > 0 && item.height > 0) == [.background, .reference, .sticker].contains(item.kind),
                  item.recipeName.map({ item.kind == .recipe && $0.unicodeScalars.count <= 64 }) ?? (item.kind != .recipe)
            else { throw LocalFile.storage }
        }
        for item in index.excluded {
            try Self.checkComponents(item.components)
            guard roots[item.rootId] != nil, ProjectDisk.isDigest(item.digest),
                  identities.insert(item).inserted else { throw LocalFile.storage }
        }
    }

    private func authorized(_ root: Root, fd: Int32) throws -> Bool {
        let vault = try LocalFile.openChild(fd, "authorizations", directory: true, within: LocalFile.volume(fd))
        defer { close(vault) }
        let st = try LocalFile.info(vault)
        guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else { throw LocalFile.unsafe }
        let (data, _) = try LocalFile.readFile(vault, root.authorization.uuidString + ".json", limit: 8192,
                                               privateMode: true)
        return try Self.decode(Binding.self, bytes: data, limit: 8192) == root.binding
    }

    private func publish(_ index: Index, fd: Int32, revision: String?, scan: UUID? = nil) throws {
        try validate(index, fd: fd)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(index)
        guard bytes.count <= Self.indexLimit else { throw LocalFile.limitError }
        try LocalFile.publish(fd, "index.json", bytes: bytes, expected: revision, limit: Self.indexLimit) { install in
            control.lock()
            defer { control.unlock() }
            if let scan, activeScan != scan || scanCancelled { throw Self.cancelled }
            try install()
            if scan != nil { activeScan = nil }
        }
    }

    private static func keys(_ data: Object, _ allowed: Set<String>) throws {
        guard Set(data.keys) == allowed else { throw invalid }
    }

    private static func uuid(_ raw: Any?) throws -> UUID {
        guard let text = raw as? String, let id = UUID(uuidString: text), text.utf8.count == 36
        else { throw invalid }
        return id
    }

    private static func integer(_ raw: Any?, _ range: ClosedRange<Int>) throws -> Int {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite,
              n.doubleValue == Double(n.intValue), range.contains(n.intValue) else { throw invalid }
        return n.intValue
    }

    private static func category(_ raw: String) -> Bool { raw == "auto" || Kind(rawValue: raw) != nil }

    private static func selection(_ urls: [URL]) throws -> URL {
        guard urls.count == 1, let url = urls.first, url.isFileURL else { throw invalid }
        return url
    }

    private static func label(_ text: String) -> String {
        guard (try? LocalFile.checkComponent(text)) != nil else { return "素材" }
        return String(text.unicodeScalars.prefix(128))
    }

    private static func checkComponents(_ components: [String]) throws {
        guard (1...9).contains(components.count) else { throw LocalFile.unsafe }
        for name in components {
            try LocalFile.checkComponent(name)
            let folded = Stage4Data.fold(name)
            guard !folded.hasPrefix("."), !package(folded) else { throw LocalFile.unsafe }
            try Stage4Data.excludeLegacy(URL(fileURLWithPath: "/" + name))
        }
    }

    private static func package(_ name: String) -> Bool {
        let ext = (name as NSString).pathExtension
        return ["app", "bundle", "framework", "plugin", "appex", "pkg", "xcodeproj", "xcworkspace",
                "yjproject", "yjportable", "photoslibrary", "photolibrary", "rtfd", "pages", "numbers", "key"].contains(ext)
    }

    private func rootPath(_ url: URL) throws -> String {
        let path = Stage4Data.physical(url)
        let home = Stage4Data.physical(directory)
        let privateArea = LocalFile.encloses(home, path) || LocalFile.encloses(path, home)
        guard path != "/", !privateArea,
              !path.split(separator: "/").contains(where: { Self.package(Stage4Data.fold(String($0))) }),
              !path.split(separator: "/").contains(where: { ["mobile documents", "cloudstorage"].contains(Stage4Data.fold(String($0))) })
        else { throw LocalFile.unsafe }
        do { try Stage4Data.excludeLegacy(url) } catch { throw LocalFile.unsafe }
        return path
    }

    private func openRoot(_ root: Root) throws -> Int32 {
        let url = URL(fileURLWithPath: root.binding.path, isDirectory: true)
        _ = try rootPath(url)
        let fd = try LocalFile.openPath(url)
        do {
            guard try Node(fd) == root.binding.node, try LocalFile.path(fd) == root.binding.path else {
                throw LocalFile.unsafe
            }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    private func chosenRoot(_ url: URL, id: UUID, category: String) throws -> Root {
        _ = try rootPath(url)
        let fd = try LocalFile.openPath(url)
        defer { close(fd) }
        let canonical = try LocalFile.path(fd)
        _ = try rootPath(URL(fileURLWithPath: canonical, isDirectory: true))
        let binding = Binding(rootId: id, path: canonical, node: try Node(fd), category: category)
        return Root(binding: binding, authorization: UUID(), status: .ready)
    }

    private func selected(_ data: Object, _ index: Index) throws -> Int {
        let id = try Self.uuid(data["id"])
        let version = try Self.uuid(data["version"])
        guard let raw = data["kind"] as? String, let kind = Kind(rawValue: raw) else { throw Self.invalid }
        guard let slot = index.entries.firstIndex(where: { $0.id == id }) else { throw LocalFile.missing }
        let item = index.entries[slot]
        guard item.version == version, item.kind == kind else { throw Self.stale }
        return slot
    }

    private func scanOperation(_ op: String, data: Object, urls: [URL], scan: UUID, fd: Int32,
                               index: inout Index, revision: String?) throws -> Object {
        let root: Root
        let old: Root?
        switch op {
        case "materialAdd":
            try Self.keys(data, ["scanId", "category"])
            guard let category = data["category"] as? String, Self.category(category) else { throw Self.invalid }
            guard index.roots.count < 32 else { throw LocalFile.limitError }
            old = nil
            root = try chosenRoot(Self.selection(urls), id: UUID(), category: category)
        case "materialRefresh", "materialRelocateRoot":
            try Self.keys(data, ["scanId", "rootId"])
            let id = try Self.uuid(data["rootId"])
            guard let found = index.roots.first(where: { $0.id == id }) else { throw LocalFile.missing }
            old = found
            if op == "materialRefresh" {
                guard urls.isEmpty else { throw Self.invalid }
                root = found
            } else {
                root = try chosenRoot(Self.selection(urls), id: id, category: found.category)
            }
        default: throw Self.invalid
        }
        if index.roots.contains(where: {
            $0.id != root.id && $0.binding.node == root.binding.node && $0.category == root.category
        }) { throw AIError("INVALID", "该目录已按这个分类添加。") }

        var nextRoot = root
        var result = [Item]()
        var counts = Counts()
        var folder: Int32? = nil
        do { folder = try openRoot(nextRoot) }
        catch let error as AIError where op == "materialRefresh" && ["MISSING", "UNSAFE"].contains(error.code) {
            nextRoot.status = error.code == "MISSING" ? .missing : .unsafe
        }
        let previous = index.entries.filter { $0.rootId == nextRoot.id }
        // Record a fresh version even for identical bytes on every successful refresh.
        var known = Dictionary(uniqueKeysWithValues: previous.map { ($0.identity, $0) })
        let excluded = Set(index.excluded.filter { $0.rootId == nextRoot.id })
        if let folder {
            defer { close(folder) }
            nextRoot.status = .ready
            var remainingBytes = 1024 * 1024 * 1024
            var remainingNames = 10_000
            let room = 5000 - (index.entries.count - previous.count)
            try scanFolder(folder, root: nextRoot, prefix: [], lineage: [try Node(folder)], room: room, remainingBytes: &remainingBytes,
                           remainingNames: &remainingNames, known: &known, excluded: excluded,
                           result: &result, counts: &counts)
            try withVerifiedRoot(nextRoot) { _ in }
        }
        let replacements = Set(result.map { $0.components })
        for var item in known.values {
            item.version = UUID()
            if nextRoot.status != .ready { item.status = nextRoot.status }
            else if folder != nil {
                if replacements.contains(item.components) { item.status = .changed }
                else { item.status = sourceStatus(nextRoot, item) }
            }
            result.append(item)
        }
        index.roots.removeAll { $0.id == nextRoot.id }
        index.roots.append(nextRoot)
        index.entries.removeAll { $0.rootId == nextRoot.id }
        index.entries.append(contentsOf: result)
        guard index.entries.count <= 5000 else { throw LocalFile.limitError }

        let newAuthorization = old?.authorization != nextRoot.authorization
        var vault: Int32?
        var authorizationFile: stat?
        let authName = nextRoot.authorization.uuidString + ".json"
        var installed = false
        defer {
            if let vault {
                if !installed, let authorizationFile, let live = try? LocalFile.entry(vault, authName),
                   LocalFile.sameNode(authorizationFile, live) { _ = unlinkat(vault, authName, 0) }
                close(vault)
            }
        }
        if newAuthorization {
            try checkpoint()
            let dir = try LocalFile.privateDirectory(fd, "authorizations")
            vault = dir
            let bytes = try JSONEncoder().encode(nextRoot.binding)
            try LocalFile.publish(dir, authName, bytes: bytes, expected: nil, limit: 8192)
            authorizationFile = try LocalFile.entry(dir, authName)
        }
        try publish(index, fd: fd, revision: revision, scan: scan)
        installed = true
        if newAuthorization, let old { discardAuthorization(old.authorization, fd: fd) }
        pruneCache(fd, keeping: index.entries)
        return ["ok": true, "rootId": nextRoot.id.uuidString, "added": counts.added,
                "skipped": counts.skipped, "invalid": counts.invalid]
    }

    private func withVerifiedRoot<T>(_ root: Root, _ body: (Int32) throws -> T) throws -> T {
        let fd = try openRoot(root)
        defer { close(fd) }
        return try body(fd)
    }

    private func entries(_ folder: Int32, _ next: (String) throws -> Void) throws {
        let copy = dup(folder)
        guard copy >= 0 else { throw LocalFile.storage }
        guard let stream = fdopendir(copy) else {
            close(copy)
            throw LocalFile.storage
        }
        defer { closedir(stream) }
        while true {
            errno = 0
            guard let row = readdir(stream) else {
                if errno != 0 { throw LocalFile.storage }
                break
            }
            let name = withUnsafeBytes(of: &row.pointee.d_name) {
                String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
            }
            guard let name else { try next(""); continue }
            if name != "." && name != ".." { try next(name) }
        }
    }

    private func scanFolder(_ folder: Int32, root: Root, prefix: [String], lineage: [Node], room: Int,
                            remainingBytes: inout Int, remainingNames: inout Int, known: inout [Excluded: Item],
                            excluded: Set<Excluded>, result: inout [Item], counts: inout Counts) throws {
        try checkpoint()
        var names = [String]()
        try entries(folder) { name in
            try checkpoint()
            guard remainingNames > 0 else { throw LocalFile.limitError }
            remainingNames -= 1
            names.append(name)
        }
        for name in names {
            try checkpoint()
            let components = prefix + [name]
            do { try Self.checkComponents(components) }
            catch { counts.skipped += 1; continue }
            let listing: stat
            do {
                guard let item = try LocalFile.entry(folder, name) else { throw LocalFile.missing }
                listing = item
            } catch {
                counts.invalid += 1
                continue
            }
            if listing.st_mode & S_IFMT == S_IFDIR {
                guard prefix.count < 8 else { throw LocalFile.limitError }
                let child: Int32
                do {
                    let path = try LocalFile.path(folder) + "/" + name
                    try LocalFile.mountsAllow(path)
                    child = try LocalFile.openChild(folder, name, directory: true, within: root.binding.node.volume)
                } catch {
                    counts.invalid += 1
                    continue
                }
                defer { close(child) }
                try scanFolder(child, root: root, prefix: components, lineage: lineage + [try Node(child)], room: room, remainingBytes: &remainingBytes,
                               remainingNames: &remainingNames, known: &known, excluded: excluded,
                               result: &result, counts: &counts)
                continue
            }
            guard let kind = Kind.detect(name, category: root.category) else {
                counts.skipped += 1
                continue
            }
            guard listing.st_size > 0, listing.st_size <= kind.limit else {
                counts.invalid += 1
                continue
            }
            guard listing.st_size <= remainingBytes else { throw LocalFile.limitError }
            remainingBytes -= Int(listing.st_size)
            do {
                try autoreleasepool {
                    let (bytes, info) = try LocalFile.readFile(folder, name, limit: Int(listing.st_size),
                                                               within: root.binding.node.volume, checking: checkpoint)
                    guard LocalFile.sameFile(listing, info) else { throw LocalFile.changed }
                    try verifyLeaf(root, components, info: info, lineage: lineage)
                    let digest = ProjectDisk.digest(bytes)
                    let identity = Excluded(rootId: root.id, components: components, digest: digest)
                    if excluded.contains(identity) { counts.skipped += 1; return }
                    let inspected = try inspect(bytes, kind: kind, name: name)
                    try verifyLeaf(root, components, info: info, lineage: lineage)
                    guard result.count < room else { throw Budget.exhausted }
                    var item = known.removeValue(forKey: identity)
                    if item == nil {
                        item = Item(id: UUID(), rootId: root.id, version: UUID(), components: components, kind: kind,
                                    digest: digest, stamp: Stamp(info), status: .ready, favorite: false, license: .unknown,
                                    width: inspected.width, height: inspected.height, recipeName: inspected.recipeName)
                        counts.added += 1
                    } else {
                        item?.version = UUID()
                        item?.status = .ready
                        item?.stamp = Stamp(info)
                    }
                    if let item { result.append(item) }
                }
            } catch Budget.exhausted {
                throw LocalFile.limitError
            } catch let error as AIError where error.code == "CANCELLED" {
                throw error
            } catch {
                counts.invalid += 1
            }
        }
    }

    private enum Budget: Error { case exhausted }

    // Reopen each component from the authorized root after a read. A still-open
    // descriptor alone is insufficient when an ancestor was renamed or swapped.
    private func withLeaf<T>(_ root: Root, _ components: [String],
                             _ body: (Int32, String, [Node]) throws -> T) throws -> T {
        try Self.checkComponents(components)
        guard let leaf = components.last else { throw LocalFile.unsafe }
        var fd = try openRoot(root)
        defer { close(fd) }
        var lineage = [try Node(fd)]
        for part in components.dropLast() {
            try LocalFile.mountsAllow(try LocalFile.path(fd) + "/" + part)
            let next = try LocalFile.openChild(fd, part, directory: true, within: root.binding.node.volume)
            close(fd)
            fd = next
            lineage.append(try Node(fd))
        }
        return try body(fd, leaf, lineage)
    }

    private func verifyLeaf(_ root: Root, _ components: [String], info: stat, lineage: [Node]) throws {
        try withLeaf(root, components) { fd, name, actual in
            guard lineage == actual, let live = try LocalFile.entry(fd, name), LocalFile.sameFile(info, live) else {
                throw LocalFile.changed
            }
        }
    }

    private func sourceStatus(_ root: Root, _ item: Item) -> Status {
        do {
            return try withLeaf(root, item.components) { fd, name, _ in
                let file = try LocalFile.openChild(fd, name, directory: false, within: root.binding.node.volume)
                defer { close(file) }
                return try Stamp(LocalFile.info(file)) == item.stamp ? .invalid : .changed
            }
        } catch { return Self.status(error) }
    }

    private static func status(_ error: Error) -> Status {
        switch (error as? AIError)?.code {
        case "MISSING": return .missing
        case "CHANGED": return .changed
        case "UNSAFE": return .unsafe
        default: return .invalid
        }
    }

    private func consume(_ slot: Int, fd: Int32, index: inout Index, revision: String?) throws -> (Data, Inspection) {
        let item = index.entries[slot]
        guard item.status == .ready else {
            switch item.status {
            case .missing: throw LocalFile.missing
            case .changed: throw LocalFile.changed
            case .unsafe: throw LocalFile.unsafe
            default: throw Self.invalid
            }
        }
        guard let root = index.roots.first(where: { $0.id == item.rootId }) else { throw LocalFile.storage }
        do {
            return try checkedBytes(root, item)
        } catch {
            let status = Self.status(error)
            index.entries[slot].status = status
            index.entries[slot].version = UUID()
            try publish(index, fd: fd, revision: revision)
            pruneCache(fd, keeping: index.entries)
            switch status {
            case .missing: throw LocalFile.missing
            case .unsafe: throw LocalFile.unsafe
            case .changed: throw LocalFile.changed
            default: throw Self.invalid
            }
        }
    }

    private func checkedBytes(_ root: Root, _ item: Item) throws -> (Data, Inspection) {
        let (bytes, info, lineage) = try readEntry(root, item.components, limit: item.kind.limit)
        guard ProjectDisk.digest(bytes) == item.digest else { throw LocalFile.changed }
        let name = item.components.last ?? ""
        let inspected = try inspect(bytes, kind: item.kind, name: name)
        try verifyLeaf(root, item.components, info: info, lineage: lineage)
        return (bytes, inspected)
    }

    private func readEntry(_ root: Root, _ components: [String], limit: Int) throws -> (Data, stat, [Node]) {
        let (bytes, info, lineage) = try withLeaf(root, components) { fd, name, lineage in
            let (data, info) = try LocalFile.readFile(fd, name, limit: limit, within: root.binding.node.volume,
                                                      checking: checkpoint)
            return (data, info, lineage)
        }
        try verifyLeaf(root, components, info: info, lineage: lineage)
        return (bytes, info, lineage)
    }

    private func inspect(_ bytes: Data, kind: Kind, name: String) throws -> Inspection {
        try checkpoint()
        let result: Inspection
        switch kind {
        case .recipe:
            let look = try ColorRecipe.read(bytes)
            result = Inspection(recipeName: look["name"] as? String)
        case .cube:
            _ = try ColorRecipe.cube(bytes)
            result = Inspection()
        case .background, .reference:
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            let ext = (name as NSString).pathExtension.lowercased()
            let type = (ext == "png" ? "public.png" : "public.jpeg") as CFString
            guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
                  CGImageSourceGetType(source) == type, CGImageSourceGetCount(source) == 1,
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
                  let width = props[kCGImagePropertyPixelWidth] as? Int,
                  let height = props[kCGImagePropertyPixelHeight] as? Int,
                  (1...8192).contains(width), (1...8192).contains(height),
                  width * height <= (kind == .background ? 16_000_000 : 24_000_000)
            else { throw Self.invalid }
            let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
            guard (1...8).contains(orientation) else { throw Self.invalid }
            let thumbnail = try AIGenImage.materialPNG(bytes: bytes, edge: 192)
            result = Inspection(width: orientation >= 5 ? height : width, height: orientation >= 5 ? width : height,
                                thumbnail: thumbnail)
        case .sticker:
            result = try inspectStickerPNG(bytes)
        }
        try checkpoint()
        return result
    }

    // IEEE 802.3 CRC-32 matching PNG chunk checksums (pure Swift; no extra framework import).
    private static let crcTable: [UInt32] = (0..<256).map { index in
        var c = UInt32(index)
        for _ in 0..<8 {
            c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
        }
        return c
    }

    private static func crc32(_ slice: UnsafeRawBufferPointer) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in slice {
            c = crcTable[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset]) << 24 | UInt32(data[offset + 1]) << 16 |
        UInt32(data[offset + 2]) << 8 | UInt32(data[offset + 3])
    }

    private static func readBE16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) << 8 | UInt16(data[offset + 1])
    }

    // Contract §1.2: strict single-frame transparent PNG validation (chunk CRC, no acTL/APNG,
    // no trailing garbage, header alpha or legal pre-IDAT tRNS, >=1 visible & >=1 translucent pixel).
    private func inspectStickerPNG(_ bytes: Data) throws -> Inspection {
        guard (1...33_554_432).contains(bytes.count), bytes.count >= 8 + 12 + 13 + 12 else {
            throw Self.invalid
        }
        let magic: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard Array(bytes.prefix(8)) == magic else { throw Self.invalid }

        var offset = 8
        var chunkIndex = 0
        var width = 0
        var height = 0
        var bitDepth: UInt8 = 0
        var colorType: UInt8 = 0
        var seenPLTE = false
        var plteEntries = 0
        var seenIDAT = false
        var seenTRNS = false
        var hasValidTRNS = false
        var seenIEND = false

        while offset < bytes.count {
            try checkpoint()
            guard bytes.count - offset >= 12 else { throw Self.invalid }
            let length64 = Int64(Self.readBE32(bytes, at: offset))
            let typeBytes = Array(bytes[(offset + 4)..<(offset + 8)])
            guard typeBytes.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) }) else {
                throw Self.invalid
            }
            let typeName = String(decoding: typeBytes, as: UTF8.self)
            guard length64 >= 0, Int64(bytes.count - offset - 12) >= length64 else { throw Self.invalid }
            let length = Int(length64)
            let dataStart = offset + 8
            let dataEnd = dataStart + length
            let expectedCRC = Self.readBE32(bytes, at: dataEnd)
            let actualCRC = bytes.withUnsafeBytes { raw -> UInt32 in
                let slice = UnsafeRawBufferPointer(rebasing: raw[(offset + 4)..<dataEnd])
                return Self.crc32(slice)
            }
            guard actualCRC == expectedCRC else { throw Self.invalid }

            if chunkIndex == 0 {
                guard typeName == "IHDR", length == 13 else { throw Self.invalid }
                width = Int(Self.readBE32(bytes, at: dataStart))
                height = Int(Self.readBE32(bytes, at: dataStart + 4))
                bitDepth = bytes[dataStart + 8]
                colorType = bytes[dataStart + 9]
                let compression = bytes[dataStart + 10]
                let filter = bytes[dataStart + 11]
                let interlace = bytes[dataStart + 12]
                guard (1...8192).contains(width), (1...8192).contains(height),
                      width * height <= 16_000_000,
                      compression == 0, filter == 0, interlace <= 1,
                      [0, 2, 3, 4, 6].contains(colorType)
                else { throw Self.invalid }
                let validDepths: [UInt8]
                switch colorType {
                case 0: validDepths = [1, 2, 4, 8, 16]
                case 3: validDepths = [1, 2, 4, 8]
                default: validDepths = [8, 16]
                }
                guard validDepths.contains(bitDepth) else { throw Self.invalid }
            } else if typeName == "IHDR" || typeName == "acTL" {
                throw Self.invalid
            } else if typeName == "PLTE" {
                guard !seenPLTE, !seenIDAT, !seenTRNS, length > 0, length % 3 == 0, length <= 768 else {
                    throw Self.invalid
                }
                seenPLTE = true
                plteEntries = length / 3
            } else if typeName == "tRNS" {
                guard !seenTRNS, !seenIDAT else { throw Self.invalid }
                seenTRNS = true
                let maxSample = UInt16((1 << Int(bitDepth)) - 1)
                switch colorType {
                case 0:
                    guard length == 2, Self.readBE16(bytes, at: dataStart) <= maxSample else {
                        throw Self.invalid
                    }
                    hasValidTRNS = true
                case 2:
                    guard length == 6,
                          Self.readBE16(bytes, at: dataStart) <= maxSample,
                          Self.readBE16(bytes, at: dataStart + 2) <= maxSample,
                          Self.readBE16(bytes, at: dataStart + 4) <= maxSample else {
                        throw Self.invalid
                    }
                    hasValidTRNS = true
                case 3:
                    guard seenPLTE, (1...plteEntries).contains(length),
                          bytes[dataStart..<dataEnd].contains(where: { $0 < 255 }) else {
                        throw Self.invalid
                    }
                    hasValidTRNS = true
                default:
                    throw Self.invalid
                }
            } else if typeName == "IDAT" {
                seenIDAT = true
            } else if typeName == "IEND" {
                guard length == 0, seenIDAT, dataEnd + 4 == bytes.count else { throw Self.invalid }
                seenIEND = true
            }

            offset = dataEnd + 4
            chunkIndex += 1
        }
        guard seenIEND, offset == bytes.count else { throw Self.invalid }
        guard colorType == 4 || colorType == 6 || hasValidTRNS else { throw Self.invalid }

        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              let type = CGImageSourceGetType(source) as String?, type == "public.png",
              CGImageSourceGetCount(source) == 1,
              let cg = CGImageSourceCreateImageAtIndex(source, 0, options),
              cg.width == width, cg.height == height
        else { throw Self.invalid }

        // Decode to 8-bit sRGB premultiplied RGBA and require both visible and translucent pixels.
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { throw Self.invalid }
        var rgba = Data(count: width * height * 4)
        var drawn = false
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: cs,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue).rawValue)
            else { return }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            drawn = true
        }
        guard drawn else { throw Self.invalid }

        var hasVisible = false
        var hasTransparent = false
        try rgba.withUnsafeBytes { raw in
            let ptr = raw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                if (y & 255) == 0 { try checkpoint() }
                let row = y * width * 4
                for x in 0..<width {
                    let a = ptr[row + x * 4 + 3]
                    if a > 0 { hasVisible = true }
                    if a < 255 { hasTransparent = true }
                    if hasVisible && hasTransparent { break }
                }
                if hasVisible && hasTransparent { break }
            }
        }
        guard hasVisible && hasTransparent else { throw Self.invalid }

        let thumbnail = try AIGenImage.materialPNG(bytes: bytes, edge: 192)
        return Inspection(width: width, height: height, thumbnail: thumbnail)
    }

    private func relocatedComponents(_ url: URL, root: Root) throws -> [String] {
        try Stage4Data.excludeLegacy(url)
        let base = root.binding.path.split(separator: "/")
        let path = Stage4Data.physical(url).split(separator: "/")
        guard path.count > base.count,
              path.prefix(base.count).map({ Stage4Data.fold(String($0)) }) ==
                base.map({ Stage4Data.fold(String($0)) }) else { throw LocalFile.unsafe }
        let components = path.dropFirst(base.count).map(String.init)
        try Self.checkComponents(components)
        return components
    }

    private func relocate(_ slot: Int, url: URL, fd: Int32, index: inout Index, revision: String?) throws -> Object {
        var item = index.entries[slot]
        guard let root = index.roots.first(where: { $0.id == item.rootId }) else { throw LocalFile.storage }
        let components = try relocatedComponents(url, root: root)
        let name = components.last ?? ""
        guard Kind.detect(name, category: root.category) == item.kind else { throw Self.invalid }
        let (bytes, info, lineage) = try readEntry(root, components, limit: item.kind.limit)
        guard ProjectDisk.digest(bytes) == item.digest else { throw LocalFile.changed }
        _ = try inspect(bytes, kind: item.kind, name: name)
        try verifyLeaf(root, components, info: info, lineage: lineage)
        item.components = components
        item.version = UUID()
        item.stamp = Stamp(info)
        item.status = .ready
        let identity = item.identity
        guard !index.entries.contains(where: { $0.id != item.id && $0.identity == identity })
        else { throw AIError("INVALID", "该素材位置已有同内容的索引条目。") }
        index.excluded.removeAll { $0 == identity }
        index.entries[slot] = item
        try publish(index, fd: fd, revision: revision)
        pruneCache(fd, keeping: index.entries)
        return ["ok": true, "item": itemObject(item, index: index)]
    }

    private func remove(_ data: Object, fd: Int32, index: inout Index, revision: String?) throws -> Object {
        let count: Int
        var authorization: UUID?
        if Set(data.keys) == ["rootId"] {
            let id = try Self.uuid(data["rootId"])
            guard let root = index.roots.first(where: { $0.id == id }) else { throw LocalFile.missing }
            authorization = root.authorization
            count = index.entries.filter { $0.rootId == id }.count
            index.roots.removeAll { $0.id == id }
            index.entries.removeAll { $0.rootId == id }
            index.excluded.removeAll { $0.rootId == id }
        } else {
            try Self.keys(data, ["id", "version", "kind"])
            let slot = try selected(data, index)
            guard index.excluded.count < 10_000 else { throw LocalFile.limitError }
            index.excluded.append(index.entries.remove(at: slot).identity)
            count = 1
        }
        try publish(index, fd: fd, revision: revision)
        if let authorization { discardAuthorization(authorization, fd: fd) }
        pruneCache(fd, keeping: index.entries)
        return ["ok": true, "removed": count]
    }

    private func discardAuthorization(_ id: UUID, fd: Int32) {
        guard let vault = try? LocalFile.openChild(fd, "authorizations", directory: true, within: LocalFile.volume(fd))
        else { return }
        defer { close(vault) }
        let name = id.uuidString + ".json"
        if let info = try? LocalFile.entry(vault, name), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 {
            _ = unlinkat(vault, name, 0)
        }
    }

    private func list(_ data: Object, index: Index) throws -> Object {
        try Self.keys(data, ["kind", "rootId", "query", "filter", "offset", "limit"])
        guard let kind = data["kind"] as? String, kind == "all" || Kind(rawValue: kind) != nil,
              let filter = data["filter"] as? String, ["all", "favorite", "invalid", "duplicate"].contains(filter),
              let rawQuery = data["query"] as? String, rawQuery.unicodeScalars.count <= 80
        else { throw Self.invalid }
        let rootId = (data["rootId"] as? String == "all") ? nil : try Self.uuid(data["rootId"])
        let offset = try Self.integer(data["offset"], 0...Int.max)
        let limit = try Self.integer(data["limit"], 1...48)
        let query = Self.searchKey(rawQuery)
        var rootStatus = [UUID: Status]()
        let roots = index.roots.sorted { (Self.searchKey($0.binding.path), $0.id.uuidString) <
            (Self.searchKey($1.binding.path), $1.id.uuidString) }.map { root -> Object in
                var nextRoot = root
                do {
                    try withVerifiedRoot(root) { _ in }
                    nextRoot.status = .ready
                }
                catch { nextRoot.status = Self.status(error) == .missing ? .missing : .unsafe }
                rootStatus[nextRoot.id] = nextRoot.status
                return nextRoot.object
        }
        let items = index.entries.map { original -> Item in
            var item = original
            if let status = rootStatus[item.rootId], status != .ready { item.status = status }
            return item
        }
        let duplicates = Self.duplicates(items)
        var counts = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0.rawValue, 0) })
        let filtered = items.filter { item in
            guard rootId == nil || rootId == item.rootId else { return false }
            if filter == "favorite" && !item.favorite { return false }
            if filter == "invalid" && item.status == .ready { return false }
            if filter == "duplicate" && (item.status != .ready || (duplicates[item.digest] ?? 0) < 2) { return false }
            if !query.isEmpty {
                let labels = [item.label, item.kind.rawValue, item.recipeName ?? "",
                              [.recipe: "配方", .cube: "色表", .background: "背景", .reference: "换装参考", .sticker: "贴纸"][item.kind] ?? ""]
                guard labels.contains(where: { Self.searchKey($0).contains(query) }) else { return false }
            }
            counts[item.kind.rawValue, default: 0] += 1
            return kind == "all" || item.kind.rawValue == kind
        }
        let rows = filtered.sorted { (Self.searchKey($0.label), $0.id.uuidString) <
            (Self.searchKey($1.label), $1.id.uuidString) }.dropFirst(min(offset, filtered.count)).prefix(limit)
        return ["ok": true, "roots": roots, "items": rows.map { $0.object(duplicates: duplicates[$0.digest] ?? 0) },
                "counts": counts, "total": filtered.count]
    }

    private static func searchKey(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    private static func duplicates(_ items: [Item]) -> [String: Int] {
        var counts = [String: Int]()
        for item in items where item.status == .ready { counts[item.digest, default: 0] += 1 }
        return counts
    }

    private func itemObject(_ item: Item, index: Index) -> Object {
        item.object(duplicates: Self.duplicates(index.entries)[item.digest] ?? 0)
    }

    private func cacheName(_ item: Item) -> String { "v1-\(item.kind.rawValue)-\(item.digest).png" }

    private func thumbnail(_ bytes: Data, inspected: Inspection, item: Item, fd: Int32) throws -> Data {
        if item.kind == .reference {
            guard let png = inspected.thumbnail, png.data.count <= Self.thumbLimit else { throw LocalFile.limitError }
            return png.data
        }
        let filename = cacheName(item)
        let cache = try? LocalFile.privateDirectory(fd, "thumbs")
        defer { if let cache { close(cache) } }
        if let cache, let (data, _) = try? LocalFile.readFile(cache, filename, limit: Self.thumbLimit, privateMode: true),
           Self.verifyThumb(data) {
            _ = utimensat(cache, filename, nil, AT_SYMLINK_NOFOLLOW)
            return data
        }
        if let cache, let info = try? LocalFile.entry(cache, filename), info.st_mode & S_IFMT == S_IFREG,
           info.st_nlink == 1, info.st_uid == geteuid() { _ = unlinkat(cache, filename, 0) }
        let png: Data
        if let thumb = inspected.thumbnail {
            png = thumb.data
        } else {
            let side = 32
            let seed = Array(bytes.prefix(32))
            var rgba = Data(capacity: side * side * 4)
            for y in 0..<side {
                for x in 0..<side {
                    let color = item.kind == .cube ? [x * 8, y * 8, (x + y) * 4] :
                        (0..<3).map { 48 + Int(seed[(x / 8 * 3 + y / 8 + $0) % seed.count]) % 160 }
                    rgba.append(contentsOf: color.map(UInt8.init) + [255])
                }
            }
            guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
                  let provider = CGDataProvider(data: rgba as CFData),
                  let image = CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: side * 4, space: cs,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
            else { throw LocalFile.storage }
            let encoded = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(encoded, "public.png" as CFString, 1, nil)
            else { throw LocalFile.storage }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output) else { throw LocalFile.storage }
            png = try AIGenImage.materialPNG(bytes: encoded as Data, edge: 192).data
        }
        guard Self.verifyThumb(png) else { throw LocalFile.limitError }
        if let cache {
            try? LocalFile.publish(cache, filename, bytes: png, expected: nil, limit: Self.thumbLimit)
            pruneCache(fd, keeping: nil)
        }
        return png
    }

    private static func verifyThumb(_ data: Data) -> Bool {
        guard data.count <= thumbLimit, let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...192).contains(w), (1...192).contains(h) else { return false }
        return (try? AIGenImage.checkPNG(data, width: w, height: h)) != nil
    }

    private func pruneCache(_ fd: Int32, keeping items: [Item]?) {
        guard let cache = try? LocalFile.openChild(fd, "thumbs", directory: true, within: LocalFile.volume(fd))
        else { return }
        defer { close(cache) }
        guard let state = try? LocalFile.info(cache), state.st_uid == geteuid(), state.st_mode & 0o777 == 0o700 else { return }
        let authorized = items.map { Set($0.filter { $0.status == .ready && $0.kind != .reference }.map(cacheName)) }
        var files: [(String, stat)] = []
        var total: Int64 = 0
        try? entries(cache) { name in
            let parts = name.split(separator: "-")
            guard parts.count == 3, parts[0] == "v1", Kind(rawValue: String(parts[1])) != nil,
                  name.hasSuffix(".png"), ProjectDisk.isDigest(String(parts[2].dropLast(4))),
                  let stat = try LocalFile.entry(cache, name), stat.st_mode & S_IFMT == S_IFREG,
                  stat.st_uid == geteuid(), stat.st_nlink == 1 else { return }
            files.append((name, stat))
            total += stat.st_size
        }
        files.sort { ($0.1.st_mtimespec.tv_sec, $0.1.st_mtimespec.tv_nsec) <
            ($1.1.st_mtimespec.tv_sec, $1.1.st_mtimespec.tv_nsec) }
        for (name, st) in files where total > Self.cacheLimit || authorized?.contains(name) == false {
            if let current = try? LocalFile.entry(cache, name), LocalFile.sameFile(current, st),
               unlinkat(cache, name, 0) == 0 { total -= st.st_size }
        }
    }
}
