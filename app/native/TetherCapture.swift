import Foundation
import ImageCaptureCore
import UniformTypeIdentifiers
import CryptoKit

struct TetherDevice {
    let id: String
    let name: String
    let canTrigger: Bool
    let canReceive: Bool
}
enum TetherEvent {
    case devices([TetherDevice])
    case ready([TetherItem])
    case added(TetherItem)
    case disconnected(String)
    case failure(String)
}
protocol TetherTransport: AnyObject {
    var simulated: Bool { get }
    var onEvent: ((TetherEvent) -> Void)? { get set }
    func discover()
    func connect(deviceID: String)
    func trigger()
    func read(_ item: TetherItem, offset: Int64, length: Int64,
              completion: @escaping (Result<Data, Error>) -> Void)
    func disconnect()
}

// Only this adapter crosses from the serialized service to the main run loop.
// Capture the sink by value: a queued operation cannot adopt a newer generation.
private final class CameraTransport: TetherTransport {
    let simulated = false
    var onEvent: ((TetherEvent) -> Void)?
    private var browser: CameraBrowser?
    func discover() {
        DispatchQueue.main.async { [self, onEvent] in
            browser?.stop()
            browser = CameraBrowser()
            browser?.send = onEvent
            browser?.start()
        }
    }
    func connect(deviceID: String) {
        DispatchQueue.main.async { [self, onEvent] in
            browser?.send = onEvent
            browser?.open(deviceID)
        }
    }
    func trigger() {
        DispatchQueue.main.async { [self] in browser?.shoot() }
    }
    func read(_ item: TetherItem, offset: Int64, length: Int64,
              completion: @escaping (Result<Data, Error>) -> Void) {
        DispatchQueue.main.async { [self] in
            browser?.read(item, offset, length, completion)
        }
    }
    func disconnect() {
        DispatchQueue.main.async { [self] in browser?.stop(); browser = nil }
    }
}

private final class CameraBrowser: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    private let browser = ICDeviceBrowser()
    var send: ((TetherEvent) -> Void)?
    private var selected: ICCameraDevice?
    private var ready = false
    private var files = [String: ICCameraFile]()

    func start() {
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        browser.setValue(NSNumber(value: mask), forKey: "browsedDeviceTypeMask")
        guard mask == 257, (browser.value(forKey: "browsedDeviceTypeMask") as? NSNumber)?.uintValue == mask else {
            send?(.disconnected("无法限定本机相机，已停止发现。"))
            return
        }
        browser.start()
    }

    func stop() {
        send = nil
        ready = false
        if let camera = selected {
            selected = nil
            camera.delegate = nil
            camera.requestCloseSession()
        }
        files.removeAll()
        browser.delegate = nil
        if browser.isBrowsing { browser.stop() }
    }

    private func lost(_ message: String) {
        send?(.disconnected(message))
        stop()
    }

    private func identify(_ camera: ICCameraDevice) -> TetherDevice? {
        guard !camera.isRemote, let key = [camera.persistentIDString, camera.serialNumberString]
            .compactMap({ $0?.trimmingCharacters(in: .whitespacesAndNewlines) }).first(where: { !$0.isEmpty })
        else { return nil }
        let parts = [String(camera.usbVendorID), String(camera.usbProductID), key]
        let id = hex(SHA256.hash(data: Data(parts.joined(separator: "|").utf8)))
        let name = camera.name ?? "本机相机"
        let safe = [camera.serialNumberString, camera.persistentIDString].compactMap { $0 }
            .contains { !$0.isEmpty && name.contains($0) } ? "本机相机" : String(name.prefix(96))
        let trigger = camera.capabilities.contains(ICDeviceCapability.cameraDeviceCanTakePicture.rawValue)
        // CanReceiveFile means uploads to the camera, not tethered capture.
        let bodyShutter = camera.capabilities.contains(
            ICDeviceCapability.cameraDeviceCanTakePictureUsingShutterReleaseOnCamera.rawValue)
        let readable = !camera.isAccessRestrictedAppleDevice && (!ready || selected !== camera || camera.hasOpenSession)
        return TetherDevice(id: id, name: safe, canTrigger: trigger && readable,
                            canReceive: readable && (trigger || bodyShutter))
    }

    private var cameras: [ICCameraDevice] { (browser.devices ?? []).compactMap { $0 as? ICCameraDevice } }
    private func update() {
        let list = cameras.compactMap(identify)
        let groups = Dictionary(grouping: list, by: { $0.id })
        let unique = list.filter { groups[$0.id]?.count == 1 }
        send?(.devices(unique))
        if unique.count != cameras.count { send?(.failure("相机身份缺失或冲突，无法安全配对。")) }
    }
    func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) { update() }
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        if !moreComing { update() }
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device === selected { lost("相机已断开，请重新连接并恢复。") }
        else if !moreGoing { update() }
    }

    func open(_ id: String) {
        let matches = cameras.filter { identify($0)?.id == id }
        guard matches.count == 1, let camera = matches.first, !camera.isAccessRestrictedAppleDevice else {
            lost("相机未连接、身份冲突或无读取权限。")
            return
        }
        if camera.capabilities.contains(ICDeviceCapability.cameraDeviceSupportsHEIF.rawValue) {
            // Some providers default to a converted JPEG. Never register it as an original.
            camera.mediaPresentation = .originalAssets
        }
        selected = camera
        camera.delegate = self
        camera.requestOpenSession()
    }

    func shoot() {
        guard ready, let camera = selected, camera.hasOpenSession,
              let info = identify(camera), info.canTrigger, info.canReceive else {
            send?(.failure("相机未就绪或不支持遥控拍摄。"))
            return
        }
        camera.requestTakePicture()
    }

    private func presentsOriginals(_ camera: ICCameraDevice) -> Bool {
        !camera.capabilities.contains(ICDeviceCapability.cameraDeviceSupportsHEIF.rawValue)
            || camera.mediaPresentation == .originalAssets
    }
    private func describe(_ file: ICCameraFile) -> TetherItem? {
        guard let camera = selected, presentsOriginals(camera), let name = file.originalFilename ?? file.name else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        guard !["thm","xmp","aae","mov","mp4"].contains(ext),
              let type = file.uti.flatMap({ UTType($0) }) ?? UTType(filenameExtension: ext),
              type.conforms(to: .image) else { return nil }
        let created = file.fileCreationDate ?? file.creationDate
        let modified = file.fileModificationDate ?? file.modificationDate
        let asset = file.originatingAssetID ?? ""
        guard created != nil || modified != nil || !asset.isEmpty else {
            send?(.failure("相机文件缺少稳定标识，无法安全接收。"))
            return nil
        }
        var parts = [name, String(file.fileSize), asset]
        for date in [created, modified] { parts.append(date.map { String($0.timeIntervalSince1970.bitPattern) } ?? "") }
        var parent = file.parentFolder
        while let folder = parent {
            guard parts.count < 128, let component = folder.name else { return nil }
            parts.append(component)
            parent = folder.parentFolder
        }
        guard let bytes = try? JSONEncoder().encode(parts) else { return nil }
        return TetherItem(key: hex(SHA256.hash(data: bytes)), name: name, size: file.fileSize)
    }

    private func register(_ file: ICCameraFile) -> TetherItem? {
        guard let item = describe(file) else { return nil }
        if let old = files[item.key], old !== file {
            lost("相机原件标识重复，请检查后重新连接。")
            return nil
        }
        files[item.key] = file
        return item
    }
    func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        guard camera === selected, !ready else { return }
        guard presentsOriginals(camera) else {
            lost("相机未提供原始文件，已停止接收转换副本。")
            return
        }
        guard let media = camera.mediaFiles, media.count <= 100000 else {
            lost("相机目录无法读取或过大。")
            return
        }
        var catalog = [TetherItem]()
        for case let file as ICCameraFile in media {
            guard camera === selected else { return }
            if let item = register(file) { catalog.append(item) }
        }
        guard camera === selected else { return }
        ready = true
        update()
        send?(.ready(catalog))
    }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        guard camera === selected, ready else { return }
        for case let file as ICCameraFile in items {
            if let item = register(file) { send?(.added(item)) }
        }
    }
    func read(_ item: TetherItem, _ offset: Int64, _ length: Int64,
              _ done: @escaping (Result<Data, Error>) -> Void) {
        let failure = Failure("相机文件已变化或读取失败，请重新连接。")
        guard ready, let file = files[item.key], describe(file) == item, file.device === selected,
              offset >= 0, (1...1048576).contains(length), offset <= item.size - length else {
            done(.failure(failure))
            return
        }
        file.requestReadData(atOffset: offset, length: length) { [weak self] data, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.ready, self.files[item.key] === file, self.describe(file) == item,
                      error == nil, let data else { done(.failure(failure)); return }
                done(.success(data))
            }
        }
    }
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if device === selected, error != nil { lost("无法打开相机会话，请检查权限和设备占用。") }
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) { didRemove(device) }
    func didRemove(_ device: ICDevice) { if device === selected { lost("相机已断开，请重新连接。") } }
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) { update() }
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) { update() }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) { didRemove(device) }
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        guard camera === selected else { return }
        let removed = Set(items.map(ObjectIdentifier.init))
        files = files.filter { !removed.contains(ObjectIdentifier($0.value)) }
    }
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {
        if ready, camera === selected { lost("相机原件名称有变化，请重新连接。") }
    }
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent data: Data) {}
}

// A new mailbox per generation. Even a late callback retained by the framework
// can only reach the old, invalidated mailbox. Disconnect outranks queued data.
private final class CameraInbox {
    enum Message {
        case event(TetherEvent)
        case chunk(UUID, Result<Data,Error>)
    }
    private let lock = NSLock()
    private var messages = [Message]()
    private var stopped = false
    func post(_ message: Message) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped else { return }
        if case .event(.disconnected) = message {
            stopped = true
            messages = [message]
        } else if messages.count >= 4096 {
            stopped = true
            messages = [.event(.disconnected("相机事件过多，请重新连接并恢复。"))]
        } else { messages.append(message) }
    }
    func clear() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        messages.removeAll()
    }
    var idle: Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped && messages.isEmpty
    }
    var live: Bool {
        lock.lock(); defer { lock.unlock() }
        return !stopped
    }
    func pop() -> Message? {
        lock.lock(); defer { lock.unlock() }
        return messages.isEmpty ? nil : messages.removeFirst()
    }
}

private struct CaptureDirectory {
    let url: URL
    private let device: dev_t
    private let inode: ino_t
    init(_ directory: URL) throws {
        let path = directory.path
        let alias = ["/var", "/tmp"].contains { path == $0 || path.hasPrefix($0 + "/") }
        let directory = alias ? URL(fileURLWithPath:"/private" + path, isDirectory:true) : directory
        try ProjectDisk.directory(directory)
        var st = stat()
        guard lstat(directory.path, &st) == 0, st.st_mode & S_IFMT == S_IFDIR else {
            throw Failure("收片目录不可用，请重新选择。")
        }
        url = directory
        device = st.st_dev
        inode = st.st_ino
    }
    func check() throws {
        let now = try CaptureDirectory(url)
        guard device == now.device, inode == now.inode else { throw Failure("收片目录已更换，请重新授权。") }
    }
}

final class TetherCapture {
    private let photos: Photos
    private let projects: ProjectStore
    private let store: TetherStore
    private var transport: TetherTransport?
    private var inbox = CameraInbox()
    private var devices = [TetherDevice]()
    private var recoveryFlags = [String:Bool]()
    private var device: TetherDevice?
    private var project: UUID?
    private var folder: CaptureDirectory?
    private var resume = false
    private var status = "idle", message = "未连接相机"
    private var since = 0.0
    private let clock: () -> Double
    private var pending = ArraySlice<TetherItem>()
    private var recovery = ArraySlice<TetherReceipt>()
    private var received = Set<String>()
    private var triggered = Set<UUID>()
    private var shot: Double?
    private var lastShot = -Double.infinity
    private var bytes = Data()
    private var readID: UUID?
    private var readStart = 0.0
    private var simulated: Bool { transport?.simulated ?? false }
    private var loaded: Bool { status == "ready" || status == "transferring" }

    init(directory: URL, photos: Photos, projects: ProjectStore, transport: TetherTransport?,
         clock: @escaping () -> Double = { ProcessInfo.processInfo.systemUptime }) {
        self.photos = photos
        self.projects = projects
        self.transport = transport
        self.clock = clock
        store = TetherStore(directory: directory)
    }

    private func subscribe() {
        inbox.clear()
        inbox = CameraInbox()
        transport?.onEvent = { [weak inbox] event in inbox?.post(.event(event)) }
    }

    func stop() throws {
        inbox.clear()
        if project != nil {
            transport?.onEvent = nil
            transport?.disconnect()
        }
        project = nil
        folder = nil
        device = nil
        devices = []
        recoveryFlags.removeAll()
        status = "idle"
        message = "未连接相机"
        shot = nil
        readID = nil
        bytes = Data()
        pending = []
        recovery = []
        received.removeAll()
        try store.disconnect()
    }

    private func recoverable(_ id: String) throws -> Bool {
        try store.hasSession(project: projects.activeIdentity, deviceID: id, simulated: simulated)
    }

    func checkConnect(_ data: Object) throws -> String {
        guard Set(data.keys) == ["deviceId","resume"], let id = data["deviceId"] as? String,
              project == projects.activeIdentity, device == nil, inbox.idle,
              devices.contains(where: { $0.id == id && $0.canReceive }) else {
            throw Failure("请重新查找并选择可接收照片的本机相机。")
        }
        guard try recoverable(id) == EditInput.flag(data["resume"]) else {
            throw Failure("会话已变化，请重新查找相机并选择恢复。")
        }
        return id
    }

    private struct Delta {
        var photos = [Object](), duplicates = [Object](), errors = [String]()
    }
    func perform(_ op: Operation, data: Object, urls: [URL]) throws -> Object {
        var delta = Delta()
        if let project, projects.activeIdentity != project { try stop() }
        guard op == .tetherConnect ? urls.count == 1 : urls.isEmpty,
              op == .tetherConnect || op == .tetherTrigger || data.isEmpty else {
            throw Failure("联机参数不正确。")
        }
        switch op {
        case .tetherDiscover:
            guard device == nil else { throw Failure("请先断开当前相机。") }
            try stop()
            if transport == nil { transport = CameraTransport() }
            project = projects.activeIdentity
            since = clock()
            status = "discovering"
            message = "正在查找本机相机…"
            subscribe()
            transport?.discover()
        case .tetherConnect:
            let id = try checkConnect(data)
            folder = try CaptureDirectory(urls[0])
            resume = try EditInput.flag(data["resume"])
            device = devices.first { $0.id == id }
            since = clock()
            status = "connecting"
            message = "正在读取相机目录…"
            subscribe()
            transport?.connect(deviceID: id)
        case .tetherPoll:
            do { try poll(&delta) }
            catch {
                let reason = error.localizedDescription
                try stop()
                status = "error"
                message = reason
                delta.errors.append(reason)
            }
        case .tetherTrigger:
            guard Set(data.keys) == ["deviceId","requestId"], let raw = data["requestId"] as? String,
                  let key = UUID(uuidString: raw), key.uuidString.lowercased() == raw.lowercased(),
                  triggered.count < 100000, triggered.insert(key).inserted,
                  let device, device.id == data["deviceId"] as? String, device.canTrigger, device.canReceive,
                  status == "ready", pending.isEmpty, recovery.isEmpty, shot == nil,
                  inbox.idle, clock() - lastShot >= 1 else {
                throw Failure("相机未就绪、不支持触发或请求重复，请核对设备。")
            }
            try folder?.check()
            lastShot = clock()
            shot = lastShot
            status = "transferring"
            message = "已提交快门请求，正在等待新片。"
            transport?.trigger()
        case .tetherDisconnect: try stop()
        default: throw Failure("未知联机操作。")
        }
        var list = [Object]()
        for d in devices {
            do {
                // Discovery snapshots are advisory. Always re-read the ledger before connecting.
                let flag = try recoveryFlags[d.id] ?? recoverable(d.id)
                recoveryFlags[d.id] = flag
                list.append(["id":d.id, "name":d.name, "canTrigger":d.canTrigger,
                             "canReceive":d.canReceive, "recoverable":flag])
            } catch { delta.errors.append(error.localizedDescription) }
        }
        return ["status":status, "simulated":simulated, "message":message, "devices":list,
                "deviceId":(device?.id as Any?) ?? NSNull(), "pending":pending.count + recovery.count,
                "received":received.count, "photos":delta.photos, "duplicates":delta.duplicates,
                "errors":delta.errors]
    }

    private func valid(_ item: TetherItem) -> Bool {
        let name = item.name
        return ProjectDisk.isDigest(item.key) && (1...134217728).contains(item.size) &&
            !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty && !name.hasPrefix(".") &&
            name.decomposedStringWithCanonicalMapping.utf8.count <= 255 && !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
            name.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private func event(_ event: TetherEvent, _ delta: inout Delta) throws {
        switch event {
        case .disconnected(let reason):
            try stop()
            status = "disconnected"
            message = reason
        case .failure(let reason):
            delta.errors.append(reason)
            if status == "connecting" { throw Failure(reason) }
        case .devices(let list):
            guard list.count <= 256, Set(list.map(\.id)).count == list.count,
                  list.allSatisfy({ ProjectDisk.isDigest($0.id) }) else { throw Failure("相机身份无效或冲突。") }
            devices = list
            recoveryFlags.removeAll()
            if let id = device?.id {
                guard let active = list.first(where: { $0.id == id }), active.canReceive else {
                    try self.event(.disconnected("相机已断开或读取权限失效。"), &delta)
                    return
                }
                device = active
            } else {
                status = list.isEmpty ? "disconnected" : "discovering"
                message = list.isEmpty ? "未连接相机" : "请选择相机和本机收片目录。"
            }
        case .ready(let catalog):
            guard status == "connecting", let device, let folder, let project else { return }
            try folder.check()
            let filtered = catalog.filter(valid)
            if catalog.count != filtered.count { delta.errors.append("已跳过名称、大小或标识无效的相机文件。") }
            let plan = try store.begin(project: project, deviceID: device.id, simulated: simulated,
                                       folder: folder.url, catalog: filtered, resume: resume)
            recoveryFlags[device.id] = true
            pending = plan.pending[...]
            recovery = plan.received[...]
            delta.errors += plan.errors
            status = "ready"
        case .added(let item):
            guard loaded else { return }
            guard valid(item) else { delta.errors.append("原件名称、大小或标识无效，已拒绝接收。"); return }
            if try store.enqueue(item) {
                shot = nil
                pending.append(item)
            }
        }
    }

    private func register(_ receipt: TetherReceipt, _ delta: inout Delta) {
        do {
            guard let folder, let device, receipt.url.deletingLastPathComponent().path == folder.url.path,
                  receipt.url.lastPathComponent.first != "." else { throw Failure("收片位置不符。") }
            try folder.check()
            try ProjectDisk.regular(receipt.url)
            // Recovery receipts can wait several polls after the ledger checked them.
            guard try ProjectDisk.digest(Local.read(receipt.url, limit: ProjectDisk.originalLimit)) == receipt.sha256
            else { throw Failure("本地收片内容已变更，请检查原件。") }
            if let existingID = projects.activePhotoID(forDigest: receipt.sha256) {
                do {
                    let relinked = try projects.recoverLink(id: existingID, url: receipt.url, digest: receipt.sha256)
                    // A restored file at its original path needs no new link, but a
                    // previously missing row still needs registration. Leave lazy rows lazy.
                    if !relinked && photos.isProjectUnavailable(existingID) {
                        let refreshed = try projects.perform("projectPhotos", data: ["ids": [existingID]], urls: [])
                        if let error = (refreshed["errors"] as? [String])?.first { throw Failure(error) }
                    }
                } catch {
                    delta.errors.append("\(receipt.url.lastPathComponent) · 自动恢复失败，请为原照片重新定位。\(error.localizedDescription)")
                }
                received.insert(receipt.sha256)
                delta.duplicates.append(["id": existingID, "name": receipt.url.lastPathComponent])
                return
            }
            let result = photos.open([receipt.url], reference: false, expectedDigest: receipt.sha256)
            if let error = (result["errors"] as? [String])?.first { throw Failure(error) }
            received.insert(receipt.sha256)
            for var photo in result["photos"] as? [Object] ?? [] {
                photo["tether"] = ["deviceName":device.name,"simulated":simulated] as Object
                delta.photos.append(photo)
            }
            delta.duplicates += result["duplicates"] as? [Object] ?? []
        } catch { delta.errors.append("已保存，导入失败：" + error.localizedDescription) }
    }

    private func consume(_ result: Result<Data, Error>, _ delta: inout Delta) throws {
        guard let item = pending.first, let folder else { return }
        readID = nil
        let receipt: TetherReceipt
        do {
            let part = try result.get()
            guard !part.isEmpty, part.count <= 1048576, bytes.count + part.count <= item.size else {
                throw Failure("相机传输长度异常，请重新连接并恢复。")
            }
            bytes.append(part)
            guard bytes.count == item.size else { return }
            try autoreleasepool {
                let input = try MainImage(bytes, pathExtension: (item.name as NSString).pathExtension)
                _ = try input.decoded()
            }
            try folder.check()
            guard inbox.live else { return }
            receipt = try store.commit(item, data: bytes)
        } catch {
            bytes = Data()
            pending.removeFirst()
            delta.errors.append(item.name + " · " + error.localizedDescription)
            try store.fail(item, reason: error.localizedDescription)
            return
        }
        bytes = Data()
        pending.removeFirst()
        register(receipt, &delta)
    }

    private func poll(_ delta: inout Delta) throws {
        guard project != nil else { return }
        if readID != nil && clock() - readStart > 30 && inbox.live {
            if let item = pending.first { try store.fail(item, reason: "读取超时") }
            throw Failure("读取相机超时，请重新连接并恢复。")
        }
        for _ in 0..<32 {
            guard let next = inbox.pop() else { break }
            switch next {
            case .event(let value): try event(value, &delta)
            case .chunk(let token, let result):
                if token == readID { try consume(result, &delta) }
            }
        }
        if status == "connecting", clock() - since > 60 { throw Failure("读取相机目录超时，请重新连接。") }
        if status == "discovering", devices.isEmpty, clock() - since > 8 { throw Failure("发现相机超时，请检查设备及权限。") }
        guard loaded, inbox.live else { return }
        if let shot, clock() - shot >= 15 {
            self.shot = nil
            delta.errors.append("未收到新片，请先检查相机。不会自动重发快门。")
        }
        if let receipt = recovery.popFirst() {
            register(receipt, &delta)
        } else if readID == nil, let item = pending.first {
            guard valid(item) else { throw Failure("待恢复原件无效。") }
            let token = UUID()
            readID = token
            readStart = clock()
            let offset = Int64(bytes.count)
            transport?.read(item, offset: offset, length: min(1048576, item.size - offset)) { [weak inbox] result in
                inbox?.post(.chunk(token, result))
            }
        }
        status = pending.isEmpty && recovery.isEmpty && shot == nil ? "ready" : "transferring"
        if shot != nil { message = "已提交快门请求，正在等待新片。" }
        else if status == "transferring" { message = "正在接收和校验照片…" }
        else { message = device?.canTrigger == true ? "相机已就绪" : "请在相机上按快门" }
    }
}
