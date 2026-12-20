import CoreImage
import ImageIO
import UniformTypeIdentifiers

extension Photos {
    static var mainTypes: [UTType] { [.jpeg, .png, .heic, .heif, .tiff, .rawImage] + [UTType("com.adobe.photoshop-image")].compactMap { $0 } }

    static func originalExtension(_ data: Data) throws -> String {
        try MainImage(data).ext
    }
}

struct ExportColor {
    let icc: String
    let confirmed: Bool
    init(_ data: Object) throws {
        guard let target = (data["icc"] ?? "srgb") as? String,
              ["srgb","displayP3","adobeRGB"].contains(target) else { throw Failure("目标色彩空间无效。") }
        icc = target
        if let raw = data["confirm8bit"] {
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID()
            else { throw Failure("请用布尔值确认 8 位导出。") }
            confirmed = flag.boolValue
        } else { confirmed = false }
    }
    static let standard = ExportColor(icc: "srgb", confirmed: false)
    private init(icc: String, confirmed: Bool) { self.icc = icc; self.confirmed = confirmed }

    var space: CFString {
        switch icc {
        case "displayP3": return CGColorSpace.displayP3
        case "adobeRGB": return CGColorSpace.adobeRGB1998
        default: return CGColorSpace.sRGB
        }
    }
}

// Probe bytes, never the extension. Keep the exact bytes supplied to the decoder.
struct MainImage {
    let data: Data
    let source: CGImageSource
    let kind, ext: String
    let width, height, depth: Int
    let orientation: CGImagePropertyOrientation
    let profile: String?
    let embedded: Bool
    let gainMap: Bool
    let psd: PSDDocument?
    // The editing path and the risk of losing source bits are distinct.
    enum Precision {
        case legacy8, legacyWide, high
        var needs8BitConfirmation: Bool { self != .legacy8 }
    }
    var precision: Precision {
        if kind == "jpeg" || kind == "png" || kind == "psd" { return depth > 8 ? .legacyWide : .legacy8 }
        return .high
    }
    var precise: Bool { precision == .high }

    init(_ bytes: Data, pathExtension: String = "") throws {
        let opts = [kCGImageSourceShouldCache:false] as CFDictionary
        guard bytes.count <= 128 * 1024 * 1024 else { throw Failure("原片超过 128 MiB 限制。") }
        if bytes.starts(with:"8BPS".utf8) {
            let doc = try PSDCodec.decode(bytes)
            guard let src = CGImageSourceCreateWithData(bytes as CFData, opts) else {
                throw Failure("无法读取 PSD 容器。")
            }
            psd = doc
            source = src
            data = bytes
            kind = "psd"; ext = "psd"; depth = 8
            width = doc.width; height = doc.height; orientation = .up
            gainMap = false; embedded = doc.icc != nil
            profile = doc.icc.map { data in
                for (name,label) in [(CGColorSpace.sRGB,"sRGB"),(CGColorSpace.displayP3,"Display P3"),
                                     (CGColorSpace.adobeRGB1998,"Adobe RGB")] {
                    if CGColorSpace(name:name)?.copyICCData() as Data? == data { return label }
                }
                return "RGB ICC"
            }
            return
        }
        let extHint = pathExtension.lowercased()
        if extHint == "psd" || extHint == "psb" {
            throw Failure("文件扩展名为 .\(extHint)，但内容不是有效的 PSD 分层文件，已拒绝导入。")
        }
        psd = nil
        guard
              let src = CGImageSourceCreateWithData(bytes as CFData, opts),
              let type = CGImageSourceGetType(src) as String?, let uti = UTType(type),
              CGImageSourceGetStatus(src) == .statusComplete, CGImageSourceGetCount(src) > 0
        else { throw Failure("图片损坏或系统不支持该格式，请选择完整的 JPEG、PNG、HEIC、16 位 TIFF 或相机 RAW。") }
        data = bytes
        source = src
        var icc = false
        switch uti {
        case .jpeg, .png:
            icc = try Container.check(bytes)
            kind = uti == .jpeg ? "jpeg" : "png"
            ext = uti == .jpeg ? "jpg" : "png"
        case .heic, .heif:
            kind = "heic"
            ext = uti == .heic ? "heic" : "heif"
            icc = try Self.heifProfile(bytes)
        case .tiff:
            kind = "tiff"
            ext = "tiff"
            icc = try Self.checkTIFF(bytes)
        default:
            guard uti.conforms(to:.rawImage) else { throw Failure("图片格式不支持，请选择 JPEG、PNG、HEIC、16 位 TIFF 或相机 RAW。") }
            kind = "raw"
            ext = uti.preferredFilenameExtension?.lowercased() ?? "raw"
        }
        embedded = icc
        guard kind == "raw" || CGImageSourceGetCount(src) == 1,
              let p = CGImageSourceCopyPropertiesAtIndex(src,0,opts) as? [CFString:Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int
        else { throw Failure("请选择完整的单张静态原片。") }
        try Self.checkSize(w,h)
        gainMap = (kind == "heic" || kind == "jpeg") && Self.hasGainMap(src)
        if gainMap && kind == "heic" {
            throw Failure("检测到 HEIC 含 HDR 增益图。本批只支持 SDR，请先将副本转换为 SDR。")
        }
        // For untagged JPEG ImageIO synthesizes an sRGB ProfileName even when
        // the file has neither APP2 ICC nor an EXIF colour-space declaration.
        let reported = p[kCGImagePropertyProfileName] as? String
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString:Any]
        let implicitJPEG = kind == "jpeg" && !icc && reported?.hasPrefix("sRGB") == true
            && exif?[kCGImagePropertyExifColorSpace] as? Int != 1
        profile = implicitJPEG ? nil : reported
        // Container.check has already validated the PNG signature and 13-byte IHDR.
        let reportedDepth = p[kCGImagePropertyDepth] as? Int ?? 8
        depth = kind == "raw" ? 16 : (kind == "png" ? Int(bytes[bytes.startIndex+24]) : reportedDepth)
        if kind == "tiff", depth != 16 || p[kCGImagePropertyColorModel] as? String != "RGB" {
            throw Failure("本批仅支持单页 RGB 16 位 TIFF。")
        }
        if kind == "raw" {
            let raw = try Self.rawFilter(bytes)
            let native = raw.nativeSize
            guard native.width.isFinite, native.height.isFinite,
                  native.width > 0, native.height > 0, max(native.width,native.height) <= 65500 else { throw Self.rawError }
            try Self.checkSize(Int(native.width), Int(native.height))
            orientation = raw.orientation
            (width,height) = orientation.rawValue >= 5 ? (Int(native.height),Int(native.width)) : (Int(native.width),Int(native.height))
        } else {
            orientation = CGImagePropertyOrientation(rawValue:p[kCGImagePropertyOrientation] as? UInt32 ?? 1) ?? .up
            (width,height) = orientation.rawValue >= 5 ? (h,w) : (w,h)
        }
    }

    private static func hasGainMap(_ source: CGImageSource) -> Bool {
        if #available(macOS 15, *),
           CGImageSourceCopyAuxiliaryDataInfoAtIndex(source,0,kCGImageAuxiliaryDataTypeISOGainMap) != nil { return true }
        return CGImageSourceCopyAuxiliaryDataInfoAtIndex(source,0,kCGImageAuxiliaryDataTypeHDRGainMap) != nil
    }

    private static func checkSize(_ w: Int,_ h: Int) throws {
        guard w > 0, h > 0, max(w,h) <= 65500, w*h <= 80_000_000 else {
            throw Failure("原片尺寸异常，最多 8000 万像素，长边不超过 65500。")
        }
    }

    private static let rawError = Failure("RAW 原片不完整或本机不支持该相机的完整显影。请用本机支持的 RAW 或 16 位 TIFF，不能使用内嵌预览。")
    private static func rawFilter(_ bytes: Data) throws -> CIRAWFilter {
        guard let raw = CIRAWFilter(imageData:bytes,identifierHint:nil) else { throw rawError }
        raw.isDraftModeEnabled = false
        raw.scaleFactor = 1
        return raw
    }

    private static let context = CIContext(options:[.workingFormat:CIFormat.RGBAf.rawValue, .cacheIntermediates:false])

    func decoded() throws -> CGImage {
        if let psd { return try PSDCodec.composite(psd) }
        if kind == "raw" {
            let raw = try Self.rawFilter(data)
            guard let image = raw.outputImage, image.extent.size == CGSize(width:width,height:height),
                  let space = CGColorSpace(name:CGColorSpace.displayP3),
                  let result = Self.context.createCGImage(image,from:image.extent,format:.RGBA16,
                                                           colorSpace:space,deferred:false),
                  result.bitsPerComponent == 16, result.width == width, result.height == height
            else { throw Self.rawError }
            return result
        }
        let opts = [kCGImageSourceShouldCacheImmediately:true] as CFDictionary
        guard let cg = CGImageSourceCreateImageAtIndex(source,0,opts),
              CGImageSourceGetStatusAtIndex(source,0) == .statusComplete,
              let space = cg.colorSpace, !precise || (space.model == .rgb && cg.bitsPerComponent >= depth),
              depth <= 8 || cg.bitsPerComponent >= depth,
              !precise || !embedded || profile != nil else {
            throw Failure("原片解码、位深或色彩配置异常，无法保证原始精度。")
        }
        let hdr = Failure("本批只支持 SDR，请先将 HDR 或浮点原片的副本转换为 SDR。")
        if CGColorSpaceUsesITUR_2100TF(space) || cg.bitmapInfo.contains(.floatComponents) { throw hdr }
        if #available(macOS 15, *), cg.contentHeadroom > 1 { throw hdr }
        let swap = orientation.rawValue >= 5
        guard cg.width == (swap ? height : width), cg.height == (swap ? width : height) else {
            throw Failure("原片方向或尺寸异常。")
        }
        if orientation == .up { return cg }
        // Exact EXIF permutations in bottom-left Quartz coordinates. Avoid the
        // half-float working surfaces used by CI for an otherwise lossless turn.
        let w = CGFloat(width), h = CGFloat(height)
        let matrix: CGAffineTransform
        switch orientation {
        case .upMirrored: matrix = .init(a:-1,b:0,c:0,d:1,tx:w,ty:0)
        case .down: matrix = .init(a:-1,b:0,c:0,d:-1,tx:w,ty:h)
        case .downMirrored: matrix = .init(a:1,b:0,c:0,d:-1,tx:0,ty:h)
        case .leftMirrored: matrix = .init(a:0,b:-1,c:-1,d:0,tx:w,ty:h)
        case .right: matrix = .init(a:0,b:-1,c:1,d:0,tx:0,ty:h)
        case .rightMirrored: matrix = .init(a:0,b:1,c:1,d:0,tx:0,ty:0)
        case .left: matrix = .init(a:0,b:1,c:-1,d:0,tx:w,ty:0)
        default: throw Failure("原片方向异常。")
        }
        let opaque = [CGImageAlphaInfo.none,.noneSkipFirst,.noneSkipLast].contains(cg.alphaInfo)
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        let rgb = space.model == .rgb ? space : CGColorSpace(name:CGColorSpace.sRGB)!
        guard let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:16,
                                  bytesPerRow:width*8,space:rgb,
                                  bitmapInfo:CGBitmapInfo.byteOrder16Little.rawValue | alpha.rawValue) else {
            throw Failure("无法分配 16 位方向校正缓冲区。")
        }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.concatenate(matrix)
        ctx.draw(cg,in:CGRect(x:0,y:0,width:cg.width,height:cg.height))
        guard let result = ctx.makeImage(), result.bitsPerComponent == 16 else {
            throw Failure("无法保留原片方向与位深。")
        }
        return result
    }

    var info: Object {
        let raw = kind == "raw"
        let assumed = !raw && !embedded && profile == nil
        var note = raw ? "本机 RAW 全尺寸显影，16 位输出" : "\(depth) 位 \(kind.uppercased())"
        if precision == .legacyWide {
            note += "，旧版预览和专业编辑使用 8 位，JPEG 和 PNG 仅导出 8 位。TIFF 16 位只支持从原片重新计算基础调整。"
        }
        if gainMap { note += "，仅使用 SDR 主图，导出不保留 HDR 增益图" }
        var fields: Object = ["format":kind,"bitDepth":depth,"highPrecision":precise,
                "colorSpace":["name":raw ? "Display P3" : (profile ?? "sRGB"),"hasICC":embedded,"assumed":assumed] as Object,
                "decode":["kind":raw ? "raw-decoded" : "native","note":note]]
        if let psd {
            fields["warnings"] = psd.warnings
            fields["psdLayers"] = psd.layers.map { l -> Object in
                ["id":l.id,"name":l.name,"x":l.x,"y":l.y,"width":l.width,"height":l.height,
                 "visible":l.visible,"opacity":l.opacity,"blend":l.blend]
            }
        }
        return fields
    }

    // ImageIO may label a partial stream complete. Check top-level box lengths first.
    private static func heifProfile(_ data: Data) throws -> Bool {
        try data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Bool in
            let failure = Failure("HEIC 文件缺失或损坏。")
            var i = 0, found = false
            while i < p.count {
                guard p.count-i >= 8 else { throw failure }
                let n = Int(UInt32(bigEndian:p.loadUnaligned(fromByteOffset:i,as:UInt32.self)))
                var count = n == 0 ? p.count-i : n
                if n == 1 {
                    guard p.count-i >= 16, let size = Int(exactly:UInt64(bigEndian:p.loadUnaligned(fromByteOffset:i+8,as:UInt64.self))),
                          size >= 16 else { throw failure }
                    count = size
                }
                guard count >= 8, count <= p.count-i else { throw failure }
                if UInt32(bigEndian:p.loadUnaligned(fromByteOffset:i+4,as:UInt32.self)) == 0x6d657461 {
                    for signature in ["colrprof","colrrICC"] {
                        if let r = data.range(of:Data(signature.utf8),in:i..<i+count) {
                            let start = r.upperBound
                            guard i+count-start >= 128 else { throw failure }
                            let length = Int(UInt32(bigEndian:p.loadUnaligned(fromByteOffset:start,as:UInt32.self)))
                            guard length >= 128, length <= i+count-start,
                                  CGColorSpace(iccData:data.subdata(in:start..<start+length) as CFData) != nil
                            else { throw Failure("HEIC 内嵌 ICC 无法解析。") }
                            found = true
                        }
                    }
                }
                i += count
            }
            return found
        }
    }

    // Validate the primary TIFF strip/tile ranges and embedded ICC before ImageIO draws.
    private static func checkTIFF(_ data: Data) throws -> Bool {
        try data.withUnsafeBytes { (p:UnsafeRawBufferPointer) -> Bool in
            let bad = Failure("TIFF 目录、图像数据或颜色配置损坏。")
            guard p.count >= 8 else { throw bad }
            let little = p[0] == 73
            func word(_ i:Int) -> Int {
                let n = p.loadUnaligned(fromByteOffset:i,as:UInt16.self)
                return Int(little ? n.littleEndian : n.bigEndian)
            }
            func long(_ i:Int) -> Int {
                let n = p.loadUnaligned(fromByteOffset:i,as:UInt32.self)
                return Int(little ? n.littleEndian : n.bigEndian)
            }
            let first = long(4)
            guard word(2) == 42, first <= p.count-2 else { throw bad }
            let end = first+2+word(first)*12
            guard end <= p.count-4, long(end) == 0 else { throw Failure("仅支持完整的单页 TIFF。") }
            var offsets = [Int](), lengths = [Int](), icc = false
            for i in stride(from:first+2,to:end,by:12) {
                let tag = word(i), count = long(i+4)
                if tag == 34675 {
                    let start = long(i+8)
                    guard !icc, count >= 128, count <= p.count-start,
                          let space = CGColorSpace(iccData:data.subdata(in:start..<start+count) as CFData),
                          space.model == .rgb else { throw Failure("TIFF 内嵌 ICC 无法解析。") }
                    icc = true
                }
                guard [273,279,324,325].contains(tag) else { continue }
                let type = word(i+2), size = type == 3 ? 2 : 4
                let start = size*count <= 4 ? i+8 : long(i+8)
                guard type == 3 || type == 4, count > 0, count <= 1_000_000, size*count <= p.count-start else { throw bad }
                let values = (0..<count).map { size == 2 ? word(start+2*$0) : long(start+4*$0) }
                if tag == 273 || tag == 324 { offsets = values } else { lengths = values }
            }
            guard !offsets.isEmpty, offsets.count == lengths.count else { throw bad }
            for (offset,n) in zip(offsets,lengths) where n == 0 || n > p.count-offset { throw bad }
            return icc
        }
    }
}

extension CGImage {
    // Only display proxies and explicitly 8-bit outputs use this conversion.
    func quantized(space: CGColorSpace, fill: RGBColor? = nil) throws -> CGImage {
        let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data:nil,width:width,height:height,bitsPerComponent:8,
                                  bytesPerRow:width*4,space:space,bitmapInfo:info) else {
            throw Failure("无法生成 8 位副本。")
        }
        let rect = CGRect(x:0,y:0,width:width,height:height)
        if let fill {
            ctx.setFillColor(CGColor(srgbRed:CGFloat(fill.r)/255,green:CGFloat(fill.g)/255,blue:CGFloat(fill.b)/255,alpha:1))
            ctx.fill(rect)
        } else { ctx.setBlendMode(.copy) }
        ctx.draw(self,in:rect)
        guard let image = ctx.makeImage() else { throw Failure("无法生成显示副本。") }
        return image
    }

    // Scan in bands at 16 bits so 65534/65535 opacity is not lost to display rounding.
    func hasTransparency() throws -> Bool {
        guard ![CGImageAlphaInfo.none,.noneSkipLast,.noneSkipFirst].contains(alphaInfo) else { return false }
        let info = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let rows = min(height,64)
        guard let space = colorSpace, let ctx = CGContext(data:nil,width:width,height:rows,bitsPerComponent:16,
                                                          bytesPerRow:width*8,space:space,bitmapInfo:info),
              let ptr = ctx.data?.assumingMemoryBound(to:UInt16.self) else { throw Failure("无法核验原图透明通道。") }
        ctx.setBlendMode(.copy)
        for offset in stride(from:0,to:height,by:rows) {
            let y = min(offset,height-rows)
            ctx.draw(self,in:CGRect(x:0,y:-y,width:width,height:height))
            for i in stride(from:3,to:width*rows*4,by:4) where ptr[i] != 65535 { return true }
        }
        return false
    }
}
