import Darwin
import Foundation
import Security

private enum WorkerIdentity {
    static let hostID = "local.yingjian.editor.stage8b3"
    static let sandboxKey = "com.apple.security.app-sandbox"

    static func enclosingHost() -> URL? {
        let bundle = Bundle.main
        let worker = bundle.bundleURL.standardizedFileURL.resolvingSymlinksInPath()
        guard bundle.bundleIdentifier == YJWire.service,
              worker.lastPathComponent == "YJInference.xpc",
              worker.deletingLastPathComponent().lastPathComponent == "XPCServices",
              worker.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == "Contents"
        else { return nil }
        let host = worker.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        guard host.pathExtension == "app",
              bundle.executableURL?.resolvingSymlinksInPath() == worker.appendingPathComponent("Contents/MacOS/YJInference"),
              let own = signature(at: worker),
              let identity = requirement(id: YJWire.service, info: own),
              let ownRequirement = parse(identity),
              let entitlements = own[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              entitlements.count == 1,
              let sandbox = entitlements[sandboxKey] as? NSNumber,
              CFGetTypeID(sandbox) == CFBooleanGetTypeID(), sandbox.boolValue,
              let task = SecTaskCreateFromSelf(nil),
              let liveSandbox = SecTaskCopyValueForEntitlement(task, sandboxKey as CFString, nil),
              CFGetTypeID(liveSandbox) == CFBooleanGetTypeID(),
              (liveSandbox as? NSNumber)?.boolValue == true
        else { return nil }

        var running: SecCode?
        guard SecCodeCopySelf([], &running) == errSecSuccess, let running,
              SecCodeCheckValidity(running, [], ownRequirement) == errSecSuccess
        else { return nil }
        return host
    }

    static func hostRequirement(for connection: NSXPCConnection, enclosing host: URL) -> String? {
        // The process identifier is provided by the incoming XPC connection.
        // Dynamic-code mode gets the kernel-backed code identity without opening
        // the enclosing host bundle, which the worker sandbox prevents.
        let pid = connection.processIdentifier
        var executable = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &executable, UInt32(executable.count))
        guard length > 0,
              String(cString: executable) == host.appendingPathComponent("Contents/MacOS/YingJian").path
        else { return nil }

        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid),
                          kSecGuestAttributeDynamicCode as String: NSNumber(value: true)] as CFDictionary
        var peer: SecCode?
        var peerCode: SecStaticCode?
        var path: CFURL?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              SecCodeCopyStaticCode(peer, [], &peerCode) == errSecSuccess, let peerCode,
              SecCodeCopyPath(peerCode, [], &path) == errSecSuccess, let path,
              (path as URL).standardizedFileURL.path == host.path,
              let info = information(about: peerCode),
              let identity = requirement(id: hostID, info: info),
              let expected = parse(identity),
              SecCodeCheckValidity(peer, [], expected) == errSecSuccess
        else { return nil }
        return identity
    }

    private static func parse(_ text: String) -> SecRequirement? {
        var result: SecRequirement?
        return SecRequirementCreateWithString(text as CFString, [], &result) == errSecSuccess ? result : nil
    }

    private static func signature(at url: URL) -> [String: Any]? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: UInt32(kSecCSStrictValidate)), nil) == errSecSuccess
        else { return nil }
        return information(about: code)
    }

    private static func information(about code: SecStaticCode) -> [String: Any]? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)),
                                            &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    private static func requirement(id: String, info: [String: Any]) -> String? {
        guard info[kSecCodeInfoIdentifier as String] as? String == id,
              let hash = info[kSecCodeInfoUnique as String] as? Data, hash.count == 20
        else { return nil }
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return "identifier \"\(id)\" and cdhash H\"\(hex)\""
    }
}

private final class Listener: NSObject, NSXPCListenerDelegate {
    private let enclosingHost: URL
    private let lock = NSLock()
    private var generation = UUID()
    private var active: InferenceService?
    private var idle: DispatchSourceTimer?

    init(enclosingHost: URL) {
        self.enclosingHost = enclosingHost
        super.init()
        armIdle()
    }

    private func armIdle() {
        let token = generation
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(30))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            if self.generation == token && self.active == nil { _exit(EXIT_SUCCESS) }
        }
        idle = timer
        timer.activate()
    }

    private func retire(_ token: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard generation == token, active != nil else { return }
        active = nil
        armIdle()
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active == nil else { return false }
        guard connection.effectiveUserIdentifier == geteuid(), connection.processIdentifier > 0,
              let requirement = WorkerIdentity.hostRequirement(for: connection, enclosing: enclosingHost)
        else { _exit(EXIT_FAILURE) }
        idle?.cancel()
        idle = nil
        let token = UUID()
        generation = token
        let service = InferenceService(connection: connection) { [weak self] in self?.retire(token) }
        active = service
        // This API authenticates each incoming message using the connection's actual peer.
        // Service listeners cannot use setConnectionCodeSigningRequirement on the listener.
        connection.setCodeSigningRequirement(requirement)
        connection.exportedInterface = NSXPCInterface(with: YJInferenceProtocol.self)
        connection.exportedObject = service
        connection.interruptionHandler = { [weak service] in service?.disconnected() }
        connection.invalidationHandler = { [weak service] in service?.disconnected() }
        connection.activate()
        return true
    }
}

guard let host = WorkerIdentity.enclosingHost() else { _exit(EXIT_FAILURE) }
private let delegate = Listener(enclosingHost: host)
let listener = NSXPCListener.service()
listener.delegate = delegate
withExtendedLifetime(delegate) { listener.resume() }
_exit(EXIT_FAILURE)
