import Foundation
// Wren (shared). Data framing is specified in §4. No app types in worker.
@objc(YJInferenceProtocol) protocol YJInferenceProtocol: NSObjectProtocol {
    @objc(exchange:reply:) func exchange(_ message: Data, reply: @escaping (Data) -> Void)
}
enum YJWire {
    static let service = "local.yingjian.editor.stage8b3.inference"
    // v2 terminal replies certify that the job has drained and released the workspace lock.
    static let version: UInt8 = 2
    static let headerBytes = 32
    static let maxBody = 16 * 1024 * 1024
    enum Op: UInt8 { case load = 1, tile, finish, cancel, ready = 129, output, finished, cancelled, error = 255 }
}

extension YJWire {
    enum Invalid: Error { case frame, tensor }
    private static func valid(_ op: Op, _ model: UInt8, _ seq: UInt32, _ size: Int) -> Bool {
        guard model == 1 || model == 2, size <= maxBody else { return false }
        let jobSequence = seq > 0 && seq < UInt32.max
        switch op {
        case .load: return seq == 0 && size == (model == 1 ? 14_164_143 : 143_964)
        case .ready: return seq == 0 && size == 0
        case .tile: return jobSequence && size == (model == 1 ? 4_194_304 : 200_704)
        case .output: return jobSequence && size == (model == 1 ? 3_145_728 : 1_806_336)
        case .finish, .finished: return jobSequence && size == 0
        case .cancel, .cancelled: return seq == UInt32.max && size == 0
        case .error: return (1...16).contains(size)
        }
    }

    static func frame(_ op: Op, model: UInt8, nonce: Data, sequence: UInt32, body: Data) throws -> Data {
        guard nonce.count == 16, valid(op, model, sequence, body.count) else { throw Invalid.frame }
        var packet = Data([89,74,73,80,version,op.rawValue,model,0])
        packet.reserveCapacity(headerBytes + body.count)
        packet.append(nonce)
        for word in [sequence, UInt32(body.count)] {
            withUnsafeBytes(of: word.bigEndian) { packet.append(contentsOf: $0) }
        }
        packet.append(body)
        return packet
    }

    static func parse(_ bytes: Data) throws -> (op: Op, model: UInt8, nonce: Data, sequence: UInt32, body: Data) {
        guard (headerBytes...headerBytes + maxBody).contains(bytes.count) else { throw Invalid.frame }
        let h = Array(bytes.prefix(headerBytes))
        guard h.prefix(5).elementsEqual([89,74,73,80,version]), let op = Op(rawValue:h[5]),
              h[6] == 1 || h[6] == 2, h[7] == 0 else { throw Invalid.frame }
        func word(_ i: Int) -> UInt32 { h[i..<i+4].reduce(0) { ($0 << 8) | UInt32($1) } }
        guard Int(word(28)) == bytes.count - headerBytes, valid(op, h[6], word(24), Int(word(28))) else { throw Invalid.frame }
        return (op,h[6],Data(h[8..<24]),word(24),Data(bytes.dropFirst(headerBytes)))
    }

    // Both targets are arm64. Read unaligned little-endian Float32, never reinterpret untrusted strides.
    static func checkTensor(_ bytes: Data, model: UInt8, output: Bool) throws {
        guard model == 1 || model == 2,
              bytes.count == (model == 1 ? (output ? 3145728 : 4194304) : (output ? 1806336 : 200704))
        else { throw Invalid.tensor }
        try bytes.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            func value(_ i: Int) -> Float { raw.loadUnaligned(fromByteOffset:4*i, as:Float.self) }
            let n = 512*512
            for i in 0..<bytes.count/4 {
                let x = value(i)
                guard x.isFinite else { throw Invalid.tensor }
                if output {
                    guard abs(x) <= 8 else { throw Invalid.tensor }
                } else if model == 2 {
                    guard (0...1).contains(x) else { throw Invalid.tensor }
                } else if i < n {
                    guard abs(x) == 0.5 else { throw Invalid.tensor }
                } else {
                    guard abs(x) <= 1, value(i%n) > 0 || x.bitPattern == 0 else { throw Invalid.tensor }
                }
            }
        }
    }
}
