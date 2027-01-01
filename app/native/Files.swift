import Foundation
import Darwin

typealias Object = [String: Any]

struct Failure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Keep the existing store API. Invalid overrides never fall back to user data.
enum Stage4Data {
    private static let invalid = Failure("请为阶段 9 第一批 选择本机独立数据目录，不能使用旧版目录、文件或符号链接。")

    static func resolve(in support: URL,
                        override: String? = ProcessInfo.processInfo.environment["YJ_DATA_HOME"]) throws -> URL {
        let home: URL
        if let override {
            guard override.hasPrefix("/"), !override.split(separator: "/").contains(".."),
                  !override.utf8.contains(0) else { throw invalid }
            home = URL(fileURLWithPath: override, isDirectory: true)
        } else {
            home = Looks.libraryDirectory(in: support)
        }
        try validate(home, create: override == nil)
        return home
    }

    // Also reject paths supplied by panels or previously saved project references.
    private static let legacy: Set<String> = [
        "影简", "映简",
        "影简-stage4", "stage4",
        "影简-stage4-b2", "影简-stage4b2", "stage4b2", "stage4-b2",
        "影简-stage4-b3", "影简-stage4b3", "stage4b3", "stage4-b3",
        "影简-stage5-b1", "影简-stage5b1", "stage5b1", "stage5-b1",
        "影简-stage5-b2", "影简-stage5b2", "stage5b2", "stage5-b2",
        "影简-stage5-b3", "影简-stage5b3", "stage5b3", "stage5-b3",
        "影简-stage5-b3-compare", "影简-stage5b3compare", "影简-stage5b3-compare",
        "stage5b3compare", "stage5b3-compare", "stage5-b3-compare",
        "影简-stage6-b1", "影简-stage6b1", "stage6b1", "stage6-b1",
        "影简-stage6-b2", "影简-stage6b2", "stage6b2", "stage6-b2",
        "影简-stage7-b1", "影简-stage7b1", "stage7b1", "stage7-b1",
        "影简-stage7-b2", "影简-stage7b2", "stage7b2", "stage7-b2",
        "影简-stage8-b1", "影简-stage8b1", "stage8b1", "stage8-b1",
        "影简-stage8-b2", "影简-stage8b2", "stage8b2", "stage8-b2",
        "影简-stage8-b3", "影简-stage8b3", "stage8b3", "stage8-b3",
        "影简-stage8-b4", "影简-stage8b4", "stage8b4", "stage8-b4",
        "影简-stage8-b5", "影简-stage8b5", "stage8b5", "stage8-b5"
    ]

    static func excludeLegacy(_ url: URL) throws {
        guard url.isFileURL, !url.pathComponents.contains("..") else { throw invalid }
        guard url.pathComponents.allSatisfy({
            !legacy.contains(Self.fold($0).replacingOccurrences(of: "簡", with: "简"))
        }) else { throw invalid }
    }

    static func fold(_ name: String) -> String {
        name.precomposedStringWithCompatibilityMapping.folding(options: [.caseInsensitive], locale: nil)
    }

    static func physical(_ url: URL) -> String {
        let path = url.path
        return path == "/var" || path == "/tmp" || path.hasPrefix("/var/") || path.hasPrefix("/tmp/")
            ? "/private" + path : path
    }

    static func validate(_ home: URL, create: Bool = false) throws {
        try excludeLegacy(home)
        guard home.path != "/" else { throw invalid }
        try LocalFile.mountsAllow(physical(home))
        let fd = try openDirectory(physical(home), create: create)
        defer { close(fd) }
        _ = try LocalFile.volume(fd)
        try LocalFile.checkFlags(fd, try LocalFile.info(fd))
        for name in ["looks.json", "looks.lock", "meta.json", "styles.json", "styles.lock",
                     "projects", "exports", "ai", "tether", "materials", "material-backgrounds",
                     "material-stickers", "models", "models.lock", "results"] {
            var st = stat()
            if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw invalid }
            } else if name.hasSuffix(".json") || name.hasSuffix(".lock") {
                guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else { throw invalid }
            } else {
                guard st.st_mode & S_IFMT == S_IFDIR else { throw invalid }
            }
        }
    }

    private static func openDirectory(_ path: String, create: Bool) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC
        let fd = open(path, flags)
        if fd >= 0 { return fd }
        guard create, errno == ENOENT, path != "/" else { throw invalid }
        let parent = (path as NSString).deletingLastPathComponent
        let parentFD = try openDirectory(parent, create: true)
        defer { close(parentFD) }
        try Local.check(URL(fileURLWithPath: parent, isDirectory: true))
        let name = (path as NSString).lastPathComponent
        guard mkdirat(parentFD, name, 0o700) == 0 || errno == EEXIST else { throw invalid }
        return try openDirectory(path, create: false)
    }
}

enum Local {
    static func check(_ url: URL) throws {
        try Stage4Data.excludeLegacy(url)
        try Stage4Data.excludeLegacy(url.resolvingSymlinksInPath())
        guard url.isFileURL, try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true
        else { throw Failure("请选择本机磁盘上的文件或目录。") }
    }

    static func read(_ url: URL, limit: Int) throws -> Data {
        try check(url)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw Failure("无法打开，请检查文件位置和读取权限。") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw Failure("请选择普通文件。")
        }
        guard info.st_size <= limit else { throw Failure("文件超过 \(limit) 字节限制。") }
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count == info.st_size,
              !bytes.isEmpty else { throw Failure("文件为空或读取不完整。") }
        return bytes
    }

    // Only publish a fully written and checked sibling. RENAME_EXCL also protects
    // against a file appearing between name selection and the final rename.
    static func publish(_ bytes: Data, as requested: URL, verify: (URL) throws -> Void) throws -> String {
        let dir = requested.deletingLastPathComponent()
        try check(dir)
        let temp = dir.appendingPathComponent(".yj-\(UUID().uuidString).tmp")
        try bytes.write(to: temp, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: temp) }
        try verify(temp)
        let stem = requested.deletingPathExtension().lastPathComponent
        for i in 1...10000 {
            let url = i == 1 ? requested :
                dir.appendingPathComponent("\(stem)_\(i)").appendingPathExtension(requested.pathExtension)
            if renamex_np(temp.path, url.path, UInt32(RENAME_EXCL)) == 0 { return url.path }
            guard errno == EEXIST else { throw Failure("无法安全保存，请检查磁盘空间、目录权限或改用本机目录。") }
        }
        throw Failure("同名文件过多，请换一个目录。")
    }
}

func validNumber(_ value: Any?) -> Bool {
    guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          (-100.0...100.0).contains(n.doubleValue) else { return false }
    return n.doubleValue.rounded() == n.doubleValue
}

final class Looks {
    static func libraryDirectory(in support: URL) -> URL {
        support.appendingPathComponent("影简-stage9-b1", isDirectory: true)
    }

    let directory: URL
    private var loaded = false
    private var revision: String?
    private static let limit = 64 * 1024 * 1024
    private static let recordLimit = 24 * 1024 * 1024

    init(directory: URL) { self.directory = directory }

    private static func encode(_ value: Any) throws -> Data {
        try JSONEncoder().encode(RecipeJSON(raw: value))
    }

    // Keep binary64 values exact through the library rather than introducing a
    // decimal intermediate on the next load.
    private struct RecipeJSON: Encodable {
        let raw: Any
        func encode(to encoder: Encoder) throws {
            var out = encoder.singleValueContainer()
            switch raw {
            case let value as String: try out.encode(value)
            case let value as NSNumber: try out.encode(value.doubleValue)
            case let value as Object: try out.encode(value.mapValues { RecipeJSON(raw: $0) })
            case let value as [Any]: try out.encode(value.map { RecipeJSON(raw: $0) })
            default: throw Failure("配方内容无效。")
            }
        }
    }

    private static func validate(_ list: [Object]) throws {
        var channels = 0
        for look in list {
            try ColorRecipe.validate(look)
            let lut = (look["params"] as? Object)?["lut"] as? Object
            channels += (lut?["values"] as? [NSNumber])?.count ?? 0
            guard channels <= 3_295_500 else { throw Failure("配方库中的色表总量超限。") }
        }
    }

    private func read(_ fd: Int32) throws -> ([Object], String?) {
        do {
            guard let bytes = try LocalFile.readOptional(fd, "looks.json", limit: Self.limit) else {
                return ([], nil)
            }
            return (try ColorRecipe.readLibrary(bytes), ProjectDisk.digest(bytes))
        } catch {
            throw Failure("本机配方库损坏、超限或无法读取，已保留原文件。")
        }
    }

    func load() throws -> [Object] {
        try LocalFile.withHome(directory, lock: "looks.lock") { fd in
            let (list, digest) = try read(fd)
            revision = digest
            loaded = true
            return list
        }
    }

    func save(_ list: [Object]) throws {
        try Self.validate(list)
        let bytes = try Self.encode(list)
        _ = try ColorRecipe.readLibrary(bytes)
        try LocalFile.withHome(directory, lock: "looks.lock") { fd in
            let (_, digest) = try read(fd)
            guard loaded ? revision == digest : digest == nil else {
                throw Failure("配方库已更新，请重新读取后再保存。")
            }
            try LocalFile.publish(fd, "looks.json", bytes: bytes, expected: digest, limit: Self.limit)
            revision = ProjectDisk.digest(bytes)
            loaded = true
        }
    }

    func importText(_ url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "json" else { throw Failure("请选择 JSON 配方。") }
        let bytes = try LocalFile.readSelected(url, limit: Self.recordLimit)
        let look = try ColorRecipe.read(bytes)
        return String(decoding: try Self.encode(look), as: UTF8.self)
    }

    func exportText(_ text: String, to url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "json" else { throw Failure("请选择 JSON 格式。") }
        let look = try ColorRecipe.read(Data(text.utf8))
        let bytes = try Self.encode(look)
        _ = try ColorRecipe.read(bytes)
        let parent = url.deletingLastPathComponent()
        let fd = try LocalFile.openPath(parent)
        defer { close(fd) }
        let stem = url.deletingPathExtension().lastPathComponent
        for i in 1...10_000 {
            let name = i == 1 ? url.lastPathComponent : "\(stem)_\(i).json"
            try LocalFile.checkComponent(name)
            if try LocalFile.entry(fd, name) != nil { continue }
            do {
                try LocalFile.publish(fd, name, bytes: bytes, expected: nil, limit: Self.recordLimit)
                return parent.appendingPathComponent(name).path
            } catch let error as AIError where error.code == "CHANGED" {
                continue
            }
        }
        throw Failure("同名文件过多，请换一个目录。")
    }
}

// C07 is a closed, versioned format. Never serialize an unvalidated JS object
// or accept extra fields in samples, snapshots, scene recipes or LUTs.
struct StyleProfiles {
    let directory: URL
    private static let limit = 8 * 1024 * 1024
    private static let invalid = Failure("风格档案格式或参数无效，请检查样片、历史版本和颜色数据。")
    private static let scenes: Set<String> = ["indoor-warm", "cool-mixed", "bright-outdoor", "balanced"]
    private static let recipeKeys: Set<String> = ["v", "whites", "blacks", "vibrance", "curveRgb"]
    private static let featureKeys: Set<String> = ["meanLuma", "dynamicRange", "warm", "tint", "chroma"]
    private static let profileKeys: Set<String> = ["schema", "id", "name", "createdAt", "updatedAt",
                                                   "minSamples", "status", "samples", "model"]

    private static func text(_ raw: Any?) throws -> String {
        guard let s = raw as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              s.utf8.count <= 256 else { throw invalid }
        let normalized = s.precomposedStringWithCompatibilityMapping
        guard normalized != ".", normalized != "..",
              normalized.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:<>").union(.controlCharacters)) == nil,
              normalized.range(of: #"(?i)www\.|[a-z0-9+_=]{40,}"#, options: .regularExpression) == nil
        else { throw invalid }
        return s
    }

    private static func identifier(_ raw: Any?, optical: Bool = false) throws -> String {
        let pattern = optical ? #"^sig-[0-9a-f]{8,32}\z"# : #"^[A-Za-z0-9_-]{1,80}\z"#
        guard let s = raw as? String, s.utf8.count <= 80,
              s.range(of: pattern, options: .regularExpression) != nil else { throw invalid }
        return s
    }

    private static func numeric(_ raw: Any?, _ range: ClosedRange<Double>, integer: Bool = false) -> Bool {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
        let x = n.doubleValue
        return x.isFinite && range.contains(x) && (!integer || x == x.rounded())
    }

    private static func recipe(_ obj: Object, extra: Set<String> = []) throws {
        guard Set(obj.keys) == recipeKeys.union(extra), let v = obj["v"] as? [NSNumber],
              v.count == 10, v.allSatisfy(validNumber),
              ["whites", "blacks", "vibrance"].allSatisfy({ validNumber(obj[$0]) }),
              let curve = obj["curveRgb"] as? [NSNumber], curve.count == 5,
              curve.allSatisfy({ numeric($0, 0...255, integer: true) }) else { throw invalid }
    }

    private static func features(_ raw: Any?, centroid: Bool = false) throws {
        let keys = centroid ? featureKeys : featureKeys.union(["p10", "p50", "p90", "highlightRatio", "shadowRatio"])
        guard let values = raw as? Object, Set(values.keys) == keys else { throw invalid }
        for (key, value) in values {
            let low = key == "warm" || key == "tint" ? -255.0 : 0.0
            guard numeric(value, low...(key.hasSuffix("Ratio") ? 1 : 255)) else { throw invalid }
        }
    }

    private static func model(_ raw: Any?, counts: [String: Int], total: Int) throws {
        if total < 3 {
            guard raw is NSNull else { throw invalid }
            return
        }
        guard let obj = raw as? Object, Set(obj.keys) == ["sampleCount", "global", "scenes", "centroid", "lut"],
              numeric(obj["sampleCount"], Double(total)...Double(total)),
              let global = obj["global"] as? Object, let groups = obj["scenes"] as? [String: Object],
              Set(groups.keys) == Set(counts.keys)
        else { throw invalid }
        try recipe(global)
        try features(obj["centroid"], centroid: true)
        for (scene, group) in groups {
            guard let n = counts[scene], numeric(group["count"], Double(n)...Double(n)) else { throw invalid }
            try recipe(group, extra: ["count"])
        }
        if obj["lut"] is NSNull { return }
        guard total >= 4, let lut = obj["lut"] as? Object, Set(lut.keys) == ["size", "name", "values"],
              numeric(lut["size"], 17...17), let values = lut["values"] as? [NSNumber],
              values.count == 14739, values.allSatisfy({ numeric($0, 0...1) }) else { throw invalid }
        _ = try text(lut["name"])
    }

    private static func profile(_ obj: Object, snapshot: Bool) throws -> String {
        guard Set(obj.keys) == (snapshot ? profileKeys : profileKeys.union(["versions"])),
              obj["schema"] as? String == "YJ-style-profiles-1", numeric(obj["minSamples"], 3...3),
              ["createdAt", "updatedAt"].allSatisfy({ numeric(obj[$0], 0...9007199254740991, integer: true) }),
              let created = obj["createdAt"] as? NSNumber, let updated = obj["updatedAt"] as? NSNumber,
              created.compare(updated) != .orderedDescending, let samples = obj["samples"] as? [Object],
              obj["status"] as? String == (samples.count >= 3 ? "ready" : "insufficient_samples")
        else { throw invalid }
        let id = try identifier(obj["id"])
        _ = try text(obj["name"])
        var counts = [String: Int](), signatures = Set<String>(), sampleIDs = Set<String>()
        for sample in samples {
            try recipe(sample, extra: ["id", "label", "photoKey", "signature", "scene", "features"])
            guard sampleIDs.insert(try identifier(sample["id"])).inserted else { throw invalid }
            _ = try text(sample["label"])
            _ = try identifier(sample["photoKey"], optical: true)
            let signature = try identifier(sample["signature"], optical: true)
            guard signatures.insert(signature).inserted,
                  let scene = sample["scene"] as? String, scenes.contains(scene) else { throw invalid }
            counts[scene, default: 0] += 1
            try features(sample["features"])
        }
        try model(obj["model"], counts: counts, total: samples.count)
        if !snapshot {
            guard let versions = obj["versions"] as? [Object], versions.count <= 3 else { throw invalid }
            for old in versions { guard try profile(old, snapshot: true) == id else { throw invalid } }
        }
        return id
    }

    private static func validate(_ list: [Object]) throws {
        guard list.count <= 32 else { throw Failure("本机最多保存 32 份风格档案。") }
        var seen = Set<String>()
        for obj in list {
            guard seen.insert(try profile(obj, snapshot: false)).inserted else { throw invalid }
        }
    }

    enum Revision: Equatable {
        case missing
        case digest(String)

        var jsonValue: Any {
            switch self {
            case .missing: return NSNull()
            case .digest(let hex): return hex
            }
        }
    }

    private var file: URL { directory.resolvingSymlinksInPath().appendingPathComponent("styles.json") }
    private var lockFile: URL { directory.resolvingSymlinksInPath().appendingPathComponent("styles.lock") }

    // Cross-process mutex for styles.json. Never unlink the lock inode so
    // concurrent processes always serialize on the same file lock.
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        try Stage4Data.validate(directory)
        let path = lockFile.path
        let fd = open(path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw Failure("无法打开风格档案锁文件，请检查目录权限。") }
        defer { _ = close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1 else {
            throw Failure("风格档案锁文件异常或使用了链接。")
        }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw Failure("无法锁定风格档案，请稍后重试。") }
        }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }

    private func existing() throws -> (profiles: [Object], digest: String?) {
        try Stage4Data.validate(directory)
        guard try ProjectDisk.exists(file) else { return ([], nil) }
        do {
            let bytes = try ProjectDisk.read(file, limit: Self.limit)
            guard let list = try JSONSerialization.jsonObject(with: bytes) as? [Object] else { throw Self.invalid }
            try Self.validate(list)
            return (list, ProjectDisk.digest(bytes))
        } catch {
            throw Failure("本机风格档案损坏、超限或不可读，已保留原文件。")
        }
    }

    func loadState() throws -> (profiles: [Object], revision: Revision) {
        try withLock {
            let current = try existing()
            return (current.profiles, current.digest.map(Revision.digest) ?? .missing)
        }
    }

    func load() throws -> [Object] { try loadState().profiles }

    // JSONSerialization writes some doubles with 17 significant digits. On
    // reload these may become NSDecimalNumber with a different doubleValue.
    // Use JSONEncoder's shortest round-trip representation for the validated
    // tree. All numeric fields are finite, non-Boolean and within JS precision.
    private struct ProfileValue: Encodable {
        let raw: Any
        init(_ raw: Any) { self.raw = raw }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch raw {
            case is NSNull: try container.encodeNil()
            case let text as String: try container.encode(text)
            case let n as NSNumber: try container.encode(n.doubleValue)
            case let obj as Object: try container.encode(obj.mapValues(ProfileValue.init))
            case let list as [Any]: try container.encode(list.map(ProfileValue.init))
            default: throw StyleProfiles.invalid
            }
        }
    }

    func save(_ profiles: [Object], expected: Revision) throws -> Revision {
        try Self.validate(profiles)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(ProfileValue(profiles))
        guard bytes.count <= Self.limit else { throw Failure("风格档案超过 8 MiB，请减少样片或历史版本。") }
        return try withLock {
            let current = try existing()
            let actual: Revision = current.digest.map(Revision.digest) ?? .missing
            guard actual == expected else {
                throw Failure("风格档案已被其他窗口或进程更新，已保留最新档案，请刷新后重试。")
            }
            do { try ProjectDisk.write(bytes, to: file, replacing: current.digest) }
            catch { throw Failure("风格档案写入失败，请检查文件是否已更改或目录是否可写。") }
            return .digest(ProjectDisk.digest(bytes))
        }
    }
}

// Descriptor-relative access shared by the recipe library and material index.
enum LocalFile {
    static let unsafe = AIError("UNSAFE", "请选择可核实的本机普通文件或目录。")
    static let missing = AIError("MISSING", "文件或目录已移走，请重新定位。")
    static let changed = AIError("CHANGED", "文件已变更，请刷新后重试。")
    static let storage = AIError("STORAGE", "本机记录无法读取或保存，已保留原有记录。")
    static let limitError = AIError("LIMIT", "文件或本次操作超过容量限制。")
    static let fileFlags = O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
    static let dirFlags = O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC

    static func checkComponent(_ name: String) throws {
        let folded = Stage4Data.fold(name)
        guard !folded.isEmpty, folded != ".", folded != "..", name.utf8.count <= 255,
              folded.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil,
              !folded.unicodeScalars.contains(where: { $0.properties.generalCategory == .format })
        else { throw unsafe }
    }

    static func mountsAllow(_ path: String) throws {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0, count < 4096 else { throw unsafe }
        var mounts = Array(repeating: statfs(), count: Int(count) + 8)
        let capacity = Int32(mounts.count * MemoryLayout<statfs>.stride)
        let found = mounts.withUnsafeMutableBufferPointer { getfsstat($0.baseAddress, capacity, MNT_NOWAIT) }
        guard found > 0, found < mounts.count else { throw unsafe }
        for var item in mounts.prefix(Int(found)) {
            let name = withUnsafeBytes(of: &item.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            if (item.f_flags & UInt32(MNT_LOCAL) == 0 || item.f_flags & UInt32(MNT_AUTOMOUNTED) != 0),
               encloses(name, path) { throw unsafe }
        }
    }

    static func encloses(_ parent: String, _ path: String) -> Bool {
        func firmlink(_ p: String) -> String {
            let prefix = "/System/Volumes/Data"
            if p == prefix { return "/" }
            return p.hasPrefix(prefix + "/") ? String(p.dropFirst(prefix.count)) : p
        }
        let parts = firmlink(path).split(separator: "/").map { Stage4Data.fold(String($0)) }
        let prefix = firmlink(parent).split(separator: "/").map { Stage4Data.fold(String($0)) }
        return parts.starts(with: prefix)
    }

    static func volume(_ fd: Int32) throws -> String {
        var state = statfs()
        guard fstatfs(fd, &state) == 0, state.f_flags & UInt32(MNT_LOCAL) != 0,
              state.f_flags & UInt32(MNT_AUTOMOUNTED) == 0 else { throw unsafe }
        return withUnsafeBytes(of: &state.f_fsid) { Data($0).base64EncodedString() }
    }

    static func info(_ fd: Int32) throws -> stat {
        var value = stat()
        guard fstat(fd, &value) == 0 else { throw unsafe }
        return value
    }

    static func entry(_ parent: Int32, _ name: String) throws -> stat? {
        var value = stat()
        guard fstatat(parent, name, &value, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return nil }
            throw unsafe
        }
        return value
    }

    static func sameNode(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_mode & S_IFMT == b.st_mode & S_IFMT
    }

    static func sameFile(_ a: stat, _ b: stat) -> Bool {
        sameNode(a, b) && a.st_nlink == b.st_nlink && a.st_size == b.st_size &&
            a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
            a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    static func checkFlags(_ fd: Int32, _ st: stat) throws {
        guard st.st_flags & UInt32(SF_DATALESS) == 0 else { throw unsafe }
        var finderInfo = [UInt8](repeating: 0, count: 32)
        let count = finderInfo.withUnsafeMutableBytes {
            fgetxattr(fd, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0)
        }
        if count < 0, errno == ENOATTR { return }
        guard count == 32, finderInfo[8] & 0x80 == 0,
              st.st_mode & S_IFMT != S_IFDIR || finderInfo[8] & 0x20 == 0 else { throw unsafe }
    }

    static func path(_ fd: Int32) throws -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &buffer) == 0 else { throw unsafe }
        return String(cString: buffer)
    }

    static func openPath(_ url: URL, checkDirectory: (Int32) throws -> Void = { _ in }) throws -> Int32 {
        do { try Stage4Data.excludeLegacy(url) } catch { throw unsafe }
        let physical = Stage4Data.physical(url)
        guard physical.hasPrefix("/") else { throw unsafe }
        try mountsAllow(physical)
        var fd = open("/", dirFlags)
        guard fd >= 0 else { throw unsafe }
        do {
            for part in physical.split(separator: "/") {
                let next = try openChild(fd, String(part), directory: true)
                close(fd)
                fd = next
                try checkDirectory(fd)
            }
            try Stage4Data.excludeLegacy(URL(fileURLWithPath: path(fd)))
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func openChild(_ parent: Int32, _ name: String, directory: Bool, within volumeID: String? = nil) throws -> Int32 {
        try checkComponent(name)
        guard let before = try entry(parent, name) else { throw missing }
        let type = directory ? S_IFDIR : S_IFREG
        guard before.st_mode & S_IFMT == type, directory || before.st_nlink == 1,
              before.st_flags & UInt32(SF_DATALESS) == 0 else { throw unsafe }
        let fd = openat(parent, name, directory ? dirFlags : fileFlags)
        guard fd >= 0 else { throw errno == ENOENT ? missing : unsafe }
        do {
            let after = try info(fd)
            guard directory ? sameNode(before, after) : sameFile(before, after) else { throw changed }
            let actual = try volume(fd)
            guard volumeID == nil || actual == volumeID else { throw unsafe }
            try checkFlags(fd, after)
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func readFile(_ parent: Int32, _ name: String, limit: Int, within volumeID: String? = nil,
                         privateMode: Bool = false, checking: () throws -> Void = {}) throws -> (Data, stat) {
        let fd = try openChild(parent, name, directory: false, within: volumeID)
        defer { close(fd) }
        let before = try info(fd)
        guard !privateMode || (before.st_uid == geteuid() && before.st_mode & 0o777 == 0o600) else { throw unsafe }
        guard before.st_size <= limit else { throw limitError }
        guard before.st_size > 0 else { throw AIError("INVALID", "文件为空。") }
        var result = Data(capacity: Int(before.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while result.count <= before.st_size {
            try checking()
            let length = min(buffer.count, Int(before.st_size) - result.count + 1)
            let n = Darwin.read(fd, &buffer, length)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw storage }
            if n == 0 { break }
            result.append(contentsOf: buffer.prefix(n))
        }
        guard result.count == before.st_size, try sameFile(before, info(fd)),
              let current = try entry(parent, name), sameFile(before, current) else { throw changed }
        return (result, before)
    }

    static func readOptional(_ parent: Int32, _ name: String, limit: Int, privateMode: Bool = false) throws -> Data? {
        guard try entry(parent, name) != nil else { return nil }
        return try readFile(parent, name, limit: limit, privateMode: privateMode).0
    }

    static func readSelected(_ url: URL, limit: Int) throws -> Data {
        let folder = url.deletingLastPathComponent()
        let fd = try openPath(folder)
        defer { close(fd) }
        let (bytes, original) = try readFile(fd, url.lastPathComponent, limit: limit, within: volume(fd))
        let again = try openPath(folder)
        defer { close(again) }
        guard try sameNode(info(fd), info(again)), let leaf = try entry(again, url.lastPathComponent),
              sameFile(original, leaf) else { throw changed }
        return bytes
    }

    static func privateDirectory(_ parent: Int32, _ name: String) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw storage }
        let fd = try openChild(parent, name, directory: true, within: volume(parent))
        do {
            let st = try info(fd)
            guard st.st_uid == geteuid(), st.st_mode & 0o777 == 0o700 else { throw unsafe }
            return fd
        } catch {
            close(fd)
            throw error
        }
    }

    static func withHome<T>(_ directory: URL, lock: String, _ body: (Int32) throws -> T) throws -> T {
        try Stage4Data.validate(directory)
        let fd = try openPath(directory)
        defer { close(fd) }
        return try withLock(fd, lock, body)
    }

    static func withLock<T>(_ parent: Int32, _ name: String, _ body: (Int32) throws -> T) throws -> T {
        let fd = openat(parent, name, O_CREAT | O_RDWR | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw storage }
        defer { close(fd) }
        let st = try info(fd)
        guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_uid == geteuid(),
              st.st_mode & 0o777 == 0o600 else { throw unsafe }
        while flock(fd, LOCK_EX) != 0 {
            if errno != EINTR { throw storage }
        }
        guard let live = try entry(parent, name), sameNode(st, live) else { throw changed }
        return try body(parent)
    }

    static func publish(_ parent: Int32, _ name: String, bytes: Data, expected: String?, limit: Int,
                        install: (() throws -> Void) throws -> Void = { try $0() }) throws {
        let temp = ".yj-\(UUID().uuidString).tmp"
        let fd = openat(parent, temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw storage }
        defer { close(fd) }
        let created = try info(fd)
        defer {
            if let live = try? entry(parent, temp), sameNode(created, live) { _ = unlinkat(parent, temp, 0) }
        }
        try bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw storage }
                offset += n
            }
        }
        guard fsync(fd) == 0, try readFile(parent, temp, limit: limit, privateMode: true).0 == bytes else { throw storage }
        if let expected {
            guard let previous = try readOptional(parent, name, limit: limit),
                  ProjectDisk.digest(previous) == expected else { throw changed }
        }
        try install {
            let status = expected == nil
                ? renameatx_np(parent, temp, parent, name, UInt32(RENAME_EXCL))
                : renameat(parent, temp, parent, name)
            guard status == 0 else { throw errno == EEXIST ? changed : storage }
        }
        _ = fsync(parent)
    }
}
