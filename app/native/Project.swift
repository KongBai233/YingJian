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

    init(identity: UUID, state: Object, fingerprints: [String: String]) throws {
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
        self.identity = identity
        var references = [String: BackgroundAssetRef]()
        self.state = try ProjectStatePrivacy.localState(state, backgrounds: &references)
        self.backgrounds = references
        self.fingerprints = fingerprints
    }

    init(_ object: Object) throws {
        guard Set(object.keys).isSubset(of: ["identity", "state", "fingerprints", "backgrounds"]),
              let id = object["identity"] as? String, let identity = UUID(uuidString: id),
              let state = object["state"] as? Object, let fingerprints = object["fingerprints"] as? [String: String]
        else { throw Failure("工程清单无效或版本不支持。") }
        try self.init(identity: identity, state: state, fingerprints: fingerprints)
        if let raw = object["backgrounds"] {
            guard let hashes = raw as? [String: String], hashes == backgrounds.mapValues(\.sha256)
            else { throw Failure("工程背景指纹清单与编辑记录不符。") }
        }
    }

    var object: Object {
        var result: Object = ["identity": identity.uuidString, "state": state, "fingerprints": fingerprints]
        if !backgrounds.isEmpty { result["backgrounds"] = backgrounds.mapValues(\.sha256) }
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

    init(_ object: Object, key: UUID) throws {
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
        if let contents = object["automatic"] as? Object { automatic = try ProjectDocument(contents) }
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

    init(_ input: URL) throws {
        guard input.isFileURL else { throw Failure("请选择本机工程文件或便携工程目录。") }
        try Stage4Data.excludeLegacy(input)
        let parent = input.deletingLastPathComponent().resolvingSymlinksInPath()
        try ProjectDisk.directory(parent)
        url = parent.appendingPathComponent(input.lastPathComponent)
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
        }
        let data = try ProjectDisk.read(manifest)
        let document = try ProjectDocument(ProjectDisk.decode(data, format: ProjectDisk.projectFormat))
        if portable {
            let publicState = ProjectPortableState(document.state).state
            let sanitized = try ProjectDocument(identity: document.identity, state: publicState,
                                                fingerprints: document.fingerprints)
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
        try Stage4Data.excludeLegacy(directory)
        let parent = directory.deletingLastPathComponent().resolvingSymlinksInPath()
        let index = parent.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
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
        let object = try ProjectDisk.decode(data, format: ProjectDisk.appFormat)
        return (try ProjectEntry(object, key: key), ProjectDisk.digest(data))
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
        active = Active(entry: entry, document: document, entryDigest: digest)
        photos.replaceProjectSources([:], fingerprints: [])
        photos.replaceBackgroundSources([:])
        return entry.summary
    }

    @discardableResult
    private func writeEntry(_ entry: ProjectEntry, index: URL, replacing digest: String?) throws -> String {
        let data = try ProjectDisk.encode(entry.object, format: ProjectDisk.appFormat)
        try ProjectDisk.write(data, to: entryURL(entry.key, index: index), replacing: digest)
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
            _ = try ProjectDisk.encode(document.object, format: ProjectDisk.projectFormat)
            let portable = ProjectPortableState(document.state)
            let projection = try ProjectDocument(identity: document.identity, state: portable.state,
                                                 fingerprints: document.fingerprints)
            _ = try ProjectDisk.encode(projection.object, format: ProjectDisk.projectFormat)
            if let manifest = active.manifestDigest, !portable.localJobs.isEmpty {
                entry.portableJobs[manifest] = portable.localJobs
            }
            if entry.location == nil { entry.automatic = document }
            _ = try ProjectDisk.encode(entry.object, format: ProjectDisk.appFormat)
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
        let document = try ProjectDocument(identity: entry.identity, state: state, fingerprints: fingerprints)
        try checkAdvancedSources(document, entry: entry)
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
        return document
    }

    private func save(_ state: Object, index: URL) throws -> Object {
        let stored = try readEntry(active.entry.key, index: index)
        var entry = stored?.entry ?? active.entry
        guard entry.identity == active.entry.identity, entry.location?.path == active.entry.location?.path else {
            throw Failure("工程索引已变更，请重新打开。")
        }
        let document = try prepare(state, entry: &entry)
        entry.usedAt = Date().timeIntervalSince1970
        if let url = entry.location {
            let location = try ProjectLocation.registered(url)
            let portable = location.portable ? ProjectPortableState(document.state) : nil
            let published = try portable.map {
                try ProjectDocument(identity: document.identity, state: $0.state, fingerprints: document.fingerprints)
            } ?? document
            let bytes = try ProjectDisk.encode(published.object, format: ProjectDisk.projectFormat)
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
            }
            // Commit native links first. Extra link records are harmless if publishing the
            // public manifest fails, and old fingerprints retain their previous links.
            if let portable {
                entry.portableJobs = entry.portableJobs.filter { $0.key == expected && $0.key != revision }
                if !portable.localJobs.isEmpty { entry.portableJobs[revision] = portable.localJobs }
            }
            let entryDigest = try writeEntry(entry, index: index, replacing: stored?.digest)
            if revision != expected { try ProjectDisk.write(bytes, to: location.manifest, replacing: expected) }
            saved = true
            active = Active(entry: entry, document: document, manifestDigest: revision,
                            entryDigest: entryDigest)
        } else {
            guard stored?.digest == active.entryDigest else {
                throw Failure("本机自动保存工程已有其他改动，请重新打开或另存。")
            }
            entry.automatic = document
            let entryDigest = try writeEntry(entry, index: index, replacing: stored?.digest)
            active = Active(entry: entry, document: document, entryDigest: entryDigest)
        }
        photos.setProjectFingerprints(document.orderedFingerprints)
        return entry.summary
    }

    private func saveNew(_ state: Object, destination: ProjectLocation, index: URL) throws -> Object {
        guard try !ProjectDisk.exists(destination.url) else {
            throw Failure("此处已有同名文件或目录，请换一个名称。")
        }
        let key = UUID()
        var entry = ProjectEntry(key: key, identity: key, location: destination.url)
        let document = try prepare(state, entry: &entry)
        let publicState = destination.portable ? ProjectPortableState(document.state).state : document.state
        let published = try ProjectDocument(identity: document.identity, state: publicState, fingerprints: document.fingerprints)
        let bytes = try ProjectDisk.encode(published.object, format: ProjectDisk.projectFormat)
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

        let staged = try writeEntry(entry, index: index, replacing: nil)
        do {
            try ProjectDisk.write(bytes, to: destination.url)
        } catch {
            _ = unlink(entryURL(key, index: index).path)
            throw error
        }
        entry.usedAt = Date().timeIntervalSince1970
        let entryDigest: String
        do {
            entryDigest = try writeEntry(entry, index: index, replacing: staged)
        } catch {
            throw Failure("已写入另存工程，但未能切换。请从「打开工程」选择刚保存的工程。")
        }
        active = Active(entry: entry, document: document, manifestDigest: ProjectDisk.digest(bytes),
                        entryDigest: entryDigest)
        photos.replaceProjectSources(registeredSources(document))
        photos.setProjectFingerprints(document.orderedFingerprints)
        photos.replaceBackgroundSources(document.backgrounds.compactMapValues { photos.backgroundSource($0.id) })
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
        if let manifestDigest, let permissions = entry.portableJobs[manifestDigest] {
            let state = ProjectPortableState.restoring(permissions, in: document.state)
            document = try ProjectDocument(identity: document.identity, state: state, fingerprints: document.fingerprints)
        }
        let result = previews(document.photos, document: document, entry: entry)
        let backgrounds = restoreBackgrounds(document, entry: entry)
        entry.usedAt = Date().timeIntervalSince1970
        let committed = try writeEntry(entry, index: index, replacing: entryDigest)
        active = Active(entry: entry, document: document, manifestDigest: manifestDigest, entryDigest: committed)
        photos.replaceProjectSources(result.sources, unavailable: result.unavailable,
                                     fingerprints: document.orderedFingerprints)
        photos.replaceBackgroundSources(backgrounds.sources)
        var reply = entry.summary
        reply["backgrounds"] = backgrounds.assets
        reply["missingBackgrounds"] = backgrounds.missing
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
        active.entry = entry
        active.entryDigest = entryDigest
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
            active.entryDigest = try writeEntry(updated, index: index, replacing: expected)
            active.entry = updated
        }
        photos.setBackgroundSource(source, id: id)
        return ["asset": asset]
    }

    private func checkActiveManifest() throws {
        guard let file = active.entry.location, let revision = active.manifestDigest else { return }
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
