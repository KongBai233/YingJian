import Foundation

struct AIError: LocalizedError {
    let code: String
    let message: String
    private var sentInfo:(request:String,ms:Int,saved:Bool)?
    func afterSend(_ request:String, ms:Int, saved:Bool) -> AIError {
        var e = self
        e.sentInfo = (request,ms,saved)
        return e
    }
    init(_ code: String, _ message: String) { self.code = code; self.message = message }
    var errorDescription: String? { message }
    static let invalid = AIError("INVALID","参数无效，请检查后重试。")
    static let timeout = AIError("TIMEOUT","请求超时，请稍后重试。")
    static let cancelled = AIError("CANCELLED","已取消。")
    static let stale = AIError("STALE","请求已失效，请重新发起。")
    static let storage = AIError("STORAGE","无法读写本机 AI 配置，请检查存储位置。")
    static let unsafe = AIError("UNSAFE_PLAN","方案不符合安全要求，已拒绝整份方案。")
    static let offline = AIError("OFFLINE","当前为离线模式，仅使用本地规则。")
    static let denied = AIError("CONSENT_REQUIRED","尚未同意向此云端发送指令。")
    static func payload(_ error:Error) -> Object {
        let e = error as? AIError ?? storage
        var payload:Object = [:]
        if let info = e.sentInfo {
            payload = ["requestId":info.request,"sent":true,"elapsedMs":info.ms,"usageSaved":info.saved]
        }
        payload["ok"] = false
        payload["code"] = e.code
        payload["message"] = e.message + (e.sentInfo == nil ? "" : " 请求已发出，可能产生费用，未自动重发。")
        return payload
    }
}

final class AITransport {
    // Never hold state over disk I/O, credential prompts, transport waits or parsing.
    private let state = NSLock()
    private let settings = NSRecursiveLock()
    private let home:URL
    private let store:AIStore
    private let cli:AICLIRunner
    private var offline = true
    private var generation:UInt64 = 0
    private var grants:[String:[String]] = [:]
    private var used = Set<UUID>()
    private var current:Ticket?
    private let tools = ["claude","codex","gemini"]
    private let ok:Object = ["ok":true]
    private static let ruleSource:Object = ["type":"rules","id":NSNull(),"model":NSNull(),"simulated":false]
    private static let noTokens:Object = ["prompt_tokens":NSNull(),"completion_tokens":NSNull(),"total_tokens":NSNull()]
    private static let retry:Set<String> = ["NO_KEY","CONSENT_REQUIRED","AUTH","FORBIDDEN","RATE_LIMIT","MODEL",
                                             "NETWORK","TIMEOUT","HTTP","BAD_RESPONSE","CLI_MISSING","CLI_UNSUPPORTED","CLI_FAILED"]
    final class Ticket {
        let uuid:UUID
        let start = DispatchTime.now()
        var failure:AIError?
        var stop:(()->Void)?
        let image:Bool
        fileprivate var started = false
        // Assigned and consumed on the model queue only. No pixels stored in the ticket.
        var verifySource:(() throws -> Void)?
        init(_ uuid:UUID, image:Bool = false) { self.uuid = uuid; self.image = image }
    }
    init(directory: URL, cli: AICLIRunner? = nil) {
        home = directory
        store = AIStore(directory:directory)
        self.cli = cli ?? AICLI()
    }
    private func locked<T>(_ f:() throws -> T) rethrows -> T {
        state.lock(); defer { state.unlock() }
        return try f()
    }
    private func config<T>(_ f:() throws -> T) rethrows -> T {
        settings.lock(); defer { settings.unlock() }
        return try f()
    }
    private func fields(_ data:Object, _ names:String...) throws {
        guard Set(data.keys) == Set(names) else { throw AIError.invalid }
    }
    private func bool(_ v:Any?) throws -> Bool {
        guard let n = v as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw AIError.invalid }
        return n.boolValue
    }
    private func id(_ d:Object, _ name:String = "id") throws -> String {
        guard let s = d[name] as? String, s.utf8.count == 36, UUID(uuidString:s) != nil else { throw AIError.invalid }
        return s
    }
    private func binding(_ p:AIProfile) -> [String] {
        [p.id,p.kind,p.name,p.baseURL,p.model,p.hasSecret ? "1":"0"]
    }
    private func view(_ p:AIProfile) throws -> Object {
        let local = tools.contains(p.kind) ? false : try AIEndpoint.parse(p.baseURL,kind:p.kind).local
        return ["id":p.id,"name":p.name,"baseURL":p.baseURL,"model":p.model,"kind":p.kind,"hasSecret":p.hasSecret,
                "capabilities":p.capabilities,
                "local":local,"cloudConsent":!p.imageEditing && locked { !offline && grants[p.id] == binding(p) }]
    }

    // Receive order is fixed before dispatching from the main thread.
    func reserve(_ data:Object) throws -> Ticket {
        let uuid = UUID(uuidString:try id(data,"requestId"))!
        let ticket = Ticket(uuid)
        let stop:(()->Void)? = try locked {
            guard used.insert(uuid).inserted else { throw AIError("CONFLICT","请求编号重复。") }
            guard current?.image != true else { throw Self.busy }
            let old = current
            old?.failure = .stale
            current = ticket
            return old?.stop
        }
        stop?()
        return ticket
    }
    private func invalidate(_ update:()->Void = {}) {
        let stop = locked { () -> (()->Void)? in
            update()
            generation &+= 1
            current?.failure = .stale
            defer { current = nil }
            return current?.stop
        }
        stop?()
    }
    func cancelAll() { invalidate() }
    private func check(_ ticket:Ticket) throws {
        guard current === ticket else { throw ticket.failure ?? AIError.stale }
    }
    private func immediate(_ op:String,_ data:Object) throws -> Object? {
        switch op {
        case "aiSetOffline":
            try fields(data,"offline")
            let flag = try bool(data["offline"])
            invalidate { offline = flag; if flag { grants.removeAll() } }
            return ["ok":true,"offline":flag]
        case "aiCancelRequest":
            try fields(data,"requestId")
            let uuid = UUID(uuidString:try id(data,"requestId"))!
            var cancelled = false
            let stop = locked { () -> (()->Void)? in
                guard let active = current, active.uuid == uuid else { used.insert(uuid); return nil }
                active.failure = .cancelled
                cancelled = true
                current = nil
                return active.stop
            }
            stop?()
            return ["ok":true,"cancelled":cancelled]
        case "aiGrantCloudConsent":
            try fields(data,"id","granted")
            if try !bool(data["granted"]) {
                let key = try id(data)
                invalidate { grants = grants.filter { $0.key.lowercased() != key.lowercased() } }
                guard try !config({ try store.profile(key).imageEditing }) else { throw AIError.invalid }
                return ["ok":true,"granted":false]
            }
        default: break
        }
        return nil
    }
    struct Snapshot {
        let profile: AIProfile
        let epoch: UInt64
    }
    func snapshot(_ op:String, data:Object) throws -> Snapshot {
        try config {
            if op == "aiSaveSecret" { try fields(data,"id") }
            else {
                try fields(data,"id","granted")
                guard op == "aiGrantCloudConsent", try bool(data["granted"]) else { throw AIError.invalid }
            }
            let p = try store.profile(id(data))
            guard ["openai","anthropic"].contains(p.kind) || (op == "aiSaveSecret" && p.imageEditing) else { throw AIError.invalid }
            let endpoint = try AIEndpoint.parse(p.baseURL,kind:p.kind)
            return try locked {
                if op == "aiGrantCloudConsent" {
                    guard !offline else { throw AIError.offline }
                    guard !endpoint.local else { throw AIError.invalid }
                }
                return Snapshot(profile:p,epoch:generation)
            }
        }
    }
    func confirmed(_ op:String,data:Object,snapshot old:Snapshot,secret:String?) throws -> Object {
        try config {
            let fresh = try snapshot(op,data:data)
            guard binding(fresh.profile) == binding(old.profile), fresh.epoch == old.epoch else { throw AIError.stale }
            if op == "aiGrantCloudConsent" { return try grant(fresh) }
            return try perform(op,data:data,secret:secret)
        }
    }
    private func grant(_ snapshot:Snapshot) throws -> Object {
        try locked {
            guard !offline, generation == snapshot.epoch else { throw AIError.stale }
            grants[snapshot.profile.id] = binding(snapshot.profile)
        }
        return ["ok":true,"granted":true]
    }
    func perform(_ op:String, data:Object, urls:[URL] = [], secret:String? = nil, approved:Bool = false) throws -> Object {
        guard (op == "aiLocateCLI" || urls.isEmpty), (op == "aiSaveSecret" || secret == nil),
              (op == "aiGrantCloudConsent" || !approved) else { throw AIError.invalid }
        if let response = try immediate(op,data) { return response }
        if op == "aiPlanCommand" || op == "aiTestConnection" {
            return try execute(op,data:data,ticket:reserve(data))
        }
        return try config {
            try Stage4Data.validate(home,create:true)
            switch op {
            case "aiGetConfig":
                try fields(data)
                let profiles = try store.profiles().map(view)
                let r = try store.routing()
                let route:Object = ["primary":(r.primary as Any?) ?? NSNull(),"backups":r.backups,
                                    "fallbackLocal":r.fallbackLocal,"timeoutMs":r.timeoutMs]
                return ["ok":true,"offline":locked { offline },"profiles":profiles,"routing":route,
                        "imageRouting":try store.imageRouting(),"futureTasks":[String]()]
            case "aiGetUsage":
                try fields(data)
                return ["ok":true,"rows":try store.usage()]
            case "aiSaveProfile":
                if data["id"] == nil { try fields(data,"name","kind","model","baseURL") }
                else { try fields(data,"id","name","kind","model","baseURL"); _ = try id(data) }
                if let kind = data["kind"] as? String, let model = data["model"] as? String {
                    try validateModel(kind,model)
                }
                cancelAll()
                let p = try store.saveProfile(data)
                invalidate { grants[p.id] = nil }
                return ["ok":true,"profile":try view(p)]
            case "aiDeleteProfile","aiClearSecret","aiSaveSecret":
                try fields(data,"id")
                let p = try store.profile(id(data))
                if op == "aiSaveSecret" {
                    guard let secret, (1...4096).contains(secret.utf8.count),
                          secret.utf8.allSatisfy({ (33...126).contains($0) }) else { throw AIError.invalid }
                }
                invalidate { grants[p.id] = nil }
                if op == "aiDeleteProfile" { try store.deleteProfile(p.id) }
                else if op == "aiClearSecret" { try store.clearSecret(p.id) }
                else if let secret { try store.saveSecret(secret,id:p.id) }
                return ok
            case "aiSetImageRouting":
                try fields(data,"outpaint","generativeRemove","changeClothes","backgroundGen")
                cancelAll()
                try store.setImageRouting(data)
                return ok
            case "aiSetRouting":
                try fields(data,"primary","backups","fallbackLocal","timeoutMs")
                cancelAll()
                try store.setRouting(data)
                return ok
            case "aiGrantCloudConsent":
                guard approved else { throw AIError.denied }
                return try grant(snapshot(op,data:data))
            case "aiDetectCLI":
                try fields(data)
                return ["ok":true,"tools":try tools.map { try cli.detect($0,url:nil) }]
            case "aiLocateCLI":
                try fields(data,"tool")
                guard let tool = data["tool"] as? String, tools.contains(tool), urls.count == 1 else { throw AIError.invalid }
                return ["ok":true,"tool":try cli.detect(tool,url:urls[0])]
            default: throw AIError.invalid
            }
        }
    }
    private func validateModel(_ kind:String,_ model:String) throws {
        let name = model.lowercased()
        guard name.range(of:#"^[a-z0-9][a-z0-9._:/-]{0,127}$"#,options:.regularExpression) != nil,
              !name.contains("//"), !name.contains(".."), !name.contains(":/"),
              !name.hasPrefix("sk-"), !name.contains("-cloud"), !name.contains(":cloud"),
              name.range(of:#"(^|/)(users|home|private|volumes|tmp|var)/|\.(jpeg|jpg|png|psd|heic|dng|tiff?|webp|raw)$"#,options:.regularExpression) == nil else { throw AIError.invalid }
    }


    private func elapsed(_ start:DispatchTime) -> Int {
        Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
    }
    private func authorize(_ p:AIProfile,_ endpoint:AIEndpoint?,_ ticket:Ticket) throws {
        try check(ticket)
        guard !offline else { throw AIError.offline }
        if let endpoint, !endpoint.local, grants[p.id] != binding(p) { throw AIError.denied }
    }
    private func input(_ data:Object,test:Bool) throws -> Object {
        if test {
            try fields(data,"id","requestId")
            _ = try id(data)
            return ["text":"全图亮度设为25","context":["faces":[],"v":[Int](repeating:0,count:10)]]
        }
        try fields(data,"requestId","photoId","baseIdx","projectEpoch","text","context")
        guard let photo = data["photoId"] as? String, (1...128).contains(photo.count),
              photo.range(of:#"[/\\\p{C}]"#,options:.regularExpression) == nil else { throw AIError.invalid }
        for key in ["baseIdx","projectEpoch"] {
            guard let n = data[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  (0...2147483647).contains(n.doubleValue), n.doubleValue.rounded() == n.doubleValue else { throw AIError.invalid }
        }
        guard let text = data["text"] as? String,let context = data["context"] as? Object else { throw AIError.invalid }
        return ["text":text,"context":context]
    }
    private func checkTest(_ plan:Object) throws {
        guard let steps = plan["steps"] as? [Object], steps.count == 1,
              steps[0]["kind"] as? String == "global-color",steps[0]["targetLabel"] as? String == "global",
              let controls = steps[0]["controls"] as? [Object], controls.count == 1,
              controls[0]["key"] as? String == "brightness",controls[0]["value"] as? Int == 25 else {
            throw AIError("MODEL","模型未按测试指令生成正确步骤。")
        }
    }
    func execute(_ op:String,data:Object,ticket:Ticket) throws -> Object {
        guard !ticket.image else { throw AIError.invalid }
        defer { locked { if current === ticket { current = nil } } }
        let test = op == "aiTestConnection"
        let request = try id(data,"requestId")
        let raw = try input(data,test:test)
        guard test || (raw["text"] as? String).map(AIPlanner.localOnly) == false else {
            throw AIError("UNSAFE_INPUT","这条指令只能在本机解析和处理。")
        }
        var attempts:[Object] = []
        var saved = true
        var final:Object = [:]
        func rules() {
            final = ["ok":true,"source":Self.ruleSource,"plan":NSNull()]
        }
        do {
            let disabled = try locked { try check(ticket); return offline }
            if disabled && test { throw AIError.offline }
            let routing = disabled ? nil : try config { try store.routing() }
            let order = test ? [try id(data)] : routing.flatMap { r in r.primary.map { [$0] + r.backups } } ?? []
            if order.isEmpty { rules() }
            else {
                guard let routing, order.count <= 4, Set(order.map { $0.lowercased() }).count == order.count,
                      (500...60000).contains(routing.timeoutMs) else { throw AIError.storage }
                let clean = try AIPlanner.validate(raw)
                let prompt = try AIPlanner.prompt(clean)
                var last = AIError.timeout
                for profileID in order {
                    try locked { try check(ticket) }
                    let start = DispatchTime.now()
                    let deadline = min(start + .milliseconds(routing.timeoutMs), ticket.start + .seconds(90))
                    guard start < deadline else { last = .timeout; break }
                    var sent = false
                    var tokens = Self.noTokens
                    var failure:AIError?
                    do {
                        let p = try config { try store.profile(profileID) }
                        guard !p.imageEditing else { throw AIError.invalid }
                        try validateModel(p.kind,p.model)
                        let isCLI = tools.contains(p.kind)
                        let endpoint = isCLI ? nil : try AIEndpoint.parse(p.baseURL,kind:p.kind)
                        try locked { try authorize(p,endpoint,ticket) }
                        let bytes:Data
                        if let endpoint {
                            var key:String?
                            if p.kind != "ollama" {
                                guard endpoint.local || p.hasSecret else { throw AIError("NO_KEY","请先为该档案设置密钥。") }
                                if p.hasSecret {
                                    key = try config {
                                        try locked { try authorize(p,endpoint,ticket) }
                                        return try store.secret(for:p)
                                    }
                                    guard key != nil else { throw AIError("NO_KEY","请重新设置该档案的密钥。") }
                                }
                            }
                            let req = try endpoint.request(p,key:key,prompt:prompt)
                            let http = AIHTTP()
                            try locked {
                                try authorize(p,endpoint,ticket)
                                let now = DispatchTime.now()
                                guard now < deadline else { throw AIError.timeout }
                                ticket.stop = { http.cancel() }
                                http.start(req,seconds:Double(deadline.uptimeNanoseconds-now.uptimeNanoseconds)/1e9)
                                sent = true
                            }
                            bytes = try http.read(until:deadline)
                        } else {
                            let status = try cli.detect(p.kind,url:nil)
                            switch status["status"] as? String {
                            case "missing": throw AIError("CLI_MISSING","未发现工具，请手动定位或改用兼容接口。")
                            case "invalid": throw AIError("CLI_INVALID","工具位置或文件校验失败。")
                            case "simulated" where cli.simulated: break
                            default: throw AIError("CLI_UNSUPPORTED","未验证安全执行能力，暂不支持此工具推理。")
                            }
                            let payload = try JSONSerialization.data(withJSONObject:["system":prompt.system,"user":prompt.user])
                            let ms = try locked { () -> Int in
                                try authorize(p,nil,ticket)
                                let now = DispatchTime.now()
                                guard now < deadline else { throw AIError.timeout }
                                ticket.stop = { [cli] in cli.cancel(request) }
                                sent = true
                                return max(1,Int((deadline.uptimeNanoseconds-now.uptimeNanoseconds)/1_000_000))
                            }
                            bytes = try cli.run(p.kind,model:p.model,input:payload,timeoutMs:ms,requestId:request)
                            guard bytes.count <= 32768 else { throw AIError("TOO_LARGE","工具输出超限。") }
                        }
                        try locked { try check(ticket); ticket.stop = nil }
                        guard DispatchTime.now() <= deadline else { throw AIError.timeout }
                        tokens = AIPlanner.usage(bytes,kind:p.kind)
                        let text = try AIPlanner.text(bytes,kind:p.kind)
                        let plan = try AIPlanner.plan(text,input:clean)
                        if test { try checkTest(plan) }
                        let source:Object = ["type":isCLI ? "cli" : (endpoint?.local == true ? "local":"cloud"),
                                             "id":p.id,"model":p.model,"simulated":isCLI && cli.simulated]
                        final = ["ok":true,"source":source]
                        if test { final["available"] = true } else { final["plan"] = plan }
                    } catch { failure = error as? AIError ?? .storage }
                    locked {
                        ticket.stop = nil
                        if let stale = ticket.failure { failure = stale }
                    }
                    let ms = elapsed(start), code = failure?.code ?? "OK"
                    attempts.append(["id":profileID,"sent":sent,"code":code,"elapsedMs":ms])
                    if sent {
                        var row:Object = ["id":profileID,"task":test ? "test":"plan","code":code,"elapsedMs":ms]
                        for name in Self.noTokens.keys { row[name] = tokens[name] ?? NSNull() }
                        do { try config { try store.recordUsage(row) } }
                        catch {
                            saved = false
                            if let failure { throw failure }
                            break
                        }
                    }
                    guard let failure else { break }
                    if test || !Self.retry.contains(code) { throw failure }
                    last = failure
                }
                if final.isEmpty {
                    guard !test && routing.fallbackLocal else { throw last }
                    rules()
                }
            }
        } catch { final = AIError.payload(error) }
        locked {
            if let error = ticket.failure { final = AIError.payload(error) }
            if current === ticket { current = nil }
        }
        if !test && final["ok"] as? Bool == true {
            for field in ["photoId","baseIdx","projectEpoch"] { final[field] = data[field] }
        }
        final["requestId"] = request
        final["attempts"] = attempts
        final["elapsedMs"] = elapsed(ticket.start)
        final["usageSaved"] = saved
        return final
    }
}

// Images have no routing loop, retries, text grants or local fallback.
extension AITransport {
    private static let busy = AIError("CONFLICT","请先完成或取消当前请求。")
    var epoch:UInt64 { locked { generation } }
    var imageBusy:Bool { locked { current?.image == true } }

    func reserveImage(_ data:Object) throws -> Ticket {
        let uuid = UUID(uuidString:try id(data,"requestId"))!
        return try locked {
            guard used.insert(uuid).inserted, current == nil else { throw Self.busy }
            guard !offline else { throw AIError.offline }
            let ticket = Ticket(uuid,image:true)
            current = ticket
            return ticket
        }
    }

    func checkImage(_ ticket:Ticket) throws {
        try locked {
            try check(ticket)
            guard ticket.image, !offline else { throw AIError.stale }
        }
    }

    // Only the owner may release a slot. A cancelled worker cannot release its successor.
    @discardableResult func finishImage(_ ticket:Ticket) -> Bool {
        locked {
            guard current === ticket, ticket.image else { return false }
            current = nil
            ticket.stop = nil
            return true
        }
    }

    func imageProfile(_ op:String, data:Object, ticket:Ticket, task:String) throws -> AIProfile {
        try checkImage(ticket)
        guard UUID(uuidString:try id(data,"requestId")) == ticket.uuid else { throw AIError.invalid }
        return try config {
            let profileID:String
            switch op {
            case "aiTestImage":
                try fields(data,"id","requestId")
                profileID = try id(data)
            case "aiGenerateImage":
                try fields(data,"requestId","photoId","baseIdx","projectEpoch","v","pro","confirm8bit","input")
                guard let route = try store.imageRouting()[task] as? String else {
                    throw AIError("NO_ROUTE","请先为此任务选择图像档案。")
                }
                profileID = route
            default: throw AIError.invalid
            }
            let p = try store.profile(profileID)
            guard p.imageEditing else { throw AIError.invalid }
            try validateModel(p.kind,p.model)
            let endpoint = try AIEndpoint.parse(p.baseURL,kind:p.kind)
            _ = try endpoint.imageURL(p)
            guard endpoint.local || p.hasSecret else { throw AIError("NO_KEY","请先为云端档案设置密钥。") }
            try checkImage(ticket)
            return p
        }
    }

    private func manifest(_ frame:AIGenFrame, profile:AIProfile, spec:AIGenSpec, test:Bool,
                          endpoint:AIEndpoint) throws -> Object {
        func item(_ image:AIGenPNG,_ role:String,_ mb:Int) throws -> Object {
            let maxBytes = mb * 1024 * 1024
            guard (1...1024).contains(image.width), (1...1024).contains(image.height),
                  (1...maxBytes).contains(image.data.count) else { throw AIError("TOO_LARGE","发送图像超限。") }
            return ["role":role,"width":image.width,"height":image.height,"bytes":image.data.count,"maxBytes":maxBytes]
        }
        guard frame.photo.width == 1024, frame.photo.height == 1024,
              frame.mask.width == 1024, frame.mask.height == 1024,
              (frame.reference == nil) == (spec.referenceId == nil) else { throw AIError.invalid }
        var images = try [item(frame.photo,test ? "synthetic":"photo",5),
                          item(frame.mask,profile.kind == "openaiImage" ? "alphaMask":"guideMask",1)]
        if let ref = frame.reference { images.append(try item(ref,"reference",5)) }
        let url = try endpoint.imageURL(profile)
        return ["target":url.absoluteString,"name":profile.name,"model":profile.model,
                "task":test ? "imageTest":spec.task,"text":spec.text,"images":images,"maxBodyBytes":AIHTTP.maxImageBody]
    }

    func executeImage(_ op:String, data:Object, ticket:Ticket, frame:AIGenFrame,
                      profile:AIProfile, spec:AIGenSpec,
                      confirm:(Object) throws -> Bool) throws -> (result:AIGenResult, info:Object) {
        try locked {
            try check(ticket)
            guard ticket.image, !ticket.started else { throw Self.busy }
            ticket.started = true
        }
        let test = op == "aiTestImage"
        var preview = false
        defer {
            ticket.verifySource = nil
            if !preview { finishImage(ticket) }
        }
        func recheck() throws {
            try checkImage(ticket)
            try ticket.verifySource?()
            let fresh = try imageProfile(op,data:data,ticket:ticket,task:spec.task)
            guard binding(fresh) == binding(profile) else { throw AIError.stale }
        }
        let endpoint = try AIEndpoint.parse(profile.baseURL,kind:profile.kind)
        try recheck()
        // All frame bytes, manifest fields and spec are immutable local values.
        let list = try manifest(frame,profile:profile,spec:spec,test:test,endpoint:endpoint)
        // Local services receive the same private pixels as cloud services.
        guard try confirm(list) else { throw AIError.cancelled }
        try recheck()
        let key:String? = try config {
            try checkImage(ticket)
            return profile.hasSecret ? try store.secret(for:profile) : nil
        }
        try checkImage(ticket)
        let body = try AIGenCodec.encode(profile:profile,spec:spec,frame:frame)
        let request = try endpoint.imageRequest(profile,key:key,body:body)
        try recheck()
        let client = AIHTTP.imageClient()
        let start = try locked { () -> DispatchTime in
            try check(ticket)
            guard !offline else { throw AIError.offline }
            ticket.stop = { client.cancel() }
            let now = DispatchTime.now()
            client.start(request,seconds:90)
            return now
        }
        var tokens = Self.noTokens
        var result:AIGenResult?
        var failure:AIError?
        do {
            let bytes = try client.read(until:start + .seconds(90))
            try checkImage(ticket)
            tokens = AIGenCodec.usage(bytes,kind:profile.kind)
            let decoded = try AIGenCodec.decode(bytes,kind:profile.kind)
            try checkImage(ticket)
            result = try AIGenImage.compose(frame:frame,image:decoded.image,mime:decoded.mime)
            try recheck()
        } catch { failure = error as? AIError ?? AIError("BAD_RESPONSE","无法使用返回的图像。") }
        locked {
            ticket.stop = nil
            if let stale = ticket.failure { failure = stale }
        }
        let ms = elapsed(start)
        var row:Object = ["id":profile.id,"task":test ? "imageTest":spec.task,
                          "code":failure?.code ?? "OK","elapsedMs":ms]
        for name in Self.noTokens.keys { row[name] = tokens[name] ?? NSNull() }
        var saved = true
        do { try config { try store.recordUsage(row) } } catch { saved = false }
        if let error = locked({ ticket.failure }) ?? failure {
            throw error.afterSend(data["requestId"] as? String ?? ticket.uuid.uuidString,ms:ms,saved:saved)
        }
        guard let result else { throw AIError.stale }
        let source:Object = ["type":endpoint.local ? "localImage":"cloudImage","model":profile.model]
        preview = !test
        return (result,["source":source,"elapsedMs":ms,"usageSaved":saved])
    }
}
