import CoreML
import Darwin
import Dispatch
import Foundation

private enum WorkerFailure: String, Error {
    case modelInvalid = "MODEL_INVALID"
    case isolation = "ISOLATION"
    case resource = "RESOURCE"
    case workerExit = "WORKER_EXIT"
    case busy = "BUSY"
    case timeout = "TIMEOUT"
}

// Core ML chooses a system temporary URL. Reserve an app-specific source basename
// so both the returned result and a compiler interrupted before return are reclaimable.
final class InferenceWorkspace {
    private static let prefix = "local.yingjian.editor.stage9b1.inference"
    private let temporary: URL
    private let directory: URL
    private let lock: Int32

    init() throws {
        temporary = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).resolvingSymlinksInPath()
        directory = temporary.appendingPathComponent(Self.prefix + "-job", isDirectory: true)
        let lockURL = temporary.appendingPathComponent(Self.prefix + ".lock")
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw WorkerFailure.isolation }
        var identity = stat()
        guard fstat(fd, &identity) == 0, identity.st_mode & S_IFMT == S_IFREG,
              identity.st_mode & 0o777 == 0o600, identity.st_uid == geteuid(),
              identity.st_nlink == 1 else {
            close(fd)
            throw WorkerFailure.isolation
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure: WorkerFailure = errno == EWOULDBLOCK ? .busy : .isolation
            close(fd)
            throw failure
        }
        lock = fd
        try clean()
    }

    deinit { close(lock) }

    func stage(specification: TrustedModels.Specification, files: [String: Data]) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let package = directory.appendingPathComponent(Self.prefix + "-" + specification.package, isDirectory: true)
        let prefix = specification.package + "/"
        for file in specification.files where file.path.hasPrefix(prefix) {
            guard let bytes = files[file.path] else { throw WorkerFailure.modelInvalid }
            let destination = package.appendingPathComponent(String(file.path.dropFirst(prefix.count)))
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            try bytes.write(to: destination, options: [.withoutOverwriting])
            guard chmod(destination.path, 0o600) == 0 else { throw WorkerFailure.isolation }
        }
        return package
    }

    func contain(compiled: URL) throws -> URL {
        let parent = compiled.deletingLastPathComponent().resolvingSymlinksInPath()
        guard parent.path == temporary.path, Self.isCompilerOutput(compiled.lastPathComponent) else {
            throw WorkerFailure.isolation
        }
        let destination = directory.appendingPathComponent("compiled.mlmodelc", isDirectory: true)
        try FileManager.default.moveItem(at: compiled, to: destination)
        return destination
    }

    func clean() throws {
        let files = FileManager.default
        // Only the fixed job directory and compiler outputs with our reserved
        // basename (with or without Core ML's UUID suffix) belong to this service.
        for name in try files.contentsOfDirectory(atPath: temporary.path)
            where name == directory.lastPathComponent || Self.isCompilerOutput(name) {
            let path = temporary.appendingPathComponent(name)
            var identity = stat()
            guard lstat(path.path, &identity) == 0, identity.st_uid == geteuid(),
                  identity.st_mode & S_IFMT == S_IFDIR else { throw WorkerFailure.isolation }
            try files.removeItem(at: path)
        }
    }

    private static func isCompilerOutput(_ name: String) -> Bool {
        guard name.hasSuffix(".mlmodelc") else { return false }
        for package in ["migan-fp16", "espcn-fp16"] {
            let basename = prefix + "-" + package
            if name == basename + ".mlmodelc" { return true }
            let begin = basename + "_"
            if name.hasPrefix(begin) {
                return UUID(uuidString: String(name.dropFirst(begin.count).dropLast(".mlmodelc".count))) != nil
            }
        }
        return false
    }
}

private final class CoreMLInference {
    private let model: MLModel
    private let spec: TrustedModels.Specification
    private let isRemoval: Bool

    init(id: String, archive: Data, workspace: InferenceWorkspace, check: () throws -> Void) throws {
        spec = try TrustedModels.specification(id: id)
        isRemoval = id == TrustedModels.ids[0]
        let files = try TrustedModels.validate(archive: archive, id: id)
        try check()
        let package = try workspace.stage(specification: spec, files: files)
        try check()
        let compiled = try workspace.contain(compiled: MLModel.compileModel(at: package))
        try check()
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: compiled, configuration: configuration)
        let description = model.modelDescription
        let contract = spec.contract
        guard Self.matches(description.inputDescriptionsByName, name: contract.inputName, shape: contract.inputShape),
              Self.matches(description.outputDescriptionsByName, name: contract.outputName, shape: contract.outputShape)
        else { throw WorkerFailure.modelInvalid }
        try check()
        _ = try predict(selfCheckInput(), check: check)
    }

    private static func matches(_ features: [String: MLFeatureDescription], name: String, shape: [Int]) -> Bool {
        guard features.count == 1, let feature = features[name], feature.type == .multiArray,
              !feature.isOptional, let constraint = feature.multiArrayConstraint,
              constraint.dataType == .float32, constraint.shape.map(\.intValue) == shape
        else { return false }
        let allowed = constraint.shapeConstraint
        switch allowed.type {
        case .enumerated:
            return allowed.enumeratedShapes.map { $0.map(\.intValue) } == [shape]
        case .range:
            let ranges = allowed.sizeRangeForDimension.map(\.rangeValue)
            return ranges.count == shape.count && zip(ranges, shape).allSatisfy {
                $0.0.location == $0.1 && $0.0.length == 1
            }
        default:
            return false
        }
    }

    private func selfCheckInput() -> Data {
        var data = Data(count: spec.inputBytes)
        let count = isRemoval ? spec.inputBytes / 16 : spec.inputBytes / 4
        data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            for index in 0..<count {
                let value: Float = isRemoval ? (index < count / 2 ? 0.5 : -0.5) : 0.25
                buffer.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: index * 4, as: UInt32.self)
            }
        }
        return data
    }

    func predict(_ data: Data, check: () throws -> Void) throws -> Data {
        let contract = spec.contract
        guard data.count == spec.inputBytes else { throw WorkerFailure.modelInvalid }
        let input = try MLMultiArray(shape: contract.inputShape.map(NSNumber.init(value:)), dataType: .float32)
        try input.withUnsafeMutableBytes { buffer, strides in
            let plane = contract.inputShape[2] * contract.inputShape[3]
            try data.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
                try Self.walk(shape: contract.inputShape, strides: strides, capacity: buffer.count / 4) { index, offset in
                    let bits = UInt32(littleEndian: source.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self))
                    let value = Float(bitPattern: bits)
                    if isRemoval && index < plane {
                        guard value == 0.5 || value == -0.5 else { throw WorkerFailure.modelInvalid }
                    } else if isRemoval {
                        let mask = UInt32(littleEndian: source.loadUnaligned(fromByteOffset: (index % plane) * 4,
                                                                            as: UInt32.self))
                        guard value.isFinite, (-1...1).contains(value),
                              mask != Float(-0.5).bitPattern || bits == 0 else { throw WorkerFailure.modelInvalid }
                    } else {
                        guard value.isFinite, (0...1).contains(value) else { throw WorkerFailure.modelInvalid }
                    }
                    buffer.storeBytes(of: value, toByteOffset: offset * 4, as: Float.self)
                }
            }
        }
        try check()
        let features = try MLDictionaryFeatureProvider(dictionary: [contract.inputName: MLFeatureValue(multiArray: input)])
        let prediction = try model.prediction(from: features)
        try check()
        guard prediction.featureNames == [contract.outputName],
              let output = prediction.featureValue(for: contract.outputName)?.multiArrayValue,
              output.dataType == .float32, output.shape.map(\.intValue) == contract.outputShape,
              output.count * 4 == spec.outputBytes else { throw WorkerFailure.modelInvalid }

        var result = Data(count: spec.outputBytes)
        try output.withUnsafeMutableBytes { buffer, strides in
            try result.withUnsafeMutableBytes { (destination: UnsafeMutableRawBufferPointer) in
                try Self.walk(shape: contract.outputShape, strides: strides, capacity: buffer.count / 4) { index, offset in
                    let value = buffer.load(fromByteOffset: offset * 4, as: Float.self)
                    guard value.isFinite, (-8...8).contains(value) else { throw WorkerFailure.modelInvalid }
                    destination.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: index * 4, as: UInt32.self)
                }
            }
        }
        return result
    }

    // The frozen layouts all have batch size one. Use the strides actually supplied
    // with the backing buffer because Core ML may return a padded or reordered view.
    private static func walk(shape: [Int], strides: [Int], capacity: Int,
                             _ visit: (Int, Int) throws -> Void) throws {
        guard strides.count == 4, strides.allSatisfy({ $0 > 0 && $0 <= capacity }),
              (shape[1] - 1) * strides[1] + (shape[2] - 1) * strides[2]
                + (shape[3] - 1) * strides[3] < capacity else { throw WorkerFailure.modelInvalid }
        var index = 0
        for channel in 0..<shape[1] {
            for row in 0..<shape[2] {
                let start = channel * strides[1] + row * strides[2]
                for column in 0..<shape[3] {
                    try visit(index, start + column * strides[3])
                    index += 1
                }
            }
        }
    }
}

final class InferenceService: NSObject, YJInferenceProtocol {
    private struct Frame {
        let op: YJWire.Op
        let model: UInt8
        let nonce: Data
        let sequence: UInt32
        let body: Data

        init(_ data: Data) throws {
            (op, model, nonce, sequence, body) = try YJWire.parse(data)
        }

        func response(_ op: YJWire.Op, body: Data = Data()) -> Data? {
            try? YJWire.frame(op, model: model, nonce: nonce, sequence: sequence, body: body)
        }

        func failure(_ error: WorkerFailure) -> Data? {
            response(.error, body: Data(error.rawValue.utf8))
        }
    }

    private typealias Reply = (Data) -> Void

    private struct Token {
        let model: UInt8
        let nonce: Data
        let id: String
        let memoryLimit: UInt64
        let end: DispatchTime
    }

    private let control = DispatchQueue(label: "local.yingjian.inference.control", qos: .userInitiated)
    private let work = DispatchQueue(label: "local.yingjian.inference.coreml", qos: .userInitiated)
    private weak var connection: NSXPCConnection?
    private let retire: () -> Void
    // Owned by the work queue. No lock or model survives the terminal reply.
    private var workspace: InferenceWorkspace?
    private var inference: CoreMLInference?
    // Owned by the control queue.
    private var job: Token?
    private var tileBytes = 0
    private var next: UInt32 = 1
    private var pending: (Frame, Reply)?
    private var deadline = DispatchTime.distantFuture
    private var done = false
    private var watchdog: DispatchSourceTimer?
    private var pressure: DispatchSourceMemoryPressure?

    private var retired = false

    init(connection: NSXPCConnection, retire: @escaping () -> Void) {
        self.connection = connection
        self.retire = retire
        super.init()
        control.asyncAfter(deadline: .now() + .seconds(TrustedModels.loadDeadlineSeconds)) { [weak self] in
            guard let self, self.job == nil, !self.done else { return }
            self.terminate()
        }
    }

    func exchange(_ message: Data, reply: @escaping (Data) -> Void) {
        guard let connection, NSXPCConnection.current() === connection else {
            disconnected()
            return
        }
        control.sync {
            guard !done else { return }
            guard let frame = try? Frame(message) else {
                terminate()
                return
            }
            handle(frame, reply: reply)
        }
    }

    func disconnected() {
        control.async { [self] in terminate() }
    }

    private func handle(_ frame: Frame, reply: @escaping Reply) {
        if let job {
            guard frame.model == job.model, frame.nonce == job.nonce else { return terminate() }
            if frame.op == .cancel {
                guard frame.sequence == UInt32.max, frame.body.isEmpty else { return terminate() }
                return terminate(afterCleanup: (frame, reply, .cancelled))
            }
            guard DispatchTime.now() < deadline else { return fail(.timeout) }
            guard pending == nil, frame.sequence == next, next != UInt32.max else { return terminate() }
            switch frame.op {
            case .tile:
                guard frame.body.count == tileBytes else { return terminate() }
                deadline = min(job.end, .now() + .seconds(TrustedModels.tileDeadlineSeconds))
                enqueue(frame, reply: reply, job: job, initial: false)
            case .finish:
                guard frame.body.isEmpty else { return terminate() }
                terminate(afterCleanup: (frame, reply, .finished))
            default:
                terminate()
            }
            return
        }

        // Uninstall uses a fresh connection to clear a previous process's cache.
        if frame.op == .cancel {
            guard frame.sequence == UInt32.max, frame.body.isEmpty else { return terminate() }
            return terminate(afterCleanup: (frame, reply, .cancelled))
        }

        guard frame.op == .load, frame.sequence == 0,
              let id = TrustedModels.ids.indices.contains(Int(frame.model) - 1)
                ? TrustedModels.ids[Int(frame.model) - 1] : nil,
              let bytes = try? TrustedModels.archiveBytes(id: id), frame.body.count == bytes,
              let spec = try? TrustedModels.specification(id: id),
              let memoryLimit = try? TrustedModels.memoryLimitBytes(id: id) else { return terminate() }

        let now = DispatchTime.now()
        let token = Token(model: frame.model, nonce: frame.nonce, id: id, memoryLimit: memoryLimit,
                          end: now + .seconds(TrustedModels.jobDeadlineSeconds))
        job = token
        tileBytes = spec.inputBytes
        deadline = now + .seconds(TrustedModels.loadDeadlineSeconds)
        startWatchdog()
        enqueue(frame, reply: reply, job: token, initial: true)
    }

    private func startWatchdog() {
        let timer = DispatchSource.makeTimerSource(queue: control)
        timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.checkLimits() }
        watchdog = timer
        timer.activate()

        let memory = DispatchSource.makeMemoryPressureSource(eventMask: .critical, queue: control)
        memory.setEventHandler { [weak self] in self?.fail(.resource) }
        pressure = memory
        memory.activate()
    }

    private func checkLimits() {
        guard !done, let job else { return }
        if DispatchTime.now() >= deadline {
            fail(.timeout)
        } else if let usage = Self.physicalFootprint(), usage >= job.memoryLimit {
            fail(.resource)
        }
    }

    private static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        let capacity = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(capacity)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard let offset = MemoryLayout<task_vm_info_data_t>.offset(of: \.phys_footprint) else { return nil }
        let required = offset + MemoryLayout.size(ofValue: info.phys_footprint)
        return status == KERN_SUCCESS && Int(count) * MemoryLayout<integer_t>.size >= required
            ? info.phys_footprint : nil
    }

    private func enqueue(_ frame: Frame, reply: @escaping Reply, job: Token, initial: Bool) {
        pending = (frame, reply)
        work.async { [self] in
            let result: Result<Data, Error> = Result {
                try autoreleasepool {
                    func check() throws {
                        try control.sync {
                            guard !done else { throw WorkerFailure.workerExit }
                            guard DispatchTime.now() < deadline else { throw WorkerFailure.timeout }
                            guard let used = Self.physicalFootprint() else { throw WorkerFailure.isolation }
                            guard used < job.memoryLimit else { throw WorkerFailure.resource }
                        }
                    }
                    try check()
                    if initial {
                        let workspace = try InferenceWorkspace()
                        self.workspace = workspace
                        inference = try CoreMLInference(id: job.id, archive: frame.body, workspace: workspace, check: check)
                        return Data()
                    }
                    guard let inference else { throw WorkerFailure.workerExit }
                    return try inference.predict(frame.body, check: check)
                }
            }
            control.async { [self] in
                guard !done, let (_, respond) = pending else { return }
                switch result {
                case .success(let body):
                    checkLimits()
                    guard !done else { return }
                    pending = nil
                    if !initial { next += 1 }
                    deadline = job.end
                    if let data = frame.response(initial ? .ready : .output, body: body) {
                        respond(data)
                    } else {
                        terminate()
                    }
                case .failure(let error):
                    fail(Self.classify(error))
                }
            }
        }
    }

    private static func classify(_ error: Error) -> WorkerFailure {
        if let failure = error as? WorkerFailure { return failure }
        let native = error as NSError
        if (native.domain == NSCocoaErrorDomain && native.code == NSFileWriteOutOfSpaceError)
            || (native.domain == NSPOSIXErrorDomain && [Int(ENOMEM), Int(ENOSPC)].contains(native.code)) {
            return .resource
        }
        return .modelInvalid
    }

    private func fail(_ error: WorkerFailure) {
        guard !done else { return }
        if let (frame, reply) = pending {
            terminate(response: frame.failure(error), reply: reply)
        } else {
            terminate()
        }
    }

    // Stop admitting work immediately. The work queue owns Core ML and cleanup,
    // but an independent deadline still ends this process if Core ML is blocked.
    private func terminate(response: Data? = nil, reply: Reply? = nil,
                           afterCleanup: (Frame, Reply, YJWire.Op)? = nil) {
        guard !done else { return }
        done = true
        watchdog?.cancel()
        pressure?.cancel()
        pending = nil
        if let response, let reply { reply(response) }
        let reusable = job != nil && afterCleanup != nil
        job = nil
        control.asyncAfter(deadline: .now() + .milliseconds(750)) { [weak self] in
            if let self, !self.retired { _exit(EXIT_FAILURE) }
        }
        work.async { [self] in
            let failure: WorkerFailure? = autoreleasepool {
                inference = nil
                defer { workspace = nil }
                do {
                    if let workspace {
                        try workspace.clean()
                    } else if afterCleanup != nil {
                        // Cancel-only sweep, or cancellation before load acquired its lock.
                        _ = try InferenceWorkspace()
                    }
                    return nil
                } catch { return (error as? WorkerFailure) ?? .isolation }
            }
            control.async { [self] in
                let cleaned = failure == nil
                if let (frame, reply, operation) = afterCleanup {
                    if let failure {
                        if let data = frame.failure(failure) { reply(data) }
                    } else if let data = frame.response(operation) {
                        if reusable {
                            retired = true
                            retire()
                            reply(data)
                            return
                        }
                        reply(data)
                    }
                }
                guard let connection else { _exit(cleaned ? EXIT_SUCCESS : EXIT_FAILURE) }
                connection.scheduleSendBarrierBlock { [self] in
                    // Permit the peer to authenticate the outgoing reply while
                    // this process identity is still live.
                    control.asyncAfter(deadline: .now() + .milliseconds(50)) {
                        _exit(cleaned ? EXIT_SUCCESS : EXIT_FAILURE)
                    }
                }
            }
        }
    }
}
