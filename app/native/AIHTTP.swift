import Foundation

struct AIEndpoint {
    let baseURL: String
    let local: Bool
    static func parse(_ baseURL: String, kind: String) throws -> AIEndpoint {
        let bad = AIError("INVALID","请检查服务根地址，仅本机可用 HTTP，地址不能带凭据、参数或操作名。")
        guard ["openai","anthropic","ollama","agnesImage","openaiImage","geminiImage"].contains(kind), baseURL.utf8.count <= 512,
              baseURL.utf8.allSatisfy({ (33...126).contains($0) }),
              !baseURL.contains(where: { "@?#%\\".contains($0) }),
              let mark = baseURL.range(of: "://"), let parts = URLComponents(string:baseURL) else { throw bad }
        let scheme = baseURL[..<mark.lowerBound].lowercased()
        let rest = baseURL[mark.upperBound...].split(separator:"/",omittingEmptySubsequences:false)
        guard let authority = rest.first, !authority.isEmpty, ["http","https"].contains(scheme),
              parts.scheme?.lowercased() == scheme, parts.user == nil, parts.password == nil,
              parts.url != nil else { throw bad }
        let auth = authority.lowercased()
        let name = auth.hasPrefix("[::1]") ? "[::1]" : String(auth.prefix { $0 != ":" })
        guard !name.isEmpty, name.utf8.count <= 253, parts.host?.lowercased() == name else { throw bad }
        let portText = String(auth.dropFirst(name.count))
        var port = ""
        if !portText.isEmpty {
            guard portText.first == ":", let number = Int(portText.dropFirst()),
                  (1...65535).contains(number), portText == ":\(number)", parts.port == number else { throw bad }
            if number != (scheme == "https" ? 443 : 80) { port = portText }
        }
        let local = ["127.0.0.1","localhost","[::1]"].contains(name)
        guard local || (scheme == "https" && kind != "ollama") else { throw bad }
        if !local {
            let labels = name.components(separatedBy:".")
            guard labels.allSatisfy({ !$0.isEmpty && $0.count <= 63 && !$0.hasPrefix("-") && !$0.hasSuffix("-")
                && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else { throw bad }
            // Reject inet_aton shorthand, octal and hexadecimal aliases even under HTTPS.
            if labels.allSatisfy({ $0.allSatisfy(\.isNumber) || $0.hasPrefix("0x") }) {
                guard labels.count == 4, labels.allSatisfy({ UInt8($0).map(String.init) == $0 }),
                      labels[0] != "127", labels[0] != "0" else { throw bad }
            }
        }
        var path = rest.dropFirst().map(String.init)
        if path.last == "" { path.removeLast() }
        guard path.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && !$0.contains("..") &&
            $0.allSatisfy { $0.isLetter || $0.isNumber || "-_~.".contains($0) } }) else { throw bad }
        let prefix = path.map { "/" + $0 }.joined()
        let low = prefix.lowercased()
        guard !["/chat/completions","/messages","/api/chat","/api/tags","/models","/responses","/images/generations","/images/edits"].contains(where:low.hasSuffix),
              low.range(of:#"/(users|home|private|volumes|var|tmp|etc|root|applications|library|desktop|documents|pictures|downloads|token|secret|password|api[-_]?key)(/|$)|/(sk-|ghp_|bearer|eyj)|\.(jpg|jpeg|heic|png|psd|tiff?|dng|raw|webp|cr[23]|nef|arw)(/|$)"#,options:.regularExpression) == nil,
              parts.percentEncodedPath == rest.dropFirst().map({"/"+$0}).joined() else { throw bad }
        return AIEndpoint(baseURL:scheme+"://"+name+port+prefix,local:local)
    }

    func imageURL(_ profile: AIProfile) throws -> URL {
        let parsed = try Self.parse(profile.baseURL, kind:profile.kind)
        guard parsed.baseURL == baseURL, parsed.local == local,
              var parts = URLComponents(string:baseURL),
              profile.model.range(of:#"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#,options:.regularExpression) != nil,
              !profile.model.contains("..") else { throw AIError.invalid }
        if parts.host == "localhost" { parts.host = "127.0.0.1" }
        switch profile.kind {
        case "agnesImage" where profile.model == "agnes-image-2.5-flash": parts.path += "/images/generations"
        case "openaiImage": parts.path += "/images/edits"
        case "geminiImage": parts.path += "/models/\(profile.model):generateContent"
        default: throw AIError.invalid
        }
        guard let url = parts.url else { throw AIError.invalid }
        return url
    }

    func imageRequest(_ profile: AIProfile, key: String?, body: AIGenBody) throws -> URLRequest {
        var r = URLRequest(url:try imageURL(profile))
        guard body.data.count <= AIHTTP.maxImageBody else { throw AIError("TOO_LARGE","发送内容超过限制。") }
        let multipart = body.contentType.range(of:#"\Amultipart/form-data; boundary=[A-Za-z0-9._-]{1,70}\z"#,
                                               options:.regularExpression) != nil
        guard !body.data.isEmpty, profile.kind == "openaiImage" ? multipart : body.contentType == "application/json"
        else { throw AIError.invalid }
        r.httpMethod = "POST"
        r.httpBody = body.data
        r.httpShouldHandleCookies = false
        r.setValue(body.contentType,forHTTPHeaderField:"Content-Type")
        if let key {
            guard (1...4096).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw AIError("KEYCHAIN","密钥无效，请重新设置。")
            }
            if profile.kind == "geminiImage" { r.setValue(key,forHTTPHeaderField:"x-goog-api-key") }
            else { r.setValue("Bearer "+key,forHTTPHeaderField:"Authorization") }
        } else if !local || profile.hasSecret { throw AIError("NO_KEY","请先设置密钥。") }
        return r
    }

    func request(_ profile: AIProfile, key: String?, prompt: (system:String,user:String)) throws -> URLRequest {
        var url = URLComponents(string:baseURL)!
        if url.host == "localhost" { url.host = "127.0.0.1" }
        var body:Object = ["model":profile.model,"stream":false]
        var messages = [["role":"user","content":prompt.user]]
        switch profile.kind {
        case "anthropic":
            url.path += url.path.hasSuffix("/v1") ? "/messages" : "/v1/messages"
            body["system"] = prompt.system
            body["max_tokens"] = 2048
        case "openai","ollama":
            url.path += profile.kind == "openai" ? "/chat/completions" : "/api/chat"
            messages.insert(["role":"system","content":prompt.system],at:0)
        default: throw AIError.invalid
        }
        body["messages"] = messages
        guard let dest = url.url else { throw AIError.invalid }
        var r = URLRequest(url:dest)
        r.httpMethod = "POST"
        r.httpBody = try JSONSerialization.data(withJSONObject:body)
        r.setValue("application/json",forHTTPHeaderField:"Content-Type")
        if profile.kind == "anthropic" { r.setValue("2023-06-01",forHTTPHeaderField:"anthropic-version") }
        if let key {
            guard !key.isEmpty, key.utf8.count <= 4096, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
                throw AIError("KEYCHAIN","密钥无效，请重新设置。")
            }
            if profile.kind == "anthropic" { r.setValue(key,forHTTPHeaderField:"x-api-key") }
            if profile.kind == "openai" { r.setValue("Bearer "+key,forHTTPHeaderField:"Authorization") }
        }
        return r
    }
}

// One session and one serial delegate per attempt. Only read the delegate's buffer after completion.
final class AIHTTP: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let done = DispatchSemaphore(value:0)
    private var rejection: AIError?
    private var bytes = Data()
    static let maxImageBody = 16 * 1024 * 1024
    private var limit = 262144
    private var deadline:DispatchTime?
    static func imageClient() -> AIHTTP {
        let client = AIHTTP()
        client.limit = 18 * 1024 * 1024
        return client
    }
    private var task: URLSessionDataTask?
    private var session: URLSession?
    private static let redirect = AIError("REDIRECT","服务要求跳转，已阻止。请检查服务地址。")
    private static let large = AIError("TOO_LARGE","服务响应超过大小限制。")
    private static let tls = AIError("TLS","无法建立可信安全连接。")
    private static let network = AIError("NETWORK","无法连接服务，请检查地址与网络。")

    func start(_ request:URLRequest, seconds:Double) {
        guard task == nil, deadline == nil else { return }
        let image = limit > 262144
        let seconds = image ? min(90,seconds) : seconds
        deadline = .now() + seconds
        if image && (request.httpBody?.count ?? Int.max) > Self.maxImageBody {
            rejection = Self.large
            done.signal()
            return
        }
        let c = URLSessionConfiguration.ephemeral
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.urlCache = nil
        c.urlCredentialStorage = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        c.connectionProxyDictionary = ["HTTPEnable":0,"HTTPSEnable":0,"SOCKSEnable":0,
                                       "ProxyAutoConfigEnable":0,"ProxyAutoDiscoveryEnable":0]
        c.timeoutIntervalForRequest = seconds
        c.timeoutIntervalForResource = seconds
        let s = URLSession(configuration:c,delegate:self,delegateQueue:nil)
        let t = s.dataTask(with:request)
        session = s
        task = t
        t.resume()
    }
    func cancel() { task?.cancel() }
    func read(until deadline: DispatchTime) throws -> Data {
        defer { session?.invalidateAndCancel() }
        guard done.wait(timeout:min(deadline,self.deadline ?? deadline)) == .success else {
            cancel()
            throw AIError.timeout
        }
        if let rejection { throw rejection }
        return bytes
    }
    func urlSession(_ session:URLSession, task:URLSessionTask, needNewBodyStream completionHandler:@escaping(InputStream?)->Void) {
        completionHandler(nil)
    }
    func urlSession(_ session:URLSession, task:URLSessionTask, willPerformHTTPRedirection response:HTTPURLResponse,
                    newRequest request:URLRequest, completionHandler:@escaping(URLRequest?)->Void) {
        rejection = Self.redirect
        completionHandler(nil)
    }
    func urlSession(_ session:URLSession, task:URLSessionTask, didReceive challenge:URLAuthenticationChallenge,
                    completionHandler:@escaping(URLSession.AuthChallengeDisposition,URLCredential?)->Void) {
        let trust = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
        completionHandler(trust ? .performDefaultHandling : .rejectProtectionSpace,nil)
    }
    func urlSession(_ session:URLSession, dataTask:URLSessionDataTask, didReceive response:URLResponse,
                    completionHandler:@escaping(URLSession.ResponseDisposition)->Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let declared = (response as? HTTPURLResponse)?.value(forHTTPHeaderField:"Content-Length")
        switch status {
        case 300...399: rejection = Self.redirect
        case _ where response.expectedContentLength > Int64(limit) || (declared.map { Int($0) ?? Int.max } ?? 0) > limit: rejection = Self.large
        case 200...299: break
        case 401: rejection = AIError("AUTH","认证失败，请检查该档案的密钥。")
        case 403: rejection = AIError("FORBIDDEN","服务拒绝访问，请检查账号权限。")
        case 404: rejection = AIError("MODEL","未找到模型或服务接口。")
        case 429: rejection = AIError("RATE_LIMIT","请求过多或额度不足。")
        default: rejection = AIError("HTTP","服务返回异常状态。")
        }
        completionHandler(rejection == nil ? .allow : .cancel)
    }
    func urlSession(_ session:URLSession,dataTask:URLSessionDataTask,didReceive data:Data) {
        guard rejection == nil else { return }
        guard data.count <= limit - bytes.count else { rejection = Self.large; dataTask.cancel(); return }
        bytes.append(data)
    }
    func urlSession(_ session:URLSession,task:URLSessionTask,didCompleteWithError error:Error?) {
        defer { done.signal() }
        guard rejection == nil, let error else { return }
        switch (error as NSError).code {
        case NSURLErrorTimedOut: rejection = AIError.timeout
        case NSURLErrorCancelled: rejection = AIError.cancelled
        case -1206 ... -1200, NSURLErrorAppTransportSecurityRequiresSecureConnection: rejection = Self.tls
        default: rejection = Self.network
        }
    }
}
