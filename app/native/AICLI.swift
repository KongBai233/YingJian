import Foundation
import Security
import Darwin

protocol AICLIRunner {
    var simulated: Bool { get }
    func detect(_ tool: String, url: URL?) throws -> Object
    func run(_ tool: String, model: String, input: Data, timeoutMs: Int, requestId: String) throws -> Data
    func cancel(_ requestId: String)
}

// Production performs only static inspection. No discovered file is ever launched.
final class AICLI: AICLIRunner {
    let simulated = false
    private let lock = NSLock()
    private struct Identity: Equatable {
        let url:URL
        let device:dev_t
        let inode:ino_t
        let size:off_t
        let seconds:Int
        let nanos:Int
        init(_ url:URL,_ st:stat) {
            self.url = url; device = st.st_dev; inode = st.st_ino; size = st.st_size
            seconds = st.st_ctimespec.tv_sec; nanos = st.st_ctimespec.tv_nsec
        }
    }
    private var chosen:[String:Identity] = [:]
    private let invalid = AIError("CLI_INVALID","请选择同名、签名有效且权限安全的本机 arm64 可执行文件，不支持脚本或链接。")
    private func metadata(_ url:URL) throws -> Identity {
        guard url.isFileURL, url.path.hasPrefix("/"), !url.pathComponents.contains(".."),
              !url.pathComponents.contains("."), url.path == url.standardizedFileURL.path else { throw invalid }
        var prefix = ""
        for component in url.pathComponents.dropFirst() {
            prefix += "/" + component
            var st = stat()
            guard lstat(prefix,&st) == 0, st.st_uid == 0 || st.st_uid == geteuid(),
                  st.st_mode & 0o022 == 0 else { throw invalid }
            if prefix == url.path {
                guard st.st_mode & S_IFMT == S_IFREG, st.st_nlink == 1, st.st_mode & 0o6000 == 0,
                      st.st_size >= 32, access(prefix,X_OK) == 0 else { throw invalid }
                try Local.check(url)
                return Identity(url,st)
            }
            guard st.st_mode & S_IFMT == S_IFDIR else { throw invalid }
        }
        throw invalid
    }
    private func verify(_ url:URL) throws -> Identity {
        let before = try metadata(url)
        let fd = open(url.path,O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw invalid }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd,&st) == 0, Identity(url,st) == before else { throw invalid }
        func word(_ position:Int64) throws -> UInt32 {
            var n:UInt32 = 0
            guard position >= 0, position <= before.size-4, pread(fd,&n,4,position) == 4 else { throw invalid }
            return n
        }
        func arm64(_ offset:Int64) throws -> Bool {
            guard offset <= before.size-32 else { return false }
            return try word(offset) == 0xfeedfacf && word(offset+4) == 0x0100000c && word(offset+12) == 2
        }
        let magic = try word(0).bigEndian
        var match = try arm64(0)
        if magic == 0xcafebabe || magic == 0xcafebabf {
            let count = try word(4).bigEndian
            guard (1...32).contains(count) else { throw invalid }
            for index in 0..<count {
                let start:Int64 = 8 + Int64(index) * (magic == 0xcafebabe ? 20:32)
                guard try word(start).bigEndian == 0x0100000c else { continue }
                let high = try word(start+8).bigEndian
                guard magic == 0xcafebabe || high == 0 else { throw invalid }
                let position = magic == 0xcafebabe ? high : try word(start+12).bigEndian
                if try arm64(Int64(position)) { match = true }
            }
        }
        var code:SecStaticCode?
        guard match, SecStaticCodeCreateWithPath(url as CFURL,[],&code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code,SecCSFlags(rawValue:kSecCSCheckAllArchitectures),nil) == errSecSuccess,
              try metadata(url) == before else { throw invalid }
        return before
    }
    func detect(_ tool:String,url:URL?) throws -> Object {
        guard ["claude","codex","gemini"].contains(tool) else { throw AIError.invalid }
        lock.lock(); defer { lock.unlock() }
        func result(_ status:String,_ message:String) -> Object {
            ["tool":tool,"status":status,"found":status != "missing","simulated":false,"message":message]
        }
        let unsupported = result("unsupported","已发现文件，未验证安全执行能力，暂不支持推理。")
        if let url {
            guard url.lastPathComponent == tool, let identity = try? verify(url) else { throw invalid }
            chosen[tool] = identity
            return unsupported
        }
        if let previous = chosen[tool] {
            guard (try? metadata(previous.url)) == previous else { return result("invalid","所选文件已变化，请重新定位。") }
            return unsupported
        }
        let local = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin").path
        var found = false
        for root in ["/opt/homebrew/bin","/usr/local/bin","/usr/bin",local] {
            let file = URL(fileURLWithPath:root,isDirectory:true).appendingPathComponent(tool)
            var st = stat()
            guard lstat(file.path,&st) == 0 else { continue }
            found = true
            if (try? verify(file)) != nil { return unsupported }
        }
        return found ? result("invalid",invalid.message) : result("missing","未发现 \(tool)，请手动定位或使用兼容接口。")
    }
    func run(_ tool:String,model:String,input:Data,timeoutMs:Int,requestId:String) throws -> Data {
        throw AIError("CLI_UNSUPPORTED","尚未验证工具安全执行能力。")
    }
    func cancel(_ requestId:String) {}
}
