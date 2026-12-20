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
    private static let invalid = Failure("请为阶段 6 选择本机独立数据目录，不能使用旧版目录、文件或符号链接。")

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
    private static let legacy: Set<String> = ["影简", "映简", "影简-stage4", "影简-stage4-b2", "stage4b2", "影简-stage4-b3", "stage4b3", "影简-stage5-b1", "stage5b1", "影简-stage5-b2", "stage5b2", "影简-stage5-b3", "stage5b3", "影简-stage5-b3-compare", "stage5b3compare", "影简-stage6-b1", "stage6b1", "影简-stage6-b2", "stage6b2"]

    static func excludeLegacy(_ url: URL) throws {
        guard url.isFileURL, !url.pathComponents.contains("..") else { throw invalid }
        let parts = url.standardized.pathComponents
        for (parent, name) in zip(parts, parts.dropFirst()) where legacy.contains(name.lowercased()) {
            if ["application support", "shared"].contains(parent.lowercased()) { throw invalid }
        }
    }

    static func validate(_ home: URL, create: Bool = false) throws {
        guard home.isFileURL, home.path != "/", !home.pathComponents.contains(".."),
              home.pathComponents.allSatisfy({ !legacy.contains($0.lowercased()) }) else { throw invalid }
        // macOS presents the system temporary directories as /var/... and /tmp/...
        // Open their physical paths, without following any user-supplied symlinks.
        let path = home.path
        let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
        let fd = try openDirectory(physical, create: create)
        defer { close(fd) }
        try Local.check(home)
        for name in ["looks.json", "meta.json", "styles.json", "styles.lock", "projects", "exports"] {
            var st = stat()
            if fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw invalid }
            } else if name.hasSuffix(".json") || name == "styles.lock" {
                guard st.st_mode & S_IFMT == S_IFREG && st.st_nlink == 1 else { throw invalid }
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

struct Looks {
    static func libraryDirectory(in support: URL) -> URL {
        support.appendingPathComponent("影简-stage7-b1", isDirectory: true)
    }

    let directory: URL
    private var file: URL { directory.appendingPathComponent("looks.json") }
    private static let fields: Set<String> = ["亮度","色温","饱和度","对比度","高光","阴影","色调","曝光"]
    private static let limit = 4 * 1024 * 1024

    private static func validate(_ look: Object) throws {
        guard Set(look.keys) == ["format","name","params"], look["format"] as? String == "YJ-color-1",
              let name = look["name"] as? String, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let params = look["params"] as? Object, Set(params.keys) == fields,
              params.values.allSatisfy(validNumber) else { throw Failure("配方格式或参数不正确。") }
    }

    func load() throws -> [Object] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let data = try Local.read(file, limit: Self.limit)
        guard let list = try JSONSerialization.jsonObject(with: data) as? [Object] else {
            throw Failure("本机配方库损坏，已保留原文件。")
        }
        try list.forEach(Self.validate)
        return list
    }

    func save(_ list: [Object]) throws {
        try list.forEach(Self.validate)
        let data = try JSONSerialization.data(withJSONObject: list, options: [.sortedKeys])
        guard data.count <= Self.limit else { throw Failure("本机配方库超过 4 MB。") }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Local.check(directory)
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("配方目录不能是符号链接。")
        }
        _ = try load() // Do not replace an unreadable or incompatible library.
        try data.write(to: file, options: .atomic)
    }

    func importText(_ url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "json",
              let text = String(data: try Local.read(url, limit: 32000), encoding: .utf8)
        else { throw Failure("请选择 UTF-8 编码的 JSON 配方。") }
        return text // The JS importer owns parsing and reports compatibility errors.
    }

    func exportText(_ text: String, to url: URL) throws -> String {
        let data = Data(text.utf8)
        guard url.pathExtension.lowercased() == "json", data.count <= 32000,
              let look = try JSONSerialization.jsonObject(with: data) as? Object
        else { throw Failure("请选择 JSON 格式，配方最多 32000 字节。") }
        try Self.validate(look)
        return try Local.publish(data, as: url) { temp in
            guard try Local.read(temp, limit: 32000) == data else { throw Failure("配方写入校验失败。") }
        }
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
