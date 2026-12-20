import Foundation
import CoreGraphics

struct PSDLayer {
    let id: String
    let name: String
    let x: Int
    let y: Int
    let width: Int
    let height: Int
    let visible: Bool
    let opacity: Int
    let blend: String
    let rgba: Data
}

struct PSDDocument {
    let width: Int
    let height: Int
    let layers: [PSDLayer]
    let icc: Data?
    let warnings: [String]
}

enum PSDCodec {
    private static let byteLimit = 128 * 1024 * 1024
    private static let iccLimit = 16 * 1024 * 1024
    private static let limit = Failure("PSD 超出 128 MiB、画布 2400 万像素、单边 30000、64 层或累计 4800 万像素限制，请缩小画布、减少图层或改用其他格式。")
    private static let invalid = Failure("PSD 数据截断、长度或对齐无效。")
    private static let profileError = Failure("PSD 的 ICC 损坏或不是有效的 RGB 颜色描述文件。")
    private static let modes = ["normal":"norm","multiply":"mul ","screen":"scrn","overlay":"over","softLight":"sLit"]
    private static let targets = ["srgb":CGColorSpace.sRGB,"displayP3":CGColorSpace.displayP3,"adobeRGB":CGColorSpace.adobeRGB1998]

    private static func canvas(_ w: Int, _ h: Int) throws {
        guard (1...30000).contains(w), (1...30000).contains(h), w*h <= 24_000_000 else { throw limit }
    }

    // Width and height derived from signed Int32 endpoints in 64-bit Int.
    private static func rectangle(_ w: Int, _ h: Int, _ total: inout Int) throws {
        guard w >= 0, h >= 0 else { throw Failure("PSD 图层矩形坐标反向。") }
        guard w <= 30000, h <= 30000, total + w*h <= 48_000_000 else { throw limit }
        total += w*h
    }

    // Each child cursor borrows exactly one declared range from the input.
    // No pointer leaves decode's withUnsafeBytes scope.
    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var offset = 0
        var left: Int { bytes.count - offset }

        mutating func take(_ count: Int) throws -> Reader {
            guard count >= 0, count <= left else { throw invalid }
            let start = offset
            offset += count
            return Reader(bytes: UnsafeRawBufferPointer(rebasing: bytes[start..<offset]))
        }
        mutating func block() throws -> Reader { let n = try u32(); return try take(n) }
        mutating func byte() throws -> Int {
            guard left > 0 else { throw invalid }
            offset += 1
            return Int(bytes[offset-1])
        }
        mutating func u16() throws -> Int {
            guard left >= 2 else { throw invalid }
            offset += 2
            return Int(bytes.loadUnaligned(fromByteOffset: offset-2, as: UInt16.self).bigEndian)
        }
        mutating func i16() throws -> Int { Int(Int16(bitPattern: UInt16(try u16()))) }
        mutating func u32() throws -> Int {
            guard left >= 4 else { throw invalid }
            offset += 4
            return Int(bytes.loadUnaligned(fromByteOffset: offset-4, as: UInt32.self).bigEndian)
        }
        mutating func i32() throws -> Int { Int(Int32(bitPattern: UInt32(try u32()))) }
        mutating func key() throws -> String {
            let part = try take(4)
            return String(decoding: part.bytes, as: UTF8.self)
        }
        mutating func padding(_ n: Int) throws {
            guard try take(n).bytes.allSatisfy({ $0 == 0 }) else { throw invalid }
        }
        mutating func pascal(_ alignment: Int) throws -> String {
            let n = try byte()
            let b = try take(n).bytes
            try padding((alignment - (n+1)%alignment)%alignment)
            return String(bytes: b, encoding: .utf8) ?? String(bytes: b, encoding: .macOSRoman) ?? ""
        }
    }

    private static func space(_ icc: Data?) throws -> CGColorSpace {
        guard let icc else {
            guard let s = CGColorSpace(name: CGColorSpace.sRGB) else { throw profileError }
            return s
        }
        guard icc.count <= iccLimit else { throw Failure("PSD 的 ICC 超过 16 MiB，请转换为标准 RGB 配置。") }
        try icc.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var r = Reader(bytes: b)
            guard b.count >= 132, try r.u32() == b.count else { throw profileError }
            r.offset = 16
            guard try r.key() == "RGB " else { throw profileError }
            r.offset = 36
            guard try r.key() == "acsp" else { throw profileError }
            r.offset = 128
            let count = try r.u32()
            guard count > 0, count <= r.left/12 else { throw profileError }
            for _ in 0..<count {
                _ = try r.u32()
                let at = try r.u32(), size = try r.u32()
                guard at >= 132 + 12*count, at%4 == 0, size >= 8, size <= b.count-at else { throw profileError }
            }
        }
        guard let s = CGColorSpace(iccData: icc as CFData), s.model == .rgb else { throw profileError }
        return s
    }

    private static func profile(_ resources: inout Reader, _ warnings: inout [String]) throws -> Data? {
        var icc: Data?
        while resources.left > 0 {
            guard try resources.key() == "8BIM" else { throw Failure("PSD 图像资源签名无效。") }
            let id = try resources.u16()
            _ = try resources.pascal(2)
            let b = try resources.block().bytes
            try resources.padding(b.count%2)
            if id == 0x040f {
                guard b.count <= iccLimit else { throw Failure("PSD 的 ICC 超过 16 MiB，请转换为标准 RGB 配置。") }
                guard icc == nil else { throw Failure("PSD 含重复的 ICC，无法确定颜色空间。") }
                icc = Data(b)
                _ = try space(icc)
            }
        }
        if icc == nil { warnings.append("PSD 未嵌入 ICC，按 sRGB 打开。") }
        return icc
    }

    private enum Feature: String, CaseIterable {
        case text = "文字", smart = "智能对象", shape = "矢量形状或填充", adjust = "调整层"
        case style = "图层样式", unknown = "未知附加特性"
    }

    // Tags are opaque. We never follow an embedded link or try to execute a descriptor.
    private static func tags(_ data: inout Reader, name: inout String, global: Bool = false) throws -> Set<Feature> {
        var features = Set<Feature>(), unicode = false
        while data.left > 0 {
            guard try data.key() == "8BIM" else { throw Failure("PSD 图层附加信息签名无效或不支持 PSB。") }
            let key = try data.key()
            var block = try data.block()
            let align = global ? 4 : 2
            try data.padding((align-block.left%align)%align)
            switch key {
            case "luni":
                let n = try block.u32()
                guard !unicode, n <= block.left/2, block.left - 2*n <= 2,
                      let s = String(bytes: try block.take(2*n).bytes, encoding: .utf16BigEndian)
                else { throw Failure("PSD 图层 Unicode 名称无效。") }
                try block.padding(block.left)
                unicode = true
                name = s
            case "TySh","tySh": features.insert(.text)
            case "SoLd","SoLE","PlLd","plLd": features.insert(.smart)
            case "SoCo","GdFl","PtFl","vscg","vogk","vstk","vsmd","vowv": features.insert(.shape)
            case "brit","levl","curv","expA","vibA","hue ","hue2","blnc","blwh","phfl","mixr","clrL",
                 "nvrt","post","thrs","grdm","selc","CgEd","cAdj": features.insert(.adjust)
            case "lfx2","lrFX","lmfx": features.insert(.style)
            case "vmsk","vsms": throw Failure("暂不支持 PSD 矢量蒙版。")
            case "lsct","lsdk": throw Failure("暂不支持 PSD 图层分组。")
            case "Layr","Lr16","Lr32","Mt16","Mt32","Mtrn","Alph","FMsk":
                throw Failure("PSD 包含额外图层数据、专色或通道歧义。")
            case "lyid","lclr","lnsr","shmd","fxrp","clbl","infx","knko","lspf","iOpa":
                features.insert(.unknown)
            default: features.insert(.unknown)
            }
        }
        return features
    }

    private struct Record {
        let name: String, x: Int, y: Int, w: Int, h: Int, opacity: Int, visible: Bool, blend: String
        let channels: [(id: Int, size: Int)]
        let skip: Bool
    }

    private static func record(_ input: inout Reader, _ total: inout Int, _ warnings: inout [String]) throws -> Record {
        let y = try input.i32(), x = try input.i32(), bottom = try input.i32(), right = try input.i32()
        let w = right-x, h = bottom-y
        try rectangle(w,h,&total)
        let n = try input.u16()
        guard n <= 4 else { throw Failure("PSD 图层含额外通道、专色或栅格蒙版。") }
        var channels: [(id: Int, size: Int)] = []
        for _ in 0..<n {
            let id = try input.i16(), size = try input.u32()
            if id == -2 || id == -3 { throw Failure("暂不支持 PSD 栅格蒙版通道。") }
            guard (-1...2).contains(id) else { throw Failure("PSD 图层含额外通道或专色。") }
            guard !channels.contains(where: { $0.id == id }) else { throw Failure("PSD 图层通道重复。") }
            guard size >= 2 else { throw invalid }
            channels.append((id,size))
        }
        guard try input.key() == "8BIM" else { throw Failure("PSD 图层签名无效。") }
        let mode = try input.key()
        if mode == "pass" { throw Failure("不支持 PSD 分组穿透混合模式。") }
        guard let blend = modes.first(where: { $0.value == mode })?.key else {
            throw Failure("不支持 PSD 混合模式「\(mode)」。")
        }
        let opacity = try input.byte()
        guard try input.byte() == 0 else { throw Failure("暂不支持 PSD 剪贴图层。") }
        let flags = try input.byte()
        try input.padding(1)
        var extra = try input.block()
        guard try extra.block().left == 0 else { throw Failure("暂不支持 PSD 栅格蒙版。") }
        let ranges = try extra.block()
        guard ranges.left%8 == 0 else { throw invalid }
        var name = try extra.pascal(4)
        let features = try tags(&extra, name: &name)
        let label = "「" + String(name.prefix(60)) + "」"
        let recognized = !features.isDisjoint(with: [.text,.smart,.shape,.adjust])
        let empty = w*h == 0
        let skip = recognized && (empty || n == 0)
        guard (n == 0 && (skip || empty)) || (0...2).allSatisfy({ c in channels.contains { $0.id == c } })
        else { throw Failure("PSD 图层\(label)缺少必要 RGB 通道。") }
        for f in Feature.allCases where features.contains(f) {
            if skip {
                warnings.append("已跳过\(label)的\(f.rawValue)，没有可用像素，合成效果可能不同。")
            } else if f == .unknown {
                warnings.append("\(label)含未知附加特性，未保留。")
            } else {
                warnings.append("\(label)含\(f.rawValue)，仅保留像素，不能编辑\(f.rawValue)。")
            }
        }
        return Record(name:name,x:x,y:y,w:w,h:h,opacity:opacity,visible:flags & 2 == 0,blend:blend,channels:channels,skip:skip)
    }

    // A nil sink validates the same row tables and runs without allocating pixels.
    private static func unpack(_ src: inout Reader, w: Int, h: Int, ids: [Int],
                               to dst: UnsafeMutableRawBufferPointer?) throws {
        let compression = try src.u16()
        guard compression < 2 else {
            throw Failure(compression <= 3 ? "暂不支持 PSD ZIP 压缩。" : "PSD 压缩方式无效。")
        }
        var table = try src.take(compression == 1 ? 2*h*ids.count : 0)
        if compression == 0 {
            guard src.left == w*h*ids.count else { throw invalid }
            if dst == nil { src.offset += src.left; return }
        }
        let malformed = Failure("PSD RLE 行长度、数据或解码宽度无效。")
        for id in ids {
            let channel = id == -1 ? 3 : id
            for y in 0..<h {
                let base = 4*y*w + channel
                if compression == 0 {
                    let row = try src.take(w).bytes
                    if let dst { for x in 0..<w { dst[base+x*4] = row[x] } }
                    continue
                }
                let size = try table.u16()
                var row = try src.take(size)
                var x = 0
                while row.left > 0 {
                    let code = try row.byte()
                    if code == 128 { continue }
                    let count = code < 128 ? code+1 : 257-code
                    guard count <= w-x else { throw malformed }
                    if code < 128 {
                        let bytes = try row.take(count).bytes
                        if let dst { for i in 0..<count { dst[base+4*(x+i)] = bytes[i] } }
                    } else {
                        let value = UInt8(try row.byte())
                        if let dst { for i in 0..<count { dst[base+4*(x+i)] = value } }
                    }
                    x += count
                }
                guard x == w else { throw malformed }
            }
        }
        guard src.left == 0 else { throw invalid }
    }

    static func decode(_ data: Data) throws -> PSDDocument {
        guard data.count <= byteLimit else { throw limit }
        return try data.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var file = Reader(bytes:b)
            guard try file.key() == "8BPS" else { throw Failure("PSD 文件签名无效。") }
            guard try file.u16() == 1 else { throw Failure("仅支持 PSD 版本 1，不支持 PSB。") }
            try file.padding(6)
            let channels = try file.u16(), h = try file.u32(), w = try file.u32()
            try canvas(w,h)
            guard try file.u16() == 8 else { throw Failure("PSD 仅支持每通道 8 位。") }
            guard try file.u16() == 3 else { throw Failure("PSD 仅支持 RGB，不支持 CMYK、Lab 等模式。") }
            guard channels == 3 || channels == 4 else { throw Failure("PSD 仅支持 RGB 或 RGBA，不支持额外通道或专色。") }
            guard try file.block().left == 0 else { throw Failure("RGB PSD 颜色模式数据长度无效。") }
            var warnings: [String] = []
            var resources = try file.block()
            let icc = try profile(&resources,&warnings)
            var section = try file.block()
            var records: [Record] = [], total = 0, body = Reader(bytes: UnsafeRawBufferPointer(start:nil,count:0))
            if section.left > 0 {
                var info = try section.block()
                if info.left > 0 {
                    let count = try info.i16()
                    guard abs(count) <= 64 else { throw limit }
                    guard count == 0 || (count < 0) == (channels == 4) else {
                        throw Failure("PSD 合成透明度标记与通道数不符，存在专色或通道歧义。")
                    }
                    for _ in 0..<abs(count) { records.append(try record(&info,&total,&warnings)) }
                    body = info
                    for layer in records {
                        for channel in layer.channels {
                            var plane = try info.take(channel.size)
                            try unpack(&plane,w:layer.w,h:layer.h,ids:[channel.id],to:nil)
                        }
                    }
                    try info.padding(info.offset%2)
                    guard info.left == 0 else { throw invalid }
                }
                if section.left > 0 {
                    guard try section.block().left == 0 else { throw Failure("暂不支持 PSD 全局蒙版。") }
                    var name = ""
                    let list = try tags(&section,name:&name,global:true)
                    for f in Feature.allCases where list.contains(f) { warnings.append("PSD 全局\(f.rawValue)未保留。") }
                }
            }
            var layers: [PSDLayer] = []
            let ids = Array(0..<channels)
            var merged = file
            try unpack(&merged,w:w,h:h,ids:ids,to:nil)
            if records.isEmpty {
                var rgba = Data(repeating:255,count:w*h*4)
                try rgba.withUnsafeMutableBytes { try unpack(&file,w:w,h:h,ids:ids,to:$0) }
                layers.append(PSDLayer(id:"psd-0",name:"合成图",x:0,y:0,width:w,height:h,visible:true,opacity:255,blend:"normal",rgba:rgba))
                warnings.append("此文件只有合成图，已作为单个像素层打开")
            } else {
                for (index, layer) in records.enumerated() {
                    if layer.skip {
                        for c in layer.channels { _ = try body.take(c.size) }
                        continue
                    }
                    var rgba = Data(repeating:255,count:4*layer.w*layer.h)
                    try rgba.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                        for channel in layer.channels {
                            var plane = try body.take(channel.size)
                            try unpack(&plane,w:layer.w,h:layer.h,ids:[channel.id],to:dst)
                        }
                    }
                    layers.append(PSDLayer(id:"psd-\(index)",name:layer.name,x:layer.x,y:layer.y,width:layer.w,
                                           height:layer.h,visible:layer.visible,opacity:layer.opacity,blend:layer.blend,rgba:rgba))
                }
                guard layers.contains(where: { $0.width*$0.height > 0 }) || !records.contains(where: \.skip)
                else { throw Failure("PSD 的文字、形状、智能对象或调整层没有可用像素层。") }
            }
            return PSDDocument(width:w,height:h,layers:layers,icc:icc,warnings:warnings)
        }
    }

    private static func validate(_ d: PSDDocument) throws -> CGColorSpace {
        try canvas(d.width,d.height)
        guard (1...64).contains(d.layers.count) else { throw limit }
        var total = 0
        for l in d.layers {
            try rectangle(l.width,l.height,&total)
            guard Int32(exactly:l.x) != nil, Int32(exactly:l.y) != nil,
                  Int32(exactly:l.x+l.width) != nil, Int32(exactly:l.y+l.height) != nil,
                  (0...255).contains(l.opacity), l.rgba.count == 4*l.width*l.height else {
                throw Failure("PSD 图层坐标、像素长度或不透明度无效。")
            }
            guard modes[l.blend] != nil else { throw Failure("不支持的 PSD 混合模式。") }
        }
        return try space(d.icc)
    }

    private static func blend(_ mode: String, _ b: Double, _ s: Double) -> Double {
        switch mode {
        case "multiply": return b*s
        case "screen": return b+s-b*s
        case "overlay": return b <= 0.5 ? 2*b*s : 1-2*(1-b)*(1-s)
        case "softLight":
            if s <= 0.5 { return b-(1-2*s)*b*(1-b) }
            let d = b <= 0.25 ? ((16*b-12)*b+4)*b : sqrt(b)
            return b+(2*s-1)*(d-b)
        default: return s // normal, validated at entry
        }
    }

    // Source-over on straight samples. Only the overlap sees the blend function.
    // Accumulate in short strips to avoid a 32-byte-per-pixel full-size canvas.
    private static func merge(_ layers: [PSDLayer], w: Int, h: Int) -> Data {
        var output = Data(count:4*w*h)
        let step = max(1,131072/w)
        output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            for y0 in stride(from:0,to:h,by:step) {
                let end = min(h,y0+step)
                var strip = [SIMD4<Double>](repeating:.zero,count:(end-y0)*w)
                for l in layers where l.visible && l.opacity > 0 {
                    let left = max(0,l.x), right = min(w,l.x+l.width)
                    let top = max(y0,l.y), bottom = min(end,l.y+l.height)
                    guard left < right, top < bottom else { continue }
                    let normal = l.blend == "normal"
                    l.rgba.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                        for y in top..<bottom {
                            var i = ((y-l.y)*l.width+left-l.x)*4, j = (y-y0)*w+left
                            for _ in left..<right {
                                let a = Double(Int(src[i+3])*l.opacity)/65025
                                if a > 0 {
                                    var s = SIMD4(Double(src[i])/255,Double(src[i+1])/255,Double(src[i+2])/255,a)
                                    let b = strip[j]
                                    if b.w > 0 {
                                        let back = b.w*(1-a), alpha = a+back
                                        if !normal {
                                            for c in 0..<3 { s[c] += b.w*(blend(l.blend,b[c],s[c])-s[c]) }
                                        }
                                        s = (s*a+b*back)/alpha
                                        s.w = alpha
                                    }
                                    strip[j] = s
                                }
                                i += 4
                                j += 1
                            }
                        }
                    }
                }
                var off = 4*w*y0
                for px in strip {
                    for c in 0..<4 { out[off+c] = UInt8(clamping:Int((px[c]*255).rounded())) }
                    off += 4
                }
            }
        }
        return output
    }

    private static func image(_ bytes: Data, _ w: Int, _ h: Int, _ s: CGColorSpace,
                              _ alpha: CGImageAlphaInfo) throws -> CGImage {
        let info = CGBitmapInfo.byteOrder32Big.union(CGBitmapInfo(rawValue:alpha.rawValue))
        guard let provider = CGDataProvider(data: bytes as CFData),
              let im = CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:4*w,
                               space:s,bitmapInfo:info,provider:provider,decode:nil,shouldInterpolate:false,
                               intent:.relativeColorimetric) else { throw Failure("无法创建 PSD 像素图。") }
        return im
    }

    static func composite(_ document: PSDDocument) throws -> CGImage {
        let s = try validate(document)
        let w = document.width, h = document.height
        return try image(merge(document.layers,w:w,h:h),w,h,s,.last)
    }

    static func flattened(_ image: CGImage, name: String) throws -> PSDDocument {
        let w = image.width, h = image.height
        try canvas(w,h)
        guard image.bitsPerComponent == 8, let s = image.colorSpace, s.model == .rgb,
              let icc = s.copyICCData() as Data? else { throw Failure("PSD 需要带 ICC 的 8 位 RGB 成片。") }
        _ = try space(icc)
        var pixels = Data(count:4*w*h)
        let order = image.bitmapInfo.intersection(.byteOrderMask)
        if image.alphaInfo == .last, image.bitsPerPixel == 32, image.decode == nil,
           order == .byteOrder32Big || order.isEmpty, image.bytesPerRow == w*4,
           let data = image.dataProvider?.data, CFDataGetLength(data) == pixels.count {
            pixels = data as Data
        } else {
            try pixels.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
                let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
                guard let ctx = CGContext(data:p.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                                          space:s,bitmapInfo:flags) else { throw Failure("无法创建 PSD 成片缓冲区。") }
                ctx.setBlendMode(.copy)
                ctx.interpolationQuality = .none
                ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
                ctx.flush()
                for i in stride(from:0,to:p.count,by:4) {
                    let a = Int(p[i+3])
                    if a > 0 && a < 255 {
                        for c in 0..<3 { p[i+c] = UInt8(clamping:(Int(p[i+c])*255+a/2)/a) }
                    }
                }
            }
        }
        let layer = PSDLayer(id:"psd-0",name:name,x:0,y:0,width:w,height:h,visible:true,opacity:255,blend:"normal",rgba:pixels)
        return PSDDocument(width:w,height:h,layers:[layer],icc:icc,warnings:[])
    }

    // Convert RGB as opaque, including hidden samples. Alpha is copied separately.
    private static func convert(_ l: PSDLayer, _ source: CGColorSpace, _ target: CGColorSpace) throws -> PSDLayer {
        guard !l.rgba.isEmpty else { return l }
        let w = l.width, h = l.height
        let im = try image(l.rgba,w,h,source,.noneSkipLast)
        var result = Data(count:l.rgba.count)
        try result.withUnsafeMutableBytes { (p: UnsafeMutableRawBufferPointer) in
            let flags = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue
            guard let ctx = CGContext(data:p.baseAddress,width:w,height:h,bitsPerComponent:8,bytesPerRow:4*w,
                                      space:target,bitmapInfo:flags) else { throw Failure("无法建立 PSD 颜色转换缓冲区。") }
            ctx.setBlendMode(.copy)
            ctx.setRenderingIntent(.relativeColorimetric)
            ctx.interpolationQuality = .none
            ctx.draw(im,in:CGRect(x:0,y:0,width:w,height:h))
            ctx.flush()
            l.rgba.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                for i in stride(from:3,to:src.count,by:4) { p[i] = src[i] }
            }
        }
        return PSDLayer(id:l.id,name:l.name,x:l.x,y:l.y,width:w,height:h,visible:l.visible,opacity:l.opacity,blend:l.blend,rgba:result)
    }

    private static func opaque(_ rgba: Data) -> Bool {
        rgba.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
            for i in stride(from:3,to:p.count,by:4) where p[i] != 255 { return false }
            return true
        }
    }

    // If only a three-channel composite fits the file budget, prove coverage
    // before allocating any converted layers or merged image. Match the final
    // byte rounding of merge(), including stacks of partially opaque layers.
    private static func coversCanvas(_ layers: [PSDLayer], _ layouts: [Layout], w: Int, h: Int) -> Bool {
        let visible = zip(layers,layouts).filter { l,_ in
            l.visible && l.opacity > 0 && l.x < w && l.x+l.width > 0 && l.y < h && l.y+l.height > 0
        }
        if visible.contains(where: { l,f in
            f.channels == 3 && l.opacity == 255 && l.x <= 0 && l.y <= 0 && l.x+l.width >= w && l.y+l.height >= h
        }) { return true }
        var row = [Double](repeating:0,count:w)
        for y in 0..<h {
            for x in 0..<w { row[x] = 0 }
            for (l,_) in visible where y >= l.y && y < l.y+l.height {
                l.rgba.withUnsafeBytes { (p: UnsafeRawBufferPointer) in
                    let start = max(0,l.x), end = min(w,l.x+l.width)
                    var i = 4*((y-l.y)*l.width+start-l.x)+3
                    for x in start..<end {
                        let alpha = Double(Int(p[i])*l.opacity)/65025
                        row[x] = alpha+row[x]*(1-alpha)
                        i += 4
                    }
                }
            }
            if row.contains(where: { ($0*255).rounded() < 255 }) { return false }
        }
        return true
    }

    private struct Layout {
        let pascal: Data, units: Int, channels: Int
        var extra: Int { 8 + pascal.count + 16 + units*2 }
        init(_ l: PSDLayer) throws {
            var p = Data(l.name.unicodeScalars.prefix(255).map { UInt8($0.isASCII ? $0.value : 63) })
            p.insert(UInt8(p.count),at:0)
            while p.count%4 != 0 { p.append(0) }
            pascal = p
            units = l.name.utf16.count
            guard units <= byteLimit/2 else { throw limit }
            channels = opaque(l.rgba) ? 3 : 4
        }
        func size(_ area: Int) -> Int { 34 + 6*channels + extra + channels*(area+2) }
    }

    private struct Writer {
        var bytes: Data
        init(_ size: Int) { bytes = Data(capacity:size) }
        mutating func key(_ s: String) { bytes.append(contentsOf:s.utf8) }
        mutating func u16(_ n: Int) {
            var v = UInt16(truncatingIfNeeded:n).bigEndian
            withUnsafeBytes(of:&v) { bytes.append(contentsOf:$0) }
        }
        mutating func u32(_ n: Int) {
            var v = UInt32(truncatingIfNeeded:n).bigEndian
            withUnsafeBytes(of:&v) { bytes.append(contentsOf:$0) }
        }
        mutating func plane(_ rgba: Data, _ channel: Int) {
            let start = bytes.count, n = rgba.count/4
            bytes.count += n
            bytes.withUnsafeMutableBytes { (dst: UnsafeMutableRawBufferPointer) in
                rgba.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    for i in 0..<n { dst[start+i] = src[4*i+channel] }
                }
            }
        }
        mutating func record(_ l: PSDLayer, _ layout: Layout) throws {
            guard let mode = modes[l.blend] else { throw Failure("不支持的 PSD 混合模式。") }
            u32(l.y); u32(l.x); u32(l.y+l.height); u32(l.x+l.width)
            u16(layout.channels)
            for id in (3-layout.channels)...2 { u16(id); u32(2+l.width*l.height) }
            key("8BIM"); key(mode)
            bytes.append(contentsOf:[UInt8(l.opacity),0,l.visible ? 0 : 2,0])
            u32(layout.extra)
            u32(0); u32(0)
            bytes.append(layout.pascal)
            key("8BIMluni"); u32(4+layout.units*2); u32(layout.units)
            for unit in l.name.utf16 { u16(Int(unit)) }
        }
    }

    // Both consumers use the same straight RGBA8 bytes. Converting a source
    // composite instead would clip out-of-gamut colors after blending.
    private struct PreparedOutput {
        let target: CGColorSpace
        let icc, merged: Data
        let layers: [PSDLayer]
        let layout: [Layout]
        let resources, section, layerInfo, pad, count, size: Int
    }

    private static func prepare(_ document: PSDDocument, output: String) throws -> PreparedOutput {
        let source = try validate(document)
        guard let name = targets[output], let target = CGColorSpace(name:name),
              let icc = target.copyICCData() as Data?, icc.count <= iccLimit else {
            throw Failure("请选择 PSD 目标空间 sRGB、Display P3 或 Adobe RGB。")
        }
        _ = try space(icc)
        let w = document.width, h = document.height
        let layout = try document.layers.map(Layout.init)
        let resources = 12+icc.count+icc.count%2
        var length = 2
        for (l,f) in zip(document.layers,layout) { length += f.size(l.width*l.height) }
        let pad = length%2
        let layerInfo = length+pad
        let section = 8+layerInfo
        let overhead = 26+4+4+resources+4+section+2
        guard overhead+3*w*h <= byteLimit else { throw limit }

        // Alpha does not change under conversion. Only a borderline file needs
        // a separate coverage pass to decide the byte budget before conversion.
        if overhead+4*w*h > byteLimit {
            guard coversCanvas(document.layers, layout, w:w, h:h) else { throw limit }
        }
        let layers: [PSDLayer]
        if document.icc == icc || CFEqual(source,target) {
            layers = document.layers
        } else {
            guard HighPrecision.canRender(source, to: target) else { throw profileError }
            layers = try document.layers.map { try convert($0,source,target) }
        }
        let merged = merge(layers,w:w,h:h)
        let count = opaque(merged) ? 3 : 4
        let size = overhead + count*w*h
        guard size <= byteLimit else { throw limit }
        return PreparedOutput(target:target,icc:icc,merged:merged,layers:layers,layout:layout,
                              resources:resources,section:section,layerInfo:layerInfo,pad:pad,count:count,size:size)
    }

    static func previewComposite(_ document: PSDDocument, output: String) throws -> CGImage {
        let prepared = try prepare(document,output:output)
        return try image(prepared.merged,document.width,document.height,prepared.target,.last)
    }

    static func encode(_ document: PSDDocument, output: String) throws -> Data {
        let prepared = try prepare(document,output:output)
        let w = document.width, h = document.height
        let layers = prepared.layers, layout = prepared.layout, icc = prepared.icc
        let count = prepared.count, size = prepared.size
        var out = Writer(size)
        out.key("8BPS"); out.u16(1); out.u32(0); out.u16(0)
        out.u16(count); out.u32(h); out.u32(w); out.u16(8); out.u16(3)
        out.u32(0); out.u32(prepared.resources)
        out.key("8BIM"); out.u16(0x040f); out.u16(0); out.u32(icc.count)
        out.bytes.append(icc)
        if icc.count%2 != 0 { out.bytes.append(0) }
        out.u32(prepared.section); out.u32(prepared.layerInfo)
        out.u16(count == 4 ? -layers.count : layers.count)
        for (l,f) in zip(layers,layout) { try out.record(l,f) }
        for (l,f) in zip(layers,layout) {
            for id in (3-f.channels)...2 { out.u16(0); out.plane(l.rgba,id == -1 ? 3 : id) }
        }
        if prepared.pad == 1 { out.bytes.append(0) }
        out.u32(0)
        out.u16(0)
        for id in 0..<count { out.plane(prepared.merged,id) }
        guard out.bytes.count == size else { throw invalid }
        return out.bytes
    }
}
