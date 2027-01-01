import Foundation
import ImageIO
import CryptoKit
import UniformTypeIdentifiers
import zlib
import Darwin

// ImageIO can return a partial bitmap with statusComplete. Check the original
// container first, including on re-open for export. No image data is repaired.
enum Container {
    typealias Bytes = UnsafeBufferPointer<UInt8>

    // Return true only for a real, parseable profile. Ignore text, EXIF thumbnails
    // and compressed image bytes that happen to contain a profile signature.
    @discardableResult
    static func check(_ data: Data) throws -> Bool {
        var profile: Data?
        let valid = try data.withUnsafeBytes { raw -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            if b.starts(with: [0xff,0xd8]) { return try jpeg(b, &profile) }
            guard b.starts(with: [137,80,78,71,13,10,26,10]) else { return false }
            return try png(b, &profile)
        }
        guard valid else { throw Failure("图片损坏、不完整或格式不支持，请选择完整的单帧 JPEG 或 PNG。") }
        guard let profile else { return false }
        guard CGColorSpace(iccData:profile as CFData) != nil else { throw badICC }
        return true
    }

    private static let badICC = Failure("图片内嵌的 ICC 颜色配置不完整或无法解析，请重新保存原图。")

    private static func png(_ b: Bytes, _ profile: inout Data?) throws -> Bool {
        func word(_ i: Int) -> Int {
            let hi = Int(b[i]) * 256 + Int(b[i+1])
            let lo = Int(b[i+2]) * 256 + Int(b[i+3])
            return hi * 65536 + lo
        }
        var i = 8, imageBytes = 0, closed = false
        while i + 12 <= b.count {
            let n = word(i), tag = word(i+4)
            guard n <= b.count - i - 12 else { return false }
            let crc = crc32(0, b.baseAddress!.advanced(by:i+4), UInt32(n+4))
            guard Int(crc) == word(i+8+n) else { return false }
            if i == 8 && tag != 0x49484452 { return false }
            switch tag {
            case 0x49484452: // IHDR
                guard i == 8, n == 13 else { return false }
            case 0x69434350: // iCCP: keyword, NUL, method 0, zlib stream
                let first = i+8, end = first+n
                guard profile == nil, imageBytes == 0,
                      let nul = b[first..<min(end,first+80)].firstIndex(of:0),
                      nul > first, nul+2 < end, b[nul+1] == 0 else { throw badICC }
                let stream = b.baseAddress!.advanced(by:nul+2)
                let available = UInt(end-nul-2)
                // Read the ICC size first. Cap expansion at the capacity of JPEG's
                // 255 APP2 segments without reserving that much for every PNG.
                var header = [UInt8](repeating:0,count:4), size: UInt = 4
                guard uncompress(&header,&size,stream,available) == Z_BUF_ERROR, size == 4 else { throw badICC }
                size = header.reduce(UInt(0)) { ($0 << 8) | UInt($1) }
                guard (128...16_777_216).contains(size) else { throw badICC }
                var bytes = Data(count:Int(size)), input = available
                let status = bytes.withUnsafeMutableBytes { raw in
                    uncompress2(raw.bindMemory(to:UInt8.self).baseAddress,&size,stream,&input)
                }
                guard status == Z_OK, input == available, size == bytes.count else { throw badICC }
                profile = bytes
            case 0x49444154: // IDAT
                guard !closed else { return false }
                imageBytes += n
            case 0x49454e44: // IEND
                return n == 0 && imageBytes > 0 && i + 12 == b.count
            case 0x6163544c: return false // acTL (animated PNG)
            default: if imageBytes > 0 { closed = true }
            }
            i += 12 + n
        }
        return false
    }

    private static func jpeg(_ b: Bytes, _ profile: inout Data?) throws -> Bool {
        var chunks = [Int: Range<Int>](), total = 0
        var i = 2, frame = false, scanned = false
        while i < b.count {
            guard b[i] == 0xff else { return false }
            while i < b.count && b[i] == 0xff { i += 1 }
            guard i < b.count else { return false }
            let marker = b[i]
            i += 1
            if marker == 0xd9 { // EOI; allow trailing camera data
                if total > 0 {
                    guard chunks.count == total else { throw badICC }
                    var combined = Data()
                    for n in 1...total {
                        guard let range = chunks[n] else { throw badICC }
                        combined.append(contentsOf:b[range])
                    }
                    profile = combined
                }
                return scanned
            }
            guard marker >= 0xc0, !(0xd0...0xd8).contains(marker), i+2 <= b.count else { return false }
            let length = Int(b[i])*256 + Int(b[i+1])
            guard length >= 2, length <= b.count-i else { return false }
            if (0xc0...0xcf).contains(marker) && ![0xc4,0xc8,0xcc].contains(marker) {
                guard length >= 11, length == 8 + Int(b[i+7])*3 else { return false }
                frame = true
            }
            if marker == 0xe2, b[i+2..<i+length].starts(with:"ICC_PROFILE\0".utf8) {
                guard length > 16 else { throw badICC }
                let index = Int(b[i+14]), count = Int(b[i+15])
                guard index > 0, index <= count, chunks[index] == nil,
                      total == 0 || total == count else { throw badICC }
                total = count
                chunks[index] = i+16..<i+length
            }
            // Skip whole length-prefixed segments, including embedded EXIF thumbnails.
            guard marker == 0xda else { i += length; continue }
            guard frame, length >= 8, length == 6 + Int(b[i+2])*2 else { return false }
            i += length
            var entropy = false
            // A scan ends at an unescaped marker. Progressive images have many
            // scans, with optional table segments before the next SOS.
            while i < b.count {
                if b[i] != 0xff { entropy = true; i += 1; continue }
                let start = i
                while i < b.count && b[i] == 0xff { i += 1 }
                guard i < b.count else { return false }
                if b[i] == 0 { entropy = true; i += 1; continue }
                if (0xd0...0xd7).contains(b[i]) { i += 1; continue }
                i = start
                break
            }
            guard entropy else { return false }
            scanned = true
        }
        return false
    }
}


private let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
private let rgba = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue

struct OutputOptions {
    let watermark: Object?
    let flattenPSD: Bool
    init() { watermark = nil; flattenPSD = false }

    init(_ data: Object) throws {
        let raw = data["watermark"]
        try WatermarkRender.validate(raw)
        watermark = raw as? Object
        flattenPSD = try EditInput.flag(data["flattenPSD"])
        if flattenPSD && data["format"] as? String != "psd" {
            throw Failure("只有 PSD 导出可以选择合并源图层。")
        }
    }
}

enum Format: String {
    case png, jpeg, tiff16, psd
    var type: String { self == .psd ? "com.adobe.photoshop-image" : self == .tiff16 ? UTType.tiff.identifier : (self == .png ? UTType.png.identifier : UTType.jpeg.identifier) }
    var ext: String { self == .psd ? "psd" : self == .tiff16 ? "tiff" : (self == .png ? "png" : "jpg") }

    func encode(_ image: CGImage) throws -> Data {
        guard self != .psd else { throw Failure("PSD 必须通过图层编码器导出。") }
        if self == .tiff16 {
            guard image.bitsPerComponent == 16 else { throw Failure("拒绝将低精度图像包装成 16 位 TIFF。") }
            return try HighPrecision.encodeTIFF(image)
        }
        let bytes = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(bytes, type as CFString, 1, nil)
        else { throw Failure("无法创建编码器。") }
        let options = [kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary
        CGImageDestinationAddImage(dst, image, self == .jpeg ? options : nil)
        guard CGImageDestinationFinalize(dst) else { throw Failure("图片编码失败。") }
        var output = bytes as Data
        if self == .png, let space = image.colorSpace, space.name == CGColorSpace.adobeRGB1998 {
            try Self.restoreAdobeProfile(&output, space)
        }
        return output
    }

    // ImageIO sometimes rewrites Adobe RGB (1998) as an anonymous ICC. Restore
    // the exact target in the encoder's iCCP chunk without changing any IDAT.
    private static func restoreAdobeProfile(_ png: inout Data, _ space: CGColorSpace) throws {
        let error = Failure("无法写入 Adobe RGB 颜色配置。")
        guard let profile = space.copyICCData() as Data? else { throw error }
        var index = 8
        while index + 12 <= png.count {
            let size = png[index..<index+4].reduce(0) { ($0 << 8) | Int($1) }
            guard size <= png.count-index-12 else { throw error }
            let type = png[index+4..<index+8]
            if type.elementsEqual("IDAT".utf8) { break }
            if type.elementsEqual("iCCP".utf8) {
                var n = compressBound(UInt(profile.count))
                var compressed = Data(count:Int(n))
                let status = profile.withUnsafeBytes { src in
                    compressed.withUnsafeMutableBytes { dst in
                        compress2(dst.bindMemory(to:UInt8.self).baseAddress, &n,
                                  src.bindMemory(to:UInt8.self).baseAddress, UInt(src.count), Z_DEFAULT_COMPRESSION)
                    }
                }
                guard status == Z_OK else { throw error }
                var body = Data("iCCPAdobe RGB (1998)\0\0".utf8)
                body.append(compressed.prefix(Int(n)))
                let checksum = body.withUnsafeBytes { crc32(0,$0.bindMemory(to:UInt8.self).baseAddress,UInt32($0.count)) }
                var length = UInt32(body.count-4).bigEndian
                var crc = UInt32(checksum).bigEndian
                var chunk = withUnsafeBytes(of:&length) { Data($0) }
                chunk.append(body)
                withUnsafeBytes(of:&crc) { chunk.append(contentsOf:$0) }
                png.replaceSubrange(index..<index+12+size,with:chunk)
                return
            }
            index += size+12
        }
        throw error
    }

    // width/height are the rendered size: crop and quarter turns change it.
    func verify(_ url: URL, expected: Data, width: Int, height: Int, color: ExportColor = .standard) throws {
        guard try Local.read(url, limit: expected.count) == expected else {
            throw Failure("成片与编码内容不同，已取消写入。")
        }
        if self == .psd {
            let document = try PSDCodec.decode(expected)
            guard document.width == width, document.height == height, !document.layers.isEmpty,
                  let profile = document.icc, profile == CGColorSpace(name:color.space)?.copyICCData() as Data?
            else { throw Failure("PSD 画布、图层或颜色配置校验失败。") }
        }
        let opts = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(src) as String? == type,
              let image = CGImageSourceCreateImageAtIndex(src, 0, opts),
              CGImageSourceGetStatusAtIndex(src, 0) == .statusComplete,
              image.width == width, image.height == height,
              image.bitsPerComponent == (self == .tiff16 ? 16 : 8),
              let actual = image.colorSpace, actual.model == .rgb,
              let target = CGColorSpace(name:color.space), target.model == .rgb,
              let actualICC = actual.copyICCData() as Data?, let targetICC = target.copyICCData() as Data?,
              !actualICC.isEmpty, actualICC == targetICC else { throw Failure("成片校验失败。") }
    }
}

private func bitmap(_ image: CGImage, width: Int, height: Int) throws -> CGContext {
    guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: srgb, bitmapInfo: rgba)
    else { throw Failure("内存不足，无法生成图像。") }
    ctx.interpolationQuality = .high
    ctx.setBlendMode(.copy)
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    return ctx
}

func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }

private let dataPrefix = "data:image/png;base64,"

private struct Original {
    let input: MainImage
    var source: CGImageSource { input.source }
    let width, height: Int
    let sha256: String
    let isPNG: Bool

    func document(_ pro: Any?) throws -> PSDDocument? {
        guard let edits = try PSDLayerEdit.parse((pro as? Object)?["psdLayers"]) else { return input.psd }
        guard let doc = input.psd, doc.layers.count == edits.count else {
            throw Failure("仅 PSD 原片可编辑源层，且必须保留全部源图层。")
        }
        let layers = try edits.map { edit -> PSDLayer in
            guard let l = doc.layers.first(where: { $0.id == edit.id }) else {
                throw Failure("PSD 图层与原片不匹配，请重开工程。")
            }
            return PSDLayer(id:l.id,name:l.name,x:l.x,y:l.y,width:l.width,height:l.height,
                            visible:edit.visible,opacity:edit.opacity,blend:l.blend,rgba:l.rgba)
        }
        return PSDDocument(width:doc.width,height:doc.height,layers:layers,icc:doc.icc,warnings:doc.warnings)
    }

    init(_ url: URL, auxiliary: Bool = false, verifiedBytes: Data? = nil) throws {
        let data = try verifiedBytes ?? Local.read(url, limit: 128 * 1024 * 1024)
        input = try MainImage(data, pathExtension: url.pathExtension)
        guard !auxiliary || ["png","jpeg"].contains(input.kind) else { throw Failure("参考图和背景仅支持 JPEG 或 PNG。") }
        width = input.width
        height = input.height
        sha256 = hex(SHA256.hash(data: data))
        isPNG = input.kind == "png" || input.psd != nil
    }

    // Upright 8-bit sRGB premultiplied RGBA. With no downsample, ImageIO applies
    // EXIF rotation/mirroring at full size. Every adjustment runs after this.
    func upright(limit: Int? = nil, document: PSDDocument? = nil) throws -> CGImage {
        if let doc = document ?? input.psd {
            let image = try PSDCodec.composite(doc)
            let scale = min(1,Double(limit ?? max(width,height))/Double(max(width,height)))
            guard let output = try bitmap(image,width:max(1,Int((Double(width)*scale).rounded())),
                                          height:max(1,Int((Double(height)*scale).rounded()))).makeImage()
            else { throw Failure("生成 PSD 合成图失败。") }
            return output
        }
        if input.precise {
            guard limit == 1600 else { throw Failure("高精度原片不能使用低精度导出路径。") }
            let preview = try Pro.precise(input.decoded(), v: Array(repeating:0,count:10),
                                          pro:nil, output:"srgb", preview:true)
            return try preview.quantized(space:srgb)
        }
        let edge = min(limit ?? Int.max, max(width,height))
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary),
              CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              max(image.width,image.height) <= edge,
              limit != nil || (image.width == width && image.height == height)
        else { throw Failure("图像解码失败或尺寸异常。") }
        guard let result = try bitmap(image, width: image.width, height: image.height).makeImage()
        else { throw Failure("无法生成图像。") }
        return result
    }

    // Budget is charged only after the original passed every check and both images encoded.
    func preview(id: String, name: String, remaining: inout Int, overflow: Error) throws -> Object {
        let image: CGImage
        let preciseAlpha: Bool
        if input.precise {
            let decoded = try input.decoded()
            preciseAlpha = try decoded.hasTransparency()
            let preview = try Pro.precise(decoded, v:Array(repeating:0,count:10), pro:nil, output:"srgb", preview:true)
            image = try preview.quantized(space:srgb)
        } else {
            preciseAlpha = false
            image = try upright(limit:1600)
        }
        let k = min(1.0, 192.0 / Double(max(image.width, image.height)))
        let ctx = try bitmap(image, width: max(1,Int((Double(image.width)*k).rounded())),
                             height: max(1,Int((Double(image.height)*k).rounded())))
        guard let small = ctx.makeImage() else { throw Failure("无法生成缩略图。") }
        let src = try Format.png.encode(image), thumb = try Format.png.encode(small)
        guard src.count + thumb.count <= remaining else { throw overflow }
        remaining -= src.count + thumb.count
        // 0.3.0: hasAlpha is a real pixel scan (any pixel with alpha < 255). For PNGs larger
        // than the 1600 px preview, fall back to a full-size scan so sparse translucent pixels
        // are never averaged away into false-opaque previews.
        let hasAlpha: Bool
        if !isPNG {
            hasAlpha = preciseAlpha
        } else if Original.hasTranslucentPixels(image) {
            hasAlpha = true
        } else if max(width, height) > 1600 {
            hasAlpha = autoreleasepool {
                (try? upright()).map(Original.hasTranslucentPixels) ?? false
            }
        } else {
            hasAlpha = false
        }
        return input.info.merging(["id": id, "name": name, "width": width, "height": height,
                "hasAlpha": hasAlpha,
                "src": dataPrefix + src.base64EncodedString(),
                "thumb": dataPrefix + thumb.base64EncodedString()]) { _, new in new }
    }

    /// True when any decoded pixel has alpha < 255. Reads straight-alpha RGBA.
    static func hasTranslucentPixels(_ image: CGImage) -> Bool {
        guard image.alphaInfo != .none else { return false }
        let w = image.width, h = image.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return false }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: buffer.count, by: 4) where buffer[i + 3] < 255 {
            return true
        }
        return false
    }
}

/// One encoded full-size result. Nothing is written yet.
struct Rendered {
    let data: Data
    let width, height: Int
    let stem: String      // display name without extension, never a path
    let name: String      // display name used in messages
    let sha256: String    // original content fingerprint
}

private func displayName(_ raw: String?, fallback url: URL) -> String {
    // A project may carry a name. Keep only the last component so it is never a path.
    let name = (raw.flatMap { $0.split(separator: "/").last.map(String.init) } ?? "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty || name == "." || name == ".." ? url.lastPathComponent : name
}

// Accessed exclusively on the bridge's serial worker. Only opaque session IDs cross to JS.
final class Photos {
    private var localResolver: LocalResolve?
    private struct Entry { var url: URL; var sha256: String; var name: String; var hasAlpha: Bool? = nil; var precision: MainImage.Precision? = nil }
    private var files: [String: Entry] = [:]
    private var projectFingerprints: [(id: String, sha256: String)] = []
    private var unavailable: [String: String] = [:]
    private var cache: [(id: String, sha256: String, image: CGImage)] = [] // last few 1600 px bases
    private var portraitCache: [(id: String, sha256: String, analysis: PortraitAnalysis)] = []
    private static let cacheLimit = 3
    private static let portraitCacheLimit = 6

    // MARK: Open and deduplicate

    func open(_ urls: [URL], reference: Bool, expectedDigest: String? = nil) -> Object {
        var photos = [Object](), errors = [String](), duplicates = [Object]()
        var known = [String: String]() // sha256 -> id, including this batch
        if !reference {
            // Project order wins, even for deferred previews and unavailable originals.
            for row in projectFingerprints where known[row.sha256] == nil {
                known[row.sha256] = row.id
            }
            for (id, entry) in files where known[entry.sha256] == nil {
                known[entry.sha256] = id
            }
        }
        var remaining = 96 * 1024 * 1024
        for url in urls {
            autoreleasepool {
                let name = url.lastPathComponent
                do {
                    let original = try Original(url, auxiliary: reference)
                    if let expectedDigest, original.sha256 != expectedDigest {
                        throw Failure("已保存的原件内容变化，拒绝导入。")
                    }
                    if !reference, let existing = known[original.sha256] {
                        duplicates.append(["id": existing, "name": name])
                        return
                    }
                    let id = UUID().uuidString
                    let item = try original.preview(id: id, name: name, remaining: &remaining,
                                                    overflow: Failure("本批预览过大，请分批打开。"))
                    photos.append(item)
                    if !reference {
                        files[id] = Entry(url: url, sha256: original.sha256, name: name,
                                          hasAlpha: item["hasAlpha"] as? Bool, precision: original.input.precision)
                        known[original.sha256] = id
                    }
                } catch { errors.append("\(name) · \(error.localizedDescription)") }
            }
        }
        return ["photos": photos, "errors": errors, "duplicates": duplicates]
    }

    // MARK: Project integration (Project.swift owns storage and relinking UI)

    func projectSource(_ id: String) -> ProjectSource? {
        guard let entry = files[id] else { return nil }
        return ProjectSource(url: entry.url, sha256: entry.sha256, name: entry.name)
    }

    func setProjectFingerprints(_ fingerprints: [(id: String, sha256: String)]) {
        // Retire only rows removed by this save. Other imports may still be unsaved.
        let retained = Set(fingerprints.map(\.id))
        for row in projectFingerprints where !retained.contains(row.id) {
            files[row.id] = nil
            unavailable[row.id] = nil
            clearPreviewCaches(row.id)
        }
        projectFingerprints = fingerprints
    }

    func replaceProjectSources(_ sources: [String: ProjectSource], unavailable: [String: String] = [:],
                               fingerprints: [(id: String, sha256: String)] = []) {
        projectFingerprints = fingerprints
        self.unavailable = unavailable
        files = sources.mapValues(Self.entry)
        cache.removeAll()
        portraitCache.removeAll()
    }

    func setProjectSource(_ source: ProjectSource, id: String) {
        unavailable[id] = nil
        files[id] = Self.entry(source)
        clearPreviewCaches(id)
    }

    func setProjectUnavailable(_ reason: String, id: String) {
        files[id] = nil
        unavailable[id] = reason
        clearPreviewCaches(id)
    }

    func unavailableReason(_ id: String) -> String {
        unavailable[id] ?? "照片未打开，请重新选择。"
    }

    func isProjectUnavailable(_ id: String) -> Bool { unavailable[id] != nil }

    private func clearPreviewCaches(_ id: String) {
        cache.removeAll { $0.id == id }
        portraitCache.removeAll { $0.id == id }
    }

    private static func entry(_ source: ProjectSource) -> Entry {
        Entry(url: source.url, sha256: source.sha256.lowercased(),
              name: displayName(source.name, fallback: source.url))
    }

    /// Read-only: validates container and fingerprint before any preview. Registers nothing.
    func projectPreview(_ source: ProjectSource, id: String, name: String,
                        remaining: inout Int) throws -> Object {
        let original = try Original(source.url)
        guard original.sha256 == source.sha256.lowercased() else {
            throw Failure("原片内容与工程记录不一致，请重新定位。")
        }
        let item = try original.preview(id: id, name: name, remaining: &remaining, overflow: ProjectPreviewLimit())
        if var existing = files[id], existing.sha256 == original.sha256 {
            existing.hasAlpha = item["hasAlpha"] as? Bool
            existing.precision = original.input.precision
            files[id] = existing
        }
        return item
    }

    // MARK: Backgrounds — registration belongs to this project, not the photo list.

    private var backgrounds: [String: ProjectSource] = [:]
    // Single-flight Bridge may roll back only its most recent undelivered registration.
    private var pendingGeneration: (asset:Object, url:URL, dev:dev_t, ino:ino_t)?
    private struct PendingMaterial {
        let asset: Object
        let url: URL
        let home, directory, file: stat
    }
    private var pendingMaterial: PendingMaterial?
    private var backgroundCache: [(id: String, sha256: String, image: CGImage)] = []
    private struct PendingSticker {
        let asset: Object
        let url: URL
        let home, directory, file: stat
        let createdFile: Bool
    }
    private var stickers = [String: ProjectSource]()
    private var pendingSticker: PendingSticker?
    private var stickerCache: [(id: String, sha256: String, image: CGImage)] = []

    func backgroundSource(_ id: String) -> ProjectSource? { backgrounds[id] }
    func stickerSource(_ id: String) -> ProjectSource? { stickers[id] }

    func replaceBackgroundSources(_ sources: [String: ProjectSource]) {
        pendingGeneration = nil
        pendingMaterial = nil
        backgrounds = sources
        backgroundCache.removeAll()
    }

    func replaceStickerSources(_ sources: [String: ProjectSource]) {
        pendingSticker = nil
        stickers = sources
        stickerCache.removeAll()
    }

    func setStickerSource(_ source: ProjectSource, id: String) {
        if pendingSticker?.asset["id"] as? String == id {
            pendingSticker = nil
        }
        stickers[id] = source
        stickerCache.removeAll { $0.id == id }
    }

    func setBackgroundSource(_ source: ProjectSource, id: String) {
        if pendingGeneration?.asset["id"] as? String == id { pendingGeneration = nil }
        if pendingMaterial?.asset["id"] as? String == id || pendingMaterial?.url == source.url {
            pendingMaterial = nil
        }
        backgrounds[id] = source
        backgroundCache.removeAll { $0.id == id }
    }

    private func asset(_ original: Original, id: String, name: String) throws -> Object {
        guard !id.isEmpty, id.utf8.count <= 128, !name.trimmingCharacters(in: .whitespaces).isEmpty,
              name.utf8.count <= 256, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/\\:").union(.controlCharacters)) == nil
        else { throw Failure("背景图片名称不合法，请使用不含路径的简短名称。") }
        let thumb: Data
        if name == Self.materialName, original.isPNG,
           (try? AIGenImage.checkPNG(original.input.data,width:original.width,height:original.height)) != nil {
            thumb = try AIGenImage.materialThumbnail(AIGenPNG(data:original.input.data,width:original.width,
                                                             height:original.height)).data
        } else { thumb = try Format.png.encode(original.upright(limit: 192)) }
        return ["id": id, "name": name, "sha256": original.sha256,
                "width": original.width, "height": original.height,
                "thumb": dataPrefix + thumb.base64EncodedString()]
    }

    // The service supplies a native directory, never a path from a receipt.
    // Keep both parents open until publication or rollback has finished.
    private static let materialName = "素材背景.png"
    private struct MaterialFolder {
        static let unsafe = AIError("UNSAFE","素材背景目录或文件身份异常，已停止操作。")
        static let storage = AIError("STORAGE","无法安全写入素材背景，请检查磁盘空间和权限。")
        let url: URL
        let parent, fd: Int32
        let home, directory: stat

        static func same(_ a: stat, _ b: stat) -> Bool {
            a.st_ino == b.st_ino && a.st_dev == b.st_dev && a.st_mode == b.st_mode && a.st_uid == b.st_uid
        }

        static func access<T>(_ target: URL, expectedName: String = "material-backgrounds", create: Bool, operation: (MaterialFolder) throws -> T) throws -> T {
            let name = expectedName
            guard target.isFileURL, (target.host ?? "").isEmpty, target.lastPathComponent == name,
                  !target.pathComponents.contains(".."), !target.path.utf8.contains(0) else { throw unsafe }
            let path = target.path
            let physical = path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private"+path : path
            let url = URL(fileURLWithPath:physical,isDirectory:true)
            let root = url.deletingLastPathComponent()
            do { try Stage4Data.validate(root) } catch { throw unsafe }
            let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
            let parent = Darwin.open(root.path,flags)
            guard parent >= 0 else { throw unsafe }
            defer { close(parent) }
            var home = stat(), before = stat(), directory = stat()
            guard fstat(parent,&home) == 0, home.st_uid == geteuid() else { throw unsafe }
            if create, mkdirat(parent,name,0o700) != 0 && errno != EEXIST { throw storage }
            guard fstatat(parent,name,&before,AT_SYMLINK_NOFOLLOW) == 0,
                  before.st_mode & S_IFMT == S_IFDIR, before.st_mode & 0o7777 == 0o700,
                  before.st_uid == geteuid(), before.st_dev == home.st_dev else { throw unsafe }
            let fd = openat(parent,name,flags)
            guard fd >= 0 else { throw unsafe }
            defer { close(fd) }
            guard fstat(fd,&directory) == 0, same(before,directory) else { throw unsafe }
            let folder = MaterialFolder(url:url,parent:parent,fd:fd,home:home,directory:directory)
            guard folder.current() else { throw unsafe }
            return try operation(folder)
        }

        func current() -> Bool {
            let root = Darwin.open(url.deletingLastPathComponent().path,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW_ANY)
            guard root >= 0 else { return false }
            defer { close(root) }
            var h = stat(), d = stat()
            return fstat(root,&h) == 0 && Self.same(home,h) &&
                fstatat(root,url.lastPathComponent,&d,AT_SYMLINK_NOFOLLOW) == 0 && Self.same(directory,d)
        }

        func matches(_ name: String, _ file: stat) -> Bool {
            var live = stat()
            return current() && fstatat(fd,name,&live,AT_SYMLINK_NOFOLLOW) == 0 &&
                Self.same(live,file) && live.st_mode & S_IFMT == S_IFREG && live.st_nlink == 1 &&
                live.st_uid == geteuid() && live.st_mode & 0o7777 == 0o600 && live.st_dev == home.st_dev &&
                live.st_size == file.st_size &&
                live.st_ctimespec.tv_sec == file.st_ctimespec.tv_sec &&
                live.st_ctimespec.tv_nsec == file.st_ctimespec.tv_nsec &&
                live.st_mtimespec.tv_sec == file.st_mtimespec.tv_sec &&
                live.st_mtimespec.tv_nsec == file.st_mtimespec.tv_nsec
        }

        func read(_ name: String, _ file: stat) throws -> Data {
            guard file.st_size >= 0, file.st_size <= 96*1024*1024, matches(name,file) else { throw Self.unsafe }
            let input = openat(fd,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
            guard input >= 0 else { throw Self.unsafe }
            let handle = FileHandle(fileDescriptor:input,closeOnDealloc:true)
            defer { try? handle.close() }
            var opened = stat()
            guard fstat(input,&opened) == 0, Self.same(file,opened), opened.st_nlink == 1,
                  opened.st_size == file.st_size else { throw Self.unsafe }
            let bytes = try handle.read(upToCount:Int(file.st_size)+1) ?? Data()
            guard bytes.count == file.st_size, matches(name,file) else { throw Self.unsafe }
            return bytes
        }

        func publish(_ png: AIGenPNG, digest: String, as leaf: String) throws -> stat {
            var path = ".yj-\(UUID().uuidString).tmp"
            let writer = openat(fd,path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard writer >= 0 else { throw Self.storage }
            defer { close(writer) }
            var installed = false, written = 0
            defer {
                // Even for a short write, remove only this inode with the exact
                // prefix written by us. Never clean a replaced directory or link.
                var st = stat()
                if !installed, fstat(writer,&st) == 0, st.st_size == written,
                   let bytes = try? read(path,st), bytes == png.data.prefix(written), matches(path,st) {
                    _ = unlinkat(fd,path,0)
                }
            }
            try png.data.withUnsafeBytes { raw in
                while written < raw.count {
                    let n = Darwin.write(writer,raw.baseAddress!+written,raw.count-written)
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw Self.storage }
                    written += n
                }
            }
            var file = stat()
            guard fsync(writer) == 0, fstat(writer,&file) == 0, file.st_size == written else { throw Self.storage }
            let check = try read(path,file)
            guard ProjectDisk.digest(check) == digest else { throw Self.storage }
            try AIGenImage.checkPNG(check,width:png.width,height:png.height)
            guard matches(path,file), renameatx_np(fd,path,fd,leaf,UInt32(RENAME_EXCL)) == 0 else { throw Self.storage }
            path = leaf
            guard fsync(fd) == 0, fstat(writer,&file) == 0, matches(leaf,file),
                  ProjectDisk.digest(try read(leaf,file)) == digest, matches(leaf,file) else { throw Self.storage }
            installed = true
            return file
        }

        func publishContentAddressed(_ png: AIGenPNG, digest: String) throws -> (file: stat, createdFile: Bool) {
            let leaf = digest + ".png"
            var existing = stat()
            if fstatat(fd, leaf, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                let bytes: Data
                do { bytes = try read(leaf, existing) }
                catch { throw AIError("ASSET_INVALID", "清洗后的贴纸资产受损或被替换，已停止操作。") }
                guard ProjectDisk.digest(bytes) == digest,
                      (try? AIGenImage.checkPNG(bytes, width: png.width, height: png.height)) != nil,
                      matches(leaf, existing) else {
                    throw AIError("ASSET_INVALID", "清洗后的贴纸资产受损或被替换，已停止操作。")
                }
                return (existing, false)
            }
            guard errno == ENOENT else { throw Self.unsafe }
            return (try publish(png, digest: digest, as: leaf), true)
        }
    }

    func registerMaterialSticker(_ png: AIGenPNG, directory: URL) throws -> (asset: Object, createdFile: Bool) {
        let thumb = try AIGenImage.materialThumbnail(png)
        let name = StickerRender.materialStickerName
        let id = "st-" + UUID().uuidString.lowercased()
        let digest = ProjectDisk.digest(png.data)
        guard stickers[id] == nil, thumb.data.count <= 256 * 1024 else { throw MaterialFolder.storage }
        let asset: Object = [
            "id": id, "name": name, "sha256": digest,
            "width": png.width, "height": png.height,
            "thumb": dataPrefix + thumb.data.base64EncodedString()
        ]
        do {
            return try MaterialFolder.access(directory, expectedName: "material-stickers", create: true) { folder in
                let url = folder.url.appendingPathComponent(digest + ".png")
                let (file, createdFile) = try folder.publishContentAddressed(png, digest: digest)
                setStickerSource(ProjectSource(url: url, sha256: digest, name: name), id: id)
                pendingSticker = PendingSticker(
                    asset: asset, url: url, home: folder.home, directory: folder.directory,
                    file: file, createdFile: createdFile
                )
                return (asset, createdFile)
            }
        } catch let e as AIError { throw e }
        catch { throw MaterialFolder.storage }
    }

    func rollbackMaterialSticker(_ asset: Object, createdFile: Bool, keepFile: Bool) {
        guard let p = pendingSticker, NSDictionary(dictionary: p.asset).isEqual(to: asset),
              let id = p.asset["id"] as? String, let source = stickers[id], source.url == p.url,
              source.sha256 == p.asset["sha256"] as? String else { return }
        pendingSticker = nil
        stickers.removeValue(forKey: id)
        stickerCache.removeAll { $0.id == id }
        guard createdFile && p.createdFile && !keepFile,
              !stickers.contains(where: { $0.key != id && $0.value.url == p.url }),
              !files.values.contains(where: { $0.url == p.url }) else { return }
        try? MaterialFolder.access(p.url.deletingLastPathComponent(), expectedName: "material-stickers", create: false) { folder in
            let leaf = p.url.lastPathComponent
            guard MaterialFolder.same(folder.home, p.home), MaterialFolder.same(folder.directory, p.directory),
                  ProjectDisk.digest(try folder.read(leaf, p.file)) == source.sha256,
                  folder.matches(leaf, p.file) else { return }
            _ = unlinkat(folder.fd, leaf, 0)
        }
    }

    private func stickerOriginal(_ source: ProjectSource, width: Int, height: Int) throws -> Original {
        let invalid = AIError("ASSET_INVALID", "贴纸资产缺失、损坏或已被替换，已停止操作。")
        let url = source.url, folder = url.deletingLastPathComponent()
        let expectedLeaf = source.sha256 + ".png"
        guard ProjectDisk.isDigest(source.sha256), url.lastPathComponent == expectedLeaf else { throw invalid }
        let bytes: Data
        if folder.lastPathComponent == "material-stickers" {
            do {
                bytes = try MaterialFolder.access(folder, expectedName: "material-stickers", create: false) { directory in
                    var st = stat()
                    guard fstatat(directory.fd, expectedLeaf, &st, AT_SYMLINK_NOFOLLOW) == 0 else { throw invalid }
                    return try directory.read(expectedLeaf, st)
                }
            } catch { throw invalid }
        } else if folder.lastPathComponent == "stickers" {
            do { bytes = try ProjectDisk.read(url, limit: 96 * 1024 * 1024) }
            catch { throw invalid }
        } else {
            throw invalid
        }
        guard ProjectDisk.digest(bytes) == source.sha256,
              let original = try? Original(url, auxiliary: true, verifiedBytes: bytes),
              original.isPNG, original.input.depth == 8, original.input.orientation == .up,
              original.sha256 == source.sha256, original.width == width, original.height == height else {
            throw invalid
        }
        do {
            try AIGenImage.checkCanvas(width, height)
            try AIGenImage.checkPNG(bytes, width: width, height: height)
        } catch { throw invalid }
        return original
    }

    func verifySticker(_ source: ProjectSource, id: String, width: Int, height: Int) throws -> Object {
        let original = try stickerOriginal(source, width: width, height: height)
        let thumb = try AIGenImage.materialThumbnail(
            AIGenPNG(data: original.input.data, width: original.width, height: original.height)
        ).data
        return [
            "id": id,
            "name": StickerRender.materialStickerName,
            "sha256": original.sha256,
            "width": original.width,
            "height": original.height,
            "thumb": dataPrefix + thumb.base64EncodedString()
        ]
    }

    private func verifiedStickerImages(_ list: [StickerItem]) throws -> [String: CGImage] {
        guard !list.isEmpty else { return [:] }
        var resolved = [String: CGImage]()
        var seen = Set<String>()
        for item in list {
            guard seen.insert(item.assetId).inserted else { continue }
            guard let source = stickers[item.assetId], source.sha256 == item.sha256 else {
                throw AIError("ASSET_INVALID", "贴纸「\(item.name)」未登记或指纹不符，已停止操作。")
            }
            let original = try stickerOriginal(source, width: item.width, height: item.height)
            if let hit = stickerCache.firstIndex(where: { $0.id == item.assetId && $0.sha256 == item.sha256 }) {
                let entry = stickerCache.remove(at: hit)
                stickerCache.append(entry)
                resolved[item.assetId] = entry.image
            } else {
                let decoded = try original.input.decoded()
                stickerCache.append((item.assetId, item.sha256, decoded))
                if stickerCache.count > Self.cacheLimit { stickerCache.removeFirst() }
                resolved[item.assetId] = decoded
            }
        }
        return resolved
    }

    private func applyStickers(_ image: CGImage, pro: Any?) throws -> CGImage {
        let list = try Pro.stickers(pro)
        guard !list.isEmpty else { return image }
        let assets = try verifiedStickerImages(list)
        return try StickerRender.apply(image, stickers: list, images: assets)
    }

    func registerMaterialBackground(_ png: AIGenPNG, directory: URL) throws -> Object {
        let thumb = try AIGenImage.materialThumbnail(png)
        let name = Self.materialName, id = "bg-"+UUID().uuidString
        let leaf = UUID().uuidString+".png", digest = ProjectDisk.digest(png.data)
        guard backgrounds[id] == nil, thumb.data.count <= 256*1024 else { throw MaterialFolder.storage }
        let asset: Object = ["id":id,"name":name,"sha256":digest,"width":png.width,"height":png.height,
                             "thumb":dataPrefix+thumb.data.base64EncodedString()]
        do {
            return try MaterialFolder.access(directory,create:true) { folder in
                let url = folder.url.appendingPathComponent(leaf)
                let file = try folder.publish(png,digest:digest,as:leaf)
                setBackgroundSource(ProjectSource(url:url,sha256:digest,name:name),id:id)
                pendingMaterial = PendingMaterial(asset:asset,url:url,home:folder.home,directory:folder.directory,file:file)
                return asset
            }
        } catch let e as AIError { throw e }
        catch { throw MaterialFolder.storage }
    }

    // Only the most recent undelivered asset can be withdrawn. Rebinding or
    // replacing project sources retires the rollback capability, never the file.
    func rollbackMaterialBackground(_ asset: Object) {
        guard let p = pendingMaterial, NSDictionary(dictionary:p.asset).isEqual(to:asset),
              let id = p.asset["id"] as? String, let source = backgrounds[id], source.url == p.url,
              source.sha256 == p.asset["sha256"] as? String,
              !backgrounds.contains(where:{ $0.key != id && $0.value.url == p.url }),
              !files.values.contains(where:{ $0.url == p.url }) else { return }
        pendingMaterial = nil
        backgrounds.removeValue(forKey:id)
        backgroundCache.removeAll { $0.id == id }
        try? MaterialFolder.access(p.url.deletingLastPathComponent(),create:false) { folder in
            let leaf = p.url.lastPathComponent
            guard MaterialFolder.same(folder.home,p.home), MaterialFolder.same(folder.directory,p.directory),
                  ProjectDisk.digest(try folder.read(leaf,p.file)) == source.sha256,
                  folder.matches(leaf,p.file) else { return }
            _ = unlinkat(folder.fd,leaf,0)
        }
    }

    func openBackground(_ url: URL) throws -> Object {
        let original = try Original(url, auxiliary:true)
        let id = "bg-" + UUID().uuidString
        let result = try asset(original, id: id, name: url.lastPathComponent)
        setBackgroundSource(ProjectSource(url: url, sha256: original.sha256, name: url.lastPathComponent), id: id)
        return ["asset": result]
    }

    // Reopen a managed copy through its directory, never through a new path
    // lookup after validation. Keep ordinary legacy background imports intact.
    private func backgroundOriginal(_ source: ProjectSource) throws -> Original {
        let url = source.url, folder = url.deletingLastPathComponent()
        guard source.name == Self.materialName else { return try Original(url,auxiliary:true) }
        let bytes: Data
        if folder.lastPathComponent == "material-backgrounds" {
            bytes = try MaterialFolder.access(folder,create:false) { directory in
                var st = stat()
                let name = url.lastPathComponent
                guard fstatat(directory.fd,name,&st,AT_SYMLINK_NOFOLLOW) == 0 else { throw MaterialFolder.unsafe }
                return try directory.read(name,st)
            }
        } else if folder.lastPathComponent == "backgrounds", url.lastPathComponent == source.sha256 {
            bytes = try ProjectDisk.read(url,limit:96*1024*1024)
        } else {
            return try Original(url,auxiliary:true)
        }
        let original = try Original(url,auxiliary:true,verifiedBytes:bytes)
        guard original.sha256 == source.sha256 else { throw MaterialFolder.unsafe }
        try AIGenImage.checkPNG(bytes,width:original.width,height:original.height)
        return original
    }

    // Also accepts extensionless portable assets. Never register before the project commits.
    func verifyBackground(_ source: ProjectSource, id: String, name: String) throws -> Object {
        let original = try backgroundOriginal(source)
        guard original.sha256 == source.sha256 else {
            throw Failure("背景图片内容与工程记录不一致，请重新选择原背景图。")
        }
        return try asset(original, id: id, name: name)
    }

    // Re-read the container even on cache hits. Decode the same verified bytes on a miss.
    private func checkedBackground(_ ref: BackgroundAssetRef, outfit: Bool = false) throws -> Original {
        guard let source = backgrounds[ref.id], source.sha256 == ref.sha256,
              let original = try? backgroundOriginal(source), original.sha256 == ref.sha256 else {
            if outfit {
                throw Failure("换装参考图「\(ref.name)」缺失或内容已变更，请重新定位参考图或关闭换装层后再导出。")
            }
            throw Failure("背景图片「\(ref.name)」缺失或内容已变更，请重新定位背景图或改用纯色/透明底后再导出。")
        }
        return original
    }

    private func watermarkImage(_ settings: Any?) throws -> CGImage? {
        guard let ref = try Pro.watermarkAsset(settings) else { return nil }
        do { return try checkedBackground(ref).input.decoded() }
        catch { throw Failure("图片水印「\(ref.name)」缺失、损坏或内容已变更，请重新定位。") }
    }

    func validateReuse(id: String, pro: Any?, watermark: Any? = nil) throws {
        if let raw = pro as? Object, raw["localResult"] != nil {
            let (_,edits) = try localInput(id,verified(id).1,raw)
            if (raw["localResult"] as? Object)?["lockAsset"] != nil && StickerRender.hasStickers(edits) {
                throw LocalRaster.unsupported
            }
            try checkReusedBackground(edits)
            _ = try verifiedStickerImages(try Pro.stickers(edits))
            _ = try watermarkImage(watermark)
            return
        }
        if let g = try generatedBase(id,pro) {
            return try g.photos.validateReuse(id:id,pro:g.pro,watermark:watermark)
        }
        _ = try verified(id).1.document(pro)
        try checkReusedBackground(pro)
        _ = try verifiedStickerImages(try Pro.stickers(pro))
        _ = try watermarkImage(watermark)
    }

    func checkReusedBackground(_ pro: Any?) throws {
        if let ref = try Pro.backgroundAsset(pro) { _ = try checkedBackground(ref) }
        if let ref = try Pro.outfitAsset(pro) { _ = try checkedBackground(ref, outfit: true) }
    }

    private struct PreviewBackground {
        var image: CGImage?
        var outfit: CGImage?
        var missing: Object?
        var outfitMissing: Object?
        var hasMissing: Bool { missing != nil || outfitMissing != nil }

        func annotate(_ payload: Object) -> Object {
            guard hasMissing else { return payload }
            var result = payload
            result["bgMissing"] = true
            result["bgMissingAsset"] = missing ?? outfitMissing
            if let outfitMissing {
                result["outfitMissing"] = true
                result["outfitMissingAsset"] = outfitMissing
            }
            if let missing, let outfitMissing,
               missing["id"] as? String != outfitMissing["id"] as? String {
                result["missingAssets"] = [missing, outfitMissing]
            }
            return result
        }
    }

    private func loadPreviewAsset(_ ref: BackgroundAssetRef, outfit: Bool) -> (CGImage?, Object?) {
        do {
            let original = try checkedBackground(ref, outfit: outfit)
            if let hit = backgroundCache.firstIndex(where: { $0.id == ref.id && $0.sha256 == ref.sha256 }) {
                let entry = backgroundCache.remove(at: hit)
                backgroundCache.append(entry)
                return (entry.image, nil)
            }
            let image = try original.upright(limit: 1600)
            backgroundCache.append((ref.id, ref.sha256, image))
            if backgroundCache.count > Self.cacheLimit { backgroundCache.removeFirst() }
            return (image, nil)
        } catch {
            backgroundCache.removeAll { $0.id == ref.id }
            return (nil, ["id": ref.id, "name": ref.name, "sha256": ref.sha256,
                          "reason": error.localizedDescription])
        }
    }

    private func previewBackground(_ pro: Any?) throws -> PreviewBackground {
        // Invalid recipes must fail validation, never be presented as missing files.
        let bgRef = try Pro.backgroundAsset(pro)
        let outfitRef = try Pro.outfitAsset(pro)
        var result = PreviewBackground()
        if let bgRef { (result.image, result.missing) = loadPreviewAsset(bgRef, outfit: false) }
        if let outfitRef { (result.outfit, result.outfitMissing) = loadPreviewAsset(outfitRef, outfit: true) }
        return result
    }

    // MARK: Professional preview

    private func verified(_ id: String) throws -> (Entry, Original) {
        guard let entry = files[id] else { throw Failure(unavailableReason(id)) }
        let original: Original
        do { original = try Original(entry.url) }
        catch { throw Failure("\(entry.name) · 找不到可用原片，请重新定位。（\(error.localizedDescription)）") }
        guard original.sha256 == entry.sha256 else { throw Failure("\(entry.name) · 原片已变更，请重新定位或重新打开。") }
        return (entry, original)
    }

    private func previewBase(_ id: String) throws -> CGImage {
        let base: CGImage
        if let hit = cache.firstIndex(where: { $0.id == id && $0.sha256 == files[id]?.sha256 }) {
            let item = cache.remove(at: hit)
            cache.append(item)
            base = item.image
        } else {
            let (entry, original) = try verified(id)
            base = try original.upright(limit: 1600)
            cache.removeAll { $0.id == id }
            cache.append((id, entry.sha256, base))
            if cache.count > Self.cacheLimit { cache.removeFirst() }
        }
        return base
    }

    private func sourcePrecision(_ id: String) throws -> MainImage.Precision {
        if let value = files[id]?.precision { return value }
        let value = try verified(id).1.input.precision
        files[id]?.precision = value
        return value
    }

    func highPrecision(_ id: String) throws -> Bool {
        try sourcePrecision(id) == .high
    }

    func needs8BitConfirmation(_ id: String) throws -> Bool {
        try sourcePrecision(id).needs8BitConfirmation
    }

    // PSD visibility and order change the actual analysis input. Do not reuse a
    // different layer combination through the original-id portrait cache.
    private func analysisForEdit(_ id: String, base: CGImage, pro: Any?) throws -> PortraitAnalysis {
        if (pro as? Object)?["psdLayers"] != nil { return PortraitVision.analyze(base) }
        return try portraitAnalysis(for:id, image:base)
    }

    private func editedPreviewBase(id: String, pro: Any?) throws -> CGImage {
        guard (pro as? Object)?["psdLayers"] != nil else { return try previewBase(id) }
        let original = try verified(id).1
        return try original.upright(limit:1600, document:original.document(pro))
    }

    private func preciseBase(_ original: Original, document: PSDDocument?, v: Any?, pro: Any?,
                             output: String, preview: Bool) throws -> CGImage {
        var edits = pro as? Object
        edits?.removeValue(forKey:"psdLayers")
        let base = try document.map(PSDCodec.composite) ?? original.input.decoded()
        return try Pro.precise(base,v:v,pro:edits as Any? ?? pro,output:output,preview:preview)
    }

    // The professional groups are defined by presence, not by their effect.
    // The bridge checks the requested look before interpolation (including 0%).
    private static let colorFields: Set<String> = [
        "whites","blacks","vibrance","curves","hsl","texture","clarity","sharpen",
        "lumaNoise","chromaNoise","dehaze","grain","vignette","lut"
    ]
    private static func professional(_ raw: Any?) -> Bool {
        guard let pro = raw as? Object else { return false }
        return !colorFields.isDisjoint(with:pro.keys)
    }

    // A UI step may include neutral frame and layer defaults. Use the same
    // neutrality test as Pro.precise instead of checking for an empty dictionary.
    private static func basicOnly(_ raw: Any?) throws -> Bool {
        guard var edits = raw as? Object else { return true }
        edits.removeValue(forKey:"generated")
        edits.removeValue(forKey:"stickers")
        guard !professional(edits) else { return false }
        return try edits.isEmpty || Pro.preservesLayers(v:Array(repeating:0,count:10),pro:edits)
    }

    // Generated PNGs render in a short-lived Photos instance. The source's
    // precision restriction survives this change of base.
    private var inheritedPrecision = false
    private func checkColor(_ original: Original, pro: Any?, layer: Any? = nil,
                            format: Format, icc: String) throws {
        let step = layer as? Object
        let groups = step?["groups"] as? [String]
        guard Self.professional(pro) || Self.professional(step?["basePro"]) ||
              Self.professional(step?["targetPro"]) || groups?.contains(where:{ $0 != "basic" }) == true
        else { return }
        if inheritedPrecision || original.input.precision.needs8BitConfirmation {
            throw AIError("PRECISION","高位深原片仅支持基础八项，不能套用专业调色或色表。")
        }
        if format == .tiff16 || icc != "srgb" {
            throw AIError("PRECISION","专业调色和色表不支持此输出，请改用 sRGB PNG 或 JPEG。")
        }
    }

    private static func previewPayload(_ image: CGImage, composite: Bool = false) throws -> Object {
        let scaled: CGImage
        let edge = max(image.width,image.height)
        if edge > 1600 || composite {
            // PSD composites use straight alpha even when already proxy-sized.
            func side(_ n: Int) -> Int { max(1,(n*min(1600,edge)+edge/2)/edge) }
            guard let small = try bitmap(image,width:side(image.width),height:side(image.height)).makeImage()
            else { throw Failure("无法缩放预览。") }
            scaled = small
        } else { scaled = image }
        let png = try Format.png.encode(scaled)
        guard png.count <= 16*1024*1024 else { throw Failure("预览图超过 16 MiB。") }
        return ["src":dataPrefix + png.base64EncodedString(),"width":scaled.width,"height":scaled.height]
    }

    func colorPreview(id: String, v: [Int], pro: Object, format: String,
                      bg: RGBColor?, watermark: Any?) throws -> Object {
        guard format == "png" || format == "jpeg" else { throw AIError.invalid }
        return try fullPreview(id:id,v:v,pro:pro,format:format == "png" ? .png : .jpeg,
                               bg:bg,watermark:watermark,legacy:false)
    }

    private func fullPreview(id: String, v: Any?, pro: Any?, format: Format,
                             bg: RGBColor?, watermark: Any?, legacy: Bool) throws -> Object {
        let (entry,original) = try verified(id)
        if let raw = pro as? Object, raw["localResult"] != nil {
            return try Self.previewPayload(localOutput(id,original,v,raw,format,"srgb",bg,watermark))
        }
        try checkColor(original,pro:pro,format:format,icc:"srgb")
        if let g = try generatedBase(id,pro,verifiedEntry:entry) {
            g.photos.inheritedPrecision = original.input.precision.needs8BitConfirmation
            return try g.photos.fullPreview(id:id,v:v,pro:g.pro,format:format,bg:bg,watermark:watermark,legacy:legacy)
        }
        let doc = try original.document(pro)
        let mark = try OutputOptions(["watermark":watermark ?? NSNull()]).watermark
        let item: Object = ["id":id,"v":v ?? NSNull(),"pro":pro ?? NSNull()]
        var result = try autoreleasepool {
            let image = try pixels(id,item,original,doc,mark,watermarkImage(mark),format,bg,true,.standard,
                                   colorCandidate:!legacy)
            return try Self.previewPayload(image)
        }
        if legacy, Pro.mayWarnExpand(pro) {
            let analysis = try analysisForEdit(id,base:original.upright(limit:1600,document:doc),pro:pro)
            result["expandWarning"] = Pro.expandWarning(pro,analysis:analysis)
        }
        return result
    }

    func preview(id: String, v: Any?, pro: Any?, watermark: Any? = nil, icc: String = "srgb",
                 format: String? = nil, bg: RGBColor? = nil, flattenPSD: Bool = false) throws -> Object {
        if flattenPSD && format != "psd" { throw Failure("只有 PSD 预览可以选择合并源图层。") }
        let color = try ExportColor(["icc":icc])
        guard let target = Format(rawValue:format ?? "png") else { throw Failure("导出格式无效。") }
        if let raw = pro as? Object, raw["localResult"] != nil {
            return try Self.previewPayload(localOutput(id,verified(id).1,v,raw,target,icc,bg,watermark))
        }
        let professional = Self.professional(pro)
        if color.icc == "srgb", target == .png || target == .jpeg {
            let wideBasic = try needs8BitConfirmation(id) && Self.basicOnly(pro)
            if professional || wideBasic {
                return try fullPreview(id:id,v:v,pro:pro,format:target,bg:bg,watermark:watermark,legacy:true)
            }
        } else if professional {
            try checkColor(verified(id).1,pro:pro,format:target,icc:color.icc)
        }
        if let g = try generatedBase(id,pro) {
            return try g.photos.preview(id:id,v:v,pro:g.pro,watermark:watermark,icc:icc,
                                        format:format,bg:bg,flattenPSD:flattenPSD)
        }
        try WatermarkRender.validate(watermark)
        let asset = try watermarkImage(watermark)
        let stickerList = try Pro.stickers(pro)
        let stickerAssets = try verifiedStickerImages(stickerList)
        let jpeg = format == "jpeg" && bg != nil
        func payload(_ image: CGImage) throws -> Object {
            try Self.previewPayload(image,composite:format == "psd")
        }
        func composite(_ doc: PSDDocument) throws -> CGImage {
            let output = try preparedPSD(doc,mark:watermark as? Object,asset:asset,
                                         stickers:stickerList,stickerImages:stickerAssets)
            return try PSDCodec.previewComposite(output,output:color.icc)
        }
        // Unsupported layer edits still get a live preview. Only export requires consent to flatten.
        if format == "psd", !flattenPSD, try Pro.preservesLayers(v:v,pro:pro),
           let doc = try verified(id).1.document(pro) {
            return try payload(composite(doc))
        }
        func finish(_ image: CGImage) throws -> Object {
            if format == "psd" {
                let pixels = try image.bitsPerComponent == 8 ? image :
                    image.quantized(space:CGColorSpace(name:color.space)!)
                return try payload(composite(PSDCodec.flattened(pixels,name:"成片")))
            }
            let withStickers = try StickerRender.apply(image,stickers:stickerList,images:stickerAssets)
            let marked = try WatermarkRender.apply(withStickers,watermark:watermark,asset:asset)
            return try payload(marked.bitsPerComponent == 8 ? marked :
                               marked.quantized(space:srgb,fill:jpeg ? bg : nil))
        }
        if try highPrecision(id) || format == "tiff16" || color.icc != "srgb" {
            let original = try verified(id).1
            let base = try preciseBase(original,document:original.document(pro),v:v,pro:pro,output:color.icc,preview:true)
            return try finish(base)
        }
        let base = try editedPreviewBase(id:id,pro:pro)
        let analysis = Pro.needsPortraitAnalysis(pro) || Pro.mayWarnExpand(pro)
            ? try analysisForEdit(id,base:base,pro:pro) : nil
        let background = try previewBackground(pro)
        let image = try Pro.render(base,v:v,pro:pro,jpeg:jpeg,bg:bg,analysis:analysis,
                                   bgImage:background.image,outfitImage:background.outfit,
                                   missingBgFallback:background.hasMissing,preview:true)
        var result = try finish(image)
        if let warning = Pro.expandWarning(pro,analysis:analysis) { result["expandWarning"] = warning }
        return background.annotate(result)
    }

    /// Contract §4.1 — returns the cached PortraitAnalysis as a JSON-safe object.
    func analyzePortrait(id: String) throws -> Object {
        let base = try previewBase(id)
        let analysis = try portraitAnalysis(for: id, image: base)
        return portraitPayload(id,analysis,base:base,alpha:nil)
    }

    private func portraitPayload(_ id:String,_ analysis:PortraitAnalysis,base:CGImage,alpha:Bool?) -> Object {
        var faces: [Object] = []
        for face in analysis.faces {
            let landmarks: Object = [
                "contour": face.contour.map { [$0.x, $0.y] },
                "leftEye": face.leftEye.map { [$0.x, $0.y] },
                "rightEye": face.rightEye.map { [$0.x, $0.y] },
                "leftBrow": face.leftBrow.map { [$0.x, $0.y] },
                "rightBrow": face.rightBrow.map { [$0.x, $0.y] },
                "nose": face.nose.map { [$0.x, $0.y] },
                "outerLips": face.outerLips.map { [$0.x, $0.y] },
                "innerLips": face.innerLips.map { [$0.x, $0.y] },
                "leftPupil": face.leftPupil.map { [$0.x, $0.y] } ?? NSNull(),
                "rightPupil": face.rightPupil.map { [$0.x, $0.y] } ?? NSNull()
            ]
            var faceObj: Object = [
                "index": face.index,
                "label": face.label,
                "confidence": face.confidence,
                "box": [face.box.minX, face.box.minY, face.box.width, face.box.height],
                "landmarks": landmarks,
                "yaw": face.yaw,
                "roll": face.roll
            ]
            if let thumb = PortraitVision.faceThumb(face, in: base) {
                faceObj["thumb"] = thumb
            }
            faces.append(faceObj)
        }
        let fullAlpha: Bool
        if let alpha { fullAlpha = alpha }
        else if let known = files[id]?.hasAlpha {
            fullAlpha = known || analysis.hasAlpha
        } else if analysis.hasAlpha {
            fullAlpha = true
        } else if let (_, original) = try? verified(id), original.isPNG && max(original.width, original.height) > 1600 {
            let detected = autoreleasepool { (try? original.upright()).map(Original.hasTranslucentPixels) ?? false }
            files[id]?.hasAlpha = detected
            fullAlpha = detected
        } else {
            fullAlpha = false
        }
        let result: Object = [
            "id": id,
            "faces": faces,
            "hasPersonMask": analysis.personMask != nil,
            "hasAlpha": fullAlpha,
            "personBox": analysis.personBox.map { [$0.minX, $0.minY, $0.width, $0.height] } ?? NSNull(),
            "engine": "apple-vision-offline"
        ]
        return result
    }

    /// Contract §4.2 — temporary candidate preview, does not touch cache or history.
    func previewInpaint(id: String, v: Any?, pro: Any?,
                        target: Any?, protect: Any?, protectPoints: Any?,
                        allowFaces: Any? = nil, usePersonMask: Any? = nil) throws -> Object {
        if (pro as? Object)?["localResult"] != nil { throw LocalRaster.unsupported }
        if let g = try generatedBase(id,pro) {
            return try g.photos.previewInpaint(id:id,v:v,pro:g.pro,target:target,protect:protect,
                                               protectPoints:protectPoints,allowFaces:allowFaces,usePersonMask:usePersonMask)
        }
        guard try !highPrecision(id) else { throw Failure("高精度原片暂不支持局部消除。") }
        let base = try editedPreviewBase(id:id,pro:pro)
        let analysis = try analysisForEdit(id,base:base,pro:pro)
        let background = try previewBackground(pro)
        let result = try Pro.previewInpaint(base, v: v, pro: pro, target: target, protect: protect,
                                            protectPoints: protectPoints, allowFaces: allowFaces,
                                            usePersonMask: usePersonMask, analysis: analysis,
                                            bgImage: background.image, outfitImage: background.outfit,
                                            missingBgFallback: background.hasMissing)
        return background.annotate(result)
    }

    // MARK: Portrait analysis cache

    private func portraitAnalysis(for id: String, image: @autoclosure () throws -> CGImage) throws -> PortraitAnalysis {
        let sha256 = files[id]?.sha256 ?? ""
        if let hit = portraitCache.firstIndex(where: { $0.id == id && $0.sha256 == sha256 }) {
            let entry = portraitCache.remove(at: hit)
            portraitCache.append(entry)
            return entry.analysis
        }
        // Every caller uses the same EXIF-upright 1600 px input, even on a cold export.
        let analysis = try PortraitVision.analyze(image())
        portraitCache.removeAll { $0.id == id }
        portraitCache.append((id, sha256, analysis))
        if portraitCache.count > Self.portraitCacheLimit { portraitCache.removeFirst() }
        return analysis
    }

    // MARK: Full-size export

    private func preparedPSD(_ doc: PSDDocument, mark: Object?, asset: CGImage?,
                             stickers stickerList: [StickerItem] = [],
                             stickerImages: [String: CGImage] = [:]) throws -> PSDDocument {
        var layers = doc.layers
        let space = doc.icc.flatMap { CGColorSpace(iccData:$0 as CFData) } ?? srgb
        if !stickerList.isEmpty {
            guard layers.count + stickerList.count <= 64 else {
                throw Failure("添加贴纸图层后超过 PSD 的 64 层上限，请减少贴纸数量或改用其他格式。")
            }
            let built = try StickerRender.psdLayers(
                stickers: stickerList, canvasWidth: doc.width, canvasHeight: doc.height,
                space: space, images: stickerImages, idOffset: layers.count
            )
            layers.append(contentsOf: built)
        }
        if let mark {
            guard layers.count < 64 else { throw Failure("添加水印后超过 PSD 的 64 层上限。") }
            let overlay = try WatermarkRender.overlay(width:doc.width,height:doc.height,space:space,
                                                       watermark:mark,asset:asset)
            guard let layer = try PSDCodec.flattened(overlay,name:"水印").layers.first
            else { throw Failure("无法生成 PSD 水印层。") }
            layers.append(PSDLayer(id:"psd-\(layers.count)",name:"水印",x:0,y:0,width:doc.width,height:doc.height,
                                   visible:true,opacity:255,blend:"normal",rgba:layer.rgba))
        }
        return PSDDocument(width:doc.width,height:doc.height,layers:layers,icc:doc.icc,warnings:[])
    }

    private func encodePSD(_ doc: PSDDocument, color: ExportColor, mark: Object?, asset: CGImage?,
                           stickers stickerList: [StickerItem] = [],
                           stickerImages: [String: CGImage] = [:]) throws -> Data {
        let output = try preparedPSD(doc,mark:mark,asset:asset,stickers:stickerList,stickerImages:stickerImages)
        let data = try PSDCodec.encode(output,output:color.icc)
        guard data.count <= 128*1024*1024, try PSDCodec.decode(data).layers.count == output.layers.count
        else { throw Failure("PSD 超出大小限制或写入图层不完整。") }
        return data
    }

    /// Contract §3.3 — bg / requireBgForTransparent added in 0.3.0 (B04).
    /// Default values keep every 0.2.0 call site source-compatible.
    // One full-size image path for print and raster exports, including PSD edits.
    private func pixels(_ id: String, _ item: Object, _ original: Original, _ doc: PSDDocument?,
                        _ mark: Object?, _ asset: CGImage?, _ format: Format, _ bg: RGBColor?,
                        _ requireBgForTransparent: Bool, _ color: ExportColor,
                        colorCandidate: Bool = false) throws -> CGImage {
        let image: CGImage
        let wideBasic = try original.input.precision == .legacyWide &&
            (colorCandidate || Self.basicOnly(item["pro"]))
        if original.input.precise || inheritedPrecision || wideBasic || format == .tiff16 || color.icc != "srgb" {
            let result = try autoreleasepool {
                let base = try preciseBase(original,document:doc,v:item["v"],pro:item["pro"],
                                           output:color.icc,preview:false)
                if format == .psd { return base }
                let withStickers = try applyStickers(base,pro:item["pro"])
                return try WatermarkRender.apply(withStickers,watermark:mark,asset:asset)
            }
            guard result.width == original.width, result.height == original.height,
                  result.bitsPerComponent == 16, result.colorSpace?.name == color.space
            else { throw Failure("成片尺寸、位深或目标色彩空间与请求不符。") }
            if format == .tiff16 {
                image = result
            } else {
                if format == .jpeg && bg == nil && (requireBgForTransparent || original.input.precise || wideBasic || inheritedPrecision || doc != nil),
                   try result.hasTransparency() { throw Failure("透明图像导出 JPEG 请先选底色，或改用 PNG / TIFF。") }
                image = try result.quantized(space:CGColorSpace(name:color.space)!,
                                             fill:format == .jpeg ? (bg ?? .white) : nil)
            }
        } else {
            let background = try Pro.backgroundAsset(item["pro"]).map { try checkedBackground($0).upright() }
            let outfit = try Pro.outfitAsset(item["pro"]).map { try checkedBackground($0, outfit: true).upright() }
            let base = try original.upright(document:doc)
            // B04 native guard: transparent source → JPEG requires an explicit fill color.
            if format == .jpeg && bg == nil &&
                (Pro.isCutoutTransparent(item["pro"]) || ((requireBgForTransparent || doc != nil || Self.professional(item["pro"])) && Original.hasTranslucentPixels(base))) {
                throw Failure("透明图像导出 JPEG 前必须先选择填充底色，或改用 PNG 保留透明通道。")
            }
            let analysis: PortraitAnalysis? = Pro.needsPortraitAnalysis(item["pro"])
                ? try analysisForEdit(id,base:max(base.width,base.height) <= 1600 ? base :
                                      original.upright(limit:1600,document:doc),pro:item["pro"])
                : nil
            image = try autoreleasepool {
                let output = try Pro.render(base, v: item["v"], pro: item["pro"], jpeg: format == .jpeg,
                               bg: bg, analysis: analysis, bgImage: background, outfitImage: outfit,
                               missingBgFallback: false, preview: false)
                if format == .psd { return output }
                let withStickers = try applyStickers(output,pro:item["pro"])
                return try WatermarkRender.apply(withStickers,watermark:mark,asset:asset)
            }
        }
        return image
    }

    func printImage(_ item: Object, settings: Object, watermark: Any?, confirm8bit: Bool, preview: Bool) throws -> CGImage {
        try PrintPDF.checkSource(item)
        try PrintPDF.validate(settings)
        guard let id = item["id"] as? String else { throw Failure("请先选择照片。") }
        let (entry, original) = try verified(id)
        guard preview || confirm8bit || !original.input.precision.needs8BitConfirmation else {
            throw Failure("请明确确认将高位原片转换为 8 位印刷图像。")
        }
        // PrintPDF converts the finished sRGB raster to the generic CMYK profile.
        let target = settings["icc"] as? String ?? "srgb"
        let color = try ExportColor(["icc":target == "genericCMYK" ? "srgb" : target])
        try checkColor(original,pro:item["pro"],layer:item["layer"],format:.png,icc:color.icc)
        if let g = try generatedBase(id,item["pro"],verifiedEntry:entry) {
            var edited = item
            edited["pro"] = g.pro
            return try g.photos.printImage(edited,settings:settings,watermark:watermark,
                                           confirm8bit:confirm8bit,preview:preview)
        }
        let doc = try original.document(item["pro"])
        let mark = try OutputOptions(["watermark":watermark ?? NSNull()]).watermark
        let asset = try watermarkImage(mark)
        return try pixels(id, item, original, doc, mark, asset, .png, nil, false, color)
    }

    func render(_ item: Object, format: Format,
                bg: RGBColor? = nil, requireBgForTransparent: Bool = false,
                color: ExportColor = .standard, options: OutputOptions = OutputOptions()) throws -> Rendered {
        guard let id = item["id"] as? String else { throw Failure("照片未打开，请重新选择。") }
        let (entry, original) = try verified(id)
        do {
            if let raw = item["pro"] as? Object, raw["localResult"] != nil {
                guard !options.flattenPSD else { throw LocalRaster.unsupported }
                let image = try localOutput(id,original,item["v"],raw,format,color.icc,bg,options.watermark)
                let bytes:Data
                if format == .png {
                    let pixels = try AIGenImage.raster(image,image.width,image.height)
                    bytes = try AIGenImage.encodePixels(pixels,image.width,image.height,limit:330_000_000)
                } else { bytes = try format.encode(image) }
                return Rendered(data:bytes,width:image.width,height:image.height,
                                stem:ExportNaming.sourceStem(entry.name),name:entry.name,sha256:entry.sha256)
            }
            let image: CGImage
            try checkColor(original,pro:item["pro"],layer:item["layer"],format:format,icc:color.icc)
            if format != .tiff16 && !color.confirmed && original.input.precision.needs8BitConfirmation {
                throw Failure("请明确确认导出 8 位副本，或改用 16 位 TIFF。")
            }
            if let g = try generatedBase(id,item["pro"],verifiedEntry:entry) {
                var edited = item
                edited["pro"] = g.pro
                g.photos.inheritedPrecision = original.input.precision.needs8BitConfirmation
                let out = try g.photos.render(edited,format:format,bg:bg,requireBgForTransparent:true,
                                              color:color,options:options)
                return Rendered(data:out.data,width:out.width,height:out.height,stem:ExportNaming.sourceStem(entry.name),
                                name:entry.name,sha256:entry.sha256)
            }
            let doc = try original.document(item["pro"])
            let mark = options.watermark
            let asset = try watermarkImage(mark)
            let stickerList = try Pro.stickers(item["pro"])
            let stickerAssets = try verifiedStickerImages(stickerList)
            func rendered(_ data: Data, _ width: Int, _ height: Int) -> Rendered {
                let stem = ExportNaming.sourceStem(entry.name)
                return Rendered(data:data,width:width,height:height,stem:stem,name:entry.name,sha256:entry.sha256)
            }
            if format == .psd, let doc, !options.flattenPSD {
                guard try Pro.preservesLayers(v:item["v"],pro:item["pro"]) else {
                    throw Failure("当前调整无法写成独立 PSD 图层，请撤销相关调整或明确选择合并导出。")
                }
                return try rendered(encodePSD(doc,color:color,mark:mark,asset:asset,
                                              stickers:stickerList,stickerImages:stickerAssets),doc.width,doc.height)
            }
            image = try pixels(id, item, original, doc, mark, asset, format, bg, requireBgForTransparent, color)
            if format == .psd {
                let flat = try PSDCodec.flattened(image,name:"成片")
                return try rendered(encodePSD(flat,color:color,mark:mark,asset:asset,
                                              stickers:stickerList,stickerImages:stickerAssets),image.width,image.height)
            }
            return try rendered(format.encode(image),image.width,image.height)
        } catch { throw Failure("\(entry.name) · \(error.localizedDescription)") }
    }

    func export(_ items: [Object], format: Format, to folder: URL,
                bg: RGBColor? = nil, requireBgForTransparent: Bool = false, color: ExportColor = .standard,
                naming: ExportNaming? = nil, options: OutputOptions = OutputOptions()) -> Object {
        var paths = [String](), errors = [String]()
        for (i,item) in items.enumerated() {
            autoreleasepool {
                do {
                    let id = item["id"] as? String ?? ""
                    guard files[id] != nil else {
                        throw Failure("第 \(i+1) 张 · \(unavailableReason(id))")
                    }
                    // Per-item bg wins over request-level bg.
                    var itemBg = bg
                    if let raw = item["bg"] { itemBg = try Pro.parseHexColor(raw) }
                    let out = try render(item, format: format, bg: itemBg,
                                         requireBgForTransparent: requireBgForTransparent, color: color, options:options)
                    let stem = try ExportNaming.outputStem(out.stem, rule:naming, index:i)
                    let target = folder.appendingPathComponent(stem).appendingPathExtension(format.ext)
                    paths.append(try Local.publish(out.data, as: target) {
                        try format.verify($0, expected: out.data, width: out.width, height: out.height, color:color)
                    })
                } catch { errors.append(error.localizedDescription) }
            }
        }
        return ["files": paths, "errors": errors]
    }
}

extension Photos {
    func printRequest(_ data: Object, preview: Bool, urls: [URL]) throws -> Object {
        let keys: Set<String> = preview ? ["item","printSettings","watermark"] :
                                          ["items","printSettings","watermark","confirm8bit"]
        guard keys.isSuperset(of: data.keys), let settings = data["printSettings"] as? Object,
              urls.count == (preview ? 0 : 1) else { throw Failure("印刷请求或授权目录无效。") }
        try PrintPDF.validate(settings)
        let confirmed = try EditInput.flag(data["confirm8bit"])
        let items = preview ? [data["item"] as? Object ?? [:]] : (data["items"] as? [Object] ?? [])
        guard (1...50).contains(items.count) else { throw Failure("请选择 1 至 50 张照片导出 PDF。") }
        func page<T>(_ index: Int, _ body: () throws -> T) throws -> T {
            do { return try autoreleasepool(invoking: body) }
            catch { throw Failure("第 \(index+1) 页 · \(error.localizedDescription)") }
        }
        var needs = false
        for (index, item) in items.enumerated() {
            try page(index) {
                try PrintPDF.checkSource(item)
                _ = try EditInput.object(item, ["id","v","pro"], "印刷照片")
                guard let id = item["id"] as? String, !id.isEmpty else { throw Failure("请先选择照片。") }
                _ = try Color(item["v"])
                if try needs8BitConfirmation(id) {
                    needs = true
                    if !preview && !confirmed { throw Failure("请明确确认将高位原片转换为 8 位印刷图像。") }
                }
            }
        }
        func image(_ index: Int) throws -> CGImage {
            try printImage(items[index], settings:settings, watermark:data["watermark"],
                           confirm8bit:confirmed, preview:preview)
        }
        if preview {
            var result = try PrintPDF.preview(image(0), settings:settings)
            result["needs8BitConfirmation"] = needs
            return result
        }
        let folder = urls[0]
        try Local.check(folder)
        let result = try PrintPDF.encode(count: items.count, settings: settings, image: image)
        guard result.pages.count == items.count, result.data.count <= 512 * 1024 * 1024 else {
            throw Failure("PDF 页数不符或超过 512 MiB，请拆批导出。")
        }
        let path = try Local.publish(result.data, as:folder.appendingPathComponent("影简印刷.pdf")) { temp in
            guard try Local.read(temp, limit:result.data.count) == result.data else {
                throw Failure("PDF 写入不完整。")
            }
            try PrintPDF.verify(temp, settings:settings, pages:result.pages)
        }
        return ["files":[path], "errors":[String](), "pages":result.pages]
    }
}

// MARK: Confirmed generation assets
extension Photos {
    // Keep the photo slot, identity and original SHA untouched. The short-lived
    // instance has separate image/portrait caches and verifies its own file again.
    private func generatedBase(_ id: String, _ raw: Any?, verifiedEntry: Entry? = nil) throws -> (photos:Photos,pro:Object)? {
        guard var pro = raw as? Object, pro.keys.contains("generated") else { return nil }
        if verifiedEntry == nil { _ = try verified(id) }
        let value = pro.removeValue(forKey:"generated")
        guard let ref = try AIGenImage.asset(value),
              let a = (value as? Object)?["asset"] as? Object,
              let source = backgrounds[ref.id], source.sha256 == ref.sha256,
              (try? ProjectDisk.regular(source.url)) != nil,
              let image = try? Original(source.url,auxiliary:true), image.isPNG,
              image.input.orientation == .up, image.input.depth == 8,
              image.sha256 == ref.sha256, image.width == a["width"] as? Int,
              image.height == a["height"] as? Int else {
            throw Failure("生成结果缺失、尺寸不符或已被替换，请重新定位原生成结果。")
        }
        if pendingGeneration?.asset["id"] as? String == ref.id { pendingGeneration = nil }
        let isolated = Photos()
        isolated.setProjectSource(source,id:id)
        isolated.replaceBackgroundSources(backgrounds)
        isolated.replaceStickerSources(stickers)
        return (isolated,pro)
    }

    func analyzePortrait(id: String, pro: Any?) throws -> Object {
        if let raw = pro as? Object, raw["localResult"] != nil {
            let (base,_) = try localInput(id,verified(id).1,raw)
            let small = try Self.analysisImage(base)
            return portraitPayload(id,PortraitVision.analyze(small),base:small,
                                   alpha:Original.hasTranslucentPixels(base))
        }
        if let g = try generatedBase(id,pro) {
            try Pro.validate(g.pro)
            _ = try g.photos.verified(id).1.document(g.pro)
            return try g.photos.analyzePortrait(id:id)
        }
        return try analyzePortrait(id:id)
    }

    private func checkGenerationGeometry(_ source: Original, _ pro: Object) throws {
        // Pro.Frame's exact permutations never interpolate across a crop boundary.
        // Reject combinations with cross-boundary samples, including pre-crop
        // neighbourhood filters, rather than silently sending different edits.
        let swap = ((pro["turn"] as? Int ?? 0) % 2) != 0
        let w = swap ? source.height : source.width, h = swap ? source.width : source.height
        let crop = (pro["crop"] as? [NSNumber])?.map(\.doubleValue) ?? [0,0,1,1]
        let parts = [crop[0]*Double(w),crop[1]*Double(h),crop[2]*Double(w),crop[3]*Double(h)]
        let plan = try LayerPlan(pro)
        if crop != [0,0,1,1] {
            let ambiguous = ["angle","tiltX","tiltY","texture","clarity","sharpen","lumaNoise","chromaNoise","dehaze"]
                .contains { (pro[$0] as? NSNumber)?.doubleValue ?? 0 != 0 }
            guard !ambiguous, plan?.needsAnalysis != true, plan?.layers.contains(where:{ $0.detail.active }) != true,
                  parts[2] >= 0.5, parts[3] >= 0.5,
                  parts.allSatisfy({ abs($0.rounded()-$0) < 1e-9 }) else {
                throw AIError("INVALID","当前裁切与调整可能采到框外像素。请先导出可见成片，再打开该副本生成。")
            }
        }
        var width = max(1,Int(parts[2].rounded())), height = max(1,Int(parts[3].rounded()))
        try AIGenImage.checkCanvas(width,height)
        if let expand = plan?.expand {
            if expand.direction != .top && expand.direction != .bottom { width = Int((Double(width)*expand.ratio).rounded()) }
            if expand.direction != .left && expand.direction != .right { height = Int((Double(height)*expand.ratio).rounded()) }
            try AIGenImage.checkCanvas(width,height)
        }
        // Reserve space for full-resolution source, sRGB conversion, Pro rasters and crop.
        guard w*h*16 + width*height*4 <= 512*1024*1024 else { throw AIGenImage.tooLarge }
    }

    func generationBase(id: String, v: Any?, pro: Any?, confirm8bit: Bool) throws -> CGImage {
        if (pro as? Object)?["localResult"] != nil { throw LocalRaster.unsupported }
        do {
            let (entry,source) = try verified(id)
            guard confirm8bit || !source.input.precision.needs8BitConfirmation else {
                throw AIError("CONFIRM_8BIT","请先确认将高位图像合并为 8 位 sRGB 生成副本。")
            }
            try checkColor(source,pro:pro,format:.png,icc:"srgb")
            if let g = try generatedBase(id,pro,verifiedEntry:entry) {
                return try g.photos.generationBase(id:id,v:v,pro:g.pro,confirm8bit:confirm8bit)
            }
            guard let edits = pro as? Object else { throw AIError.invalid }
            do { _ = try Color(v); try Pro.validate(edits) } catch { throw AIError.invalid }
            try checkGenerationGeometry(source,edits)
            let doc = try source.document(edits)
            let result: CGImage
            if source.input.precision.needs8BitConfirmation {
                let precise = try preciseBase(source,document:doc,v:v,pro:edits,output:"srgb",preview:false)
                let withStickers = try applyStickers(precise,pro:edits)
                result = try withStickers.quantized(space:srgb)
            } else {
                var reserved = source.width*source.height*16
                func auxiliary(_ ref: BackgroundAssetRef, outfit: Bool) throws -> CGImage {
                    let asset = try checkedBackground(ref,outfit:outfit)
                    // Check retained surfaces and transient decode before materializing the asset.
                    let area = asset.width*asset.height
                    guard reserved+area*12+64*1024*1024 <= 512*1024*1024 else { throw AIGenImage.tooLarge }
                    reserved += area*4
                    return try autoreleasepool { try asset.upright() }
                }
                let bg = try Pro.backgroundAsset(edits).map { try auxiliary($0,outfit:false) }
                let outfit = try Pro.outfitAsset(edits).map { try auxiliary($0,outfit:true) }
                let base = try autoreleasepool { try AIGenImage.clean(source.upright(document:doc)) }
                let analysis: PortraitAnalysis? = Pro.needsPortraitAnalysis(edits)
                    ? try analysisForEdit(id,base:max(base.width,base.height) <= 1600 ? base :
                                          source.upright(limit:1600,document:doc),pro:edits) : nil
                let rendered = try Pro.render(base,v:v,pro:edits,jpeg:false,analysis:analysis,bgImage:bg,
                                              outfitImage:outfit,missingBgFallback:false,preview:false)
                result = try applyStickers(rendered,pro:edits)
            }
            try AIGenImage.checkCanvas(result.width,result.height)
            return try AIGenImage.clean(result)
        } catch let error as AIError { throw error }
        catch { throw AIError("SOURCE_CHANGED","原片或依赖素材不可用，或当前调整无法安全合并，请检查后再试。") }
    }

    func registerGeneration(_ result: AIGenResult, directory: URL) throws -> Object {
        do {
            try AIGenImage.checkPNG(result.png,width:result.width,height:result.height)
            guard directory.lastPathComponent == "generated" else { throw AIError.storage }
            let pathName = directory.path
            let directory = (pathName.hasPrefix("/var/") || pathName.hasPrefix("/tmp/"))
                ? URL(fileURLWithPath:"/private"+pathName,isDirectory:true) : directory
            try Stage4Data.validate(directory,create:true)
            var dir = stat()
            guard lstat(directory.path,&dir) == 0, dir.st_uid == geteuid(), dir.st_mode & 0o077 == 0 else {
                throw AIError.storage
            }
            let id = "bg-"+UUID().uuidString, name = "生成结果.png"
            let digest = ProjectDisk.digest(result.png)
            let target = directory.appendingPathComponent(UUID().uuidString+".png")
            var inode = stat()
            let path = try Local.publish(result.png,as:target) { temp in
                let fd = Darwin.open(temp.path,O_RDONLY|O_NOFOLLOW_ANY|O_NONBLOCK|O_CLOEXEC)
                guard fd >= 0 else { throw AIError.storage }
                defer { close(fd) }
                guard fstat(fd,&inode) == 0, inode.st_size == result.png.count,
                      inode.st_mode & S_IFMT == S_IFREG, inode.st_nlink == 1, inode.st_uid == geteuid(),
                      fchmod(fd,0o600) == 0, fsync(fd) == 0 else { throw AIError.storage }
                let check = try Original(temp,auxiliary:true)
                guard check.isPNG, check.input.data == result.png, check.sha256 == digest,
                      check.width == result.width, check.height == result.height,
                      check.input.depth == 8, check.input.orientation == .up else { throw AIError.storage }
                _ = try check.input.decoded()
                var current = stat()
                guard lstat(temp.path,&current) == 0, current.st_nlink == 1,
                      current.st_ino == inode.st_ino, current.st_dev == inode.st_dev,
                      current.st_mode & 0o777 == 0o600 else { throw AIError.storage }
            }
            let url = URL(fileURLWithPath:path)
            let asset: Object = ["id":id,"name":name,"sha256":digest,"width":result.width,"height":result.height]
            setBackgroundSource(ProjectSource(url:url,sha256:digest,name:name),id:id)
            pendingGeneration = (asset,url,inode.st_dev,inode.st_ino)
            return asset
        } catch { throw AIError("STORAGE","无法安全登记生成结果，原片未更改。") }
    }

    // Called only by the serial Bridge while committing. Never delete by a
    // caller-supplied path, hash alone, or ID from a previous project.
    func rollbackGeneration(_ asset: Object) {
        guard let pending = pendingGeneration, NSDictionary(dictionary:pending.asset).isEqual(to:asset),
              let id = asset["id"] as? String, let source = backgrounds[id],
              source.url == pending.url, source.sha256 == asset["sha256"] as? String,
              !backgrounds.contains(where:{ $0.key != id && $0.value.url == pending.url }),
              !files.values.contains(where:{ $0.url == pending.url }) else { return }
        pendingGeneration = nil
        backgrounds.removeValue(forKey:id)
        backgroundCache.removeAll { $0.id == id }
        let fd = Darwin.open(pending.url.deletingLastPathComponent().path,O_RDONLY|O_NOFOLLOW_ANY|O_DIRECTORY|O_CLOEXEC)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var st = stat()
        let file = pending.url.lastPathComponent
        func matches() -> Bool {
            fstatat(fd,file,&st,AT_SYMLINK_NOFOLLOW) == 0 && st.st_dev == pending.dev &&
            st.st_ino == pending.ino && st.st_nlink == 1 && st.st_mode & S_IFMT == S_IFREG
        }
        guard matches(), let data = try? Local.read(pending.url,limit:96*1024*1024),
              ProjectDisk.digest(data) == source.sha256, matches() else { return }
        _ = unlinkat(fd,file,0)
    }
}

extension Photos {
    func bindLocalResults(_ resolve:@escaping LocalResolve) { localResolver = resolve }

    // A valid matrix sRGB ICC (e.g. LittleCMS) need not have an Apple
    // color-space name. Check D50 primaries and the transfer function, not
    // the editable description. Do not accept profiles with overriding LUTs.
    private static func localSRGB(_ space:CGColorSpace) -> Bool {
        guard space.model == .rgb else { return false }
        if space.name == CGColorSpace.sRGB { return true }
        guard let data = space.copyICCData() as Data?, (132...16*1024*1024).contains(data.count) else { return false }
        if data == srgb.copyICCData() as Data? { return true }
        let b = [UInt8](data)
        func word(_ i:Int)->Int { b[i..<i+4].reduce(0){$0*256+Int($1)} }
        func tag(_ i:Int)->String { String(decoding:b[i..<i+4],as:UTF8.self) }
        let n = word(128)
        guard word(0)==b.count, tag(16)=="RGB ", tag(20)=="XYZ ", n<=128,132+12*n<=b.count else { return false }
        let primaries:[String:[Double]] = ["rXYZ":[0.43604,0.22249,0.01392],
            "gXYZ":[0.38511,0.71690,0.09706],"bXYZ":[0.14305,0.06061,0.71391],
            "wtpt":[0.9642,1,0.8249]]
        var found = Set<String>()
        for i in 0..<n {
            let at = 132+12*i, key = tag(at), start = word(at+4), size = word(at+8)
            guard size>=8, start>=132+12*n,start+size<=b.count,found.insert(key).inserted else { return false }
            var expected:[Double], offset:Int
            if let xyz = primaries[key] {
                guard tag(start)=="XYZ " else { return false }
                expected = xyz; offset = 8
            } else if ["rTRC","gTRC","bTRC"].contains(key) {
                guard tag(start)=="para",size>=12,word(start+8)==3<<16 || word(start+8)==4<<16 else { return false }
                expected = [2.4,1/1.055,0.055/1.055,1/12.92,0.04045]
                if word(start+8)==4<<16 { expected += [0,0] }
                offset = 12
            } else {
                guard ["desc","cprt","chad","chrm","dmnd","dmdd","tech","vued","view","meas","lumi"].contains(key)
                else { return false }
                continue
            }
            guard size>=offset+4*expected.count else { return false }
            for (k,value) in expected.enumerated() {
                if abs(Double(word(start+offset+4*k))/65536-value)>0.00015 { return false }
            }
        }
        return found.isSuperset(of:["rXYZ","gXYZ","bXYZ","wtpt","rTRC","gTRC","bTRC"])
    }

    static func checkLocalOriginal(_ input:MainImage) throws {
        guard !input.precision.needs8BitConfirmation, !input.gainMap, input.depth == 8 else {
            throw AIError("HIGH_DEPTH","本地工具仅支持 8 位 sRGB，请先另存兼容副本。")
        }
        try LocalRaster.budget(LocalRaster.count(input.width,input.height)*24+64*1024*1024)
        let decoded = try input.decoded()
        guard decoded.bitsPerComponent == 8, let space = decoded.colorSpace, localSRGB(space)
        else { throw AIError("UNSUPPORTED","无法确认原片为 sRGB，请先转换到 sRGB。") }
    }

    // No cache by photo ID. Every call verifies the original and the complete
    // immutable result, including the resolver's current project membership.
    private func localInput(_ id:String,_ original:Original,_ raw:Object) throws -> (CGImage,Object) {
        try Self.checkLocalOriginal(original.input)
        var edits = raw
        guard let ref = edits.removeValue(forKey:"localResult") as? Object,
              ref["originDigest"] as? String == original.sha256,
              edits["generated"] == nil, edits["psdLayers"] == nil,
              let resolve = localResolver else { throw LocalRaster.invalid }
        _ = try LocalResult.validate(ref)
        let p = try resolve(id,ref)
        guard ref["width"] as? Int == p.width, ref["height"] as? Int == p.height else { throw LocalRaster.invalid }
        let n = try LocalRaster.count(p.width,p.height)
        try LocalRaster.budget(20*n)
        let bytes = try LocalRaster.encode(width:p.width,height:p.height,channels:4,body:p.rgba)
        guard hex(SHA256.hash(data:bytes)) == ref["resultDigest"] as? String else { throw LocalRaster.invalid }
        try Pro.validate(edits)
        return (try AIGenImage.bitmap(p.rgba,p.width,p.height),edits)
    }

    private static func analysisImage(_ image:CGImage) throws -> CGImage {
        let edge = max(image.width,image.height)
        if edge<=1600 { return image }
        func side(_ n:Int)->Int { max(1,(n*1600+edge/2)/edge) }
        guard let small = try bitmap(image,width:side(image.width),height:side(image.height)).makeImage()
        else { throw LocalRaster.unsupported }
        return small
    }

    private func localRender(_ image:CGImage,_ v:Any?,_ edits:Object,_ analysis:PortraitAnalysis?) throws -> CGImage {
        if try Pro.preservesLayers(v:v,pro:edits) { return image }
        let bg = try Pro.backgroundAsset(edits).map { try checkedBackground($0).upright() }
        let outfit = try Pro.outfitAsset(edits).map { try checkedBackground($0,outfit:true).upright() }
        return try Pro.render(image,v:v,pro:edits,jpeg:false,analysis:analysis,bgImage:bg,outfitImage:outfit)
    }

    private func localOutput(_ id:String,_ original:Original,_ v:Any?,_ pro:Object,
                             _ format:Format,_ icc:String,_ bg:RGBColor?,_ watermark:Any?) throws -> CGImage {
        guard icc == "srgb",format == .png || format == .jpeg else { throw LocalRaster.unsupported }
        let (source,edits) = try localInput(id,original,pro)
        if (pro["localResult"] as? Object)?["lockAsset"] != nil {
            guard try Pro.preservesLayers(v:v,pro:edits), !StickerRender.hasStickers(edits) else {
                throw LocalRaster.unsupported
            }
        }
        let analysis = try Pro.needsPortraitAnalysis(edits) ? PortraitVision.checked(Self.analysisImage(source)):nil
        var image = try localRender(source,v,edits,analysis)
        if format == .jpeg && Original.hasTranslucentPixels(image) {
            guard let bg else { throw Failure("透明图像导出 JPEG 请先选底色，或改用 PNG。") }
            let pixels = try Raster(image.width,image.height)
            pixels.context.setBlendMode(.copy)
            pixels.context.draw(image,in:CGRect(x:0,y:0,width:image.width,height:image.height))
            pixels.composite(bg)
            guard let flat = pixels.context.makeImage() else { throw LocalRaster.unsupported }
            image = flat
        }
        image = try applyStickers(image,pro:edits)
        try WatermarkRender.validate(watermark)
        return try WatermarkRender.apply(image,watermark:watermark,asset:watermarkImage(watermark))
    }

    private func localSource(_ id:String,_ v:[Int],_ pro:Object,_ inherited:Data,
                             _ check:LocalCheck) throws -> (LocalBase,LocalScene) {
        try check()
        _ = try Color(v)
        let (entry,original) = try verified(id)
        let source:CGImage, edits:Object
        if pro["localResult"] != nil {
            (source,edits) = try localInput(id,original,pro)
            if (pro["localResult"] as? Object)?["lockAsset"] != nil {
                guard try Pro.preservesLayers(v:v,pro:edits) else { throw LocalRaster.unsupported }
            }
        } else {
            try Self.checkLocalOriginal(original.input)
            if let g = try generatedBase(id,pro,verifiedEntry:entry) {
                let (b,s) = try g.photos.localSource(id,v,g.pro,inherited,check)
                return (LocalBase(pixels:b.pixels,originDigest:original.sha256,protection:b.protection),s)
            }
            edits = pro
            source = try original.upright(document:original.document(edits))
        }
        try Pro.validate(edits)
        try LocalRaster.budget(LocalRaster.count(source.width,source.height)*36+192*1024*1024)
        let small = try Self.analysisImage(source)
        try check()
        let analysis = try PortraitVision.checked(small)
        try check()
        guard let rects = try? AIGenImage.faceBoxes(small) else { throw LocalRaster.analysisFailed }
        let scene = try Pro.localScene(source,pro:edits,analysis:analysis,detected:rects,inherited:inherited,check:check)
        try check()
        let image = try localRender(source,v,edits,analysis)
        let n = try LocalRaster.count(image.width,image.height)
        guard scene.automatic.count == n else { throw LocalRaster.unsupported }
        let data = try AIGenImage.raster(image,image.width,image.height)
        let hard = try LocalRaster.union(scene.automatic,scene.persistent,check)
        return (LocalBase(pixels:LocalPixels(width:image.width,height:image.height,rgba:data),
                          originDigest:original.sha256,protection:hard),scene)
    }

    func localBase(id:String,v:[Int],pro:Object,task:String) throws -> LocalBase {
        guard task == "remove" || task == "upscale" else { throw AIError.invalid }
        guard (pro["localResult"] as? Object)?["lockAsset"] == nil else { throw LocalRaster.unsupported }
        let (base,scene) = try localSource(id,v,pro,Data(),{})
        if task == "remove" { return base }
        guard !scene.persistent.contains(255) else { throw LocalRaster.unsupported }
        return LocalBase(pixels:base.pixels,originDigest:base.originDigest,protection:Data())
    }

    func localTargets(id:String,v:[Int],pro:Object) throws -> Object {
        let (_,s) = try localSource(id,v,pro,Data(),{})
        return ["faces":s.labels,"persons":s.persons,"background":!s.matte.isEmpty && s.matte.contains(0)]
    }

    func localFrame(id:String,v:[Int],pro:Object,plan:Object,inherited:Data,check:LocalCheck) throws -> LocalFrame {
        let lock = (pro["localResult"] as? Object)?["lockAsset"] as? String
        guard (lock == nil) == inherited.isEmpty else { throw LocalRaster.invalid }
        let (base,scene) = try localSource(id,v,pro,inherited,check)
        if let lock {
            let body = try LocalRaster.encode(width:base.pixels.width,height:base.pixels.height,channels:1,body:inherited)
            guard inherited.contains(255), LocalResult.sha(body) == lock else { throw LocalRaster.invalid }
        }
        return try LocalRaster.frame(base,scene,plan,check)
    }
}
