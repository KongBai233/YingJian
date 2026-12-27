import CryptoKit
import Foundation

enum TrustedModels {
    enum Invalid: Error { case model, archive }

    struct File: Decodable {
        let path: String
        let bytes: Int
        let sha256: String
    }

    struct Specification: Decodable {
        struct Contract: Decodable {
            let inputName: String
            let inputShape: [Int]
            let outputName: String
            let outputShape: [Int]
        }

        let package: String
        let contract: Contract
        let files: [File]

        var inputBytes: Int { contract.inputShape.reduce(4, *) }
        var outputBytes: Int { contract.outputShape.reduce(4, *) }
    }

    static let ids = ["migan-512-fp16", "espcn-3x-fp16"]
    static let loadDeadlineSeconds = 60
    static let tileDeadlineSeconds = 30
    static let jobDeadlineSeconds = 300

    private struct Entry {
        let text: String
        let manifestBytes: Int
        let manifestSHA256: String
        let archiveBytes: Int
        let memoryLimitBytes: UInt64
    }

    private static func entry(id: String) throws -> Entry {
        switch id {
        case ids[0]:
            return Entry(text: miganManifest, manifestBytes: 1707,
                         manifestSHA256: "f795029ff9b9f397ce08e521180fbb561077dac7fd8e05f3037166095899d7d3",
                         archiveBytes: 14_164_143, memoryLimitBytes: 512 * 1024 * 1024)
        case ids[1]:
            return Entry(text: espcnManifest, manifestBytes: 1739,
                         manifestSHA256: "1a35afd9cdd7cb6ae6b579c4abc40d3c69ce25e48963135d78392030cc1e4735",
                         archiveBytes: 143_964, memoryLimitBytes: 256 * 1024 * 1024)
        default:
            throw Invalid.model
        }
    }

    static func manifest(id: String) throws -> Data {
        let item = try entry(id: id)
        let data = Data((item.text + "\n").utf8)
        guard data.count == item.manifestBytes, digest(data) == item.manifestSHA256 else {
            throw Invalid.model
        }
        return data
    }

    static func specification(id: String) throws -> Specification {
        try JSONDecoder().decode(Specification.self, from: manifest(id: id))
    }

    static func archiveBytes(id: String) throws -> Int {
        try entry(id: id).archiveBytes
    }

    static func memoryLimitBytes(id: String) throws -> UInt64 {
        try entry(id: id).memoryLimitBytes
    }

    static func validate(archive: Data, id: String) throws -> [String: Data] {
        let item = try entry(id: id)
        guard archive.count == item.archiveBytes else { throw Invalid.archive }
        let start = archive.startIndex
        let declared = archive.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
        let fileStart = 4 + item.manifestBytes
        let trusted = try manifest(id: id)
        // Exact bytes reject duplicates and re-encoded JSON before any decoding.
        guard declared == item.manifestBytes,
              archive[(start + 4)..<(start + fileStart)].elementsEqual(trusted) else {
            throw Invalid.archive
        }
        let specification = try JSONDecoder().decode(Specification.self, from: trusted)
        var files: [String: Data] = [:]
        var offset = start + fileStart
        for file in specification.files {
            let end = offset + file.bytes
            guard end <= archive.endIndex else { throw Invalid.archive }
            let bytes = archive[offset..<end]
            guard digest(bytes) == file.sha256 else { throw Invalid.archive }
            files[file.path] = Data(bytes)
            offset = end
        }
        guard files.count == 5, offset == archive.endIndex else { throw Invalid.archive }
        return files
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    // Frozen v1 manifests. The final LF is appended by manifest(id:).
    private static let miganManifest = #"""
    {"contract":{"adapter":"masked-rgb-v1","dtype":"float32","inputName":"input","inputShape":[1,4,512,512],"layout":"NCHW","outputName":"output","outputShape":[1,3,512,512],"scale":1},"files":[{"bytes":1083,"path":"licenses/migan-LICENSE","sha256":"674e33456b8d03693b84ab305aa7372d93c91e68b234651b0adad106d518e6eb"},{"bytes":1083,"path":"licenses/migan-LICENSE-WEIGHTS","sha256":"674e33456b8d03693b84ab305aa7372d93c91e68b234651b0adad106d518e6eb"},{"bytes":204705,"path":"migan-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel","sha256":"f5af526e9a1b0e4a16535de4ca03860697aefeeecadb3a90ea8781e1f90c8caa"},{"bytes":13954944,"path":"migan-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin","sha256":"8b696ff75c01c902cf210a0d42355760587179ad43da22a8dee3470e80c06588"},{"bytes":617,"path":"migan-fp16.mlpackage/Manifest.json","sha256":"af1354c092d2f7a530710775bc5c3858dba28045e167d513c53f2dd1d2666615"}],"modelId":"migan-512-fp16","modelVersion":"1.0.0","origin":{"converter":"coremltools-8.3.0","converterSHA256":"a9a30c8949267c362e9ffc4d2ed4ae6c0cd4040b16dc337677bb83aabc338ea4","publisher":"Picsart MI-GAN-512 Places2","revision":"406830d0fa60666da0071c342ad2fbc8f30c5c64","source":{"bytes":28079181,"path":"migan_pipeline_v2.onnx","sha256":"6f1f3530a1a2324b19752018ce756088b07973cda8d7d890034ace5c8a48c40b"}},"package":"migan-fp16.mlpackage","rights":{"codeSpdx":"MIT","commercial":"unresolved","notice":"Co-Mod-GAN / Places2 商用权利链待书面闭合，格纹可能产生伪纹。","use":"research-only","weightsSpdx":"MIT"},"runtime":{"architecture":"arm64","computeUnits":"cpuOnly","format":"coreml-mlprogram","minimumOS":"13.0","precision":"fp16"},"schemaVersion":"YJ-model-1","task":"remove"}
    """#
    private static let espcnManifest = #"""
    {"contract":{"adapter":"y601-lanczos3-v1","dtype":"float32","inputName":"input","inputShape":[1,1,224,224],"layout":"NCHW","outputName":"output","outputShape":[1,1,672,672],"scale":3},"files":[{"bytes":7295,"path":"espcn-fp16.mlpackage/Data/com.apple.CoreML/model.mlmodel","sha256":"96997a454828d74af593de2f09131f66e5e0d5775c9ca761958ba2e21d7590df"},{"bytes":119808,"path":"espcn-fp16.mlpackage/Data/com.apple.CoreML/weights/weight.bin","sha256":"ba6436aac715cf94f9e8e69b5595b040e3d859469fee2a2d8680a64143b60046"},{"bytes":617,"path":"espcn-fp16.mlpackage/Manifest.json","sha256":"df44ad97e3e56fe91973ab53c66b397825ed57ab04a942864481905aa5b61375"},{"bytes":3143,"path":"licenses/espcn-card.md","sha256":"ea3b08e20344d42e97beff92c9e0aa1ebc67a888fd3bb46b98fbff02bf7bbb8d"},{"bytes":11358,"path":"licenses/onnx-model-zoo-LICENSE","sha256":"cfc7749b96f63bd31c3c42b5c471bf756814053e847c10f3eb003417bc523d30"}],"modelId":"espcn-3x-fp16","modelVersion":"1.0.0","origin":{"converter":"coremltools-8.3.0","converterSHA256":"a9a30c8949267c362e9ffc4d2ed4ae6c0cd4040b16dc337677bb83aabc338ea4","publisher":"ONNX Model Zoo ESPCN","revision":"395472c4b6b92f788357237983d83fd913cfe7e3","source":{"bytes":240078,"path":"super-resolution-10.onnx","sha256":"85f36ff88cc504a24af5e0602148bc56a8aa09a58eca8c0da2756f3e8186035e"}},"package":"espcn-fp16.mlpackage","rights":{"codeSpdx":"Apache-2.0","commercial":"unresolved","notice":"BSD300 非商业研究用途条款影响待核查。仅原生 3×，平滑区可能出现细密颗粒。","use":"research-only","weightsSpdx":"Apache-2.0"},"runtime":{"architecture":"arm64","computeUnits":"cpuOnly","format":"coreml-mlprogram","minimumOS":"13.0","precision":"fp16"},"schemaVersion":"YJ-model-1","task":"upscale"}
    """#
}
