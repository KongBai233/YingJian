import Foundation
import Darwin

struct AIProfile {
    let id: String
    let name: String
    let kind: String
    let baseURL: String
    let model: String
    let hasSecret: Bool

    fileprivate static let imageKinds: Set<String> = ["agnesImage", "openaiImage", "geminiImage"]
    fileprivate static let imageTasks = ["outpaint", "generativeRemove", "changeClothes", "backgroundGen"]

    var imageEditing: Bool { Self.imageKinds.contains(kind) }
    var capabilities: [String] { imageEditing ? Self.imageTasks : ["plan"] }

    fileprivate func acceptsUsage(_ task: String) -> Bool {
        imageEditing ? task == "imageTest" || Self.imageTasks.contains(task) : task == "test" || task == "plan"
    }
}

struct AIRouting {
    let primary: String?
    let backups: [String]
    let fallbackLocal: Bool
    let timeoutMs: Int
}

final class AIStore {
    private let directory: URL
    private let keychain: AIKeychain
    private let identityLock = NSLock()
    private var identity: Disk.Identity?
    private static let http: Set<String> = ["openai", "anthropic", "ollama"]
    private static let authenticated = AIProfile.imageKinds.union(["openai", "anthropic"])
    private static let cli: Set<String> = ["claude", "codex", "gemini"]
    private static let limits = 9_007_199_254_740_991
    private static let originalRouting = AIRouting(primary: nil, backups: [], fallbackLocal: true, timeoutMs: 15000)
    private static let invalid = AIError("INVALID", "AI 档案、路由或用量参数无效。")
    private static let conflict = AIError("CONFLICT", "AI 配置已变化，请重新读取后再试。")
    private static let damaged = AIError("STORAGE", "无法安全读取或保存 AI 配置，请检查独立数据目录。")
    private static let modelPattern = try! NSRegularExpression(pattern: #"\A[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}\z"#)
    private static let defaultImageRouting: Object = Dictionary(uniqueKeysWithValues:
        AIProfile.imageTasks.map { ($0, NSNull() as Any) }
    )
    private static let privateModel = try! NSRegularExpression(
        pattern: #"(?:^|[/:])(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AIza|AKIA|ASIA|eyJ)[A-Za-z0-9_-]+|(?:^|[/:])(?:api[-_]?key|token|secret|bearer)[-_:]|\.(?:jpe?g|png|heic|heif|tiff?|raw|dng|gif|webp|psd|avif|bmp)(?:$|[/:])"#,
        options: [.caseInsensitive]
    )

    init(directory: URL) {
        self.directory = directory
        self.keychain = AIKeychain()
    }

    init(directory: URL, keychain: AIKeychain) {
        self.directory = directory
        self.keychain = keychain
    }

    func profiles() throws -> [AIProfile] {
        try withState { state, _ in state.profiles.map(\.profile) }
    }

    func profile(_ id: String) throws -> AIProfile {
        try withState { state, _ in state.profiles[try state.index(id)].profile }
    }

    func saveProfile(_ data: Object) throws -> AIProfile {
        try withState { state, disk in
            let candidate = try Self.profileFields(data, allowID: true)
            if let id = data["id"] as? String {
                let index = try state.index(id)
                let old = state.profiles[index]
                guard old.profile.imageEditing == AIProfile.imageKinds.contains(candidate.kind) else {
                    throw AIError("CONFLICT", "文字和图像档案不能互换，请新建所需类型的档案。")
                }
                if old.reference != nil && (old.profile.kind != candidate.kind || old.profile.baseURL != candidate.baseURL) {
                    throw AIError("CONFLICT", "请先清除该档案的密钥，再修改服务类型或地址。")
                }
                state.profiles[index] = StoredProfile(id: id, fields: candidate, reference: old.reference)
                try disk.save(state)
                return state.profiles[index].profile
            }
            guard state.profiles.count < 32 else { throw Self.invalid }
            let stored = StoredProfile(id: UUID().uuidString.lowercased(), fields: candidate, reference: nil)
            state.profiles.append(stored)
            try disk.save(state)
            return stored.profile
        }
    }

    func deleteProfile(_ id: String) throws {
        try withState { state, disk in
            let index = try state.index(id)
            if let binding = state.profiles[index].binding { try keychain.delete(binding) }
            state.profiles.remove(at: index)
            state.rows.removeAll { $0.id == id }
            let route = state.routing
            state.routing = route.primary == id ? Self.originalRouting : AIRouting(
                primary: route.primary, backups: route.backups.filter { $0 != id },
                fallbackLocal: route.fallbackLocal, timeoutMs: route.timeoutMs
            )
            for task in AIProfile.imageTasks where state.imageRouting[task] as? String == id {
                state.imageRouting[task] = NSNull()
            }
            try disk.save(state)
        }
    }

    func saveSecret(_ secret: String, id: String) throws {
        try withState { state, disk in
            let index = try state.index(id)
            guard Self.authenticated.contains(state.profiles[index].profile.kind),
                  AIKeychain.valid(secret) else {
                throw AIError("INVALID", "密钥须为 1 至 4096 个可见 ASCII 字符，且该服务必须支持密钥。")
            }
            if state.profiles[index].reference == nil {
                state.profiles[index].reference = UUID().uuidString.lowercased()
                // Keep the reference recoverable if the process stops before Keychain returns.
                try disk.save(state)
            }
            if let binding = state.profiles[index].binding { try keychain.save(secret, for: binding) }
        }
    }

    func clearSecret(_ id: String) throws {
        try withState { state, disk in
            let index = try state.index(id)
            guard let binding = state.profiles[index].binding else { return }
            try keychain.delete(binding)
            state.profiles[index].reference = nil
            try disk.save(state)
        }
    }

    func secret(for profile: AIProfile) throws -> String? {
        try withState { state, _ in
            let stored = state.profiles[try state.index(profile.id)]
            let current = stored.profile
            guard current.kind == profile.kind, current.baseURL == profile.baseURL,
                  current.model == profile.model, current.name == profile.name,
                  current.hasSecret == profile.hasSecret else { throw Self.conflict }
            guard let binding = stored.binding else { return nil }
            guard let value = try keychain.secret(for: binding) else {
                throw AIError("KEYCHAIN", "该档案的密钥尚未写入或已失联，请重新设置。")
            }
            return value
        }
    }

    func routing() throws -> AIRouting {
        try withState { state, _ in state.routing }
    }

    func setRouting(_ data: Object) throws {
        try withState { state, disk in
            state.routing = try Self.readRouting(data, ids: state.textIDs)
            try disk.save(state)
        }
    }

    func imageRouting() throws -> Object {
        try withState { state, _ in state.imageRouting }
    }

    func setImageRouting(_ data: Object) throws {
        try withState { state, disk in
            state.imageRouting = try Self.readImageRouting(data, ids: state.imageIDs)
            try disk.save(state)
        }
    }

    func recordUsage(_ attempt: Object) throws {
        try withState { state, disk in
            let keys: Set<String> = ["id", "task", "code", "elapsedMs"]
            guard Set(attempt.keys) == keys.union(UsageRow.tokens),
                  let id = attempt["id"] as? String, let task = attempt["task"] as? String,
                  let code = attempt["code"] as? String,
                  !code.isEmpty, let elapsed = Self.integer(attempt["elapsedMs"]) else { throw Self.invalid }
            guard try state.profiles[state.index(id)].profile.acceptsUsage(task) else { throw Self.invalid }
            let previous = state.rows.firstIndex { $0.id == id && $0.task == task }
            var row = previous.map { state.rows[$0] } ?? UsageRow(id: id, task: task)
            try row.record(code: code, elapsed: elapsed, attempt: attempt)
            if let previous { state.rows[previous] = row } else { state.rows.append(row) }
            try disk.save(state)
        }
    }

    func usage() throws -> [Object] {
        try withState { state, _ in state.rows.map(\.object) }
    }

    private func withState<T>(_ body: (inout State, Disk) throws -> T) throws -> T {
        do {
            let disk = try Disk(home: directory)
            try pinIdentity(disk.identity)
            var state = try disk.load()
            return try body(&state, disk)
        } catch let error as AIError {
            throw error
        } catch {
            throw Self.damaged
        }
    }

    private func pinIdentity(_ current: Disk.Identity) throws {
        identityLock.lock()
        defer { identityLock.unlock() }
        if let identity, identity != current { throw Self.conflict }
        identity = current
    }

    private struct Fields {
        let name: String
        let kind: String
        let baseURL: String
        let model: String
    }

    private static func profileFields(_ data: Object, allowID: Bool = false) throws -> Fields {
        let keys: Set<String> = ["name", "kind", "baseURL", "model"]
        guard Set(data.keys) == keys || (allowID && Set(data.keys) == keys.union(["id"]) &&
                                           (data["id"] as? String).map(isID) == true),
              let rawName = data["name"] as? String, let kind = data["kind"] as? String,
              let url = data["baseURL"] as? String, let model = data["model"] as? String else { throw invalid }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        let nameCharacters = CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: " _-"))
        guard (1...40).contains(name.count), name.rangeOfCharacter(from: nameCharacters.inverted) == nil,
              validModel(model) else { throw invalid }
        if AIProfile.imageKinds.contains(kind) {
            guard !model.contains("/"), !model.contains(":"),
                  kind != "agnesImage" || model == "agnes-image-2.5-flash" else { throw invalid }
            let endpoint = try AIEndpoint.parse(url, kind: kind)
            return Fields(name: name, kind: kind, baseURL: endpoint.baseURL, model: model)
        }
        if http.contains(kind) {
            if kind == "ollama", model.lowercased().split(separator: "/").contains(where: {
                $0.hasSuffix("-cloud") || $0.hasSuffix(":cloud") || $0.contains("-cloud:")
            }) { throw invalid }
            let endpoint = try AIEndpoint.parse(url, kind: kind)
            return Fields(name: name, kind: kind, baseURL: endpoint.baseURL, model: model)
        }
        guard cli.contains(kind), url.isEmpty else { throw invalid }
        return Fields(name: name, kind: kind, baseURL: "", model: model)
    }

    private static func validModel(_ model: String) -> Bool {
        let range = NSRange(model.startIndex..., in: model)
        guard modelPattern.firstMatch(in: model, range: range) != nil, !model.contains(".."),
              !model.contains("://"), privateModel.firstMatch(in: model, range: range) == nil else { return false }
        let parts = model.lowercased().components(separatedBy: "/")
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." }),
              parts.dropLast().allSatisfy({ !$0.contains(":") }),
              !(parts.count > 1 && ["users", "home", "private", "volumes", "tmp", "var", "etc"].contains(parts[0]))
        else { return false }
        let tagged = parts.last!.components(separatedBy: ":")
        return tagged.count <= 2 && tagged.allSatisfy { !$0.isEmpty && $0 != "." }
    }

    private static func readRouting(_ data: Object, ids: Set<String>) throws -> AIRouting {
        guard Set(data.keys) == ["primary", "backups", "fallbackLocal", "timeoutMs"],
              let backups = data["backups"] as? [String], backups.count <= 3,
              Set(backups).count == backups.count, backups.allSatisfy(ids.contains),
              let fallback = data["fallbackLocal"] as? NSNumber, CFGetTypeID(fallback) == CFBooleanGetTypeID(),
              let timeout = integer(data["timeoutMs"]), (500...60_000).contains(timeout) else { throw invalid }
        let primary = data["primary"] as? String
        if let primary {
            guard ids.contains(primary), !backups.contains(primary) else { throw invalid }
        } else {
            guard data["primary"] is NSNull, backups.isEmpty else { throw invalid }
        }
        return AIRouting(primary: primary, backups: backups, fallbackLocal: fallback.boolValue, timeoutMs: timeout)
    }

    private static func readImageRouting(_ data: Object, ids: Set<String>) throws -> Object {
        guard Set(data.keys) == Set(AIProfile.imageTasks), data.values.allSatisfy({ value in
            value is NSNull || (value as? String).map(ids.contains) == true
        }) else { throw invalid }
        return data
    }

    private static func isID(_ id: String) -> Bool {
        UUID(uuidString: id)?.uuidString.lowercased() == id
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let exact = Int(exactly: number.doubleValue), (0...limits).contains(exact),
              number.decimalValue == Decimal(exact) else { return nil }
        return exact
    }

    private static func sum(_ first: Int, _ second: Int) throws -> Int {
        guard first <= limits - second else { throw AIError("STORAGE", "AI 用量已达到可精确保存的上限。") }
        return first + second
    }

    private struct StoredProfile {
        let id: String
        let fields: Fields
        var reference: String?

        var profile: AIProfile {
            AIProfile(id: id, name: fields.name, kind: fields.kind, baseURL: fields.baseURL,
                      model: fields.model, hasSecret: reference != nil)
        }

        var binding: AIKeychain.Binding? {
            reference.map { AIKeychain.Binding(profile, reference: $0) }
        }

        var object: Object {
            var value: Object = ["id": id, "name": fields.name, "kind": fields.kind,
                                 "baseURL": fields.baseURL, "model": fields.model]
            if let reference { value["keychainRef"] = reference }
            return value
        }
    }

    private struct UsageRow {
        static let tokens = ["prompt_tokens", "completion_tokens", "total_tokens"]
        let id: String
        let task: String
        var success = 0
        var failed = 0
        var cancelled = 0
        var lastMs = 0
        var counts: [String: Int] = [:]

        var requests: Int { success + failed + cancelled }

        var object: Object {
            var value: Object = ["id": id, "task": task, "success": success, "failed": failed,
                                 "cancelled": cancelled, "requests": requests, "lastMs": lastMs]
            for key in Self.tokens { value[key] = counts[key].map { $0 as Any } ?? NSNull() }
            return value
        }

        mutating func record(code: String, elapsed: Int, attempt: Object) throws {
            for key in Self.tokens where !(attempt[key] is NSNull) && AIStore.integer(attempt[key]) == nil {
                throw AIStore.invalid
            }
            _ = try AIStore.sum(requests, 1)
            for key in Self.tokens {
                let next = AIStore.integer(attempt[key])
                if requests == 0 {
                    counts[key] = next
                } else if let old = counts[key], let next {
                    counts[key] = try AIStore.sum(old, next)
                } else {
                    counts[key] = nil
                }
            }
            switch code {
            case "OK": success += 1
            case "CANCELLED", "STALE": cancelled += 1
            default: failed += 1
            }
            lastMs = elapsed
        }
    }

    private struct State {
        var profiles: [StoredProfile] = []
        var routing = AIStore.originalRouting
        var imageRouting = AIStore.defaultImageRouting
        var rows: [UsageRow] = []

        var textIDs: Set<String> { Set(profiles.filter { !$0.profile.imageEditing }.map(\.id)) }
        var imageIDs: Set<String> { Set(profiles.filter { $0.profile.imageEditing }.map(\.id)) }

        func index(_ id: String) throws -> Int {
            guard AIStore.isID(id) else { throw AIStore.invalid }
            guard let index = profiles.firstIndex(where: { $0.id == id }) else {
                throw AIError("NOT_FOUND", "AI 档案已不存在，请刷新列表。")
            }
            return index
        }

        var object: Object {
            ["schema": 2, "profiles": profiles.map(\.object), "usage": rows.map(\.object), "imageRouting": imageRouting, "routing": [
                "primary": routing.primary.map { $0 as Any } ?? NSNull(), "backups": routing.backups,
                "fallbackLocal": routing.fallbackLocal, "timeoutMs": routing.timeoutMs
            ]]
        }

        init() {}

        init(_ object: Object) throws {
            let damaged = AIStore.damaged
            let keys: Set<String> = ["schema", "profiles", "usage", "routing"]
            guard let schema = AIStore.integer(object["schema"]), schema == 1 || schema == 2,
                  Set(object.keys) == (schema == 1 ? keys : keys.union(["imageRouting"])),
                  let records = object["profiles"] as? [Object], records.count <= 32,
                  let usage = object["usage"] as? [Object], usage.count <= (schema == 1 ? 64 : 160),
                  let routing = object["routing"] as? Object else { throw damaged }
            var ids = Set<String>()
            var references = Set<String>()
            profiles = try records.map { raw in
                var record = raw
                let reference = record.removeValue(forKey: "keychainRef")
                guard let id = record.removeValue(forKey: "id") as? String, AIStore.isID(id),
                      ids.insert(id).inserted else { throw damaged }
                let fields = try AIStore.profileFields(record)
                guard fields.name == record["name"] as? String, fields.baseURL == record["baseURL"] as? String,
                      schema != 1 || !AIProfile.imageKinds.contains(fields.kind)
                else { throw damaged }
                if let reference {
                    guard AIStore.authenticated.contains(fields.kind),
                          let ref = reference as? String, AIStore.isID(ref), references.insert(ref).inserted
                    else { throw damaged }
                }
                return StoredProfile(id: id, fields: fields, reference: reference as? String)
            }
            self.routing = try AIStore.readRouting(routing, ids: textIDs)
            if schema == 2 {
                guard let image = object["imageRouting"] as? Object else { throw damaged }
                imageRouting = try AIStore.readImageRouting(image, ids: imageIDs)
            }
            let profilesByID = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.profile) })
            var pairs = Set<String>()
            rows = try usage.map { raw in
                let keys: Set<String> = ["id", "task", "requests", "success", "failed", "cancelled", "lastMs"]
                guard Set(raw.keys) == keys.union(UsageRow.tokens),
                      let id = raw["id"] as? String, let task = raw["task"] as? String,
                      profilesByID[id]?.acceptsUsage(task) == true, pairs.insert(id + ":" + task).inserted,
                      let requests = AIStore.integer(raw["requests"]), requests > 0,
                      let success = AIStore.integer(raw["success"]), let failed = AIStore.integer(raw["failed"]),
                      let cancelled = AIStore.integer(raw["cancelled"]), success + failed + cancelled == requests,
                      let lastMs = AIStore.integer(raw["lastMs"]) else { throw damaged }
                var row = UsageRow(id: id, task: task, success: success, failed: failed, cancelled: cancelled, lastMs: lastMs)
                for key in UsageRow.tokens where !(raw[key] is NSNull) {
                    guard let amount = AIStore.integer(raw[key]) else { throw damaged }
                    row.counts[key] = amount
                }
                return row
            }
        }
    }
}

private extension AIStore {
    private final class Disk {
        struct Identity: Equatable {
            let device: dev_t
            let directory: ino_t
            let lock: ino_t
        }

        let identity: Identity
        private static let directoryName = "ai"
        private static let config = "state.json"
        private static let lock = "state.lock"
        private static let maxBytes = 256 * 1024
        private let home: URL
        private let dirFD: Int32
        private let lockFD: Int32
        private var loaded: stat?

        init(home: URL) throws {
            try Stage4Data.validate(home, create: true)
            let path = home.path
            let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
            let homeFD = open(physical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard homeFD >= 0 else { throw AIStore.damaged }
            defer { close(homeFD) }
            guard mkdirat(homeFD, Self.directoryName, 0o700) == 0 || errno == EEXIST else {
                throw AIStore.damaged
            }
            let dir = openat(homeFD, Self.directoryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard dir >= 0 else { throw AIStore.damaged }
            do {
                var volume = statfs()
                var info = stat()
                guard fstatfs(dir, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                      fstat(dir, &info) == 0, Self.isDirectory(info) else { throw AIStore.damaged }
                let lock = openat(dir, Self.lock, O_CREAT | O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
                guard lock >= 0 else { throw AIStore.damaged }
                do {
                    let lockInfo = try Self.regularFile(lock)
                    while flock(lock, LOCK_EX) != 0 {
                        guard errno == EINTR else { throw AIStore.damaged }
                    }
                    try Self.verifyDirectory(home: home, dir: dir, lock: lock)
                    identity = Identity(device: info.st_dev, directory: info.st_ino, lock: lockInfo.st_ino)
                } catch {
                    close(lock)
                    throw error
                }
                self.home = home
                self.dirFD = dir
                self.lockFD = lock
            } catch {
                close(dir)
                throw error
            }
        }

        deinit {
            close(lockFD)
            close(dirFD)
        }

        func load() throws -> State {
            let file = openat(dirFD, Self.config, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if file < 0 {
                guard errno == ENOENT else { throw AIStore.damaged }
                try verify()
                return State()
            }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer { try? handle.close() }
            let before = try Self.regularFile(file)
            guard before.st_size > 0, before.st_size <= off_t(Self.maxBytes) else { throw AIStore.damaged }
            let bytes = try handle.read(upToCount: Self.maxBytes + 1)
            guard let bytes, bytes.count == before.st_size,
                  Self.unchanged(before, try Self.regularFile(file)) else { throw AIStore.conflict }
            loaded = before
            try verify()
            do {
                guard let object = try JSONSerialization.jsonObject(with: bytes) as? Object else {
                    throw AIStore.damaged
                }
                return try State(object)
            } catch {
                throw AIStore.damaged
            }
        }

        func save(_ state: State) throws {
            let bytes = try JSONSerialization.data(withJSONObject: state.object, options: [.sortedKeys])
            guard bytes.count <= Self.maxBytes else { throw AIStore.damaged }
            let temp = ".state-\(UUID().uuidString).tmp"
            let file = openat(dirFD, temp, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard file >= 0 else { throw AIStore.damaged }
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            defer {
                if let ours = try? Self.regularFile(file), let named = try? Self.namedFile(dirFD, temp),
                   Self.sameFile(ours, named) {
                    unlinkat(dirFD, temp, 0)
                }
                try? handle.close()
            }
            try handle.write(contentsOf: bytes)
            guard fsync(file) == 0 else { throw AIStore.damaged }
            let written = try Self.regularFile(file)
            guard let named = try Self.namedFile(dirFD, temp), Self.unchanged(written, named) else {
                throw AIStore.conflict
            }
            try verify()
            let result: Int32
            if loaded == nil {
                result = renameatx_np(dirFD, temp, dirFD, Self.config, UInt32(RENAME_EXCL))
            } else {
                result = renameat(dirFD, temp, dirFD, Self.config)
            }
            guard result == 0 else {
                throw errno == EEXIST ? AIStore.conflict : AIStore.damaged
            }
            // Sync the directory entry before a caller can create a Keychain item from this reference.
            guard fsync(dirFD) == 0 else { throw AIStore.damaged }
        }

        private func verify() throws {
            try Self.verifyDirectory(home: home, dir: dirFD, lock: lockFD)
            let current = try Self.namedFile(dirFD, Self.config)
            switch (loaded, current) {
            case (nil, nil): break
            case let (loaded?, current?) where Self.unchanged(loaded, current): break
            default: throw AIStore.conflict
            }
        }

        private static func verifyDirectory(home: URL, dir: Int32, lock: Int32) throws {
            let path = home.appendingPathComponent(directoryName).path
            let physical = path.hasPrefix("/var/") || path.hasPrefix("/tmp/") ? "/private" + path : path
            let check = open(physical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard check >= 0 else { throw AIStore.conflict }
            defer { close(check) }
            var original = stat()
            var current = stat()
            guard fstat(dir, &original) == 0, fstat(check, &current) == 0, isDirectory(current),
                  sameFile(original, current), let namedLock = try namedFile(dir, Self.lock),
                  sameFile(try regularFile(lock), namedLock) else { throw AIStore.conflict }
        }

        private static func isDirectory(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFDIR && info.st_mode & 0o7777 == 0o700 && info.st_uid == geteuid()
        }

        private static func isFile(_ info: stat) -> Bool {
            info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o7777 == 0o600 &&
                info.st_nlink == 1 && info.st_uid == geteuid()
        }

        private static func regularFile(_ file: Int32) throws -> stat {
            var info = stat()
            guard fstat(file, &info) == 0, isFile(info) else { throw AIStore.damaged }
            return info
        }

        private static func namedFile(_ dir: Int32, _ name: String) throws -> stat? {
            var info = stat()
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT else { throw AIStore.damaged }
                return nil
            }
            guard isFile(info) else { throw AIStore.damaged }
            return info
        }

        private static func sameFile(_ left: stat, _ right: stat) -> Bool {
            left.st_dev == right.st_dev && left.st_ino == right.st_ino
        }

        private static func unchanged(_ left: stat, _ right: stat) -> Bool {
            sameFile(left, right) && left.st_size == right.st_size &&
                left.st_mtimespec.tv_sec == right.st_mtimespec.tv_sec &&
                left.st_mtimespec.tv_nsec == right.st_mtimespec.tv_nsec &&
                left.st_ctimespec.tv_sec == right.st_ctimespec.tv_sec &&
                left.st_ctimespec.tv_nsec == right.st_ctimespec.tv_nsec
        }
    }
}
