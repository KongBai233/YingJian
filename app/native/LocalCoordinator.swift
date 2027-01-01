import Foundation
import Security
import Darwin

// Only these codes cross into the page. Errors from files, Security and XPC may contain private paths.
enum LocalFailure {
    static let messages = [
        "COPY_REQUIRED":"请另存副本保留原工程。旧版 0.8.0/0.8.1 无法编辑新版历史。",
        "ANALYSIS_FAILED":"无法核实人脸和保护范围，请重新分析后再预览。",
        "BUSY":"请先完成或取消当前操作。","TIMEOUT":"本地处理超时，请减小范围或改用经典算法。",
        "WORKER_EXIT":"推理服务已退出，请重新预览或改用经典算法。",
        "RESOURCE":"本机资源不足，请释放内存或存储空间后重试。",
        "STORAGE":"本机读写失败，请检查可用空间和目录权限。",
        "MODEL_MISSING":"尚未安装模型，请安装或选择经典算法。",
        "MODEL_INVALID":"模型校验失败，请重装受信模型或选择经典算法。",
        "INVALID":"本地工具参数无效，请重新选择。","UNSUPPORTED":"当前图像或操作组合不支持，请退回兼容步骤。",
        "HIGH_DEPTH":"本地工具仅支持 8 位 sRGB，原图精度已保留。",
        "ISOLATION":"无法确认推理服务隔离或退出，请重启应用或选择经典算法。",
        "STALE":"照片或预览已变更，请重新预览。","CANCELLED":"本次本地操作已取消。",
        "EMPTY_SELECTION":"没有可编辑像素，请调整编辑区或保护区。",
        "NO_CONTEXT":"缺少可用参考、可靠修复点或未产生可见变化，请调整范围或参数。","LIMIT":"尺寸或数据超限，请缩小范围。",
        "ASSET_INVALID":"结果资产无效，请检查工程副本。"
    ]
    static func error(_ code:String) -> AIError { AIError(code,messages[code] ?? messages["INVALID"]!) }
    static func response(_ error:Error, data:Object) -> Object {
        var result = response(error)
        if let binding = try? LocalBinding(data) {
            result.merge(binding.reply) { old,_ in old }
        }
        return result
    }
    static func response(_ error: Error) -> Object {
        let raw = error is FatalIsolation ? "ISOLATION" : ((error as? AIError)?.code ?? "STORAGE")
        let code = messages[raw] != nil ? raw : "INVALID"
        return ["ok":false,"code":code,"message":messages[code]!,
                "retryable":["BUSY","TIMEOUT","WORKER_EXIT","RESOURCE","STORAGE","MODEL_MISSING","MODEL_INVALID"].contains(code)]
    }
    static let isolation = error("ISOLATION")
    static let busy = error("BUSY")
}

// Genuine signature, sandbox, peer-identity, wire-integrity or reclaim violations (S1-S4).
// Always forces permanent fail-closed lockout until host restart; never used for transient WORKER_EXIT.
private struct FatalIsolation: Error {}

// Only an authenticated task port, audit token and pinned signature together authorize reclamation.
// The task port becomes a dead name at exit even when the numeric PID is immediately reused.
private final class InferencePeer {
    enum BindState { case pending, bound, dead }
    private var port: mach_port_t = 0
    private var token = audit_token_t()
    private let expected: SecRequirement
    private let executable: String
    let requirement: String

    private static func isDead(_ task: mach_port_t) -> Bool {
        var type: mach_port_type_t = 0
        return mach_port_type(mach_task_self_,task,&type) == KERN_SUCCESS &&
            (type & (1 << (16 + MACH_PORT_RIGHT_DEAD_NAME))) != 0
    }
    private static func isProcessDeadOrZombie(_ pid: pid_t) -> Bool {
        if kill(pid,0) != 0 && errno == ESRCH { return true }
        var bsd = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let n = proc_pidinfo(pid,PROC_PIDTBSDINFO,0,&bsd,size)
        if n <= 0 { return kill(pid,0) != 0 && errno == ESRCH }
        return bsd.pbi_status == UInt32(SZOMB)
    }
    private static func signature(_ url: URL, id: String, executable: String, sandbox: Bool) throws -> (String,SecRequirement) {
        var code: SecStaticCode?, info: CFDictionary?, requirement: SecRequirement?
        let path = url.appendingPathComponent("Contents/MacOS/" + executable)
        guard path.resolvingSymlinksInPath().path == path.path,
              SecStaticCodeCreateWithPath(url as CFURL,[],&code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code,SecCSFlags(rawValue:kSecCSStrictValidate | kSecCSCheckNestedCode),nil) == errSecSuccess,
              SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),&info) == errSecSuccess,
              let data = info as? Object, data[kSecCodeInfoIdentifier as String] as? String == id,
              (data[kSecCodeInfoMainExecutable as String] as? URL)?.path == path.path,
              let hash = data[kSecCodeInfoUnique as String] as? Data, hash.count == 20 else { throw FatalIsolation() }
        let ent = data[kSecCodeInfoEntitlementsDict as String] as? Object ?? [:]
        if sandbox {
            guard ent.count == 1, let flag = ent["com.apple.security.app-sandbox"] as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue else { throw FatalIsolation() }
        } else if !ent.isEmpty { throw FatalIsolation() }
        let value = "identifier \"\(id)\" and cdhash H\"\(hash.map { String(format:"%02x",$0) }.joined())\""
        guard SecRequirementCreateWithString(value as CFString,[],&requirement) == errSecSuccess, let requirement else { throw FatalIsolation() }
        return (value,requirement)
    }
    init() throws {
        let root = Bundle.main.bundleURL
        let child = root.appendingPathComponent("Contents/XPCServices/YJInference.xpc")
        var host: SecCode?
        let (_,hostRequirement) = try Self.signature(root,id:"local.yingjian.editor.stage9b1",executable:"YingJian",sandbox:false)
        guard SecCodeCopySelf([],&host) == errSecSuccess, let host,
              SecCodeCheckValidity(host,[],hostRequirement) == errSecSuccess else { throw FatalIsolation() }
        (requirement,expected) = try Self.signature(child,id:YJWire.service,executable:"YJInference",sandbox:true)
        executable = child.appendingPathComponent("Contents/MacOS/YJInference").path
    }
    var bound: Bool { port != 0 }
    var exited: Bool { bound && Self.isDead(port) }
    private func verified() -> Bool {
        var guest: SecCode?
        var path = [CChar](repeating:0,count:4096)
        let attrs = [kSecGuestAttributeAudit as String: withUnsafeBytes(of:token) { Data($0) }] as CFDictionary
        return proc_pidpath_audittoken(&token,&path,4096) > 0 && String(cString:path) == executable &&
            SecCodeCopyGuestWithAttributes(nil,attrs,[],&guest) == errSecSuccess &&
            guest.map { SecCodeCheckValidity($0,[],expected) == errSecSuccess } == true
    }
    func bind(_ connection: NSXPCConnection) throws -> BindState {
        if bound { return exited ? .dead : .bound }
        let pid = connection.processIdentifier
        if pid <= 0 { return .pending }
        guard pid != getpid() else { throw FatalIsolation() }
        var task: mach_port_t = 0
        if task_name_for_pid(mach_task_self_,pid,&task) != KERN_SUCCESS {
            let waitLimit = DispatchTime.now() + .milliseconds(500)
            while true {
                if Self.isProcessDeadOrZombie(pid) { return .dead }
                if DispatchTime.now() >= waitLimit { throw FatalIsolation() }
                Thread.sleep(forTimeInterval:0.005)
            }
        }
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size/4)
        let status = withUnsafeMutablePointer(to:&token) { p in
            p.withMemoryRebound(to:integer_t.self,capacity:8) { task_info(task,task_flavor_t(TASK_AUDIT_TOKEN),$0,&count) }
        }
        guard status == KERN_SUCCESS, count == 8, verified() else {
            let grace = DispatchTime.now() + .milliseconds(50)
            while true {
                if Self.isDead(task) || Self.isProcessDeadOrZombie(pid) {
                    mach_port_deallocate(mach_task_self_,task)
                    return .dead
                }
                if DispatchTime.now() >= grace {
                    mach_port_deallocate(mach_task_self_,task)
                    throw FatalIsolation()
                }
                Thread.sleep(forTimeInterval:0.005)
            }
        }
        let currentPID = connection.processIdentifier
        if currentPID > 0 && currentPID != pid {
            mach_port_deallocate(mach_task_self_,task)
            throw FatalIsolation()
        }
        port = task
        return exited ? .dead : .bound
    }
    func forceStop() {
        guard bound, !exited, verified() else { return }
        _ = proc_signal_with_audittoken(&token,SIGKILL)
    }
    deinit { if bound { mach_port_deallocate(mach_task_self_,port) } }
}

private final class InferenceReply {
    private let lock = NSLock()
    private let signal = DispatchSemaphore(value: 0)
    private var value: Result<Data,Error>?
    func wait(until limit: DispatchTime) {
        _ = signal.wait(timeout:min(limit, .now() + .milliseconds(5)))
    }
    func resolve(_ result: Result<Data,Error>) {
        lock.lock(); defer { lock.unlock() }
        if value == nil { value = result; signal.signal() }
    }
    func poll() -> Result<Data,Error>? {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

// One caller owns the connection. Cancellation is polled on the control path while a tile is in flight.
final class InferenceClient {
    private static let gate = NSLock()
    private static var active = false
    private static var blocked = false
    private var connection: NSXPCConnection?
    private var peer: InferencePeer?
    private var model: UInt8 = 0
    private var nonce = Data(count:16)
    private var sequence: UInt32 = 0
    private var check: LocalCheck = {}
    private var deadline = DispatchTime.distantFuture
    private var ready = false
    private var sent = false
    // A recovery sweep borrows the original owner's slot and never recursively starts another.
    private let recovering: Bool
    init() { recovering = false }
    private init(recoveryOf owner: InferenceClient) { recovering = true }
    private let interrupted = InferenceReply()
    private let stop = InferenceReply()

    private func status() throws {
        if stop.poll() != nil { throw AIError.cancelled }
        try check()
        if .now() >= deadline { throw AIError.timeout }
        if interrupted.poll() != nil { throw LocalFailure.error("WORKER_EXIT") }
    }
    private func release(safe: Bool) {
        Self.gate.lock(); defer { Self.gate.unlock() }
        if !recovering {
            Self.active = false
            if !safe { Self.blocked = true }
        }
        peer = nil
        connection = nil
        check = {}
        ready = false
    }
    func start(id: String, archive: Data, check: @escaping LocalCheck) throws {
        guard connection == nil, model == 0, let index = ["migan-512-fp16","espcn-3x-fp16"].firstIndex(of:id),
              archive.count == [14164143,143964][index] else { throw LocalFailure.error("MODEL_INVALID") }
        self.check = check
        try status()
        do { _ = try TrustedModels.validate(archive:archive,id:id) }
        catch { throw LocalFailure.error("MODEL_INVALID") }
        try connect(index:index,archive:archive)
        ready = true
    }

    // A fresh cancel-only session lets the service clean its private workspace at startup.
    // Neither an archive nor a path is needed, even for a damaged installation.
    func cleanBeforeRemoval(id:String) throws {
        guard connection == nil, model == 0, let index = TrustedModels.ids.firstIndex(of:id) else { throw AIError.invalid }
        try connect(index:index,archive:nil)
        let outcome = close(swept:true)
        if outcome == .fatal { throw FatalIsolation() }
        if outcome == .transient { throw LocalFailure.error("WORKER_EXIT") }
    }

    private func connect(index:Int,archive:Data?) throws {
        if !recovering {
            Self.gate.lock()
            defer { Self.gate.unlock() }
            if Self.blocked || Self.active { throw Self.blocked ? LocalFailure.isolation : LocalFailure.busy }
            Self.active = true
        }
        model = UInt8(index+1)
        deadline = .now() + .seconds(300)
        do {
            guard nonce.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault,16,$0.baseAddress!) }) == errSecSuccess
            else { throw FatalIsolation() }
            let peer = try InferencePeer()
            self.peer = peer
            try status()
            let c = NSXPCConnection(serviceName:YJWire.service)
            c.remoteObjectInterface = NSXPCInterface(with:YJInferenceProtocol.self)
            c.setCodeSigningRequirement(peer.requirement)
            // Keep connection intact until close() inspects processIdentifier to classify T1 vs S2.
            c.interruptionHandler = { [interrupted] in
                interrupted.resolve(.failure(LocalFailure.error("WORKER_EXIT")))
            }
            c.invalidationHandler = { [interrupted] in
                interrupted.resolve(.failure(LocalFailure.error("WORKER_EXIT")))
            }
            connection = c
            c.resume()
            if let archive { _ = try exchange(.load,archive,.ready,60) }
            else { _ = try exchange(.cancel,Data(),.cancelled,60) }
        } catch {
            let fatal = error is FatalIsolation
            if connection == nil {
                release(safe:!fatal)
            } else {
                let code = (error as? AIError)?.code
                let outcome = close(cancel:archive != nil && code == "CANCELLED",
                                    swept:archive == nil, busy:code == "BUSY", fatal:fatal)
                if outcome == .fatal { throw recovering ? (FatalIsolation() as Error) : LocalFailure.isolation }
            }
            throw (fatal && !recovering) ? LocalFailure.isolation : error
        }
    }
    static func decodeReply(_ data:Data, op:YJWire.Op, model:UInt8, nonce:Data, sequence:UInt32) throws -> Data {
        guard let r = try? YJWire.parse(data), r.model == model, r.sequence == sequence, r.nonce == nonce else {
            throw FatalIsolation()
        }
        if r.op == .error, r.body.count <= 16, let code = String(data:r.body,encoding:.ascii),
           ["BUSY","MODEL_INVALID","UNSUPPORTED","ISOLATION","RESOURCE","WORKER_EXIT","TIMEOUT","CANCELLED"].contains(code) {
            if code == "ISOLATION" { throw FatalIsolation() }
            throw LocalFailure.error(code)
        }
        guard r.op == op else { throw FatalIsolation() }
        if op == .output {
            do { try YJWire.checkTensor(r.body,model:model,output:true) } catch { throw LocalFailure.error("MODEL_INVALID") }
        } else if !r.body.isEmpty { throw FatalIsolation() }
        return r.body
    }
    private func exchange(_ op:YJWire.Op,_ body:Data,_ expected:YJWire.Op,_ seconds:Int) throws -> Data {
        try status()
        let limit = min(deadline,DispatchTime.now() + .seconds(seconds))
        guard let c = connection, let peer, sequence < UInt32.max-1 else { throw FatalIsolation() }
        if peer.exited { throw LocalFailure.error("WORKER_EXIT") }
        let serial = op == .cancel ? UInt32.max : sequence
        let data = try YJWire.frame(op,model:model,nonce:nonce,sequence:serial,body:body)
        let reply = InferenceReply()
        guard let remote = c.remoteObjectProxyWithErrorHandler({ _ in
            reply.resolve(.failure(LocalFailure.error("WORKER_EXIT")))
        }) as? YJInferenceProtocol else { throw FatalIsolation() }
        sent = true
        remote.exchange(data) { reply.resolve(.success($0)) }
        while true {
            if try peer.bind(c) == .dead { throw LocalFailure.error("WORKER_EXIT") }
            try check()
            if stop.poll() != nil { throw AIError.cancelled }
            guard DispatchTime.now() < limit else { throw AIError.timeout }
            if let result = reply.poll() {
                let out = try Self.decodeReply(result.get(),op:expected,model:model,nonce:nonce,sequence:serial)
                if !peer.bound {
                    switch try peer.bind(c) {
                    case .bound: break
                    case .dead:
                        if expected != .finished && expected != .cancelled { throw LocalFailure.error("WORKER_EXIT") }
                    case .pending:
                        if interrupted.poll() != nil { throw LocalFailure.error("WORKER_EXIT") }
                        throw FatalIsolation()
                    }
                }
                if peer.bound, expected != .finished && expected != .cancelled && peer.exited {
                    throw LocalFailure.error("WORKER_EXIT")
                }
                sequence += 1
                return out
            }
            try status()
            reply.wait(until:limit)
        }
    }
    func predict(_ tensor: Data) throws -> Data {
        guard ready else { throw LocalFailure.isolation }
        do {
            try YJWire.checkTensor(tensor,model:model,output:false)
            return try exchange(.tile,tensor,.output,30)
        } catch {
            let fatal = error is FatalIsolation
            if close(cancel:(error as? AIError)?.code == "CANCELLED",fatal:fatal) == .fatal {
                throw LocalFailure.isolation
            }
            if fatal { throw LocalFailure.isolation }
            throw error is YJWire.Invalid ? LocalFailure.error("MODEL_INVALID") : error
        }
    }
    func finish() throws {
        guard ready else { throw LocalFailure.isolation }
        do { _ = try exchange(.finish,Data(),.finished,1) }
        catch {
            let fatal = error is FatalIsolation
            if close(fatal:fatal) == .fatal { throw LocalFailure.isolation }
            throw fatal ? LocalFailure.isolation : error
        }
        // v2 finished is already a clean terminal acknowledgement.
        connection?.invalidate()
        release(safe:true)
    }
    // Called by the owner on every exit. interrupt() is safe from any queue.
    func interrupt() { stop.resolve(.failure(AIError.cancelled)) }
    func cancel() { interrupt(); _ = close(cancel:true) }
    private func cancelAndDrain(_ c:NSXPCConnection,_ peer:InferencePeer,_ limit:DispatchTime) throws -> Bool {
        let ack = InferenceReply()
        guard interrupted.poll() == nil, !peer.exited,
              let packet = try? YJWire.frame(.cancel,model:model,nonce:nonce,sequence:UInt32.max,body:Data()),
              let proxy = c.remoteObjectProxyWithErrorHandler({ _ in ack.resolve(.failure(LocalFailure.error("WORKER_EXIT"))) })
                  as? YJInferenceProtocol else { return false }
        proxy.exchange(packet) { ack.resolve(.success($0)) }
        while .now() < limit && !peer.exited {
            if try peer.bind(c) == .dead { return false }
            if let result = ack.poll() {
                do {
                    _ = try Self.decodeReply(result.get(),op:.cancelled,model:model,nonce:nonce,sequence:UInt32.max)
                    return peer.bound
                } catch is FatalIsolation { throw FatalIsolation() }
                catch { return false }
            }
            if interrupted.poll() != nil { break }
            ack.wait(until:limit)
        }
        return false
    }

    private enum CloseOutcome { case ok, transient, fatal }

    private func close(cancel:Bool = false, swept:Bool = false, busy:Bool = false, fatal:Bool = false) -> CloseOutcome {
        guard let c = connection, let peer else { return .ok }
        let limit = DispatchTime.now() + .seconds(1)
        var fatalError = fatal
        if !fatalError && !sent {
            c.invalidate()
            release(safe:true)
            return .ok
        }
        if !fatalError && cancel {
            do {
                if try cancelAndDrain(c,peer,limit) {
                    c.invalidate()
                    release(safe:true)
                    return .ok
                }
            } catch is FatalIsolation {
                fatalError = true
            } catch {}
        }
        // A cancel-only acknowledgement requires exit too. Failed sessions never re-enter the pool.
        var unboundConfirmedDeadOrIdle = false
        if !peer.bound {
            do {
                let state = try peer.bind(c)
                if state != .bound { unboundConfirmedDeadOrIdle = true }
            } catch {
                fatalError = true
            }
        }
        c.invalidate()
        var forced = false
        if peer.bound {
            while !peer.exited && DispatchTime.now() < limit { Thread.sleep(forTimeInterval:0.005) }
            forced = !peer.exited
            if forced {
                peer.forceStop()
                let end = DispatchTime.now() + .seconds(1)
                while !peer.exited && DispatchTime.now() < end { Thread.sleep(forTimeInterval:0.01) }
            }
            if !peer.exited { fatalError = true }
        } else if !unboundConfirmedDeadOrIdle {
            fatalError = true
        }
        if fatalError {
            release(safe:false)
            return .fatal
        }
        // BUSY is returned before acquiring the lock. Never sweep a different host's live job.
        if !recovering && !swept && !busy {
            let id = TrustedModels.ids[Int(model)-1]
            for attempt in 0..<2 {
                let recovery = InferenceClient(recoveryOf:self)
                do {
                    try recovery.cleanBeforeRemoval(id:id)
                    break
                } catch is FatalIsolation {
                    release(safe:false)
                    return .fatal
                } catch let err as AIError where err.code == "ISOLATION" {
                    release(safe:false)
                    return .fatal
                } catch {
                    if attempt == 0 { Thread.sleep(forTimeInterval:0.05) }
                }
            }
        }
        release(safe:true)
        return (swept && forced) ? .transient : .ok
    }
    deinit { cancel() }
}

enum LocalImportReason: String {
    case untrusted, missingFiles, mismatch, structure, restricted, scanLimit
    case managedInvalid, selfTest, storage, unsupported, duplicate
}
struct LocalImportItem {
    enum Result: String { case installed, skipped, failed, unprocessed }
    let modelId: String?
    let candidateIndex: Int
    let result: Result
    let reason: LocalImportReason?
}
struct LocalImportBatch {
    let items: [LocalImportItem]
    let interrupted: Bool
    let errorCode: String?
    let reason: LocalImportReason?
}
protocol LocalModelBatchInstalling: AnyObject {
    func installBatch(from url: URL, check: LocalCheck,
                      probe: (String, Data) throws -> Void) throws -> LocalImportBatch
}

private struct LocalBinding: Hashable {
    static let keys:Set<String> = ["photoId","baseIdx","projectEpoch","revision","requestId"]
    let photo:String
    let index, epoch, revision:Int
    let request:String
    static func uuid(_ value:Any?) throws -> String {
        guard let s = value as? String, let id = UUID(uuidString:s), id.uuidString.lowercased() == s,
              id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2 else { throw AIError.invalid }
        return s
    }
    init(_ data:Object) throws {
        guard let id = data["photoId"] as? String, !id.isEmpty, id.utf8.count <= 128,
              id.rangeOfCharacter(from:.controlCharacters) == nil,
              let i = LocalResult.integer(data["baseIdx"],0...299),
              let e = LocalResult.integer(data["projectEpoch"],0...2147483647),
              let r = LocalResult.integer(data["revision"],0...2147483647) else { throw AIError.invalid }
        request = try Self.uuid(data["requestId"])
        photo = id; index = i; epoch = e; revision = r
    }
    var reply:Object {
        ["ok":true,"photoId":photo,"baseIdx":index,"projectEpoch":epoch,"revision":revision,"requestId":request]
    }
}

private struct LocalAnchor {
    let index:Int
    let v:[Int]
    let pro:Object
    func matches(_ row:Object) throws -> Bool {
        guard let p = row["pro"] as? Object else { return false }
        return try LocalSchema.values(row) == v && LocalSchema.canonical(p) == LocalSchema.canonical(pro)
    }
}
private struct LocalInput {
    let binding:LocalBinding
    let current:LocalAnchor
    let task:String
    let model:String?
    let scale:Int
    private(set) var raw:Object
    var redacted:LocalInput {
        var safe = self
        safe.raw = [:]
        return safe
    }
    var v:[Int] { current.v }
    var pro:Object { current.pro }
    init(_ data:Object, planning:Bool = false) throws {
        binding = try LocalBinding(data)
        guard let pro = data["pro"] as? Object else { throw AIError.invalid }
        current = LocalAnchor(index:binding.index,v:try LocalSchema.values(data),pro:pro)
        if planning {
            raw = data; task = "plan"; model = nil; scale = 1
        } else {
            let step = try LocalSchema.pixel(data.filter { !LocalSchema.base.contains($0.key) })
            guard let name = step["task"] as? String else { throw AIError.invalid }
            raw = step; task = name; model = step["modelId"] as? String
            scale = LocalResult.integer((step["params"] as? Object)?["scale"],2...4) ?? 1
        }
    }
}

// Mutable ticket state lives under condition. Image processing and project I/O never hold it.
// The photo queue owns Photos and ProjectStore. The cancellation lane can revoke even a queued request.
final class LocalCoordinator {
    private struct Plan {
        let id:String
        let input:LocalInput
        let project:UUID
        let revision:String
        let anchor:LocalAnchor
        let body:Object
        let expires:DispatchTime
    }
    private struct Refinement {
        let id:String
        let project:UUID
        let binding:LocalBinding
        let idx:Int
        let anchor:LocalAnchor
        let body:Object
        let reference:Object
        let expires:DispatchTime
    }
    private struct Draft {
        let input:LocalInput
        let project:UUID
        let revision:String
        let product:LocalProduct
        let plan:Plan?
        let preview = UUID().uuidString.lowercased()
        var base:LocalBase?
        var output:LocalOutput?
        var receipt:String?
        var expires:DispatchTime = .now() + .seconds(120)
    }
    // Only diagnostics checked against the source planes can leave this coordinator.
    private struct CheckedFailure:Error {
        let code:String
        let details:Object
    }
    private struct Completed {
        let binding:LocalBinding
        let receipt, fingerprint:String
        let reply:Object
    }
    private let condition = NSCondition()
    private let photos:Photos
    private let projects:ProjectStore
    private let models:ModelStore
    private let home:URL
    private var draft:Draft?
    private var prepared:Plan?
    private var refinement:Refinement?
    private var finished:Completed?
    private var working:LocalBinding?
    private var committing = false
    private var managing = false
    private var generation = UUID()
    private var session = UUID()
    private var seen = Set<String>()
    private var cancelled = Set<LocalBinding>()
    private var timer:DispatchSourceTimer?
    private let clock:() -> DispatchTime
    private let cleanWorker:(String) throws -> Void
    init(home:URL, photos:Photos, projects:ProjectStore, clock:@escaping () -> DispatchTime = { .now() },
         cleanWorker:@escaping (String) throws -> Void = { try InferenceClient().cleanBeforeRemoval(id:$0) }) {
        self.cleanWorker = cleanWorker
        self.photos = photos; self.projects = projects; self.home = home; self.clock = clock
        models = ModelStore(home:home)
        photos.bindLocalResults { [weak projects,weak photos] id, reference in
            guard let projects, let photos else { throw AIError.stale }
            guard try !photos.needs8BitConfirmation(id) else { throw LocalFailure.error("HIGH_DEPTH") }
            return try projects.localPixels(id:id,reference:reference)
        }
    }
    private func locked<T>(_ f:() throws -> T) rethrows -> T {
        condition.lock(); defer { condition.unlock() }
        return try f()
    }
    var epoch:UUID { locked { generation } }
    var busy:Bool { locked { expire(); return managing || working != nil || draft != nil || prepared != nil } }
    func current(_ data:Object) -> Bool {
        locked {
            expire()
            guard let b = try? LocalBinding(data) else { return false }
            if let plan = prepared, plan.input.binding == b {
                return data["planId"] as? String == plan.id
            }
            guard let d = draft, b == d.input.binding else { return false }
            if let receipt = d.receipt { return data["receipt"] as? String == receipt }
            return data["previewId"] as? String == d.preview
        }
    }
    private func clear() {
        timer?.cancel(); timer = nil; draft = nil; prepared = nil; refinement = nil
    }
    private func expire() {
        if let expires = draft?.expires ?? prepared?.expires ?? refinement?.expires,clock() >= expires { clear() }
    }
    private func arm(_ deadline:DispatchTime) {
        timer?.cancel()
        let t = DispatchSource.makeTimerSource(queue:.global(qos:.utility))
        t.schedule(deadline:deadline)
        t.setEventHandler { [weak self] in self?.locked { self?.expire() } }
        timer = t
        t.resume()
    }
    private func publish(_ value:Draft) {
        clear()
        var d = value
        d.expires = clock() + .seconds(120)
        draft = d
        arm(d.expires)
    }
    func invalidate(endSession:Bool = false) {
        locked {
            generation = UUID()
            clear()
            if endSession {
                session = UUID()
                finished = nil
                seen.removeAll()
                cancelled.removeAll()
            }
        }
    }
    func cancel(_ data:Object) throws -> Object {
        guard Set(data.keys) == LocalBinding.keys else { throw AIError.invalid }
        let b = try LocalBinding(data)
        return locked {
            if working == b || draft?.input.binding == b || prepared?.input.binding == b {
                generation = UUID()
                clear()
            }
            if !seen.contains(b.request) { cancelled.insert(b) }
            while committing && working == b { condition.wait() }
            var r = b.reply
            r["cancelled"] = finished?.binding != b || finished?.reply["accepted"] as? Bool != true
            return r
        }
    }

    static func validImport(_ data:Object) -> Bool {
        data.isEmpty || (Set(data.keys) == ["scope"] && data["scope"] as? String == "packageOrParent")
    }
    static func modelID(_ data:Object) throws -> String {
        if let value = data["repair"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), flag.boolValue
            else { throw AIError.invalid }
        }
        guard Set(data.keys).subtracting(["repair"]) == ["modelId","modelVersion"], data["modelVersion"] as? String == "1.0.0",
              let id = data["modelId"] as? String, TrustedModels.ids.contains(id) else { throw AIError.invalid }
        return id
    }
    private func importReport(_ batch:LocalImportBatch) throws -> Object {
        guard batch.items.count <= 256 else { throw AIError.invalid }
        var items = [Object]()
        var succeeded = false, incomplete = false
        for (offset, item) in batch.items.enumerated() {
            guard item.candidateIndex == offset+1, (item.result == .failed) == (item.reason != nil)
            else { throw AIError.invalid }
            var row:Object = ["candidateIndex":item.candidateIndex, "result":item.result.rawValue,
                              "modelId":NSNull(), "modelVersion":NSNull(), "task":NSNull(), "reason":NSNull()]
            if let id = item.modelId {
                guard TrustedModels.ids.contains(id) else { throw AIError.invalid }
                row["modelId"] = id
                row["modelVersion"] = "1.0.0"
                row["task"] = id == "migan-512-fp16" ? "remove" : "upscale"
            }
            if let reason = item.reason { row["reason"] = reason.rawValue }
            if item.result == .installed || item.result == .skipped {
                guard item.modelId != nil else { throw AIError.invalid }
                succeeded = true
            } else { incomplete = true }
            items.append(row)
        }
        var report:Object = ["ok":true,"cancelled":false]
        if let code = batch.errorCode {
            report = LocalFailure.response(LocalFailure.error(code))
            if let reason = batch.reason { report["reason"] = reason.rawValue }
            if code == "LIMIT", batch.reason == .scanLimit { report["message"] = "所选目录超过扫描上限。" }
            if items.isEmpty { return report }
        }
        do { report["models"] = try models.list() }
        catch { if batch.errorCode == nil { report = LocalFailure.response(error) } }
        let interrupted = batch.interrupted || report["ok"] as? Bool != true
        report["outcome"] = interrupted ? "interrupted" : (items.isEmpty ? "notFound" : "completed")
        report["partial"] = succeeded && (incomplete || interrupted)
        report["items"] = items
        return report
    }

    private func manage(_ op:Operation, _ data:Object, _ urls:[URL], _ confirmed:Bool, _ epoch:UUID) throws -> Object {
        let id = op == .localModelRemove ? try Self.modelID(data) : nil
        guard op == .localModelImport ? Self.validImport(data) : (id != nil || data.isEmpty),
              op == .localModelImport ? urls.count == 1 : urls.isEmpty,
              op != .localModelRemove || confirmed else { throw AIError.invalid }
        try locked {
            expire()
            guard generation == epoch else { throw AIError.cancelled }
            guard !managing, working == nil, (draft == nil && prepared == nil) || op == .localModelList else { throw LocalFailure.busy }
            if op != .localModelList { clear() }
            managing = true
        }
        defer { locked { managing = false } }
        let check: LocalCheck = { [weak self] in if self?.epoch != epoch { throw AIError.cancelled } }
        try check()
        try Stage4Data.validate(home,create:true)
        if op == .localModelList { return ["ok":true,"models":try models.list()] }
        let row:Object
        if let id {
            try check()
            try cleanWorker(id)
            try check()
            try models.remove(id:id,version:"1.0.0")
            guard let missing = try models.list().first(where:{ $0["modelId"] as? String == id }),
                  missing["status"] as? String == "missing" else { throw AIError.storage }
            row = missing
        } else {
            guard urls[0].isFileURL else { throw AIError.invalid }
            let probe: (String,Data) throws -> Void = { key,archive in
                let client = InferenceClient()
                defer { client.cancel() }
                try client.start(id:key,archive:archive,check:check)
                try client.finish()
                try check()
            }
            if !data.isEmpty {
                guard let installer = (models as Any) as? LocalModelBatchInstalling else {
                    throw LocalFailure.error("UNSUPPORTED")
                }
                return try importReport(installer.installBatch(from:urls[0],check:check,probe:probe))
            }
            row = try models.install(from:urls[0],check:check,probe:probe)
        }
        return ["ok":true,"cancelled":false,"model":row]
    }

    private func verify(_ input:LocalInput, _ project:UUID, _ revision:String, _ digest:String) throws {
        let b = input.binding
        guard projects.activeIdentity == project, photos.projectSource(b.photo)?.sha256 == digest,
              try projects.localRevision(photoId:b.photo,baseIdx:b.index,v:input.v,pro:input.pro) == revision else { throw AIError.stale }
        guard try !photos.needs8BitConfirmation(b.photo) else { throw LocalFailure.error("HIGH_DEPTH") }
        do { try photos.validateReuse(id:b.photo,pro:input.pro) } catch { throw AIError.stale }
    }
    private func checkDraft(_ d:Draft, _ token:UUID) throws {
        try locked {
            expire()
            guard generation == token, draft?.preview == d.preview, draft?.receipt == d.receipt else { throw AIError.stale }
        }
    }
    private func checkSource(_ d:Draft,_ token:UUID) throws {
        try checkDraft(d,token)
        guard let digest = d.product.reference["originDigest"] as? String else { throw LocalResult.bad }
        try verify(d.input,d.project,d.revision,digest)
        try checkDraft(d,token)
    }
    private func budget(_ pixels:LocalPixels,_ input:LocalInput,steps:Int = 1) throws {
        let w = pixels.width, h = pixels.height, s = input.scale
        guard LocalResult.validSize(w,h), LocalResult.validSize(w*s,h*s) else { throw LocalFailure.error("LIMIT") }
        let area = w*h*s*s
        let bytes = area * (s == 1 ? 41 + steps : 16) + (input.model == nil ? 0 : 512*1024*1024)
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue:vm)/4)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_,host) }
        let status = withUnsafeMutablePointer(to:&vm) { p in
            p.withMemoryRebound(to:integer_t.self,capacity:Int(count)) { host_statistics64(host,HOST_VM_INFO64,$0,&count) }
        }
        guard status == KERN_SUCCESS,
              (UInt64(vm.free_count)+UInt64(vm.inactive_count))*UInt64(vm_page_size) > UInt64(bytes + 128*1024*1024),
              let available = try? home.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              available > area * (s == 1 ? 18 : 8) + 32*1024*1024 else { throw LocalFailure.error("RESOURCE") }
    }

    private func compute(_ input:LocalInput,_ token:UUID,_ ticket:Plan?) throws -> Object {
        let b = input.binding, project = projects.activeIdentity, deadline = clock() + .seconds(300)
        let check:LocalCheck = { [weak self] in
            guard let self, self.epoch == token else { throw AIError.cancelled }
            if self.clock() >= deadline { throw AIError.timeout }
        }
        try check()
        let revision = try projects.localRevision(photoId:b.photo,baseIdx:b.index,v:input.v,pro:input.pro)
        guard try !photos.needs8BitConfirmation(b.photo) else { throw LocalFailure.error("HIGH_DEPTH") }
        let anchor = ticket?.anchor ?? input.current
        let remove = input.task == "remove", up = input.task == "upscale"
        if let ticket {
            guard ticket.project == project,ticket.revision == revision,
                  try anchor.matches(projects.localAnchor(photoId:b.photo,index:anchor.index)) else { throw AIError.stale }
        }
        let body:Object = ticket?.body ?? ["version":1,"steps":[input.raw],"keepRules":[String]()]
        guard let steps = body["steps"] as? [Object],let rules = body["keepRules"] as? [String] else { throw AIError.invalid }
        if !remove && !up { try requireWritable() }
        var inherited = Data()
        if let reference = anchor.pro["localResult"] as? Object {
            inherited = try projects.localLock(id:b.photo,reference:reference)
            if !inherited.isEmpty && (up || (remove && (input.raw["params"] as? Object)?["textureMode"] as? String != "periodic")) {
                throw LocalFailure.error("UNSUPPORTED")
            }
        }
        try check()
        let frame:LocalFrame?,base:LocalBase
        if up {
            frame = nil
            base = try photos.localBase(id:b.photo,v:input.v,pro:input.pro,task:"upscale")
        } else {
            var f = try photos.localFrame(id:b.photo,v:anchor.v,pro:anchor.pro,plan:body,inherited:inherited,check:check)
            f.keepRules = rules
            frame = f; base = f.base
            if remove, f.persistent.contains(255), (input.raw["params"] as? Object)?["textureMode"] as? String != "periodic" {
                throw LocalFailure.error("UNSUPPORTED")
            }
            if !inherited.isEmpty {
                guard inherited.count == f.persistent.count else { throw LocalResult.bad }
                for (i,pair) in zip(inherited,f.persistent).enumerated() {
                    if i%65536 == 0 { try check() }
                    guard pair.0 <= pair.1 else { throw LocalResult.bad }
                }
            }
        }
        try verify(input,project,revision,base.originDigest)
        try check()
        try budget(base.pixels,input,steps:steps.count)
        let client = input.model == nil ? nil : InferenceClient()
        defer { client?.cancel() }
        var calls = 0
        let expected = input.task == "remove" ? 1 : ((base.pixels.width+207)/208)*((base.pixels.height+207)/208)
        let predict:LocalPredict = { [models] tensor in
            try check()
            guard let client,let id = input.model, calls < expected else { throw LocalFailure.isolation }
            if calls == 0 {
                let archive = try models.archive(id:id,version:"1.0.0",check:check)
                try client.start(id:id,archive:archive,check:check)
            }
            let tile = try client.predict(tensor)
            calls += 1
            return tile
        }
        var details = [Object](), texture:Object?
        func fail(_ code:String,_ diagnostic:Object) throws -> Never {
            try check()
            try verify(input,project,revision,base.originDigest)
            try check()
            throw CheckedFailure(code:code,details:diagnostic)
        }
        let product:LocalProduct,output:LocalOutput
        if let frame {
            var pixels = base.pixels,last:LocalStepResult?
            for (offset,raw) in steps.enumerated() {
                try check()
                let step = try baseline(raw,anchor:anchor)
                let index = offset+1
                let value:LocalStepResult
                do {
                    value = try LocalRaster.runStep(frame:frame,pixels:pixels,step:step,index:index,
                                                    predict:input.model == nil ? nil:predict,check:check)
                } catch let failure as LocalStepFailure {
                    try frame.audit(failure.details,index:index,step:step,before:pixels,output:nil,failure:failure.code,check:check)
                    try check()
                    try fail(failure.code,failure.details)
                }
                try frame.audit(value.details,index:index,step:step,before:pixels,output:value.output,failure:nil,check:check)
                if pixels.rgba == value.output.pixels.rgba {
                    var d = value.details; d["reason"] = "noContext"
                    try fail("NO_CONTEXT",d)
                }
                if try LocalResult.corrected(raw,value.texture) {
                    guard let support = value.texture?["support"] as? NSNumber,
                          support.intValue <= base.pixels.width * base.pixels.height else { throw LocalResult.bad }
                }
                pixels = value.output.pixels
                last = value
                details.append(value.details)
            }
            guard let final = last else { throw AIError.invalid }
            texture = final.texture
            output = final.output
            try check()
            if remove, try !LocalResult.corrected(input.raw,texture) {
                guard !frame.persistent.contains(255),var params = input.raw["params"] as? Object else {
                    throw LocalFailure.error("UNSUPPORTED")
                }
                var request = input.raw
                params.removeValue(forKey:"textureMode")
                request["params"] = params
                product = try LocalResult.make(base:base,output:output,request:request)
            } else {
                if remove { try requireWritable() }
                if base.pixels.rgba == output.pixels.rgba {
                    var d = final.details; d["reason"] = "noContext"
                    try fail("NO_CONTEXT",d)
                }
                product = try LocalResult.makeV2(frame:frame,final:final,plan:body)
            }
        } else {
            output = try LocalRaster.run(base:base,request:input.raw,predict:input.model == nil ? nil : predict,check:check)
            product = try LocalResult.make(base:base,output:output,request:input.raw)
        }
        try check()
        if let client {
            guard calls == expected else { throw LocalFailure.error("MODEL_INVALID") }
            try client.finish()
        }
        var left = base
        if anchor.index != b.index {
            guard let r = input.pro["localResult"] as? Object else { throw AIError.stale }
            let previous = try projects.localPixels(id:b.photo,reference:r)
            guard previous.width == output.pixels.width,previous.height == output.pixels.height else { throw AIError.stale }
            if previous.rgba == output.pixels.rgba, var d = details.last {
                d["reason"] = "noContext"
                try fail("NO_CONTEXT",d)
            }
            left = LocalBase(pixels:previous,originDigest:base.originDigest,protection:base.protection)
        }
        let next = Plan(id:ticket?.id ?? UUID().uuidString.lowercased(),input:input.redacted,project:project,revision:revision,
                        anchor:anchor,body:body,expires:clock() + .seconds(120))
        let d = Draft(input:input,project:project,revision:revision,product:product,plan:up || remove ? nil:next,base:left,output:output)
        var result = try compare(d,region:nil,check:check)
        result["label"] = product.label
        result["algorithm"] = try LocalResult.algorithm(product.reference)
        result["engine"] = product.reference["engine"] ?? "classic"
        result["baseWidth"] = base.pixels.width; result["baseHeight"] = base.pixels.height
        result["width"] = output.pixels.width; result["height"] = output.pixels.height
        result["selected"] = details.first?["selected"] ?? output.selected
        result["editable"] = details.first?["editable"] ?? 0
        if !up { result["details"] = details }
        if let ticket { result["planId"] = ticket.id; result["plan"] = ticket.body }
        result["texture"] = texture
        let allowed = ["透明边缘使用经典插值","该图的模型增强未产生可见变化，预览像素与 Lanczos 一致"]
        guard output.warnings.allSatisfy({ allowed.contains($0) }) else { throw LocalResult.bad }
        result["warnings"] = output.warnings
        try verify(input,project,revision,base.originDigest)
        try locked {
            guard generation == token else { throw AIError.cancelled }
            guard clock() < deadline else { throw AIError.timeout }
            publish(d)
        }
        return result
    }
    private func compare(_ d:Draft,region:[Int]?,check:LocalCheck) throws -> Object {
        guard let base = d.base, let output = d.output else { throw AIError.stale }
        let images = try LocalRaster.compare(base:base,output:output,region:region,check:check)
        var r = d.input.binding.reply
        r["previewId"] = d.preview
        r["region"] = region
        for key in ["before","after"] {
            guard let url = images[key] as? String, url.hasPrefix("data:image/png;base64,") else { throw LocalResult.bad }
            r[key] = url
        }
        return r
    }
    private func usePreview(_ op:Operation,_ data:Object,_ b:LocalBinding,_ token:UUID) throws -> Object {
        let id = try LocalBinding.uuid(data["previewId"])
        guard Set(data.keys) == LocalBinding.keys.union(op == .localApply ? ["previewId"] : ["previewId","region"])
        else { throw AIError.invalid }
        guard var d = locked({ draft }), d.input.binding == b, d.preview == id, d.receipt == nil else { throw AIError.stale }
        do {
            try checkSource(d,token)
            if op == .localPreview {
                guard let pixels = d.output?.pixels, let region = try? LocalResult.rect(data["region"],width:pixels.width,height:pixels.height,maxEdge:1024)
                else { throw AIError.invalid }
                let result = try compare(d,region:region) { try self.checkDraft(d,token) }
                try checkSource(d,token)
                return result
            }
            if LocalResult.integer(d.product.reference["version"],2...2) != nil { try requireWritable() }
            let receipt = UUID().uuidString.lowercased()
            try locked {
                guard generation == token, draft?.preview == id, clock() < d.expires else { throw AIError.stale }
                d.base = nil; d.output = nil; d.receipt = receipt
                publish(d)
            }
            var r = b.reply
            r["receipt"] = receipt; r["localResult"] = d.product.reference; r["label"] = d.product.label
            return r
        } catch {
            if (error as? AIError)?.code != "INVALID" { locked { clear() } }
            throw error
        }
    }

    private func finish(_ data:Object,_ b:LocalBinding,_ token:UUID) throws -> Object {
        let receipt = try LocalBinding.uuid(data["receipt"])
        guard let flag = data["accept"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(),
              Set(data.keys) == LocalBinding.keys.union(flag.boolValue ? ["receipt","accept","state"] : ["receipt","accept"])
        else { throw AIError.invalid }
        let state = data["state"] as? Object
        guard !flag.boolValue || state != nil else { throw AIError.invalid }
        guard JSONSerialization.isValidJSONObject(data) else { throw AIError.invalid }
        let bytes = try JSONSerialization.data(withJSONObject:data,options:[.sortedKeys,.withoutEscapingSlashes])
        guard bytes.count <= 32*1024*1024 else { throw LocalFailure.error("LIMIT") }
        let fingerprint = LocalResult.sha(bytes)
        if let done = locked({ finished }), done.receipt == receipt {
            guard b == done.binding, fingerprint == done.fingerprint else { throw AIError.stale }
            return done.reply
        }
        guard let d = locked({ draft }), d.input.binding == b, d.receipt == receipt else { throw AIError.stale }
        defer { locked { if draft?.receipt == receipt { clear() } } }
        var next:Refinement?
        var result = b.reply
        result["accepted"] = flag.boolValue
        let currentSession = locked { session }
        if let state {
            try checkSource(d,token)
            if LocalResult.integer(d.product.reference["version"],2...2) != nil { try requireWritable() }
            try locked {
                guard token == generation, draft?.receipt == receipt else { throw AIError.stale }
                committing = true
            }
            let idx = try projects.commitLocal(photoId:b.photo,baseIdx:b.index,expected:d.revision,
                                               product:d.product,state:state,check:{ try self.checkDraft(d,token) })
            result["idx"] = idx
            result["resultDigest"] = d.product.reference["resultDigest"]
            if let plan = d.plan {
                let old = plan.anchor
                let trim = b.index == 299
                if !trim || old.index != 1 {
                    let anchor = LocalAnchor(index:old.index - (trim && old.index > 1 ? 1:0),v:old.v,pro:old.pro)
                    let id = UUID().uuidString.lowercased()
                    next = Refinement(id:id,project:d.project,binding:b,idx:idx,anchor:anchor,body:plan.body,
                                      reference:d.product.reference,expires:clock() + .seconds(120))
                }
            }
        } else { try checkDraft(d,token) }
        locked {
            if currentSession == session {
                clear()
                if let next,token == generation {
                    result["refineId"] = next.id
                    refinement = next
                    arm(next.expires)
                }
                finished = Completed(binding:b,receipt:receipt,fingerprint:fingerprint,reply:result)
            }
        }
        return result
    }

    func perform(_ op:Operation,data:Object,urls:[URL],confirmed:Bool = false,expected:UUID? = nil) -> Object {
        do {
            let token = expected ?? epoch
            if [.localModelImport,.localModelList,.localModelRemove].contains(op) {
                return try manage(op,data,urls,confirmed,token)
            }
            guard urls.isEmpty else { throw AIError.invalid }
            if op == .localCancel { return try cancel(data) }
            let b = try LocalBinding(data)
            let calculate = op == .localPreview && data["previewId"] == nil
            let planned = calculate && (data["planId"] != nil || data["plan"] != nil)
            let refining = op == .localPlan && (data["refineId"] != nil || data["priorPlanId"] != nil)
            if calculate || op == .localPlan { _ = try LocalSchema.canonical(data) }
            let input = try (calculate || op == .localPlan) ? LocalInput(data,planning:planned || op == .localPlan) : nil
            var ticket:Plan?
            if planned {
                guard Set(data.keys) == LocalSchema.base.union(["plan","planId"]),
                      let plan = data["plan"] as? Object,let input else { throw AIError.invalid }
                let id = try LocalBinding.uuid(data["planId"])
                guard let current = locked({ expire();return prepared }),current.id == id,current.input.binding == b,
                      current.input.v == input.v,try LocalSchema.canonical(input.pro) == LocalSchema.canonical(current.input.pro),
                      try LocalSchema.canonical(plan) == LocalSchema.canonical(current.body) else { throw AIError.stale }
                ticket = current
            }
            try locked {
                expire()
                guard generation == token else { throw AIError.cancelled }
                guard !managing,working == nil else { throw LocalFailure.busy }
                if calculate || op == .localPlan {
                    guard !cancelled.contains(b) else { throw AIError.cancelled }
                    if let ticket {
                        guard prepared?.id == ticket.id else { throw AIError.stale }
                        clear()
                    } else {
                        guard draft?.receipt == nil, refining || (draft == nil && prepared == nil) else { throw LocalFailure.busy }
                        guard seen.insert(b.request).inserted else { throw AIError.stale }
                        if !refining { clear() }
                    }
                }
                working = b
            }
            defer { locked { working = nil; committing = false; condition.broadcast() } }
            if let input {
                if op == .localPlan { return try plan(input,token) }
                return try compute(input,token,ticket)
            }
            if op == .localFinish { return try finish(data,b,token) }
            guard op == .localPreview || op == .localApply else { throw AIError.invalid }
            return try usePreview(op,data,b,token)
        } catch let failure as CheckedFailure {
            var result = LocalFailure.response(LocalFailure.error(failure.code),data:data)
            result["details"] = failure.details
            return result
        } catch is LocalStepFailure {
            return LocalFailure.response(LocalFailure.error("ANALYSIS_FAILED"),data:data)
        } catch { return LocalFailure.response(error,data:data) }
    }
}

extension LocalCoordinator {
    func observePreview(_ data:Object) {
        guard let id = data["id"] as? String else { return }
        locked {
            if let b = working ?? draft?.input.binding ?? prepared?.input.binding ?? refinement?.binding, b.photo != id {
                generation = UUID()
                clear()
            }
        }
    }
}

// The page receives counts and bounded, clipped rectangles only. Never forward a Vision object.
private extension LocalFrame {
    func audit(_ details:Object,index:Int,step:Object,before:LocalPixels,output:LocalOutput?,
               failure:String?,check:LocalCheck) throws {
        let invalid = LocalFailure.error("ANALYSIS_FAILED")
        let remove = step["task"] as? String == "remove"
        let scratch = step["task"] as? String == "restore" && (step["params"] as? Object)?["mode"] as? String == "scratch"
        let w = before.width, h = before.height
        guard LocalResult.validSize(w,h),let target = targets[String(index)],let manual = targets["manual"] else { throw invalid }
        let n = w*h
        let planes = [target,manual,automatic,locked,persistent,base.protection]
        guard planes.allSatisfy({ $0.count == n && $0.startIndex == 0 }),before.rgba.count == n*4,
              before.rgba.startIndex == 0 else { throw invalid }
        if let output {
            guard output.mask.count == n,output.mask.startIndex == 0,output.pixels.width == w,output.pixels.height == h,
                  output.pixels.rgba.count == n*4,output.pixels.rgba.startIndex == 0,output.warnings.isEmpty else { throw invalid }
        }
        let keys = ["transparentPixels","semiTransparentBlockedPixels","manualBlockedPixels","lockedPixels","autoFaceBlockedPixels","editable"]
        var counts = Array(repeating:0,count:keys.count),overlap = 0,selected = 0
        let after = output?.pixels.rgba ?? before.rgba
        let mask = output?.mask
        for i in 0..<n {
            if i%65536 == 0 { try check() }
            let j = 4*i, a = before.rgba[j+3]
            guard (target[i] == 0 || target[i] == 255), (manual[i] == 0 || manual[i] == 255),
                  (automatic[i] == 0 || automatic[i] == 255), (locked[i] == 0 || locked[i] == 255),
                  (persistent[i] == 0 || persistent[i] == 255),
                  base.protection[i] == (automatic[i] | locked[i]),persistent[i] <= locked[i],
                  after[j+3] == a else { throw invalid }
            var editable = false
            if target[i] != 0 {
                selected += 1
                if automatic[i] != 0 { overlap += 1 }
                let bucket:Int
                if a == 0 { bucket = 0 }
                else if !remove && a != 255 { bucket = 1 }
                else if manual[i] != 0 { bucket = 2 }
                else if locked[i] != 0 { bucket = 3 }
                else if automatic[i] != 0 { bucket = 4 }
                else { bucket = 5; editable = true }
                counts[bucket] += 1
            }
            if let mask {
                guard mask[i] == (editable ? 255:0),after[j] <= a,after[j+1] <= a,after[j+2] <= a else { throw invalid }
                if !editable && (before.rgba[j] != after[j] || before.rgba[j+1] != after[j+1] || before.rgba[j+2] != after[j+2]) {
                    throw invalid
                }
            }
        }
        let editable = counts[5], partial = editable > 0 && editable < selected
        let reason:String
        if editable == 0 {
            guard failure == "EMPTY_SELECTION" else { throw invalid }
            reason = selected == 0 ? "empty" : overlap == selected ? "autoFaceAll" : overlap > 0 ? "mixedAll" : "otherAll"
        } else if failure == "NO_CONTEXT" { reason = "noContext" }
        else {
            guard failure == nil,output?.selected == selected else { throw invalid }
            reason = partial ? "partial" : "clear"
        }
        var expected:Object = ["step":index,"width":w,"height":h,"selected":selected,"partial":partial,
                               "reason":reason,"autoFaceOverlapPixels":overlap]
        for (k,v) in zip(keys,counts) { expected[k] = v }
        var rows = [Object]()
        guard boxes.allSatisfy({ (try? LocalResult.rect($0,width:w,height:h)) != nil }) else { throw invalid }
        let ordered = Set(boxes).sorted { ($0[1],$0[0],$0[2],$0[3]) < ($1[1],$1[0],$1[2],$1[3]) }
        var total = 0
        for box in ordered {
            var hit = 0
            for y in box[1]..<box[1]+box[3] {
                if y%32 == 0 { try check() }
                for x in box[0]..<box[0]+box[2] where target[y*w+x] != 0 {
                    guard automatic[y*w+x] == 255 else { throw invalid }
                    hit += 1
                }
            }
            if hit == 0 { continue }
            total += hit
            rows.append(["x":box[0],"y":box[1],"w":box[2],"h":box[3],"overlapPixels":hit])
            if rows.count > 32 { break }
        }
        expected["autoFaceBoxes"] = Array(rows.prefix(32))
        expected["boxesTruncated"] = rows.count > 32
        if let advisory = details["advisory"] {
            guard scratch, editable > 0, advisory as? String == "adjacentContact" else { throw invalid }
            expected["advisory"] = "adjacentContact"
        }
        guard (overlap == 0) == rows.isEmpty,(rows.count > 32 || total >= overlap),
              try LocalSchema.canonical(expected) == LocalSchema.canonical(details) else { throw invalid }
    }
}


private extension LocalCoordinator {
    func requireWritable() throws {
        if try projects.localNeedsCopy() { throw LocalFailure.error("COPY_REQUIRED") }
    }

    func previous(_ input:LocalInput,revision:String) throws -> (LocalAnchor,Object?) {
        let data = input.raw, b = input.binding
        let prior = data["priorPlanId"], refine = data["refineId"]
        guard prior != nil || refine != nil else {
            guard data["focusStep"] == nil else { throw AIError.invalid }
            return (input.current,nil)
        }
        guard prior == nil || refine == nil, data["selection"] == nil,data["protection"] == nil,data["featherPx"] == nil else {
            throw AIError.invalid
        }
        let pair = locked { () -> (Plan?,Refinement?) in
            expire()
            return (prepared ?? draft?.plan,refinement)
        }
        func matches(_ old:LocalBinding) -> Bool {
            b.photo == old.photo && b.epoch == old.epoch && b.revision > old.revision && b.request != old.request
        }
        let anchor:LocalAnchor, body:Object
        if let prior {
            let id = try LocalBinding.uuid(prior)
            guard let plan = pair.0,plan.id == id,plan.project == projects.activeIdentity,
                  plan.revision == revision,matches(plan.input.binding),plan.input.binding.index == b.index else { throw AIError.stale }
            anchor = plan.anchor; body = plan.body
        } else {
            let id = try LocalBinding.uuid(refine)
            guard let item = pair.1,item.id == id,item.project == projects.activeIdentity,
                  matches(item.binding),b.index == item.idx,input.v.allSatisfy({ $0 == 0 }),
                  try LocalSchema.canonical(input.pro) == LocalSchema.canonical(["localResult":item.reference]) else { throw AIError.stale }
            anchor = item.anchor; body = item.body
        }
        try locked {
            expire()
            guard (prior != nil && (prepared ?? draft?.plan)?.id == pair.0?.id) ||
                    (refine != nil && refinement?.id == pair.1?.id) else { throw AIError.stale }
            clear()
        }
        guard try anchor.matches(projects.localAnchor(photoId:b.photo,index:anchor.index)) else { throw AIError.stale }
        return (anchor,body)
    }

    func plan(_ input:LocalInput,_ token:UUID) throws -> Object {
        let data = input.raw,b = input.binding,project = projects.activeIdentity
        let allowed = LocalSchema.base.union(["text","candidate","selection","protection","featherPx","priorPlanId","refineId","focusStep"])
        guard Set(data.keys).isSubset(of:allowed),let text = data["text"] as? String,
              !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              text.unicodeScalars.count <= 500,text.utf16.count <= 1000,
              let candidate = data["candidate"] as? Object else { throw AIError.invalid }
        let revision = try projects.localRevision(photoId:b.photo,baseIdx:b.index,v:input.v,pro:input.pro)
        guard let source = photos.projectSource(b.photo)?.sha256 else { throw AIError.stale }
        try verify(input,project,revision,source)
        let (anchor,previous) = try previous(input,revision:revision)
        let oldSteps = previous?["steps"] as? [Object] ?? []
        let oldParams = oldSteps.compactMap { $0["params"] as? Object }
        let scoped = oldParams.first { $0["scope"] as? String == "selection" }
        var context:Object = ["v":anchor.v,"pro":anchor.pro,
            "selection":data["selection"] ?? scoped?["selection"] ?? Object(),
            "protection":data["protection"] ?? oldParams.first?["protection"] ?? Object(),
            "featherPx":data["featherPx"] ?? scoped?["featherPx"] ?? 0]
        try LocalSchema.masks(context)
        context["previous"] = previous
        if let focus = data["focusStep"] {
            guard !oldSteps.isEmpty,let index = LocalResult.integer(focus,1...oldSteps.count),
                  oldSteps[index-1]["task"] as? String != "adjust" ||
                    (oldSteps[index-1]["controls"] as? [Object])?.count == 1 else { throw AIError.invalid }
            context["focusStep"] = index
        }
        guard epoch == token else { throw AIError.cancelled }
        let targets = try photos.localTargets(id:b.photo,v:anchor.v,pro:anchor.pro)
        guard Set(targets.keys) == ["faces","persons","background"],
              let faces = targets["faces"] as? [String],faces.count <= 32,Set(faces).count == faces.count,
              faces.allSatisfy(LocalSchema.label),let persons = targets["persons"] as? [String],
              Set(persons).count == persons.count,Set(persons).isSubset(of:Set(faces)),let background = LocalResult.boolean(targets["background"]) else {
            throw LocalFailure.error("ANALYSIS_FAILED")
        }
        context.merge(targets) { first,_ in first }
        let result = try AIPlanner.localPlan(text:text,candidate:candidate,context:context)
        guard epoch == token else { throw AIError.cancelled }
        var reply = b.reply
        if result["status"] as? String != "ready" {
            let reasons = ["missingSelection","missingTarget","missingScope","missingContext","ambiguous","incomplete",
                           "mismatch","forbidden","modelUnavailable","unsupported","noChange"]
            guard let status = result["status"] as? String,["clarify","conflict","unsupported","empty"].contains(status),
                  let reason = result["reason"] as? String,reasons.contains(reason),
                  let message = result["message"] as? String,!message.isEmpty,message.utf8.count <= 1024,
                  !message.contains("/"),!message.contains("\\"),(result["steps"] as? [Any])?.isEmpty == true,
                  Set(result.keys) == ["status","steps","reason","message"] else { throw AIError.invalid }
            reply.merge(result) { old,_ in old }
            return reply
        }
        guard Set(result.keys) == ["status","plan"],let body = result["plan"] as? Object,
              !candidate.isEmpty,try LocalSchema.canonical(body) == LocalSchema.canonical(candidate) else {
            return b.reply.merging(["status":"conflict","steps":[Object](),"reason":"mismatch","message":"计划与原句不一致，请重新核对。"]) { old,_ in old }
        }
        let steps = try LocalSchema.validated(body)
        if let previous {
            guard try LocalSchema.isRefinement(of:previous,by:body,focus:context["focusStep"] as? Int) else {
                return b.reply.merging(["status":"conflict","steps":[Object](),"reason":"mismatch","message":"微调须保留原计划的其他步骤与保护项。"]) { old,_ in old }
            }
        }
        var selected = false,hasPixels = false
        for step in steps {
            if let p = step["params"] as? Object {
                let useSelection = p["scope"] as? String == "selection"
                selected = selected || useSelection
                hasPixels = true
                guard let m = p["protection"] as? Object,let t = p["selection"] as? Object,
                      let protection = context["protection"] as? Object,let selection = context["selection"] as? Object,
                      try LocalSchema.canonical(m) == LocalSchema.canonical(protection),
                      try !useSelection || (!t.isEmpty && (LocalSchema.canonical(t) == LocalSchema.canonical(selection)) &&
                        LocalResult.integer(p["featherPx"],0...64) == LocalResult.integer(context["featherPx"],0...64)),
                      p["scope"] as? String != "person" || persons.contains(p["targetLabel"] as? String ?? ""),
                      p["scope"] as? String != "background" || background else { throw AIError.invalid }
            } else if let target = step["targetLabel"] as? String, target != "global", !faces.contains(target) {
                throw AIError.stale
            }
        }
        guard selected || ((context["selection"] as? Object)?.isEmpty == true && LocalResult.integer(context["featherPx"],0...0) != nil),
              hasPixels || (context["protection"] as? Object)?.isEmpty == true else { throw AIError.invalid }
        try verify(input,project,revision,source)
        let id = UUID().uuidString.lowercased()
        try locked {
            guard generation == token else { throw AIError.cancelled }
            let item = Plan(id:id,input:input.redacted,project:project,revision:revision,anchor:anchor,body:body,expires:clock() + .seconds(120))
            clear(); prepared = item; arm(item.expires)
        }
        reply["status"] = "ready"; reply["planId"] = id; reply["plan"] = body
        return reply
    }

    func baseline(_ step:Object,anchor:LocalAnchor) throws -> Object {
        guard step["task"] as? String == "adjust" else { return step }
        guard let controls = step["controls"] as? [Object],let kind = step["kind"] as? String,
              let target = step["targetLabel"] as? String else { throw AIError.invalid }
        let slots = ["brightness":0,"temperature":1,"saturation":2,"contrast":5,"highlights":6,"shadows":7,"exposure":9]
        let people = (anchor.pro["portrait"] as? Object)?["people"] as? Object
        let person = people?[target] as? Object
        let part = person?[kind == "portrait-skin" ? "skin":"reshape"] as? Object
        var item = step
        item["baseline"] = try controls.map { control -> Object in
            guard let key = control["key"] as? String else { throw AIError.invalid }
            let value:Any
            switch kind {
            case "global-color":
                guard anchor.pro["colorRecipe"] == nil else { throw LocalFailure.error("UNSUPPORTED") }
                value = slots[key].map { anchor.v[$0] } ?? anchor.pro[key] ?? 0
            case "adjust-face":
                let layers = anchor.pro["retouchLayers"] as? [Object] ?? []
                guard !layers.contains(where:{ $0["kind"] as? String == "adjust" &&
                    ($0["mask"] as? Object)?["source"] as? String == "face:" + target }) else { throw LocalFailure.error("UNSUPPORTED") }
                value = 0
            default:
                guard person?["enabled"] as? Bool != false, key != "eyeSize" || part?["linkLR"] as? Bool != false else { throw LocalFailure.error("UNSUPPORTED") }
                value = part?[key] ?? 0
            }
            guard let number = LocalResult.integer(value,-100...100) else { throw LocalFailure.error("UNSUPPORTED") }
            return ["key":key,"value":number]
        }
        return item
    }
}

