import AppKit
import Darwin
import Foundation
import UniformTypeIdentifiers

struct ProjectSource {
    let url: URL
    let sha256: String
    let name: String?

    init(url: URL, sha256: String, name: String? = nil) {
        self.url = url
        self.sha256 = sha256
        self.name = name
    }
}

struct ProjectPreviewLimit: LocalizedError {
    var errorDescription: String? { "本批预览过大，请分批打开。" }
}

private struct ProjectPhoto {
    let id: String
    let name: String

    var missing: Object { ["id": id, "name": name, "missing": true] }
    var pending: Object { ["id": id, "name": name, "pending": true] }

    static func list(from state: Object) throws -> [Self] {
        guard let schema = state["schema"] as? NSNumber, CFGetTypeID(schema) != CFBooleanGetTypeID(),
              schema.doubleValue == 2, let raw = state["photos"] as? [Object], raw.count <= 2_000
        else { throw Failure("工程需要版本 2 的状态，每个工程最多支持 2000 张照片。") }
        var seen = Set<String>()
        let forbidden = ["src", "thumb", "px", "url", "path", "sourcePath", "sha256"]
        return try raw.map { item in
            guard let id = item["id"] as? String, !id.isEmpty, id.utf8.count <= 128,
                  let name = item["name"] as? String, !name.isEmpty, name.utf8.count <= 1024,
                  name.rangeOfCharacter(from: .controlCharacters) == nil,
                  forbidden.allSatisfy({ item[$0] == nil }), seen.insert(id).inserted
            else { throw Failure("工程含有无效或重复的照片记录。") }
            return Self(id: id, name: name)
        }
    }
}

private struct ProjectDocument {
    let identity: UUID
    let state: Object
    let photos: [ProjectPhoto]
    let fingerprints: [String: String]
    let backgrounds: [String: BackgroundAssetRef]
    let stickers: [String: StickerAssetRef]
    // Version 2 carries the immutable result-asset table, even when it is empty.
    let resultAssets: [String: ResultRaster.Info]
    let resultUses: [ProjectStatePrivacy.ResultUse]
    var hasV2Result: Bool { resultUses.contains { ResultReference.isV2($0.reference) } }
    let version: Int

    init(identity: UUID, state: Object, fingerprints: [String: String],
         version: Int? = nil, keepV2: Bool = false) throws {
        self.photos = try ProjectPhoto.list(from: state)
        guard let rawPhotos = state["photos"] as? [Object], rawPhotos.allSatisfy({ photo in
                  guard let log = photo["log"] as? [Object], !log.isEmpty,
                        let idx = photo["idx"] as? NSNumber, CFGetTypeID(idx) != CFBooleanGetTypeID(),
                        idx.doubleValue.rounded() == idx.doubleValue,
                        (0..<log.count).contains(idx.intValue)
                  else { return false }
                  if let versions = photo["versions"], !(versions is [Object]) { return false }
                  return true
              }),
              state["batches"] is [Object], let jobs = state["jobs"] as? [Object],
              jobs.allSatisfy({ job in
                  guard let kind = job["kind"] as? String, ["sync", "export"].contains(kind),
                        let rows = job["rows"] as? [Object] else { return false }
                  return rows.allSatisfy { row in
                      guard let id = row["id"] as? String, !id.isEmpty,
                            let item = row["item"] as? Object else { return false }
                      return item["id"] as? String == id
                  }
              })
        else { throw Failure("工程的批次或任务记录不完整，无法恢复。") }
        guard Set(photos.map(\.id)) == Set(fingerprints.keys),
              fingerprints.values.allSatisfy(ProjectDisk.isDigest)
        else { throw Failure("工程的原片指纹清单无效。") }
        // Validate the unfiltered object so a bad reference can never be cleaned into a valid one.
        let uses = try ProjectStatePrivacy.results(in: state, fingerprints: fingerprints)
        var found = [String: ResultRaster.Info]()
        for use in uses {
            for (digest, info) in use.assets {
                if let prior = found[digest], prior != info { throw ResultReference.invalid }
                found[digest] = info
            }
        }
        if version == 1, !found.isEmpty {
            throw AIError("ASSET_INVALID", "版本 1 的工程不能包含本地处理结果，已拒绝。")
        }
        let resolved = version ?? ((found.isEmpty && !keepV2) ? 1 : 2)
        self.version = resolved
        self.resultAssets = found
        self.resultUses = uses
        self.identity = identity
        var references = [String: BackgroundAssetRef]()
        var stickerRefs = [String: StickerAssetRef]()
        self.state = try ProjectStatePrivacy.localState(state, backgrounds: &references, stickers: &stickerRefs)
        self.backgrounds = references
        self.stickers = stickerRefs
        self.fingerprints = fingerprints
    }

    init(_ object: Object, version: Int) throws {
        guard Set(object.keys).isSubset(of: ["identity", "state", "fingerprints", "backgrounds", "resultAssets", "stickers"]),
              let id = object["identity"] as? String, let identity = UUID(uuidString: id),
              let state = object["state"] as? Object, let fingerprints = object["fingerprints"] as? [String: String]
        else { throw Failure("工程清单无效或版本不支持。") }
        try self.init(identity: identity, state: state, fingerprints: fingerprints, version: version)
        if version == 2 {
            // The table must equal exactly what the history references: no missing or extra entry.
            guard let table = object["resultAssets"] as? Object, table.count == resultAssets.count,
                  table.allSatisfy({ pair in
                      guard let expected = resultAssets[pair.key] else { return false }
                      return ResultRaster.info(pair.value) == expected
                  })
            else { throw AIError("ASSET_INVALID", "工程的结果资产表与历史引用不符，已拒绝。") }
        } else if object["resultAssets"] != nil {
            throw AIError("ASSET_INVALID", "版本 1 的工程不能包含结果资产表，已拒绝。")
        }
        if let raw = object["backgrounds"] {
            guard let hashes = raw as? [String: String], hashes == backgrounds.mapValues(\.sha256)
            else { throw Failure("工程背景指纹清单与编辑记录不符。") }
        }
        if let raw = object["stickers"] {
            guard let hashes = raw as? [String: String], !hashes.isEmpty,
                  hashes == stickers.mapValues(\.sha256)
            else { throw AIError("ASSET_INVALID", "工程的贴纸资产表与编辑记录不符，已拒绝。") }
        } else if !stickers.isEmpty {
            throw AIError("ASSET_INVALID", "工程的贴纸资产表与编辑记录不符，已拒绝。")
        }
    }

    var object: Object {
        var result: Object = ["identity": identity.uuidString, "state": state, "fingerprints": fingerprints]
        if !backgrounds.isEmpty { result["backgrounds"] = backgrounds.mapValues(\.sha256) }
        if !stickers.isEmpty { result["stickers"] = stickers.mapValues(\.sha256) }
        if version == 2 { result["resultAssets"] = resultAssets.mapValues(\.object) }
        return result
    }
    func fingerprint(for photo: ProjectPhoto) -> String { fingerprints[photo.id]! }

    var orderedFingerprints: [(id: String, sha256: String)] {
        photos.map { ($0.id, fingerprint(for: $0)) }
    }
}

private struct ProjectEntry {
    let key: UUID
    let identity: UUID
    let location: URL?
    var usedAt: Double
    var links: [String: [String: String]]
    var backgroundLinks: [String: [String: String]] = [:]
    var automatic: ProjectDocument?
    var portableJobs: [String: [Object]] = [:]

    var name: String { location?.deletingPathExtension().lastPathComponent ?? "未命名工程" }
    var version: Int = 1
    var summary: Object { ["name": name, "key": key.uuidString] }

    func linkedSource(for photo: ProjectPhoto, fingerprint: String) -> ProjectSource? {
        guard let path = links[photo.id]?[fingerprint] else { return nil }
        return ProjectSource(url: URL(fileURLWithPath: path), sha256: fingerprint, name: photo.name)
    }

    mutating func link(_ source: ProjectSource, id: String) {
        links[id, default: [:]][source.sha256] = source.url.path
    }

    init(key: UUID, identity: UUID, location: URL?) {
        self.key = key
        self.identity = identity
        self.location = location
        self.usedAt = 0
        self.links = [:]
    }

    init(_ object: Object, key: UUID, version: Int = 1) throws {
        guard object["key"] as? String == key.uuidString,
              let id = object["identity"] as? String, let identity = UUID(uuidString: id),
              let usedAt = object["usedAt"] as? Double, usedAt.isFinite, usedAt >= 0,
              let links = object["links"] as? [String: [String: String]],
              links.values.allSatisfy({ paths in
                  paths.allSatisfy { ProjectDisk.isDigest($0.key) && $0.value.hasPrefix("/") && !$0.value.utf8.contains(0) }
              })
        else { throw Failure("本机工程索引损坏，已保留原文件。") }
        let path = object["location"] as? String
        if let path, !path.hasPrefix("/") || path.utf8.contains(0) { throw Failure("本机工程位置无效。") }
        self.init(key: key, identity: identity, location: path.map { URL(fileURLWithPath: $0) })
        self.usedAt = usedAt
        self.links = links
        if let raw = object["backgroundLinks"] {
            guard let paths = raw as? [String: [String: String]],
                  paths.values.allSatisfy({ links in
                      links.allSatisfy { ProjectDisk.isDigest($0.key) && $0.value.hasPrefix("/") && !$0.value.utf8.contains(0) }
                  }) else { throw Failure("本机背景图片索引损坏，已保留原文件。") }
            backgroundLinks = paths
        }
        if let overrides = object["portableJobs"] {
            guard let jobs = overrides as? [String: [Object]], jobs.count <= 2,
                  jobs.keys.allSatisfy(ProjectDisk.isDigest)
            else { throw Failure("本机便携工程任务索引损坏。") }
            self.portableJobs = jobs
        }
        self.version = version
        if let contents = object["automatic"] {
            guard let document = contents as? Object else { throw Failure("本机工程索引损坏，已保留原文件。") }
            automatic = try ProjectDocument(document, version: version)
        }
        guard location == nil ? automatic?.identity == identity : automatic == nil else {
            throw Failure("本机工程索引与清单不匹配。")
        }
    }

    var object: Object {
        var result: Object = ["key": key.uuidString, "identity": identity.uuidString, "usedAt": usedAt, "links": links]
        if let location { result["location"] = location.path }
        if let automatic { result["automatic"] = automatic.object }
        if !backgroundLinks.isEmpty { result["backgroundLinks"] = backgroundLinks }
        if !portableJobs.isEmpty { result["portableJobs"] = portableJobs }
        return result
    }
}

private struct ProjectLocation {
    let url: URL
    let portable: Bool
    var manifest: URL { portable ? url.appendingPathComponent("project.json") : url }
    var originals: URL { url.appendingPathComponent("originals", isDirectory: true) }
    var backgrounds: URL { url.appendingPathComponent("backgrounds", isDirectory: true) }
    var stickers: URL { url.appendingPathComponent("stickers", isDirectory: true) }

    init(_ input: URL) throws {
        guard input.isFileURL else { throw Failure("请选择本机工程文件或便携工程目录。") }
        try Stage4Data.excludeLegacy(input)
        let parent = URL(fileURLWithPath: Stage4Data.physical(input.deletingLastPathComponent()), isDirectory: true)
        try ProjectDisk.directory(parent)
        try LocalFile.checkComponent(input.lastPathComponent)
        // Older entries use a path without repeated separators. Match it without following links.
        let path = "/" + parent.path.split(separator: "/").joined(separator: "/")
        url = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(input.lastPathComponent)
        switch url.pathExtension.lowercased() {
        case "yjproject": portable = false
        case "yjportable": portable = true
        default: throw Failure("请选择 .yjproject 工程文件或 .yjportable 便携工程目录。")
        }
        try Stage4Data.excludeLegacy(url)
    }

    static func registered(_ url: URL) throws -> Self {
        let location = try Self(url)
        guard location.url.path == url.path else {
            throw Failure("工程原目录已变更，请重新选择工程。")
        }
        return location
    }

    func load() throws -> (ProjectDocument, String) {
        if portable {
            try ProjectDisk.directory(url)
            if try ProjectDisk.exists(originals) { try ProjectDisk.directory(originals) }
            if try ProjectDisk.exists(stickers) { try ProjectDisk.directory(stickers) }
        }
        let data = try ProjectDisk.read(manifest)
        let decoded = try ProjectDisk.decode(data, formats: [ProjectDisk.projectFormat, ProjectDisk.projectFormat2])
        let document = try ProjectDocument(decoded.object, version: ProjectDisk.version(of: decoded.format))
        if portable {
            let publicState = ProjectPortableState(document.state).state
            let sanitized = try ProjectDocument(identity: document.identity, state: publicState,
                                                fingerprints: document.fingerprints, version: document.version)
            return (sanitized, ProjectDisk.digest(data))
        }
        return (document, ProjectDisk.digest(data))
    }

    func embeddedSource(for photo: ProjectPhoto, digest: String) throws -> ProjectSource? {
        guard portable, try ProjectDisk.exists(originals) else { return nil }
        try ProjectDisk.directory(originals)
        let file = originals.appendingPathComponent(digest)
        guard try ProjectDisk.exists(file) else { return nil }
        try ProjectDisk.regular(file)
        return ProjectSource(url: file, sha256: digest, name: photo.name)
    }
}

// The Bridge serializes calls on its worker. A file lock coordinates app instances
// sharing the private index, while active holds only this window's project.
final class ProjectStore {
    private struct Active {
        var entry: ProjectEntry
        var document: ProjectDocument?
        var manifestDigest: String?
        var entryDigest: String?
    }

    private let directory: URL
    private let photos: Photos
    private var active: Active
    // Authorization is session-local and tied to the exact manifest or private snapshot.
    private var writableVersions = [UUID: String]()
    private var stickerWritable = [UUID: String]()

    private var permitsV2: Bool {
        guard let revision = active.manifestDigest ?? active.entryDigest else { return false }
        return writableVersions[active.entry.key] == revision
    }

    private var permitsStickers: Bool {
        guard let revision = active.manifestDigest ?? active.entryDigest else { return false }
        return stickerWritable[active.entry.key] == revision
    }

    private func activate(_ project: Active, permitsV2: Bool, permitsStickers: Bool) {
        if let revision = project.manifestDigest ?? project.entryDigest {
            if permitsV2 { writableVersions[project.entry.key] = revision }
            if permitsStickers { stickerWritable[project.entry.key] = revision }
        }
        active = project
    }

    // Revision tickets are bound to this process and can never be guessed by the renderer.
    private let localSalt = Data((0..<32).map { _ in UInt8.random(in: 0...255) })

    /// Read-only identity of the active project, used to bind export authorisations.
    var activeIdentity: UUID { active.entry.identity }

    func activePhotoID(forDigest digest: String) -> String? {
        guard let document = active.document else { return nil }
        return document.photos.first { document.fingerprint(for: $0) == digest }?.id
    }

    // A tether receipt can restore an existing row even before its preview loads.
    func recoverLink(id: String, url: URL, digest: String) throws -> Bool {
        guard let document = active.document,
              let photo = document.photos.first(where: { $0.id == id }),
              document.fingerprint(for: photo) == digest
        else { return false }

        func matches(_ source: ProjectSource) -> Bool {
            guard let bytes = try? Local.read(source.url, limit: ProjectDisk.originalLimit) else { return false }
            return ProjectDisk.digest(bytes) == digest
        }
        let registered = photos.projectSource(id)
        if let registered, matches(registered) { return false }
        if let candidates = try? sources(for: photo, fingerprint: digest, entry: active.entry),
           candidates.contains(where: { $0.url != registered?.url && matches($0) }) {
            return false
        }

        return try withIndex { index in
            _ = try relink(id: id, url: url, index: index)
            return true
        }
    }

    init(directory: URL, photos: Photos) {
        self.directory = directory
        self.photos = photos
        let key = UUID()
        active = Active(entry: ProjectEntry(key: key, identity: key, location: nil))
    }

    @MainActor static func panel(_ op: String, data: Object) -> NSSavePanel? {
        switch op {
        case "saveProjectAs", "portableProject":
            let portable = op == "portableProject"
            let ext = portable ? "yjportable" : "yjproject"
            let panel = NSSavePanel()
            panel.title = portable ? "新建便携工程" : "另存工程"
            panel.nameFieldStringValue = "影简工程.\(ext)"
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
            panel.message = portable ? "复制全部原片和背景图片。遇到缺图，请先重新定位。"
                                     : "工程引用本机原片，请使用一个新文件名。"
            return panel
        case "openProject" where data["key"] == nil:
            let panel = NSOpenPanel()
            panel.title = "打开影简工程"
            panel.canChooseFiles = true
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = [UTType(filenameExtension: "yjproject") ?? .data, .directory]
            return panel
        case "relink", "relinkBackground":
            let panel = NSOpenPanel()
            panel.title = op == "relinkBackground" ? "重新定位背景图片" : "重新定位原片"
            panel.allowsMultipleSelection = false
            panel.allowedContentTypes = op == "relinkBackground" ? [.jpeg, .png] : Photos.mainTypes
            return panel
        default: return nil
        }
    }

    func perform(_ op: String, data: Object, urls: [URL]) throws -> Object {
        if op == "checkColorState" {
            guard urls.isEmpty, Set(data.keys) == ["state"], let state = data["state"] as? Object
            else { throw AIError.invalid }
            return try checkColorState(state)
        }
        return try withIndex { index in
            switch op {
            case "newProject": return try newProject(index: index)
            case "saveProject", "saveProjectAs", "portableProject":
                guard let state = data["state"] as? Object else { throw Failure("工程状态无效。") }
                if op == "saveProject" {
                    if let key = data["key"], key as? String != active.entry.key.uuidString {
                        throw Failure("工程已切换，请重新打开后再保存。")
                    }
                    return try save(state, index: index)
                }
                let destination = try ProjectLocation(selectedURL(urls))
                guard destination.portable == (op == "portableProject") else {
                    throw Failure("工程名的扩展名与保存类型不符。")
                }
                try rejectPrivateDestination(destination, index: index)
                return try saveNew(state, destination: destination, index: index)
            case "recentProjects":
                let listed = try entries(index)
                let recent = listed.valid.filter { $0.entry.usedAt > 0 }
                    .sorted { $0.entry.usedAt > $1.entry.usedAt }.prefix(30)
                return ["recent": recent.map { $0.entry.summary }, "errors": listed.errors]
            case "openProject":
                return try open(data: data, urls: urls, index: index)
            case "projectPhotos":
                guard let ids = data["ids"] as? [String], (1...16).contains(ids.count),
                      let doc = active.document, Set(ids).count == ids.count
                else { throw Failure("请选择本工程中最多 16 张照片分批加载。") }
                let byID = Dictionary(uniqueKeysWithValues: doc.photos.map { ($0.id, $0) })
                let requested = ids.compactMap { byID[$0] }
                guard requested.count == ids.count else { throw Failure("照片不属于当前工程。") }
                let result = previews(requested, document: doc, entry: active.entry)
                for (id, source) in result.sources { photos.setProjectSource(source, id: id) }
                for (id, reason) in result.unavailable { photos.setProjectUnavailable(reason, id: id) }
                return ["photos": result.photos, "errors": result.errors]
            case "relink":
                guard let id = data["id"] as? String else { throw Failure("照片编号无效。") }
                return try relink(id: id, url: selectedURL(urls), index: index)
            case "relinkBackground":
                return try relinkBackground(data, url: selectedURL(urls), index: index)
            default: throw Failure("未知的工程操作。")
            }
        }
    }

    private func selectedURL(_ urls: [URL]) throws -> URL {
        guard urls.count == 1, let url = urls.first, url.isFileURL else { throw Failure("未选择文件。") }
        return url
    }

    private func withIndex<T>(_ operation: (URL) throws -> T) throws -> T {
        let fm = FileManager.default
        try Stage4Data.validate(homeURL, create: true)
        let index = URL(fileURLWithPath: Stage4Data.physical(directory), isDirectory: true)
        try Stage4Data.excludeLegacy(index)
        if try !ProjectDisk.exists(index) {
            try fm.createDirectory(at: index, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        try ProjectDisk.directory(index)
        let lock = index.appendingPathComponent(".lock")
        let fd = Darwin.open(lock.path, O_WRONLY | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure("无法访问本机工程索引。") }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              flock(fd, LOCK_EX | LOCK_NB) == 0
        else { throw Failure("另一个影简窗口正在保存工程，请稍后重试。") }
        return try operation(index)
    }

    private func rejectPrivateDestination(_ location: ProjectLocation, index: URL) throws {
        guard location.url.path != index.path, !location.url.path.hasPrefix(index.path + "/") else {
            throw Failure("请选择本机工程索引外的位置。")
        }
    }

    private func entryURL(_ key: UUID, index: URL) -> URL {
        index.appendingPathComponent(key.uuidString).appendingPathExtension("json")
    }

    private func readEntry(_ key: UUID, index: URL) throws -> (entry: ProjectEntry, digest: String)? {
        let file = entryURL(key, index: index)
        guard try ProjectDisk.exists(file) else { return nil }
        let data = try ProjectDisk.read(file)
        let decoded = try ProjectDisk.decode(data, formats: [ProjectDisk.appFormat, ProjectDisk.appFormat2])
        return (try ProjectEntry(decoded.object, key: key, version: ProjectDisk.version(of: decoded.format)),
                ProjectDisk.digest(data))
    }

    private func entries(_ index: URL) throws
        -> (valid: [(entry: ProjectEntry, digest: String)], errors: [String]) {
        var valid = [(entry: ProjectEntry, digest: String)]()
        var errors = [String]()
        for file in try FileManager.default.contentsOfDirectory(atPath: index.path) {
            guard file.hasSuffix(".json"), let key = UUID(uuidString: String(file.dropLast(5))) else { continue }
            do {
                if let entry = try readEntry(key, index: index) { valid.append(entry) }
            } catch {
                errors.append("有一条本机工程记录无法读取，原文件已保留。")
            }
        }
        return (valid, errors)
    }

    private func newProject(index: URL) throws -> Object {
        let key = UUID()
        var entry = ProjectEntry(key: key, identity: key, location: nil)
        let state: Object = ["schema": 2, "photos": [], "batches": [], "jobs": []]
        let document = try ProjectDocument(identity: key, state: state, fingerprints: [:])
        entry.automatic = document
        entry.usedAt = Date().timeIntervalSince1970
        let digest = try writeEntry(entry, index: index, replacing: nil)
        activate(Active(entry: entry, document: document, entryDigest: digest),
                 permitsV2: true, permitsStickers: true)
        photos.replaceProjectSources([:], fingerprints: [])
        photos.replaceBackgroundSources([:])
        photos.replaceStickerSources([:])
        return entry.summary
    }

    @discardableResult
    private func writeEntry(_ entry: ProjectEntry, index: URL, replacing digest: String?,
                            beforeCommit: () throws -> Void = {}) throws -> String {
        let data = try ProjectDisk.encode(entry.object, format: ProjectDisk.appFormat(version: entry.version))
        try ProjectDisk.write(data, to: entryURL(entry.key, index: index), replacing: digest, beforeCommit: beforeCommit)
        return ProjectDisk.digest(data)
    }

    // This is also used before the first preview. It must never create an
    // index, allocate a project, or write a lock file.
    func checkColorAccess() throws {
        let refused = AIError("READ_ONLY", "当前工程或索引不可写或已变更，请检查权限后重新打开工程。")
        do {
            let home = directory.deletingLastPathComponent()
            try Stage4Data.validate(home)
            try checkActiveManifest()
            if let file = active.entry.location {
                let manifest = try ProjectLocation.registered(file).manifest
                guard active.manifestDigest != nil,
                      faccessat(AT_FDCWD, manifest.path, W_OK, AT_EACCESS) == 0,
                      faccessat(AT_FDCWD, manifest.deletingLastPathComponent().path, W_OK | X_OK, AT_EACCESS) == 0
                else { throw refused }
            }
            let index = URL(fileURLWithPath: Stage4Data.physical(directory), isDirectory: true)
            if try ProjectDisk.exists(index) {
                try ProjectDisk.directory(index)
                guard faccessat(AT_FDCWD, index.path, W_OK | X_OK, AT_EACCESS) == 0 else { throw refused }
                let lock = index.appendingPathComponent(".lock")
                if try ProjectDisk.exists(lock) {
                    try ProjectDisk.regular(lock)
                    guard faccessat(AT_FDCWD, lock.path, W_OK, AT_EACCESS) == 0 else { throw refused }
                }
                let actual = try readEntry(active.entry.key, index: index)?.digest
                guard actual == active.entryDigest else { throw refused }
            } else if active.entryDigest != nil || faccessat(AT_FDCWD, Stage4Data.physical(home), W_OK | X_OK, AT_EACCESS) != 0 {
                throw refused
            }
        } catch { throw refused }
    }

    private func checkColorState(_ state: Object) throws -> Object {
        try checkColorAccess()
        do {
            var entry = active.entry
            let document = try prepare(state, entry: &entry)
            _ = try ProjectDisk.encode(document.object, format: ProjectDisk.projectFormat(version: document.version))
            let portable = ProjectPortableState(document.state)
            let projection = try ProjectDocument(identity: document.identity, state: portable.state,
                                                 fingerprints: document.fingerprints, version: document.version)
            _ = try ProjectDisk.encode(projection.object, format: ProjectDisk.projectFormat(version: document.version))
            if let manifest = active.manifestDigest, !portable.localJobs.isEmpty {
                entry.portableJobs[manifest] = portable.localJobs
            }
            entry.version = document.version
            if entry.location == nil { entry.automatic = document }
            _ = try ProjectDisk.encode(entry.object, format: ProjectDisk.appFormat(version: entry.version))
            try checkColorAccess()
            return ["ok": true]
        } catch let error as AIError { throw error }
        catch let error as Failure {
            if error.message.contains("过大") { throw AIError("LIMIT", error.message) }
            throw AIError("INVALID", error.message)
        } catch { throw AIError.invalid }
    }

    private func checkAdvancedSources(_ document: ProjectDocument, entry: ProjectEntry) throws {
        let ids = Set(document.photos.map(\.id))
        var advanced = Set<String>()
        func walk(_ value: Any, photoID: String?) throws {
            if let object = value as? Object {
                let photoID = object["id"] as? String ?? photoID
                if let groups = (object["layer"] as? Object)?["groups"] as? [String],
                   groups.contains(where: { $0 != "basic" }) {
                    guard let photoID else { throw AIError.invalid }
                    if ids.contains(photoID) { advanced.insert(photoID) }
                }
                for (key, child) in object where !["pro", "layer", "tables", "lut"].contains(key) {
                    try walk(child, photoID: photoID)
                }
            } else if let values = value as? [Any], !(value is [NSNumber]) {
                for child in values { try walk(child, photoID: photoID) }
            }
        }
        try walk(document.state, photoID: nil)
        for photo in document.photos where advanced.contains(photo.id) {
            try autoreleasepool {
                let digest = document.fingerprint(for: photo)
                var candidates = try sources(for: photo, fingerprint: digest, entry: entry)
                if let source = photos.projectSource(photo.id) { candidates.insert(source, at: 0) }
                for source in candidates {
                    guard let bytes = try? LocalFile.readSelected(source.url, limit: ProjectDisk.originalLimit),
                          ProjectDisk.digest(bytes) == digest, let image = try? MainImage(bytes) else { continue }
                    guard image.depth <= 8, !image.precise else {
                        throw AIError("PRECISION", "高精度照片仅支持基础八项，未更改照片。")
                    }
                    return
                }
                throw AIError("MISSING", "工程原片缺失或内容已变更，请重新定位后再编辑。")
            }
        }
    }

    private func prepare(_ state: Object, entry: inout ProjectEntry) throws -> ProjectDocument {
        let list = try ProjectPhoto.list(from: state)
        var fingerprints = [String: String]()
        for photo in list {
            let previous = active.document?.fingerprints[photo.id]
            if let source = photos.projectSource(photo.id) {
                guard previous == nil || previous == source.sha256 else {
                    throw Failure("照片编号与原片指纹不匹配。")
                }
                fingerprints[photo.id] = source.sha256
                // A verified relink from another window takes precedence over a cached source.
                if entry.links[photo.id]?[source.sha256] == nil { entry.link(source, id: photo.id) }
            } else if let previous {
                fingerprints[photo.id] = previous
                if entry.links[photo.id]?[previous] == nil,
                   let source = try? sources(for: photo, fingerprint: previous, entry: active.entry).first {
                    entry.link(source, id: photo.id)
                }
            } else {
                throw Failure("工程含有未在当前工程登记的照片。")
            }
        }
        let document = try ProjectDocument(identity: entry.identity, state: state, fingerprints: fingerprints,
                                           keepV2: active.document?.version == 2)
        if document.hasV2Result, !permitsV2 { throw Self.copyRequired }
        if !document.stickers.isEmpty, !permitsStickers { throw Self.stickerCopyRequired }
        try checkAdvancedSources(document, entry: entry)
        // Ordinary saves may reuse a committed result only on its original photo.
        // New references enter the document only through commitLocal.
        let previousUses = Dictionary(grouping: active.document?.resultUses ?? [], by: \.photoID)
        for use in document.resultUses {
            guard previousUses[use.photoID]?.contains(where: {
                Self.sameJSON($0.reference, use.reference)
            }) == true else { throw ResultReference.invalid }
        }
        try verifyResults(document, entry: active.entry)
        for ref in document.backgrounds.values {
            let prior = active.document?.backgrounds[ref.id]
            let imported = photos.backgroundSource(ref.id)
            guard (prior?.sha256 ?? imported?.sha256) == ref.sha256 else {
                throw Failure("背景图片「\(ref.name)」未在当前工程登记或指纹不符，请重新导入。")
            }
            if let imported, imported.name == ProjectStatePrivacy.materialBackgroundName,
               ref.name != ProjectStatePrivacy.materialBackgroundName {
                throw Failure("素材背景只能用清洗后的素材引用保存。")
            }
            if ref.name == ProjectStatePrivacy.materialBackgroundName {
                var candidates = backgroundSources(ref, entry: active.entry)
                if let imported { candidates.insert(imported, at: 0) }
                if prior == nil {
                    guard let fresh = imported, try isPrivateMaterialBackground(fresh.url) else {
                        throw Failure("素材背景未在本机清洗资产目录登记，请重新选择。")
                    }
                }
                if prior == nil || !candidates.isEmpty {
                    guard candidates.contains(where: { (try? verifyMaterialBackground($0)) != nil }) else {
                        throw Failure("素材背景缺失、内容已变更或未经清洗，请重新定位。")
                    }
                }
            }
            // In a portable package the embedded path is relative. Only explicit
            // relinks should override it after moving the package.
            // An explicit relink in another window outranks this window's cached URL.
            if entry.location?.pathExtension.lowercased() != "yjportable",
               entry.backgroundLinks[ref.id]?[ref.sha256] == nil {
                let path = imported?.url.path ?? active.entry.backgroundLinks[ref.id]?[ref.sha256]
                if let path { entry.backgroundLinks[ref.id, default: [:]][ref.sha256] = path }
            }
        }
        for ref in document.stickers.values.sorted(by: { $0.id < $1.id }) {
            let prior = active.document?.stickers[ref.id]
            let imported = photos.stickerSource(ref.id)
            guard (prior?.sha256 ?? imported?.sha256) == ref.sha256,
                  prior == nil || prior == ref else {
                throw AIError("ASSET_INVALID", "贴纸资产未在当前工程登记或指纹不符，已拒绝。")
            }
            let candidates: [ProjectSource]
            if prior != nil {
                var list = stickerSources(ref, entry: active.entry)
                if let imported, imported.sha256 == ref.sha256 { list.insert(imported, at: 0) }
                candidates = list
            } else {
                guard let fresh = imported, try isPrivateMaterialSticker(fresh.url, expectedDigest: ref.sha256) else {
                    throw AIError("ASSET_INVALID", "素材贴纸未在本机清洗资产目录登记，请重新选择。")
                }
                candidates = [fresh]
            }
            guard let source = candidates.first else {
                throw AIError("ASSET_INVALID", "贴纸资产缺失，请重新添加。")
            }
            _ = try verifyStickerAsset(source, width: ref.width, height: ref.height)
        }
        return document
    }

    private func save(_ state: Object, index: URL) throws -> Object {
        let stored = try readEntry(active.entry.key, index: index)
        var entry = stored?.entry ?? active.entry
        guard entry.identity == active.entry.identity, entry.location?.path == active.entry.location?.path else {
            throw Failure("工程索引已变更，请重新打开。")
        }
        let document = try prepare(state, entry: &entry)
        let allowV2 = permitsV2 || (active.document == nil && active.entryDigest == nil && entry.location == nil)
        let allowStickers = permitsStickers || (active.document == nil && active.entryDigest == nil && entry.location == nil)
        entry.version = document.version
        entry.usedAt = Date().timeIntervalSince1970
        if let url = entry.location {
            let location = try ProjectLocation.registered(url)
            let projection = location.portable || document.hasV2Result || active.document?.hasV2Result == true ||
                !entry.portableJobs.isEmpty ? ProjectPortableState(document.state) : nil
            let published = try projection.map {
                try ProjectDocument(identity: document.identity, state: $0.state, fingerprints: document.fingerprints,
                                    version: document.version)
            } ?? document
            let bytes = try ProjectDisk.encode(published.object, format: ProjectDisk.projectFormat(version: published.version))
            let revision = ProjectDisk.digest(bytes)
            guard let expected = active.manifestDigest,
                  try ProjectDisk.digest(ProjectDisk.read(location.manifest)) == expected else {
                throw Failure("工程文件已有其他改动，请重新打开或另存。")
            }
            var addedAssets = [URL]()
            var saved = false
            defer {
                if !saved {
                    for asset in addedAssets { _ = unlink(asset.path) }
                }
            }
            if location.portable, let previous = active.document {
                let alreadyReferenced = Set(previous.fingerprints.values)
                let added = document.photos.filter { !alreadyReferenced.contains(document.fingerprint(for: $0)) }
                if !added.isEmpty {
                    try ensureAssetDirectory(location.originals)
                    addedAssets = try copyOriginals(added, document: document, entry: entry, to: location.originals)
                }
                try copyBackgrounds(document, into: location, created: &addedAssets, previous: previous)
                try copyStickers(document, into: location, created: &addedAssets, previous: previous)
            }
            // Commit native links first. Extra link records are harmless if publishing the
            // public manifest fails, and old fingerprints retain their previous links.
            if let projection {
                entry.portableJobs = entry.portableJobs.filter { $0.key == expected && $0.key != revision }
                if !projection.localJobs.isEmpty { entry.portableJobs[revision] = projection.localJobs }
            }
            let entryDigest = try writeEntry(entry, index: index, replacing: stored?.digest)
            if revision != expected { try ProjectDisk.write(bytes, to: location.manifest, replacing: expected) }
            saved = true
            activate(Active(entry: entry, document: document, manifestDigest: revision,
                            entryDigest: entryDigest), permitsV2: allowV2, permitsStickers: allowStickers)
        } else {
            guard stored?.digest == active.entryDigest else {
                throw Failure("本机自动保存工程已有其他改动，请重新打开或另存。")
            }
            entry.automatic = document
            let entryDigest = try writeEntry(entry, index: index, replacing: stored?.digest)
            activate(Active(entry: entry, document: document, entryDigest: entryDigest),
                     permitsV2: allowV2, permitsStickers: allowStickers)
        }
        photos.setProjectFingerprints(document.orderedFingerprints)
        return entry.summary
    }

    private func saveNew(_ state: Object, destination: ProjectLocation, index: URL) throws -> Object {
        if let path = active.entry.location?.path, destination.url.path.hasPrefix(path + "/") {
            throw Failure("请在原工程外选择新位置。")
        }
        guard try !ProjectDisk.exists(destination.url) else {
            throw Failure("此处已有同名文件或目录，请换一个名称。")
        }
        let key = UUID()
        var entry = ProjectEntry(key: key, identity: key, location: destination.url)
        let document = try prepare(state, entry: &entry)
        entry.version = document.version
        let projection = destination.portable || document.hasV2Result ? ProjectPortableState(document.state) : nil
        let publicState = projection?.state ?? document.state
        let published = try ProjectDocument(identity: document.identity, state: publicState,
                                            fingerprints: document.fingerprints, version: document.version)
        let bytes = try ProjectDisk.encode(published.object, format: ProjectDisk.projectFormat(version: published.version))
        let activeResults = try document.resultAssets.isEmpty ? nil : resultStore(for: active.entry)
        if destination.portable {
            let parent = destination.url.deletingLastPathComponent()
            let staged = parent.appendingPathComponent(".yj-\(UUID().uuidString).yjportable", isDirectory: true)
            try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            defer { try? FileManager.default.removeItem(at: staged) }
            let package = try ProjectLocation(staged)
            try ensureAssetDirectory(package.originals)
            _ = try copyOriginals(document.photos, document: document, entry: entry, to: package.originals)
            var copied = [URL]()
            try copyBackgrounds(published, into: package, created: &copied)
            try copyStickers(published, into: package, created: &copied)
            if let activeResults {
                try copyResults(document, from: activeResults, into: ResultStore(parent: package.url, strict: false))
            }
            try ProjectDisk.write(bytes, to: package.manifest)
            // Register a usable key without touching the most recently active project.
            entry.links = [:]
            try writeEntry(entry, index: index, replacing: nil)
            do {
                try ProjectDisk.publish(staged, to: destination.url)
            } catch {
                _ = unlink(entryURL(key, index: index).path)
                throw error
            }
            return entry.summary
        }

        var addedResults = [ResultStore.Addition]()
        var written = false
        let homeResults = try resultStore(for: entry)
        defer { if !written { addedResults.forEach(homeResults.discard) } }
        if let activeResults { addedResults = try copyResults(document, from: activeResults, into: homeResults) }
        let revision = ProjectDisk.digest(bytes)
        if let projection, !projection.localJobs.isEmpty { entry.portableJobs[revision] = projection.localJobs }
        entry.usedAt = Date().timeIntervalSince1970
        let entryDigest = try writeEntry(entry, index: index, replacing: nil)
        do {
            try ProjectDisk.write(bytes, to: destination.url)
            written = true
        } catch {
            _ = unlink(entryURL(key, index: index).path)
            throw error
        }
        activate(Active(entry: entry, document: document, manifestDigest: revision,
                        entryDigest: entryDigest), permitsV2: true, permitsStickers: true)
        photos.replaceProjectSources(registeredSources(document))
        photos.setProjectFingerprints(document.orderedFingerprints)
        photos.replaceBackgroundSources(document.backgrounds.compactMapValues { photos.backgroundSource($0.id) })
        photos.replaceStickerSources(document.stickers.compactMapValues { photos.stickerSource($0.id) })
        return entry.summary
    }

    private func open(data: Object, urls: [URL], index: URL) throws -> Object {
        var entry: ProjectEntry
        var document: ProjectDocument
        let manifestDigest: String?
        let entryDigest: String?
        if let supplied = data["key"] {
            guard let value = supplied as? String, let key = UUID(uuidString: value),
                  urls.isEmpty, let stored = try readEntry(key, index: index)
            else { throw Failure("找不到所选工程记录，请重新选择工程。") }
            (entry, entryDigest) = stored
            if let url = entry.location {
                let location = try ProjectLocation.registered(url)
                try rejectPrivateDestination(location, index: index)
                (document, manifestDigest) = try location.load()
            } else if let automatic = entry.automatic {
                document = automatic
                manifestDigest = nil
            } else {
                throw Failure("找不到自动保存的工程。")
            }
        } else {
            let location = try ProjectLocation(selectedURL(urls))
            try rejectPrivateDestination(location, index: index)
            (document, manifestDigest) = try location.load()
            if let known = try entries(index).valid.first(where: {
                $0.entry.location?.path == location.url.path && $0.entry.identity == document.identity
            }) {
                (entry, entryDigest) = known
            } else {
                entry = ProjectEntry(key: UUID(), identity: document.identity, location: location.url)
                entryDigest = nil
            }
        }
        guard document.identity == entry.identity else {
            throw Failure("工程文件已被替换，请通过文件选择重新打开。")
        }
        guard entry.version != 2 || document.version == 2 else {
            throw AIError("ASSET_INVALID", "已升级的工程不能降级为版本 1，请恢复原清单。")
        }
        entry.version = document.version
        if let manifestDigest, let permissions = entry.portableJobs[manifestDigest] {
            let state = ProjectPortableState.restoring(permissions, in: document.state)
            document = try ProjectDocument(identity: document.identity, state: state,
                                           fingerprints: document.fingerprints, version: document.version)
        }
        // A named or private project must be able to rebuild every result from its own store.
        try verifyResults(document, entry: entry)
        let result = previews(document.photos, document: document, entry: entry)
        let backgrounds = restoreBackgrounds(document, entry: entry)
        let stickers = try restoreStickers(document, entry: entry)
        entry.usedAt = Date().timeIntervalSince1970
        let allowV2 = document.hasV2Result || (manifestDigest ?? entryDigest).map {
            writableVersions[entry.key] == $0
        } == true
        let allowStickers = !document.stickers.isEmpty || (manifestDigest ?? entryDigest).map {
            stickerWritable[entry.key] == $0
        } == true
        let committed = try writeEntry(entry, index: index, replacing: entryDigest)
        activate(Active(entry: entry, document: document, manifestDigest: manifestDigest, entryDigest: committed),
                 permitsV2: allowV2, permitsStickers: allowStickers)
        photos.replaceProjectSources(result.sources, unavailable: result.unavailable,
                                     fingerprints: document.orderedFingerprints)
        photos.replaceBackgroundSources(backgrounds.sources)
        photos.replaceStickerSources(stickers.sources)
        var reply = entry.summary
        reply["backgrounds"] = backgrounds.assets
        reply["missingBackgrounds"] = backgrounds.missing
        reply["stickers"] = stickers.assets
        reply["state"] = document.state
        reply["photos"] = result.photos
        reply["errors"] = result.errors
        return reply
    }

    private func sources(for photo: ProjectPhoto, fingerprint: String, entry: ProjectEntry) throws -> [ProjectSource] {
        let linked = entry.linkedSource(for: photo, fingerprint: fingerprint)
        let embedded: ProjectSource?
        if let url = entry.location {
            do {
                embedded = try ProjectLocation.registered(url).embeddedSource(for: photo, digest: fingerprint)
            } catch {
                if let linked { return [linked] }
                throw error
            }
        } else {
            embedded = nil
        }
        if let linked, linked.url != embedded?.url { return [linked, embedded].compactMap { $0 } }
        return [embedded ?? linked].compactMap { $0 }
    }

    private func registeredSources(_ document: ProjectDocument) -> [String: ProjectSource] {
        var result = [String: ProjectSource]()
        for photo in document.photos {
            // Only already-registered photos remain available after Save As. Missing
            // originals retain their link in the index so the user can recover them.
            if let source = photos.projectSource(photo.id), source.sha256 == document.fingerprint(for: photo) {
                result[photo.id] = source
            }
        }
        return result
    }

    private func previews(_ list: [ProjectPhoto], document: ProjectDocument, entry: ProjectEntry)
        -> (photos: [Object], errors: [String], sources: [String: ProjectSource], unavailable: [String: String]) {
        var output = [Object](), errors = [String](), registration = [String: ProjectSource]()
        var unavailable = [String: String]()
        var remaining = 24 * 1024 * 1024
        var deferred = false
        var attempts = 0
        for photo in list {
            autoreleasepool {
                var failed: Error?
                do {
                    let candidates = try sources(for: photo, fingerprint: document.fingerprint(for: photo), entry: entry)
                        .filter { candidate in
                            do { return try ProjectDisk.exists(candidate.url) }
                            catch {
                                failed = error
                                return false
                            }
                        }
                    if !candidates.isEmpty, (attempts >= 16 || remaining < 512 * 1024) {
                        output.append(photo.pending)
                        deferred = true
                        return
                    }
                    if !candidates.isEmpty { attempts += 1 }
                    for candidate in candidates {
                        do {
                            let image = try photos.projectPreview(candidate, id: photo.id, name: photo.name, remaining: &remaining)
                            registration[photo.id] = candidate
                            output.append(image)
                            return
                        } catch is ProjectPreviewLimit {
                            registration[photo.id] = candidate
                            output.append(photo.pending)
                            deferred = true
                            return
                        } catch {
                            failed = error
                        }
                    }
                } catch {
                    failed = error
                }
                let reason: String
                if let failed {
                    reason = "原片无法读取、已损坏或内容与工程记录不符，请检查原件或重新定位。（\(failed.localizedDescription)）"
                } else {
                    reason = "原片缺失，请重新定位原件。"
                }
                let message = "\(photo.name) · \(reason)"
                output.append(photo.missing)
                errors.append(message)
                unavailable[photo.id] = message
            }
        }
        if deferred { errors.append("部分预览需要分批加载。") }
        return (output, errors, registration, unavailable)
    }

    private func relink(id: String, url: URL, index: URL) throws -> Object {
        guard let document = active.document, let photo = document.photos.first(where: { $0.id == id }),
              let stored = try readEntry(active.entry.key, index: index),
              stored.entry.identity == document.identity, stored.entry.location?.path == active.entry.location?.path,
              stored.digest == active.entryDigest
        else { throw Failure("工程或照片已变更，请重新打开工程后再定位。") }
        try checkActiveManifest()
        let source = ProjectSource(url: url, sha256: document.fingerprint(for: photo), name: photo.name)
        var remaining = 24 * 1024 * 1024
        let preview = try photos.projectPreview(source, id: id, name: photo.name, remaining: &remaining)
        var entry = stored.entry
        entry.link(source, id: id)
        let entryDigest = try writeEntry(entry, index: index, replacing: stored.digest)
        var updated = active
        updated.entry = entry
        updated.entryDigest = entryDigest
        activate(updated, permitsV2: permitsV2, permitsStickers: permitsStickers)
        photos.setProjectSource(source, id: id)
        return ["photo": preview]
    }

    private func relinkBackground(_ data: Object, url: URL, index: URL) throws -> Object {
        guard let id = data["id"] as? String else { throw Failure("背景图片编号无效。") }
        let ref = active.document?.backgrounds[id]
        let imported = photos.backgroundSource(id)
        // A checksum supplied by the page is never an authority for a new ID.
        guard let digest = ref?.sha256 ?? imported?.sha256,
              let name = ref?.name ?? imported?.name else {
            throw Failure("当前工程没有这张背景图片，请重新导入。")
        }
        if let requested = data["sha256"], (requested as? String)?.lowercased() != digest {
            throw Failure("背景图片指纹与当前工程不符，请重新选择。")
        }
        let source = ProjectSource(url: url, sha256: digest, name: name)
        let asset: Object
        do {
            if name == ProjectStatePrivacy.materialBackgroundName { _ = try verifyMaterialBackground(source) }
            asset = try photos.verifyBackground(source, id: id, name: name)
        } catch {
            throw Failure("所选文件无法读取或与背景图片「\(name)」内容不符，请重新选择原背景图。")
        }
        if let expected = active.entryDigest {
            guard let stored = try readEntry(active.entry.key, index: index), stored.digest == expected else {
                throw Failure("工程已变更，请重新打开后再定位背景图片。")
            }
            try checkActiveManifest()
            var updated = stored.entry
            updated.backgroundLinks[id, default: [:]][digest] = url.path
            var next = active
            next.entryDigest = try writeEntry(updated, index: index, replacing: expected)
            next.entry = updated
            activate(next, permitsV2: permitsV2, permitsStickers: permitsStickers)
        }
        photos.setBackgroundSource(source, id: id)
        return ["asset": asset]
    }

    private func checkActiveManifest() throws {
        guard let file = active.entry.location else { return }
        guard let revision = active.manifestDigest else { throw AIError.stale }
        let location = try ProjectLocation.registered(file)
        guard try ProjectDisk.digest(ProjectDisk.read(location.manifest)) == revision else {
            throw Failure("工程文件已变更，请重新打开后再定位。")
        }
    }

    private func isPrivateMaterialBackground(_ url: URL) throws -> Bool {
        let parent = url.deletingLastPathComponent()
        let home = directory.deletingLastPathComponent()
        let expected = URL(fileURLWithPath: Stage4Data.physical(home), isDirectory: true)
            .appendingPathComponent("material-backgrounds", isDirectory: true)
        let trusted = try LocalFile.openPath(expected)
        defer { close(trusted) }
        let found = try LocalFile.openPath(parent)
        defer { close(found) }
        let info = try LocalFile.info(trusted)
        return info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700 &&
            (try? LocalFile.sameNode(info, LocalFile.info(found))) == true &&
            url.pathExtension == "png" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil
    }

    private func verifyMaterialBackground(_ source: ProjectSource) throws -> Data {
        let bytes = try LocalFile.readSelected(source.url, limit: 96 * 1024 * 1024)
        guard ProjectDisk.digest(bytes) == source.sha256, let image = try? MainImage(bytes),
              image.kind == "png", image.depth == 8, image.orientation == .up,
              image.width <= 8192, image.height <= 8192 else {
            throw Failure("素材背景缺失、内容已变更或未经清洗，请重新定位。")
        }
        try AIGenImage.checkCanvas(image.width, image.height)
        try AIGenImage.checkPNG(bytes, width: image.width, height: image.height)
        return bytes
    }

    private func backgroundSources(_ ref: BackgroundAssetRef, entry: ProjectEntry) -> [ProjectSource] {
        var candidates = [ProjectSource]()
        if let path = entry.backgroundLinks[ref.id]?[ref.sha256] {
            candidates.append(ProjectSource(url: URL(fileURLWithPath: path), sha256: ref.sha256, name: ref.name))
        }
        if let url = entry.location, let location = try? ProjectLocation.registered(url), location.portable,
           (try? ProjectDisk.directory(location.backgrounds)) != nil {
            let file = location.backgrounds.appendingPathComponent(ref.sha256)
            if (try? ProjectDisk.regular(file)) != nil {
                let embedded = ProjectSource(url: file, sha256: ref.sha256, name: ref.name)
                if ref.name == ProjectStatePrivacy.materialBackgroundName { candidates.insert(embedded, at: 0) }
                else { candidates.append(embedded) }
            }
        }
        return candidates
    }

    private func restoreBackgrounds(_ document: ProjectDocument, entry: ProjectEntry)
        -> (assets: [Object], missing: [Object], sources: [String: ProjectSource]) {
        var assets = [Object](), missing = [Object](), sources = [String: ProjectSource]()
        for ref in document.backgrounds.values.sorted(by: { $0.id < $1.id }) {
            autoreleasepool {
                for source in backgroundSources(ref, entry: entry) {
                    if ref.name == ProjectStatePrivacy.materialBackgroundName,
                       (try? verifyMaterialBackground(source)) == nil { continue }
                    if let asset = try? photos.verifyBackground(source, id: ref.id, name: ref.name) {
                        sources[ref.id] = source
                        assets.append(asset)
                        return
                    }
                }
                missing.append(["id": ref.id, "name": ref.name, "sha256": ref.sha256,
                                "reason": "背景图片缺失、无法读取或内容已变更，请重新定位背景图片。"])
            }
        }
        return (assets, missing, sources)
    }

    private func copyBackgrounds(_ document: ProjectDocument, into location: ProjectLocation,
                                 created: inout [URL], previous: ProjectDocument? = nil) throws {
        guard !document.backgrounds.isEmpty else { return }
        try ensureAssetDirectory(location.backgrounds)
        let existing = Set(previous?.backgrounds.values.map(\.sha256) ?? [])
        let groups = Dictionary(grouping: document.backgrounds.values, by: \.sha256)
        for (digest, refs) in groups {
            let target = location.backgrounds.appendingPathComponent(digest)
            if try ProjectDisk.exists(target) {
                try ProjectDisk.regular(target)
                // Avoid rereading every unchanged image at each autosave. Opening
                // and exporting a new package always validate the actual bytes.
                if existing.contains(digest) { continue }
                guard try ProjectDisk.digest(ProjectDisk.read(target, limit: ProjectDisk.originalLimit)) == digest else {
                    throw Failure("便携工程中的背景图片已变更，请另存新的便携工程。")
                }
                continue
            }
            try autoreleasepool {
                for ref in refs {
                    var candidates = backgroundSources(ref, entry: active.entry)
                    if let current = photos.backgroundSource(ref.id), current.sha256 == digest {
                        candidates.insert(current, at: 0)
                    }
                    var tried = Set<URL>()
                    for source in candidates where tried.insert(source.url).inserted {
                        if ref.name == ProjectStatePrivacy.materialBackgroundName {
                            guard let bytes = try? verifyMaterialBackground(source) else { continue }
                            try ProjectDisk.write(bytes, to: target)
                            created.append(target)
                            return
                        }
                        guard (try? photos.verifyBackground(source, id: ref.id, name: ref.name)) != nil,
                              let bytes = try? Local.read(source.url, limit: ProjectDisk.originalLimit),
                              ProjectDisk.digest(bytes) == digest else { continue }
                        try ProjectDisk.write(bytes, to: target)
                        created.append(target)
                        return
                    }
                }
                // Keep an already missing historical step editable in place. A new
                // package or a new reference must always include the verified bytes.
                if existing.contains(digest) { return }
                throw Failure("背景图片「\(refs[0].name)」缺失或内容已变更，请先重新定位背景图片。")
            }
        }
    }

    private func isPrivateMaterialSticker(_ url: URL, expectedDigest: String) throws -> Bool {
        let parent = url.deletingLastPathComponent()
        let home = directory.deletingLastPathComponent()
        let expected = URL(fileURLWithPath: Stage4Data.physical(home), isDirectory: true)
            .appendingPathComponent("material-stickers", isDirectory: true)
        let trusted = try LocalFile.openPath(expected)
        defer { close(trusted) }
        let found = try LocalFile.openPath(parent)
        defer { close(found) }
        let info = try LocalFile.info(trusted)
        return info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700 &&
            (try? LocalFile.sameNode(info, LocalFile.info(found))) == true &&
            url.lastPathComponent == "\(expectedDigest).png"
    }

    private func verifyStickerAsset(_ source: ProjectSource, width: Int, height: Int) throws -> Data {
        let invalid = AIError("ASSET_INVALID", "贴纸资产缺失、损坏、未经清洗或内容与工程记录不符，已拒绝。")
        let bytes: Data
        do { bytes = try LocalFile.readSelected(source.url, limit: 96 * 1024 * 1024) }
        catch { throw invalid }
        guard ProjectDisk.digest(bytes) == source.sha256,
              (1...8192).contains(width), (1...8192).contains(height),
              width * height <= 16_000_000,
              let image = try? MainImage(bytes),
              image.kind == "png", image.depth == 8, image.orientation == .up,
              image.width == width, image.height == height else {
            throw invalid
        }
        do {
            try AIGenImage.checkCanvas(image.width, image.height)
            try AIGenImage.checkPNG(bytes, width: image.width, height: image.height)
        } catch {
            throw invalid
        }
        return bytes
    }

    private func stickerSources(_ ref: StickerAssetRef, entry: ProjectEntry) -> [ProjectSource] {
        // Portable packages read ONLY from <pkg>/stickers/<sha256>.png (no fallback to home or source dir).
        if let url = entry.location, url.pathExtension.lowercased() == "yjportable" {
            guard let location = try? ProjectLocation.registered(url) else { return [] }
            let file = location.stickers.appendingPathComponent("\(ref.sha256).png")
            return [ProjectSource(url: file, sha256: ref.sha256, name: ProjectStatePrivacy.materialStickerName)]
        }
        let home = directory.deletingLastPathComponent()
        let file = URL(fileURLWithPath: Stage4Data.physical(home), isDirectory: true)
            .appendingPathComponent("material-stickers", isDirectory: true)
            .appendingPathComponent("\(ref.sha256).png")
        return [ProjectSource(url: file, sha256: ref.sha256, name: ProjectStatePrivacy.materialStickerName)]
    }

    private func restoreStickers(_ document: ProjectDocument, entry: ProjectEntry) throws
        -> (assets: [Object], sources: [String: ProjectSource]) {
        var assets = [Object](), sources = [String: ProjectSource]()
        for ref in document.stickers.values.sorted(by: { $0.id < $1.id }) {
            let candidates = stickerSources(ref, entry: entry)
            guard let source = candidates.first else {
                throw AIError("ASSET_INVALID", "贴纸资产缺失，无法打开或导出。")
            }
            let asset: Object
            do {
                asset = try photos.verifySticker(source, id: ref.id, width: ref.width, height: ref.height)
            } catch let error as AIError where error.code == "ASSET_INVALID" {
                throw error
            } catch {
                throw AIError("ASSET_INVALID", "贴纸资产缺失、损坏或内容与工程记录不符，已拒绝。")
            }
            guard asset["sha256"] as? String == ref.sha256,
                  asset["width"] as? Int == ref.width,
                  asset["height"] as? Int == ref.height else {
                throw AIError("ASSET_INVALID", "贴纸资产摘要或尺寸与工程记录不符，已拒绝。")
            }
            sources[ref.id] = source
            assets.append(asset)
        }
        return (assets, sources)
    }

    private func copyStickers(_ document: ProjectDocument, into location: ProjectLocation,
                              created: inout [URL], previous: ProjectDocument? = nil) throws {
        guard !document.stickers.isEmpty else { return }
        try ensureAssetDirectory(location.stickers)
        let existing = Set(previous?.stickers.values.map(\.sha256) ?? [])
        let groups = Dictionary(grouping: document.stickers.values, by: \.sha256)
        for (digest, refs) in groups.sorted(by: { $0.key < $1.key }) {
            let target = location.stickers.appendingPathComponent("\(digest).png")
            if try ProjectDisk.exists(target) {
                try ProjectDisk.regular(target)
                if existing.contains(digest) { continue }
                let existingSource = ProjectSource(url: target, sha256: digest,
                                                   name: ProjectStatePrivacy.materialStickerName)
                _ = try verifyStickerAsset(existingSource, width: refs[0].width, height: refs[0].height)
                continue
            }
            var copied = false
            for ref in refs {
                var candidates = [ProjectSource]()
                if let current = photos.stickerSource(ref.id), current.sha256 == digest {
                    candidates.append(current)
                }
                candidates += stickerSources(ref, entry: active.entry)
                var tried = Set<URL>()
                for source in candidates where tried.insert(source.url).inserted {
                    guard let bytes = try? verifyStickerAsset(source, width: ref.width, height: ref.height) else {
                        continue
                    }
                    try ProjectDisk.write(bytes, to: target)
                    created.append(target)
                    copied = true
                    break
                }
                if copied { break }
            }
            guard copied else {
                throw AIError("ASSET_INVALID", "贴纸资产缺失或内容已变更，无法打包便携工程。")
            }
        }
    }

    private func ensureAssetDirectory(_ url: URL) throws {
        if try !ProjectDisk.exists(url) {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
        }
        try ProjectDisk.directory(url)
    }

    private func copyOriginals(_ list: [ProjectPhoto], document: ProjectDocument, entry: ProjectEntry,
                               to directory: URL) throws -> [URL] {
        var copied = Set<String>()
        var created = [URL]()
        do {
            for photo in list {
                let digest = document.fingerprint(for: photo)
                guard copied.insert(digest).inserted else { continue }
                let target = directory.appendingPathComponent(digest)
                let wrote = try autoreleasepool {
                    try copyOriginal(photo, digest: digest, entry: entry, target: target)
                }
                if wrote { created.append(target) }
            }
            return created
        } catch {
            for file in created { _ = unlink(file.path) }
            throw error
        }
    }

    private func copyOriginal(_ photo: ProjectPhoto, digest: String, entry: ProjectEntry, target: URL) throws -> Bool {
        if try ProjectDisk.exists(target) {
            let existing = try ProjectDisk.read(target, limit: ProjectDisk.originalLimit)
            guard ProjectDisk.digest(existing) == digest else {
                throw Failure("\(photo.name) · 便携工程中的原片与校验值不符，请另存新工程。")
            }
            return false
        }
        let current = try? sources(for: photo, fingerprint: digest, entry: active.entry)
        let stored = try? sources(for: photo, fingerprint: digest, entry: entry)
        var tried = Set<URL>()
        var invalid: Error?
        for source in (stored ?? []) + (current ?? []) where tried.insert(source.url).inserted {
            guard let bytes = try? Local.read(source.url, limit: ProjectDisk.originalLimit),
                  ProjectDisk.digest(bytes) == digest else { continue }
            // A portable manifest is untrusted. A matching digest, including for a
            // photo whose preview was deferred, does not prove a decodable original.
            var budget = 0
            do {
                _ = try photos.projectPreview(source, id: photo.id, name: photo.name, remaining: &budget)
            } catch is ProjectPreviewLimit {
                // Photos only throws this after validating the source and generating its preview.
            } catch {
                invalid = error
                continue
            }
            // The digest is the filename in both old and new packages. Copy source
            // bytes directly to retain TIFF precision, RAW sensor data and all PSD layers.
            try ProjectDisk.write(bytes, to: target)
            return true
        }
        if let invalid {
            let reason = (invalid as? Failure)?.message ?? "无法验证原片。"
            throw Failure("\(photo.name) · \(reason)")
        }
        throw Failure("\(photo.name) · 原片缺失或指纹不符，请先重新定位。")
    }
}

// MARK: - Immutable local-tool results (stage 8)

private typealias LocalContext = (document: ProjectDocument, position: Int, photo: Object, log: [Object],
                                  idx: Int, fingerprint: String)

extension ProjectStore {
    fileprivate var homeURL: URL { directory.deletingLastPathComponent() }

    private static let copyRequired = AIError("COPY_REQUIRED", "请另存副本保留原工程。旧版 0.8.0/0.8.1 无法编辑新版历史。")
    private static let stickerCopyRequired = AIError("COPY_REQUIRED", "请另存副本保留原工程。旧版 0.3.0–0.8.4 无法编辑含贴纸的新版历史。")
    private static let lockUnsupported = AIError("UNSUPPORTED", "当前编辑无法传递持久保护，请保留保护或返回较早的历史。")

    private func checkLocalProject() throws {
        try stale {
            try Stage4Data.validate(homeURL)
            try checkActiveManifest()
            let index = URL(fileURLWithPath: Stage4Data.physical(directory), isDirectory: true)
            let stored = try readEntry(active.entry.key, index: index)
            guard stored?.digest == active.entryDigest else { throw AIError.stale }
        }
    }

    func localNeedsCopy() throws -> Bool {
        try checkLocalProject()
        guard active.document != nil else { throw AIError.stale }
        return !permitsV2
    }

    func stickerNeedsCopy() throws -> Bool {
        try checkLocalProject()
        guard active.document != nil else { throw AIError.stale }
        return !permitsStickers
    }

    func isStickerDigestReferenced(_ sha256: String) -> Bool {
        guard ProjectDisk.isDigest(sha256) else { return false }
        if active.document?.stickers.values.contains(where: { $0.sha256 == sha256 }) == true {
            return true
        }
        // Fail-safe: return true on any unexpected index read error so shared files are never deleted.
        let index = URL(fileURLWithPath: Stage4Data.physical(directory), isDirectory: true)
        guard let found = try? entries(index) else { return true }
        for item in found.valid {
            if item.entry.automatic?.stickers.values.contains(where: { $0.sha256 == sha256 }) == true {
                return true
            }
            if let url = item.entry.location,
               let location = try? ProjectLocation.registered(url),
               let (doc, _) = try? location.load(),
               doc.stickers.values.contains(where: { $0.sha256 == sha256 }) {
                return true
            }
        }
        return false
    }

    private static func sameJSON(_ first: Object, _ second: Object) -> Bool {
        guard let a = try? JSONSerialization.data(withJSONObject: first, options: [.sortedKeys]),
              let b = try? JSONSerialization.data(withJSONObject: second, options: [.sortedKeys]) else { return false }
        return a == b
    }

    /// Portable packages are self-contained. Every other project uses the private data root.
    fileprivate func resultStore(for entry: ProjectEntry) throws -> ResultStore {
        if let url = entry.location, url.pathExtension.lowercased() == "yjportable" {
            return ResultStore(parent: try ProjectLocation.registered(url).url, strict: false)
        }
        return ResultStore(parent: URL(fileURLWithPath: Stage4Data.physical(homeURL), isDirectory: true), strict: true)
    }

    private func replay(_ use: ProjectStatePrivacy.ResultUse, store: ResultStore,
                        check: LocalCheck = {}) throws -> LocalPixels {
        try LocalResult.replay(use.reference) { digest in
            guard let info = use.assets[digest] else { throw ResultRaster.invalid }
            return try store.read(digest, info, check: check)
        }
    }

    private func verifyLockTransitions(_ document: ProjectDocument, read: (String, ResultRaster.Info) throws -> Data,
                                       check: LocalCheck = {}) throws {
        for (prior, next) in ProjectStatePrivacy.lockTransitions(in: document.state) {
            try check()
            guard let next, let currentMask = next["lockAsset"] as? String,
                  ResultRaster.integer(prior["width"]) == ResultRaster.integer(next["width"]),
                  ResultRaster.integer(prior["height"]) == ResultRaster.integer(next["height"]) else {
                throw ResultReference.invalid
            }
            let sameLock = prior["lockAsset"] as? String == currentMask
            let samePixels = prior["resultDigest"] as? String == next["resultDigest"] as? String
            if sameLock && samePixels { continue }
            try autoreleasepool {
                let oldAssets = try ResultReference.check(prior, origin: nil)
                let newAssets = try ResultReference.check(next, origin: nil)
                let lock = try ResultReference.lock(prior, assets: oldAssets, read: read)
                if !sameLock {
                    let newLock = try ResultReference.lock(next, assets: newAssets, read: read)
                    guard try ResultReference.preserves(lock, in: newLock, check: check) else {
                        throw ResultReference.invalid
                    }
                }
                if !samePixels {
                    let before = try LocalResult.replay(prior) { digest in
                        guard let info = oldAssets[digest] else { throw ResultReference.invalid }
                        return try read(digest, info)
                    }
                    let after = try LocalResult.replay(next) { digest in
                        guard let info = newAssets[digest] else { throw ResultReference.invalid }
                        return try read(digest, info)
                    }
                    try Self.verifyProtectedPixels(lock, before: before, after: after,
                                                   mismatch: ResultReference.invalid, check: check)
                }
            }
        }
    }

    /// Cold-open validates every distinct result, including final patch composition.
    private func verifyResults(_ document: ProjectDocument, entry: ProjectEntry,
                               check: LocalCheck = {}) throws {
        guard !document.resultUses.isEmpty else { return }
        let store = try resultStore(for: entry)
        let names = Dictionary(uniqueKeysWithValues: document.photos.map { ($0.id, $0.name) })
        var validated = Set<Data>()
        for use in document.resultUses {
            try check()
            let key = try JSONSerialization.data(withJSONObject: use.reference, options: [.sortedKeys])
            guard validated.insert(key).inserted else { continue }
            do { _ = try autoreleasepool { try replay(use, store: store, check: check) } }
            catch let error as AIError where error.code == "ASSET_INVALID" {
                let name = names[use.photoID].flatMap { ProjectStatePrivacy.isAbsolute($0) ? nil : $0 } ?? "照片"
                throw AIError("ASSET_INVALID", "「\(name)」\(use.location)的本地处理结果无法恢复。\(error.message)")
            }
        }
        try verifyLockTransitions(document, read: { try store.read($0, $1, check: check) }, check: check)
    }

    /// Copies exactly the assets the document references. Returns files this call created.
    @discardableResult
    private func copyResults(_ document: ProjectDocument, from source: ResultStore,
                             into target: ResultStore) throws -> [ResultStore.Addition] {
        var created = [ResultStore.Addition]()
        do {
            for (digest, info) in document.resultAssets.sorted(by: { $0.key < $1.key }) {
                if source.parent.standardizedFileURL.path == target.parent.standardizedFileURL.path {
                    continue
                }
                if let addition = try target.add(digest, source.read(digest, info)) { created.append(addition) }
            }
            return created
        } catch {
            created.forEach(target.discard)
            throw error
        }
    }

    // MARK: revision, reading and commit

    fileprivate func localContext(photoId: String, baseIdx: Int) throws -> LocalContext {
        guard (0...299).contains(baseIdx), let document = active.document,
              document.state["curId"] as? String == photoId,
              let fingerprint = document.fingerprints[photoId],
              let list = document.state["photos"] as? [Object],
              let position = list.firstIndex(where: { $0["id"] as? String == photoId }),
              let log = list[position]["log"] as? [Object],
              let idx = ResultRaster.integer(list[position]["idx"]), idx == baseIdx, idx < log.count
        else { throw AIError.stale }
        return (document, position, list[position], log, idx, fingerprint)
    }

    /// The original and every upstream result must still be exactly what the history records.
    fileprivate func verifyUpstream(_ context: LocalContext, check: LocalCheck = {}) throws {
        guard let source = context.document.photos.first(where: { $0.id == context.photo["id"] as? String }) else {
            throw AIError.stale
        }
        var candidates = [ProjectSource]()
        if let registered = photos.projectSource(source.id) { candidates.append(registered) }
        candidates += (try? sources(for: source, fingerprint: context.fingerprint, entry: active.entry)) ?? []
        var tried = Set<URL>()
        var original = false
        for candidate in candidates where tried.insert(candidate.url).inserted {
            try check()
            if let bytes = try? LocalFile.readSelected(candidate.url, limit: ProjectDisk.originalLimit),
               ProjectDisk.digest(bytes) == context.fingerprint { original = true; break }
        }
        try check()
        guard original else { throw AIError("STALE", "原片缺失或内容已变更，请重新定位原片后再处理。") }
        var assets = [String: ResultRaster.Info]()
        for step in context.log[0...context.idx] {
            guard let reference = (step["pro"] as? Object)?["localResult"] else { continue }
            assets.merge(try ResultReference.check(reference, origin: context.fingerprint)) { $1 }
        }
        guard !assets.isEmpty else { return }
        let store = try resultStore(for: active.entry)
        for (digest, info) in assets.sorted(by: { $0.key < $1.key }) { try store.verify(digest, info, check: check) }
    }

    fileprivate func revisionDigest(_ context: LocalContext) throws -> String {
        var assets = Set<String>()
        for step in context.log[0...context.idx] {
            guard let reference = (step["pro"] as? Object)?["localResult"] else { continue }
            assets.formUnion(try ResultReference.check(reference, origin: context.fingerprint).keys)
        }
        var body: Object = [
            "identity": active.entry.identity.uuidString, "photo": context.photo["id"] as? String ?? "",
            "idx": context.idx, "origin": context.fingerprint, "log": Array(context.log[0...context.idx]),
            "assets": assets.sorted(),
            "entry": active.entryDigest.map { $0 as Any } ?? NSNull(),
            "manifest": active.manifestDigest.map { $0 as Any } ?? NSNull()
        ]
        body["salt"] = localSalt.base64EncodedString()
        guard JSONSerialization.isValidJSONObject(body) else { throw AIError.invalid }
        return ProjectDisk.digest(try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]))
    }

    private func stale<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as AIError { throw error }
        catch { throw AIError.stale }
    }

    func localRevision(photoId: String, baseIdx: Int, v: [Int], pro: Object) throws -> String {
        let context = try localContext(photoId: photoId, baseIdx: baseIdx)
        let step = context.log[context.idx]
        let saved = (step["v"] as? [Any])?.map(ResultRaster.integer)
        guard v.count == 10, v.allSatisfy({ (-100...100).contains($0) }), saved?.count == 10,
              saved?.compactMap({ $0 }) == v,
              Self.sameJSON(step["pro"] as? Object ?? [:], pro) else { throw AIError.stale }
        try checkLocalProject()
        try verifyUpstream(context)
        return try revisionDigest(context)
    }

    func localAnchor(photoId: String, index: Int) throws -> Object {
        try stale {
            try checkLocalProject()
            guard let document = active.document, document.state["curId"] as? String == photoId,
                  let list = document.state["photos"] as? [Object],
                  let position = list.firstIndex(where: { $0["id"] as? String == photoId }),
                  let current = ResultRaster.integer(list[position]["idx"]), (0...299).contains(current),
                  (0...current).contains(index), let log = list[position]["log"] as? [Object],
                  log.indices.contains(index), let fingerprint = document.fingerprints[photoId],
                  let values = log[index]["v"] as? [Any], values.count == 10,
                  values.allSatisfy({ ResultRaster.integer($0).map { (-100...100).contains($0) } == true })
            else { throw AIError.stale }
            let context: LocalContext = (document, position, list[position], log, index, fingerprint)
            do { try verifyUpstream(context) } catch { throw AIError.stale }
            return ["v": values, "pro": log[index]["pro"] as? Object ?? [:]]
        }
    }

    private func localUse(id: String, reference: Object) throws -> ProjectStatePrivacy.ResultUse {
        try checkLocalProject()
        guard let document = active.document, let origin = document.fingerprints[id] else { throw AIError.stale }
        _ = try ResultReference.check(reference, origin: origin)
        guard let use = document.resultUses.first(where: {
            $0.photoID == id && Self.sameJSON($0.reference, reference)
        }) else { throw ResultReference.invalid }
        return use
    }

    func localPixels(id: String, reference: Object) throws -> LocalPixels {
        try replay(localUse(id: id, reference: reference), store: resultStore(for: active.entry))
    }

    func localLock(id: String, reference: Object) throws -> Data {
        let use = try localUse(id: id, reference: reference)
        let store = try resultStore(for: active.entry)
        _ = try replay(use, store: store)
        return try ResultReference.lock(use.reference, assets: use.assets) { try store.read($0, $1) }
    }

    private static func unpacked(_ value: Any, tables: [Object], field: String? = nil) -> Any {
        if let object = value as? Object {
            if field == "lut", object.count == 1, let index = ResultRaster.integer(object["table"]),
               tables.indices.contains(index) { return tables[index] }
            return object.reduce(into: Object()) { result, entry in
                result[entry.key] = unpacked(entry.value, tables: tables, field: entry.key)
            }
        }
        if let list = value as? [Any], !(value is [NSNumber]) { return list.map { unpacked($0, tables: tables) } }
        return value
    }

    private static func canonical(_ state: Object) throws -> Data {
        var plain = state
        let tables = plain.removeValue(forKey: "tables") as? [Object] ?? []
        let value = unpacked(plain, tables: tables)
        guard JSONSerialization.isValidJSONObject(value) else { throw AIError.invalid }
        return try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private static func verifyProtectedPixels(_ lock: Data, before: LocalPixels, after: LocalPixels,
                                              mismatch: AIError = lockUnsupported, check: LocalCheck) throws {
        guard before.width == after.width, before.height == after.height,
              before.rgba.count == lock.count * 4, after.rgba.count == before.rgba.count
        else { throw mismatch }
        try lock.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
            try before.rgba.withUnsafeBytes { (prior: UnsafeRawBufferPointer) in
                try after.rgba.withUnsafeBytes { (next: UnsafeRawBufferPointer) in
                    for i in 0..<mask.count {
                        if i.isMultiple(of: 65_536) { try check() }
                        guard mask[i] == 255 else { continue }
                        let at = i * 4
                        guard prior[at..<at + 4].elementsEqual(next[at..<at + 4]) else { throw mismatch }
                    }
                }
            }
        }
    }

    /// Publishes one new history step. Everything fallible is prepared first; the last
    /// `check()` runs inside the file replacement right before the rename, and nothing after a
    /// successful rename can throw.
    func commitLocal(photoId: String, baseIdx: Int, expected: String, product: LocalProduct,
                     state: Object, check: LocalCheck) throws -> Int {
        try check()
        do {
            return try withIndex { index in try commit(index, photoId, baseIdx, expected, product, state, check) }
        } catch let error as Failure {
            throw AIError(error.message.contains("另一个影简窗口") ? "BUSY" : "STORAGE", error.message)
        }
    }

    private func commit(_ index: URL, _ photoId: String, _ baseIdx: Int, _ expected: String, _ product: LocalProduct,
                        _ state: Object, _ check: LocalCheck) throws -> Int {
        try Stage4Data.validate(homeURL)
        let context = try localContext(photoId: photoId, baseIdx: baseIdx)
        try stale { try checkActiveManifest() }
        try verifyUpstream(context)
        guard try revisionDigest(context) == expected else { throw AIError.stale }

        let reference = product.reference
        let assets = try ResultReference.check(reference, origin: context.fingerprint)
        let allowV2 = permitsV2
        if ResultReference.isV2(reference), !allowV2 { throw Self.copyRequired }
        let label = try LocalResult.label(reference)
        guard product.label == label, Set(product.files.keys).isSubset(of: Set(assets.keys)) else {
            throw AIError.invalid
        }

        // The new snapshot must be the saved one plus exactly this step.
        func make(_ raw: Object) throws -> ProjectDocument {
            do {
                return try ProjectDocument(identity: active.entry.identity, state: raw,
                                           fingerprints: context.document.fingerprints, version: 2)
            } catch let error as Failure { throw AIError("INVALID", error.message) }
        }
        var base = context.document.state
        var list = base["photos"] as? [Object] ?? []
        var photo = context.photo
        var log = Array(context.log[0...context.idx])
        let appended: Object = ["layer": NSNull(), "name": label, "pro": ["localResult": reference],
                                "v": [Int](repeating: 0, count: 10)]
        log.append(appended)
        if log.count > 300 { log.remove(at: 1) }
        photo["log"] = log
        photo["idx"] = log.count - 1
        for key in ["points", "layers", "masks"] { photo[key] = [Any]() }
        list[context.position] = photo
        base["photos"] = list
        let expectedDocument = try make(base)
        let candidate = try make(state)
        guard let rawPhotos = state["photos"] as? [Object], rawPhotos.indices.contains(context.position),
              let rawLog = rawPhotos[context.position]["log"] as? [Object],
              rawLog.count == log.count, let rawStep = rawLog.last, Self.sameJSON(rawStep, appended),
              candidate.resultAssets == expectedDocument.resultAssets else { throw AIError.invalid }
        var normalized = candidate.state
        var normalizedPhotos = normalized["photos"] as? [Object] ?? []
        guard normalizedPhotos.indices.contains(context.position) else { throw AIError.invalid }
        for key in ["points", "layers", "masks"] where normalizedPhotos[context.position][key] == nil {
            normalizedPhotos[context.position][key] = [Any]()
        }
        normalized["photos"] = normalizedPhotos
        guard try Self.canonical(expectedDocument.state) == Self.canonical(normalized) else { throw AIError.invalid }
        let newIdx = log.count - 1

        guard let stored = try? readEntry(active.entry.key, index: index), stored.digest == active.entryDigest,
              stored.entry.identity == active.entry.identity,
              stored.entry.location?.path == active.entry.location?.path else { throw AIError.stale }
        let store = try resultStore(for: active.entry)
        func read(_ digest: String, _ info: ResultRaster.Info) throws -> Data {
            try check()
            if let bytes = product.files[digest] {
                guard ProjectDisk.digest(bytes) == digest, try ResultRaster.validate(bytes) == info
                else { throw ResultRaster.invalid }
                return bytes
            }
            return try store.read(digest, info, check: check)
        }
        // A product assembled from valid individual files must also replay before publication.
        try autoreleasepool {
            let next = try LocalResult.replay(reference) { digest in
                guard let info = assets[digest] else { throw ResultRaster.invalid }
                return try read(digest, info)
            }
            let currentPro = context.log[context.idx]["pro"] as? Object ?? [:]
            if let prior = currentPro["localResult"] as? Object, prior["lockAsset"] != nil {
                let priorAssets = try ResultReference.check(prior, origin: context.fingerprint)
                let inherited = try ResultReference.lock(prior, assets: priorAssets) {
                    try store.read($0, $1, check: check)
                }
                let carried = try ResultReference.lock(reference, assets: assets, read: read)
                guard try ResultReference.preserves(inherited, in: carried, check: check) else {
                    throw Self.lockUnsupported
                }
                let previous = try LocalResult.replay(prior) { digest in
                    guard let info = priorAssets[digest] else { throw ResultRaster.invalid }
                    return try store.read(digest, info, check: check)
                }
                try Self.verifyProtectedPixels(inherited, before: previous, after: next, check: check)
            }
        }
        // This walks redo, versions and queued work even when the current branch did not change them.
        // Every existing result must still be recoverable when the new history is published.
        try verifyResults(context.document, entry: active.entry, check: check)
        try verifyLockTransitions(candidate, read: read, check: check)

        var created = [ResultStore.Addition]()
        var committed = false
        defer { if !committed { created.forEach(store.discard) } }
        for (digest, bytes) in product.files.sorted(by: { $0.key < $1.key }) {
            try check()
            if let addition = try store.add(digest, bytes, check: check) { created.append(addition) }
        }
        try verifyUpstream(context, check: check)

        var entry = stored.entry
        entry.version = 2
        if let url = entry.location {
            let location = try ProjectLocation.registered(url)
            let projection = location.portable || candidate.hasV2Result || context.document.hasV2Result ||
                !entry.portableJobs.isEmpty ? ProjectPortableState(candidate.state) : nil
            let published = try projection.map {
                try ProjectDocument(identity: candidate.identity, state: $0.state,
                                    fingerprints: candidate.fingerprints, version: 2)
            } ?? candidate
            let bytes = try ProjectDisk.encode(published.object, format: ProjectDisk.projectFormat2)
            let revision = ProjectDisk.digest(bytes)
            guard let manifest = active.manifestDigest else { throw AIError.stale }
            if let projection {
                entry.portableJobs = entry.portableJobs.filter { $0.key == manifest && $0.key != revision }
                if !projection.localJobs.isEmpty { entry.portableJobs[revision] = projection.localJobs }
            }
            try ProjectDisk.write(bytes, to: location.manifest, replacing: manifest, beforeCommit: check)
            committed = true
            // The named manifest is authoritative. Open repairs a lagging entry after
            // an interrupted index update, and a committed result is never rolled back.
            let entryDigest = (try? writeEntry(entry, index: index, replacing: stored.digest)) ?? stored.digest
            activate(Active(entry: entry, document: candidate, manifestDigest: revision, entryDigest: entryDigest),
                     permitsV2: allowV2, permitsStickers: permitsStickers)
        } else {
            entry.automatic = candidate
            let data = try ProjectDisk.encode(entry.object, format: ProjectDisk.appFormat2)
            try ProjectDisk.write(data, to: entryURL(entry.key, index: index), replacing: stored.digest,
                                  beforeCommit: check)
            committed = true
            activate(Active(entry: entry, document: candidate, manifestDigest: nil,
                            entryDigest: ProjectDisk.digest(data)), permitsV2: allowV2, permitsStickers: permitsStickers)
        }
        return newIdx
    }
}
