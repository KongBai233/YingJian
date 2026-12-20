import Foundation
import CoreGraphics

/// Standard Adobe .cube 3D LUT text import/export and native point-color baking.
struct Cubes {
    let directory: URL
    private static let textLimit = 16 * 1024 * 1024
    private static let pointKeys: Set<String> = ["whites", "blacks", "vibrance", "curves", "hsl", "lut"]

    func importText(_ url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "cube" else {
            throw Failure("请选择 .cube 格式的 3D 色表文件。")
        }
        let data = try Local.read(url, limit: Self.textLimit)
        guard let text = String(data: data, encoding: .utf8), !text.contains("\0") else {
            throw Failure("请选择 UTF-8 编码的 .cube 文本色表。")
        }
        return text
    }

    func exportText(_ text: String, to url: URL) throws -> String {
        guard url.pathExtension.lowercased() == "cube" else {
            throw Failure("导出色表必须使用 .cube 扩展名。")
        }
        guard !text.isEmpty, !text.contains("\0") else {
            throw Failure("色表内容为空或包含非法字符。")
        }
        let data = Data(text.utf8)
        guard data.count <= Self.textLimit else {
            throw Failure("色表文件超过 16 MB 限制。")
        }
        try Self.validateCubeText(text)
        return try Local.publish(data, as: url) { temp in
            guard try Local.read(temp, limit: Self.textLimit) == data else {
                throw Failure("色表写入校验失败。")
            }
        }
    }

    static func validateCubeText(_ text: String) throws {
        var size: Int?
        var count = 0
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false)[0]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let head = parts.first else { continue }
            let upper = head.uppercased()
            if upper == "TITLE" { continue }
            if upper == "LUT_3D_SIZE" {
                guard size == nil, parts.count == 2, let n = Int(parts[1]), (2...65).contains(n) else {
                    throw Failure("色表维度无效，仅支持 2 到 65。")
                }
                size = n
                continue
            }
            if upper == "DOMAIN_MIN" || upper == "DOMAIN_MAX" {
                guard parts.count == 4,
                      parts[1...3].allSatisfy({ Double($0)?.isFinite == true }) else {
                    throw Failure("色表值域声明无效。")
                }
                continue
            }
            if upper == "LUT_1D_SIZE" {
                throw Failure("暂不支持 1D .cube，请使用 3D 色表。")
            }
            guard parts.count == 3,
                  let r = Double(parts[0]), let g = Double(parts[1]), let b = Double(parts[2]),
                  r.isFinite, g.isFinite, b.isFinite,
                  (0.0...1.0).contains(r), (0.0...1.0).contains(g), (0.0...1.0).contains(b)
            else { throw Failure("色表数据行格式或数值范围无效。") }
            count += 1
        }
        guard let n = size, count == n * n * n else {
            throw Failure("色表数据行数与 LUT_3D_SIZE 不一致。")
        }
    }

    static func makeCube(v: Any?, pro: Any?, size: Int) throws -> String {
        guard (2...65).contains(size) else {
            throw Failure("色表维度无效，仅支持 2 到 65。")
        }
        // A LUT maps colors independent of their location. Filter before invoking
        // Pro so portrait, protection, liquify, local layers and cutout are never
        // validated or applied against the synthetic color ramp.
        let filteredPro = (pro as? Object)?.filter { pointKeys.contains($0.key) } ?? [:]
        let width = size
        let height = size * size
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                  bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let ptr = ctx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Failure("无法创建 3D 色表采样画布。") }

        let denom = Double(size - 1)
        var offset = 0
        for b in 0..<size {
            let bv = UInt8((Double(b) * 255.0 / denom).rounded())
            for g in 0..<size {
                let gv = UInt8((Double(g) * 255.0 / denom).rounded())
                for r in 0..<size {
                    ptr[offset] = UInt8((Double(r) * 255.0 / denom).rounded())
                    ptr[offset + 1] = gv
                    ptr[offset + 2] = bv
                    ptr[offset + 3] = 255
                    offset += 4
                }
            }
        }
        guard let ramp = ctx.makeImage() else { throw Failure("无法生成 3D 色表采样图。") }
        let rendered = try Pro.render(ramp, v: v, pro: filteredPro.isEmpty ? nil : filteredPro, jpeg: false)
        guard rendered.width == width, rendered.height == height,
              let outCtx = CGContext(data: nil, width: width, height: height,
                                     bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let outPtr = outCtx.data?.assumingMemoryBound(to: UInt8.self)
        else { throw Failure("无法读取 3D 色表渲染结果。") }
        outCtx.draw(rendered, in: CGRect(x: 0, y: 0, width: width, height: height))

        var lines = [String]()
        lines.reserveCapacity(width * height + 5)
        lines.append("TITLE \"影简导出\"")
        lines.append("LUT_3D_SIZE \(size)")
        lines.append("DOMAIN_MIN 0.0 0.0 0.0")
        lines.append("DOMAIN_MAX 1.0 1.0 1.0")
        let total = width * height
        for i in 0..<total {
            let p = i * 4
            let r = Double(outPtr[p]) / 255.0
            let g = Double(outPtr[p + 1]) / 255.0
            let b = Double(outPtr[p + 2]) / 255.0
            lines.append(String(format: "%.6f %.6f %.6f", r, g, b))
        }
        return lines.joined(separator: "\n") + "\n"
    }
}

/// Page metadata (favorites, recent names). Strict: exactly two string lists.
struct MetaStore {
    let file: URL
    private static let limit = 32 * 1024

    private static func parse(_ data: Data) throws -> Object {
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object,
              Set(object.keys) == ["favorites", "recent"],
              let favorites = object["favorites"] as? [String],
              let recent = object["recent"] as? [String],
              favorites.count <= 100, recent.count <= 40
        else { throw Failure("本机元数据损坏，已保留原文件。") }
        return ["favorites": favorites, "recent": recent]
    }

    func load() throws -> Object {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return ["favorites": [String](), "recent": [String]()]
        }
        let data = try Local.read(file, limit: Self.limit)
        return try Self.parse(data)
    }

    func save(_ object: Object) throws {
        guard Set(object.keys) == ["favorites", "recent"],
              let favorites = object["favorites"] as? [String],
              let recent = object["recent"] as? [String],
              favorites.count <= 100, recent.count <= 40
        else { throw Failure("元数据格式不正确。") }
        let data = try JSONSerialization.data(withJSONObject: ["favorites": favorites, "recent": recent],
                                              options: [.sortedKeys])
        guard data.count <= Self.limit else { throw Failure("本机元数据超过 32 KB。") }
        let parent = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        try Local.check(parent)
        guard try parent.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw Failure("元数据目录不能是符号链接。")
        }
        try data.write(to: file, options: .atomic)
    }
}
