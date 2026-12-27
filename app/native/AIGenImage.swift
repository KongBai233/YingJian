import Foundation
import ImageIO
import CryptoKit
import Vision
import Darwin
import zlib

struct AIGenPNG {
    let data: Data
    let width, height: Int
}

struct AIGenFrame {
    let width, height: Int
    let base: Data
    let allowed: Data
    let photo: AIGenPNG
    let mask: AIGenPNG
    let reference: AIGenPNG?
    let featherPx: Int

    init(width: Int, height: Int, base: Data, allowed: Data, photo: AIGenPNG,
         mask: AIGenPNG, reference: AIGenPNG?, featherPx: Int = 0) {
        self.width = width
        self.height = height
        self.base = base
        self.allowed = allowed
        self.photo = photo
        self.mask = mask
        self.reference = reference
        self.featherPx = featherPx
    }
}

struct AIGenResult {
    let png: Data
    let before, after: String
    let width, height: Int
}

enum AIGenImage {
    // A local draft on the photo queue can overlap a previous reply on the
    // model queue. Share one pixel budget across the two, releasing it before
    // any bridge callback, confirmation or transport. Only leaf stages acquire
    // this lock. Helpers (including clean and checkPNG) never re-enter it.
    private static let pixelWork = NSLock()
    private static let mb = 1 << 20
    private static let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    private static let bad = AIError("BAD_RESPONSE", "图片不完整、格式不支持或编辑范围内没有可见变化。")
    private static let maskError = AIError("INVALID_MASK", "请重新圈选有效范围，并保留受保护区域。")
    static let tooLarge = AIError("TOO_LARGE", "图像尺寸或数据量超过生成限制，请缩小画布后重试。")
    private static let tasks = ["outpaint", "generativeRemove", "changeClothes", "backgroundGen"]
    private static let signature: [UInt8] = [137,80,78,71,13,10,26,10]

    static func checkCanvas(_ w: Int, _ h: Int) throws {
        guard (1...8192).contains(w), (1...8192).contains(h), w*h <= 16_000_000 else { throw tooLarge }
    }

    static func asset(_ raw: Any?) throws -> BackgroundAssetRef? {
        guard let raw else { return nil }
        let error = Failure("生成结果引用无效，请重新定位已确认的成片。")
        guard let g = raw as? Object, Set(g.keys) == ["asset","task","source","elapsedMs"],
              let task = g["task"] as? String, tasks.contains(task),
              let src = g["source"] as? Object, Set(src.keys) == ["type","model"],
              let type = src["type"] as? String, ["localImage","cloudImage","simulated"].contains(type),
              let model = src["model"] as? String, model.utf8.count <= 128, !model.contains(".."),
              model.range(of:#"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z"#,options:.regularExpression) != nil,
              model.range(of:#"(?i)\A(?:sk[-_]|gh[pousr]_|github_pat_|xox[baprs]-|AIza|AKIA|ASIA|eyJ)[A-Za-z0-9_-]+|\A(?:api[-_]?key|token|secret|bearer)[-_]|\.(?:jpe?g|png|heic|heif|tiff?|raw|dng|gif|webp|psd|avif|bmp)\z"#,options:.regularExpression) == nil,
              let a = g["asset"] as? Object, Set(a.keys) == ["id","name","sha256","width","height"],
              let id = a["id"] as? String, id.utf8.count == 39, id.hasPrefix("bg-"),
              UUID(uuidString:String(id.dropFirst(3))) != nil, a["name"] as? String == "生成结果.png",
              let sha = a["sha256"] as? String, ProjectDisk.isDigest(sha),
              (try? number(g["elapsedMs"],0...9007199254740991,"elapsedMs")) != nil,
              let w = try? number(a["width"],1...8192,"width"),
              let h = try? number(a["height"],1...8192,"height"), w*h <= 16_000_000
        else { throw error }
        return BackgroundAssetRef(id:id,name:"生成结果.png",sha256:sha)
    }

    // Large transient bitmaps must be released between consecutive drafts.
    // Anonymous mappings are zero-filled and returned to the VM at last use,
    // instead of retaining several generations in the heap's large-block cache.
    static func surface(_ size: Int) throws -> Data {
        guard size >= 0 else { throw tooLarge }
        guard size >= 4*mb else { return Data(count:size) }
        guard let p = mmap(nil,size,PROT_READ | PROT_WRITE,MAP_PRIVATE | MAP_ANON,-1,0),
              p != MAP_FAILED else { throw tooLarge }
        return Data(bytesNoCopy:p,count:size,deallocator:.unmap)
    }

    // Only tightly packed, premultiplied sRGB buffers cross the local editing boundary.
    static func raster(_ image: CGImage, _ w: Int, _ h: Int) throws -> Data {
        var pixels = try surface(w*h*4)
        try pixels.withUnsafeMutableBytes { p in
            guard let ctx = CGContext(data:p.baseAddress,width:w,height:h,bitsPerComponent:8,
                                      bytesPerRow:4*w,space:rgb,bitmapInfo:info) else { throw tooLarge }
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = image.width == w && image.height == h ? .none : .high
            ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            let b = p.bindMemory(to:UInt8.self)
            for i in stride(from:0,to:b.count,by:4) {
                let a = b[i+3]
                if a != 255 {
                    // Includes zeroing hidden RGB, even for invalid premultiplied input.
                    for k in i...i+2 { b[k] = min(b[k],a) }
                }
            }
        }
        return pixels
    }

    static func bitmap(_ pixels: Data, _ w: Int, _ h: Int) throws -> CGImage {
        guard pixels.count == w*h*4, let provider = CGDataProvider(data:pixels as CFData),
              let image = CGImage(width:w,height:h,bitsPerComponent:8,bitsPerPixel:32,bytesPerRow:w*4,
                                  space:rgb,bitmapInfo:CGBitmapInfo(rawValue:info),provider:provider,
                                  decode:nil,shouldInterpolate:false,intent:.defaultIntent) else { throw tooLarge }
        return image
    }

    static func clean(_ image: CGImage) throws -> CGImage {
        try bitmap(raster(image,image.width,image.height),image.width,image.height)
    }

    private static func scaled(_ w: Int, _ h: Int, _ edge: Int) -> (Int, Int) {
        let longest = max(w,h)
        func side(_ n: Int) -> Int { max(1,(n*edge + longest/2)/longest) }
        return (side(w),side(h))
    }

    private static func readImage(_ data: Data, width: Int, height: Int) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData,nil),
              CGImageSourceGetStatus(src) == .statusComplete, CGImageSourceGetCount(src) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(src,0,nil) as? [CFString:Any],
              props[kCGImagePropertyPixelWidth] as? Int == width,
              props[kCGImagePropertyPixelHeight] as? Int == height,
              (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1,
              let image = CGImageSourceCreateImageAtIndex(src,0,[kCGImageSourceShouldCacheImmediately:true] as CFDictionary),
              CGImageSourceGetStatusAtIndex(src,0) == .statusComplete,
              image.width == width, image.height == height, image.bitsPerComponent == 8,
              let space = image.colorSpace, space.model == .rgb, !CGColorSpaceUsesITUR_2100TF(space),
              !image.bitmapInfo.contains(.floatComponents) else { throw bad }
        if #available(macOS 15,*), image.contentHeadroom > 1 { throw bad }
        return image
    }

    private static func word(_ value: Int) -> Data {
        var n = UInt32(value).bigEndian
        return withUnsafeBytes(of:&n) { Data($0) }
    }

    private static func chunk(_ type: String, _ bytes: Data, into result: inout Data) {
        result.append(word(bytes.count))
        let start = result.count
        result.append(contentsOf:type.utf8)
        result.append(bytes)
        let crc = result.withUnsafeBytes {
            crc32(0,$0.bindMemory(to:UInt8.self).baseAddress! + start,UInt32(4+bytes.count))
        }
        result.append(word(Int(crc)))
    }

    // Encode only pixels. No ImageIO property dictionary or metadata-bearing source
    // is copied. Filter 0 makes the actual transparent RGB bytes directly auditable.
    static func encodePixels(_ pixels: Data, _ w: Int, _ h: Int, limit: Int,
                             compressionLevel: Int32 = Z_DEFAULT_COMPRESSION, check: () throws -> Void = {}) throws -> Data {
        guard (1...65500).contains(w), (1...65500).contains(h), w*h<=80_000_000,
              pixels.count == w*h*4, limit>70 else { throw tooLarge }
        let stride = 4*w+1
        var out = Data(signature)
        chunk("IHDR",word(w)+word(h)+Data([8,6,0,0,0]),into:&out)
        chunk("sRGB",Data([0]),into:&out)
        let offset = out.count
        out.append(word(0))
        out.append(contentsOf:"IDAT".utf8)
        let start = out.count
        var z = z_stream()
        guard deflateInit_(&z,compressionLevel,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw bad }
        defer { deflateEnd(&z) }
        let capacity = min(limit-70,Int(compressBound(UInt(stride*h))))
        let prefix = out
        out = try surface(start+capacity+16)

        var row = [UInt8](repeating:0,count:stride)
        try out.withUnsafeMutableBytes { dst in
            _ = prefix.copyBytes(to:dst)
            z.next_out = dst.bindMemory(to:UInt8.self).baseAddress! + start
            z.avail_out = UInt32(capacity)
            try pixels.withUnsafeBytes { raw in
                let p = raw.bindMemory(to:UInt8.self)
                try row.withUnsafeMutableBufferPointer { b in
                    for y in 0..<h {
                        try check()
                        for x in 0..<w {
                            let i = 4*(y*w+x), j = 4*x+1, a = Int(p[i+3])
                            if a == 255 {
                                b[j] = p[i]; b[j+1] = p[i+1]; b[j+2] = p[i+2]; b[j+3] = 255
                                continue
                            }
                            b[j+3] = UInt8(a)
                            for c in 0..<3 {
                                guard p[i+c] <= a else { throw bad }
                                b[j+c] = a == 0 ? 0 : UInt8((Int(p[i+c])*255+a/2)/a)
                            }
                        }
                        z.next_in = b.baseAddress
                        z.avail_in = UInt32(stride)
                        let final = y == h-1
                        guard deflate(&z,final ? Z_FINISH : Z_NO_FLUSH) == (final ? Z_STREAM_END : Z_OK),
                              z.avail_in == 0 else { throw tooLarge }
                    }
                }
            }
        }
        let n = Int(z.total_out)
        out.withUnsafeMutableBytes { raw in
            let dst = raw.bindMemory(to:UInt8.self).baseAddress!
            word(n).copyBytes(to:dst+offset,count:4)
            let crc = crc32(0,dst+offset+4,UInt32(n+4))
            var suffix = word(Int(crc))
            chunk("IEND",Data(),into:&suffix)
            suffix.copyBytes(to:dst+start+n,count:16)
        }
        return out.prefix(start+n+16)
    }

    // Post-encoding whitelist is deliberately narrower than the input grammar.
    // Verify every chunk CRC, the exact stream end and *unassociated* alpha-zero RGB.
    static func checkPNG(_ data: Data, width w: Int, height h: Int) throws {
        try validatePNG(data,width:w,height:h,expected:nil)
    }

    private static func validatePNG(_ data: Data, width w: Int, height h: Int, expected: Container.Bytes?) throws {
        try checkCanvas(w,h)
        guard data.count <= 96*mb, data.count > 70, data.starts(with:signature) else { throw bad }
        try data.withUnsafeBytes { raw in
            let b = raw.bindMemory(to:UInt8.self)
            var i = 8
            for (type,n) in [("IHDR",13),("sRGB",1),("IDAT",data.count-70),("IEND",0)] {
                guard be(b,i) == n, b[i+4..<i+8].elementsEqual(type.utf8),
                      crc32(0,b.baseAddress!+i+4,UInt32(n+4)) == be(b,i+n+8) else { throw bad }
                if i == 8 {
                    guard be(b,16) == w, be(b,20) == h, b[24...28].elementsEqual([8,6,0,0,0]) else { throw bad }
                } else if type == "sRGB" {
                    guard b[i+8] == 0 else { throw bad }
                } else if type == "IDAT" {
                    try inflateRows(b.baseAddress!+i+8,n,width:w,height:h,channels:4,clean:true,expected:expected)
                }
                i += n+12
            }
            guard i == b.count else { throw bad }
        }
    }

    private static func be(_ b: Container.Bytes, _ i: Int) -> Int {
        (Int(b[i]) << 24) | (Int(b[i+1]) << 16) | (Int(b[i+2]) << 8) | Int(b[i+3])
    }

    private static func inflateRows(_ p: UnsafePointer<UInt8>, _ n: Int, width w: Int, height h: Int,
                                    channels: Int, clean: Bool, interlaced: Bool = false, bits: Int = 8,
                                    expected: Container.Bytes? = nil) throws {
        var z = z_stream()
        guard inflateInit_(&z,ZLIB_VERSION,Int32(MemoryLayout<z_stream>.size)) == Z_OK else { throw bad }
        defer { inflateEnd(&z) }
        z.next_in = UnsafeMutablePointer(mutating:p)
        z.avail_in = UInt32(n)
        let stride = (w*channels*bits+7)/8+1
        // Adam7 pass extents. Never allocate a decompressed input image to check its stream.
        var widths = [Int]()
        if interlaced {
            for (x,y,dx,dy) in [(0,0,8,8),(4,0,8,8),(0,4,4,8),(2,0,4,4),(0,2,2,4),(1,0,2,2),(0,1,1,2)]
                where w > x && h > y {
                widths += Array(repeating:(((w-x+dx-1)/dx)*channels*bits+7)/8+1,count:(h-y+dy-1)/dy)
            }
        } else { widths = Array(repeating:stride,count:h) }
        var row = [UInt8](repeating:0,count:stride+1)
        try row.withUnsafeMutableBufferPointer { buf in
            for (y,length) in widths.enumerated() {
                z.next_out = buf.baseAddress
                let last = y == widths.count-1
                z.avail_out = UInt32(length+(last ? 1 : 0))
                let rc = inflate(&z,Z_NO_FLUSH)
                guard rc == (last ? Z_STREAM_END : Z_OK), z.avail_out == (last ? 1 : 0),
                      buf[0] <= 4 else { throw bad }
                if clean {
                    guard buf[0] == 0 else { throw bad }
                    for x in 0..<w {
                        let k = x*4+1, a = Int(buf[k+3])
                        if a == 0 && buf[k] | buf[k+1] | buf[k+2] != 0 { throw bad }
                        if let expected {
                            let i = (y*w+x)*4
                            guard expected[i+3] == a else { throw bad }
                            for c in 0..<3 where (Int(buf[k+c])*a+127)/255 != Int(expected[i+c]) { throw bad }
                        }
                    }
                }
            }
        }
        guard z.avail_in == 0 else { throw bad }
    }

    private static func png(_ pixels: Data, _ w: Int, _ h: Int, limit: Int) throws -> AIGenPNG {
        try checkCanvas(w,h)
        guard pixels.count == w*h*4 else { throw bad }
        let data = try encodePixels(pixels,w,h,limit:limit)
        // Reopen IDAT one scanline at a time and compare ALL local pixels.
        try pixels.withUnsafeBytes { raw in
            try validatePNG(data,width:w,height:h,expected:raw.bindMemory(to:UInt8.self))
        }
        if max(w,h) <= 1024 {
            try autoreleasepool {
                let decoded = try readImage(data,width:w,height:h)
                guard try raster(decoded,w,h) == pixels else { throw bad }
            }
        }
        return AIGenPNG(data:data,width:w,height:h)
    }
}

extension AIGenImage {
    private struct Header {
        let w, h: Int
        init(_ w: Int, _ h: Int, reference: Bool) throws {
            guard w > 0, h > 0 else { throw bad }
            if reference {
                guard max(w,h) <= 8192, w*h <= 24_000_000 else { throw tooLarge }
            } else {
                guard w == h, w >= 64 else { throw bad }
                guard w <= 4096, w*h*4 <= 64*mb else { throw tooLarge }
            }
            self.w = w
            self.h = h
        }
    }

    // Parse dimensions, channels, lengths and compression before invoking any image decoder.
    private static func pngHeader(_ b: Container.Bytes, reference: Bool) throws -> Header {
        guard b.count >= 45, be(b,8) == 13, be(b,12) == 0x49484452 else { throw bad }
        let size = try Header(be(b,16),be(b,20),reference:reference)
        let color = b[25]
        guard b[26] == 0, b[27] == 0, b[28] <= 1 else { throw bad }
        if reference {
            guard [0,2,3,4,6].contains(color), [1,2,4,8,16].contains(b[24]) else { throw bad }
        } else {
            guard b[24] == 8, color == 2 || color == 6 else { throw bad }
        }
        var i = 8, stream = Data(), metadata = 0, palette = false
        while i+12 <= b.count {
            let n = be(b,i), tag = be(b,i+4)
            guard n <= b.count-i-12 else { throw bad }
            if tag != 0x49444154 && tag != 0x49484452 && tag != 0x49454e44 {
                metadata += n+12
                guard metadata <= 4*mb else { throw tooLarge }
            }
            switch tag {
            case 0x49444154:
                guard color != 3 || palette else { throw bad }
                stream.append(b.baseAddress!+i+8,count:n)
            case 0x49484452,0x49454e44: break
            case 0x504c5445:
                guard !palette, stream.isEmpty, color != 0, color != 4,
                      n > 0, n <= 768, n % 3 == 0, color != 3 || n/3 <= 1 << Int(b[24]) else { throw bad }
                palette = true
            case 0x6163544c,0x6663544c,0x66644154,0x7a545874: throw bad // APNG, compressed text
            case 0x69434350: // iCCP. Container.check validates the full stream as well.
                let end = i+8+n
                guard let stop = b[i+8..<min(end,i+88)].firstIndex(of:0), stop+6 < end else { throw bad }
                var header = [UInt8](repeating:0,count:4), len: UInt = 4
                guard uncompress(&header,&len,b.baseAddress!+stop+2,UInt(end-stop-2)) == Z_BUF_ERROR,
                      len == 4, header.reduce(0,{ $0*256+Int($1) }) <= 4*mb else { throw bad }
            case 0x69545874:
                guard let stop = b[i+8..<i+8+n].firstIndex(of:0), stop+2 < i+8+n, b[stop+1] == 0 else { throw bad }
            default:
                guard b[i+4] & 32 != 0, reference || tag != 0x74524e53 else { throw bad }
            }
            i += 12+n
        }
        guard i == b.count else { throw bad }
        guard !stream.isEmpty else { throw bad }
        if !reference && size.w*size.h*4 > stream.count*2048 { throw tooLarge }
        let channels = [0:1,2:3,3:1,4:2,6:4][Int(color)]!
        guard color == 0 || (color == 3 ? b[24] <= 8 : b[24] >= 8) else { throw bad }
        try stream.withUnsafeBytes { p in
            try inflateRows(p.bindMemory(to:UInt8.self).baseAddress!,p.count,width:size.w,height:size.h,
                            channels:channels,clean:false,interlaced:b[28] == 1,bits:Int(b[24]))
        }
        return size
    }

    // ImageIO can accept a truncated entropy stream followed by a forged EOI.
    // Validate block counts and run lengths before decoding. For progressive
    // scans we only need a bit per nonzero coefficient, never decoded values.
    private struct JPEGScan {
        struct Table {
            var last = [Int](repeating:-1,count:16)
            var offset = [Int](repeating:0,count:16)
            var symbols = [UInt8]()
        }
        struct Band {
            let id, x, y: Int
            var low = [Int](repeating:-1,count:64)
            var occupied = [UInt64]()
        }
        struct Bits {
            let bytes: Container.Bytes
            var pos: Int
            var left = 0, byte = 0

            mutating func read(_ n: Int) throws -> Int {
                var value = 0
                for _ in 0..<n {
                    if left == 0 {
                        guard pos < bytes.count else { throw bad }
                        byte = Int(bytes[pos]); pos += 1
                        if byte == 255 {
                            guard pos < bytes.count, bytes[pos] == 0 else { throw bad }
                            pos += 1
                        }
                        left = 8
                    }
                    left -= 1
                    value = (value<<1) | ((byte>>left)&1)
                }
                return value
            }
            mutating func symbol(_ table: Table) throws -> Int {
                var key = 0
                for len in 0..<16 {
                    key = (key<<1) | (try read(1))
                    if key <= table.last[len] { return Int(table.symbols[key+table.offset[len]]) }
                }
                throw bad
            }
            mutating func align() throws {
                let mask = (1<<left)-1
                guard byte & mask == mask else { throw bad }
                left = 0
            }
        }

        var tables = [Table](repeating:Table(),count:8)
        var bands = [Band]()
        var restart = 0, nx = 1, ny = 1
        var progressive = false

        mutating func define(_ b: Container.Bytes, _ start: Int, _ end: Int) throws {
            var i = start
            while i < end {
                guard i+17 <= end, b[i] & 0xec == 0 else { throw bad }
                let id = Int(b[i]>>4)*4 + Int(b[i]&3)
                var table = Table(), code = 0, count = 0
                for len in 0..<16 {
                    let n = Int(b[i+1+len])
                    table.offset[len] = count-code
                    count += n
                    code += n
                    guard code < 2<<len else { throw bad }
                    if n > 0 { table.last[len] = code-1 }
                    code <<= 1
                }
                i += 17
                guard (1...256).contains(count), i+count <= end else { throw bad }
                table.symbols = Array(b[i..<i+count])
                i += count
                tables[id] = table
            }
        }

        mutating func begin(_ b: Container.Bytes, _ start: Int, _ count: Int, _ multi: Bool) throws {
            progressive = multi
            for i in 0..<count {
                let j = start+i*3, id = Int(b[j]), x = Int(b[j+1]>>4), y = Int(b[j+1]&15)
                guard (1...4).contains(x), (1...4).contains(y), b[j+2] < 4,
                      !bands.contains(where:{ $0.id == id }) else { throw bad }
                bands.append(Band(id:id,x:x,y:y))
                nx = max(nx,x); ny = max(ny,y)
            }
            guard bands.reduce(0,{ $0 + $1.x*$1.y }) <= 10 else { throw bad }
        }

        private static func block(_ bits: inout Bits, _ dc: Table, _ ac: Table, _ start: Int, _ end: Int,
                                  _ refine: Bool, _ progressive: Bool, _ run: inout Int, _ nonzero: inout UInt64) throws {
            if start == 0 {
                let size = refine ? 1 : try bits.symbol(dc)
                guard size <= 11 else { throw bad }
                _ = try bits.read(size)
            }
            var k = max(1,start)
            while k <= end && run == 0 {
                let rs = try bits.symbol(ac), size = rs&15
                var zeros = rs>>4
                if size == 0 && zeros < 15 {
                    guard progressive || zeros == 0 else { throw bad }
                    run = (1<<zeros) + (try bits.read(zeros))
                    break
                }
                guard size <= (refine ? 1 : 10) else { throw bad }
                if size == 0 { zeros = 16 }
                _ = try bits.read(size)
                while k <= end {
                    if refine && nonzero & (1<<k) != 0 {
                        _ = try bits.read(1)
                    } else if zeros != 0 {
                        zeros -= 1
                    } else { break }
                    k += 1
                    if size == 0 && zeros == 0 { break }
                }
                guard zeros == 0 else { throw bad }
                if size != 0 {
                    guard k <= end else { throw bad }
                    nonzero |= 1<<k
                    k += 1
                }
            }
            if run > 0 {
                if refine {
                    while k <= end {
                        if nonzero & (1<<k) != 0 { _ = try bits.read(1) }
                        k += 1
                    }
                }
                run -= 1
            }
        }

        mutating func check(_ b: Container.Bytes, _ i: Int, _ length: Int, _ size: Header) throws -> Int {
            let count = Int(b[i+2]), p = i+length
            let start = Int(b[p-3]), end = Int(b[p-2]), high = Int(b[p-1]>>4), low = Int(b[p-1]&15)
            guard count > 0, count <= bands.count, start <= end, end <= 63,
                  progressive ? ((start == 0 ? end == 0 : count == 1) && low <= 13 && (high == 0 || high == low+1)) :
                    (start == 0 && end == 63 && high == 0 && low == 0) else { throw bad }
            var scans = [(index:Int,dc:Int,ac:Int,blocks:Int)]()
            var cols = (size.w+8*nx-1)/(8*nx), rows = (size.h+8*ny-1)/(8*ny)
            for j in 0..<count {
                let s = i+3+j*2
                guard let index = bands.firstIndex(where:{ $0.id == Int(b[s]) }),
                      b[s+1] & 0xcc == 0, start == 0 || bands[index].low[0] >= 0 else { throw bad }
                for k in start...end {
                    guard bands[index].low[k] == (high == 0 ? -1 : high) else { throw bad }
                    bands[index].low[k] = low
                }
                let x = bands[index].x, y = bands[index].y
                if count == 1 {
                    cols = (size.w*x+8*nx-1)/(8*nx)
                    rows = (size.h*y+8*ny-1)/(8*ny)
                }
                if start > 0 && bands[index].occupied.isEmpty {
                    bands[index].occupied = [UInt64](repeating:0,count:cols*rows)
                }
                scans.append((index,Int(b[s+1]>>4),Int(b[s+1]&3)+4,count == 1 ? 1 : x*y))
            }
            var bits = Bits(bytes:b,pos:p), run = 0
            for mcu in 0..<cols*rows {
                if restart > 0 && mcu > 0 && mcu % restart == 0 {
                    try bits.align()
                    guard run == 0, bits.pos+2 <= b.count, b[bits.pos] == 255,
                          b[bits.pos+1] == 0xd0+(mcu/restart-1)%8 else { throw bad }
                    bits.pos += 2
                }
                for (idx,dc,ac,blocks) in scans {
                    for _ in 0..<blocks {
                        var flags = start > 0 ? bands[idx].occupied[mcu] : 0
                        try Self.block(&bits,tables[dc],tables[ac],start,end,high != 0,progressive,&run,&flags)
                        if start > 0 { bands[idx].occupied[mcu] = flags }
                    }
                }
            }
            try bits.align()
            guard run == 0 else { throw bad }
            return bits.pos
        }
    }

    // Unlike general photo import, responses may not contain concatenated files,
    // additional frames or bytes after EOI. Count only entropy for the expansion cap.
    private static func jpegHeader(_ b: Container.Bytes, reference: Bool) throws -> Header {
        var i = 2, header: Header?, entropy = 0, scans = 0, metadata = 0, decoder = JPEGScan()
        while i < b.count {
            guard b[i] == 255 else { throw bad }
            while i < b.count && b[i] == 255 { i += 1 }
            guard i < b.count else { throw bad }
            let tag = b[i]
            i += 1
            if tag == 0xd9 {
                guard let header, i == b.count, scans > 0, decoder.bands.allSatisfy({ $0.low[0] >= 0 }), entropy > 0 else { throw bad }
                guard reference || header.w*header.h*4 <= entropy*2048 else { throw tooLarge }
                return header
            }
            guard i+2 <= b.count else { throw bad }
            let n = Int(b[i])*256+Int(b[i+1])
            guard n >= 2, n <= b.count-i else { throw bad }
            if (0xe0...0xef).contains(tag) || tag == 0xfe {
                metadata += n+2
                guard metadata <= 4*mb else { throw tooLarge }
            }
            switch tag {
            case 0xc0,0xc1,0xc2:
                guard header == nil, n >= 11, b[i+2] == 8, n == 8+3*Int(b[i+7]),
                      b[i+7] == 3 || (reference && [1,4].contains(b[i+7])) else { throw bad }
                header = try Header(Int(b[i+5])*256+Int(b[i+6]),Int(b[i+3])*256+Int(b[i+4]),reference:reference)
                try decoder.begin(b,i+8,Int(b[i+7]),tag == 0xc2)
            case 0xc4: try decoder.define(b,i+2,i+n)
            case 0xdd:
                guard n == 4 else { throw bad }
                decoder.restart = Int(b[i+2])*256+Int(b[i+3])
            case 0xe2:
                guard !b[i+2..<i+n].starts(with:"MPF\0".utf8) else { throw bad }
            case 0xdb,0xe0...0xef,0xfe: break
            case 0xda:
                guard let header, n >= 8, n == 6+2*Int(b[i+2]), scans < 128 else { throw bad }
                scans += 1
                let start = i+n
                i = try decoder.check(b,i,n,header)
                guard i > start else { throw bad }
                entropy += i-start
                continue
            default: throw bad
            }
            i += n
        }
        throw bad
    }

    private static func header(_ data: Data, mime: String?, reference: Bool) throws -> Header {
        guard data.count <= (reference ? 32 : 12)*mb else { throw tooLarge }
        let size = try data.withUnsafeBytes { raw -> Header in
            let b = raw.bindMemory(to:UInt8.self)
            if b.starts(with:signature), mime == nil || mime == "image/png" { return try pngHeader(b,reference:reference) }
            if b.starts(with:[255,216]), mime == nil || mime == "image/jpeg" { return try jpegHeader(b,reference:reference) }
            throw bad
        }
        _ = try Container.check(data)
        return size
    }

    private static func localBytes(_ url: URL) throws -> Data {
        guard url.isFileURL, (url.host ?? "").isEmpty, !url.pathComponents.contains("..") else { throw bad }
        let path = url.path.hasPrefix("/tmp/") || url.path.hasPrefix("/var/") ? "/private"+url.path : url.path
        let physical = URL(fileURLWithPath:path)
        try Stage4Data.excludeLegacy(physical)
        var first = stat(), opened = stat(), last = stat()
        guard lstat(path,&first) == 0, first.st_mode & S_IFMT == S_IFREG, first.st_nlink == 1 else { throw bad }
        guard first.st_size > 0, first.st_size <= 32*mb else { throw tooLarge }
        let fd = open(path,O_RDONLY|O_NOFOLLOW_ANY|O_NONBLOCK|O_CLOEXEC)
        guard fd >= 0 else { throw bad }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close() }
        func same(_ s: stat) -> Bool {
            s.st_dev == first.st_dev && s.st_ino == first.st_ino && s.st_nlink == 1 &&
            s.st_size == first.st_size && s.st_mode == first.st_mode &&
            s.st_mtimespec.tv_sec == first.st_mtimespec.tv_sec && s.st_mtimespec.tv_nsec == first.st_mtimespec.tv_nsec &&
            s.st_ctimespec.tv_sec == first.st_ctimespec.tv_sec && s.st_ctimespec.tv_nsec == first.st_ctimespec.tv_nsec
        }
        guard fstat(fd,&opened) == 0, same(opened) else { throw bad }
        try Local.check(physical)
        let properties = try physical.resourceValues(forKeys:[.isAliasFileKey,.isUbiquitousItemKey])
        guard properties.isAliasFile == false, properties.isUbiquitousItem != true,
              let bytes = try file.read(upToCount:Int(first.st_size)+1), bytes.count == first.st_size,
              fstat(fd,&opened) == 0, same(opened), lstat(path,&last) == 0, same(last) else { throw bad }
        return bytes
    }

    // All input is already in memory. Never ask ImageIO to generate a thumbnail
    // from the untrusted container or let it copy properties to the output.
    private static func redrawn(_ bytes: Data, edge: Int, limit: Int) throws -> AIGenPNG {
        pixelWork.lock()
        defer { pixelWork.unlock() }
        let size = try header(bytes,mime:nil,reference:true)
        if edge == 0 { try checkCanvas(size.w,size.h) }
        let (pixels,w,h) = try autoreleasepool { () -> (Data,Int,Int) in
            let original = try MainImage(bytes)
            let swap = original.orientation.rawValue >= 5
            guard original.kind == (bytes.starts(with:signature) ? "png" : "jpeg"),
                  !original.gainMap, original.width == (swap ? size.h : size.w),
                  original.height == (swap ? size.w : size.h),
                  let properties = CGImageSourceCopyPropertiesAtIndex(original.source,0,nil) as? [CFString:Any],
                  (properties[kCGImagePropertyOrientation] as? UInt32 ?? 1) == original.orientation.rawValue
            else { throw bad }
            let image = try original.decoded()
            return (try raster(image,image.width,image.height),image.width,image.height)
        }
        guard edge > 0, max(w,h) > edge else { return try png(pixels,w,h,limit:limit) }
        let (tw,th) = scaled(w,h,edge)
        return try png(raster(bitmap(pixels,w,h),tw,th),tw,th,limit:limit)
    }

    private static let invalidReference = AIError("REFERENCE_INVALID","请选择安全、完整的本机单张 JPEG 或 PNG，最长边不超过 8192，至多 2400 万像素和 32 MiB。")

    static func reference(_ url: URL) throws -> AIGenPNG {
        do { return try reference(bytes:localBytes(url)) }
        catch { throw invalidReference }
    }

    static func reference(bytes: Data) throws -> AIGenPNG {
        do { return try redrawn(bytes,edge:1024,limit:5*mb) }
        catch { throw invalidReference }
    }

    static func materialPNG(bytes: Data, edge: Int) throws -> AIGenPNG {
        guard edge == 0 || edge == 192 else { throw AIError.invalid }
        do { return try redrawn(bytes,edge:edge,limit:edge == 0 ? 96*mb : 256*1024) }
        catch let e as AIError where e.code == tooLarge.code {
            throw AIError("LIMIT","素材超过大小或尺寸限制，背景最多 1600 万像素，请先缩小副本。")
        } catch { throw AIError("INVALID","素材必须是完整的单张 JPEG 或 PNG。") }
    }

    // A cleaned background may exceed the 32 MiB limit for source files.
    // Decode only our canonical RGBA stream here, never an unchecked original.
    static func materialThumbnail(_ clean: AIGenPNG) throws -> AIGenPNG {
        pixelWork.lock()
        defer { pixelWork.unlock() }
        try checkPNG(clean.data,width:clean.width,height:clean.height)
        if max(clean.width,clean.height) <= 192 { return clean }
        return try autoreleasepool {
            let image = try readImage(clean.data,width:clean.width,height:clean.height)
            let (w,h) = scaled(clean.width,clean.height,192)
            return try png(raster(image,w,h),w,h,limit:256*1024)
        }
    }
}

extension AIGenImage {
    struct Mask {
        let w, h: Int
        var bytes: Data

        init(_ w: Int, _ h: Int) throws {
            guard (1...65500).contains(w), (1...65500).contains(h), w*h<=80_000_000 else { throw tooLarge }
            self.w = w
            self.h = h
            bytes = try surface(w*h)
        }

        // All coordinates are quantized once. q < 2^24, so signed dot and
        // cross products fit in Int64. Their squares can require up to 98 bits.
        private static func q(_ t: Double, _ n: Int) -> Int64 {
            Int64((t * Double(256*n)).rounded(.toNearestOrAwayFromZero))
        }

        private struct Point: Equatable {
            let x, y: Int64
            init(_ p: CGPoint, _ w: Int, _ h: Int) {
                x = q(p.x,w)
                y = q(p.y,h)
            }
        }

        // A convex capsule has at most one interval per scanline. Clamp the
        // rational centreline intersection to its endpoints, bracket it with
        // pixel centres, and search both ends using only the exact predicate.
        private static func segment(_ a: Point, _ b: Point, _ radius: Int64,
                                    _ p: UnsafeMutablePointer<UInt8>, _ value: UInt8, _ w: Int, _ h: Int) {
            let (lo,hi) = a.y <= b.y ? (a,b) : (b,a)
            let dx = hi.x-lo.x, dy = hi.y-lo.y, length = dx*dx+dy*dy
            let rr = radius*radius
            let limit = UInt64(rr).multipliedFullWidth(by:UInt64(length))
            func first(_ v: Int64) -> Int { Int(max(0,v+127)/256) }
            let x0 = first(min(a.x,b.x)-radius), x1 = min(w,first(max(a.x,b.x)+radius+1))
            let y0 = first(lo.y-radius), y1 = min(h,first(hi.y+radius+1))
            guard x0 < x1, y0 < y1 else { return }
            for y in y0..<y1 {
                let v = Int64(256*y+128)-lo.y
                @inline(__always) func hit(_ x: Int) -> Bool {
                    let u = Int64(256*x+128)-lo.x
                    let dot = u*dx+v*dy
                    if dot <= 0 { return u*u+v*v <= rr } // Includes coincident endpoints.
                    if dot >= length {
                        let s = u-dx, t = v-dy
                        return s*s+t*t <= rr
                    }
                    let cross = (u*dy-v*dx).magnitude
                    return cross.multipliedFullWidth(by:cross) <= limit
                }
                let center = dy == 0 ? (lo.x+hi.x)/512 :
                    (lo.x*dy+dx*min(dy,max(0,v)))/(256*dy)
                var mid = min(x1-1,max(x0,Int(center)))
                if !hit(mid) {
                    if mid > x0 && hit(mid-1) { mid -= 1 }
                    else if mid+1 < x1 && hit(mid+1) { mid += 1 }
                    else { continue }
                }
                var l = x0, r = mid
                while l < r {
                    let m = (l+r)/2
                    if hit(m) { r = m } else { l = m+1 }
                }
                let start = l
                l = mid
                r = x1
                while l+1 < r {
                    let m = (l+r)/2
                    if hit(m) { l = m } else { r = m }
                }
                memset(p+y*w+start,Int32(value),r-start)
            }
        }

        mutating func stroke(_ line: Brush, _ value: UInt8) {
            let width = w, height = h, radius = Self.q(line.r,min(w,h))
            bytes.withUnsafeMutableBytes { raw in
                let pixels = raw.bindMemory(to:UInt8.self).baseAddress!
                var a = Point(line.pts[0],width,height)
                var previous: Point?
                for point in line.pts.dropFirst() {
                    let b = Point(point,width,height)
                    if a == b { continue }
                    // Retracing the immediately preceding segment within one
                    // gesture cannot change its union. Never skip across ops.
                    if b != previous { Self.segment(a,b,radius,pixels,value,width,height) }
                    previous = a
                    a = b
                }
                if previous == nil { Self.segment(a,a,radius,pixels,value,width,height) }
            }
        }

        mutating func box(_ r: CGRect, _ value: UInt8, protectFace: Bool = false) {
            func index(_ t: Double, _ n: Int, upper: Bool) -> Int {
                if protectFace {
                    let v = t*Double(n)
                    return min(n,max(0,Int(upper ? ceil(v) : floor(v))))
                }
                // First pixel whose centre is >= the quantized edge.
                return Int((Self.q(t,n)+127)/256)
            }
            let left = index(r.minX,w,upper:false), right = index(r.maxX,w,upper:true)
            let top = index(r.minY,h,upper:false), bottom = index(r.maxY,h,upper:true)
            guard left < right, top < bottom else { return }
            bytes.withUnsafeMutableBytes { raw in
                for y in top..<bottom { memset(raw.baseAddress! + y*w+left,Int32(value),right-left) }
            }
        }

        // Only invoked on normalized layers from validateMask (including
        // the combined point limit). Reuse the native shape decoders.
        mutating func paint(_ input: Object) throws {
            if input.isEmpty { return }
            let operations: [Object]
            if let ops = input["ops"] as? [Object] {
                operations = ops
            } else {
                guard let boxes = input["rects"] as? [[Any]], let lines = input["strokes"] as? [Object]
                else { throw AIError.invalid }
                operations = boxes.map { ["op":"add","rect":$0] as Object }
                           + lines.map { ["op":"add","stroke":$0] as Object }
            }
            for op in operations {
                let value: UInt8 = op["op"] as? String == "add" ? 255 : 0
                if let r = try EditInput.box(op["rect"]) {
                    box(r,value)
                } else if let s = op["stroke"] as? Object {
                    stroke(try Brush.parse(s,0.004...0.25),value)
                } else { throw AIError.invalid }
            }
        }
    }

    static func faceBoxes(_ image: CGImage) throws -> [CGRect] {
        // PortraitVision.analyze intentionally degrades to [] on failure for local
        // editing. Generation needs a separate throwing request, even on cache hits.
        do {
            let request = VNDetectFaceRectanglesRequest()
            try VNImageRequestHandler(cgImage:image,orientation:.up,options:[:]).perform([request])
            guard let observations = request.results else { throw maskError }
            return try observations.map {
                let b = $0.boundingBox
                guard [b.minX,b.minY,b.maxX,b.maxY].allSatisfy({ $0.isFinite && abs($0) <= 2 }),
                      b.width > 0, b.height > 0 else { throw maskError }
                return CGRect(x:b.minX,y:1-b.maxY,width:b.width,height:b.height)
            }
        } catch { throw AIError("INVALID_MASK","无法完成人脸保护检测，请更换画面后再试。") }
    }

    // Squared Euclidean distances, saturated only beyond the last transition.
    // First solve the vertical 1-D problem, then take the lower envelope of
    // horizontal parabolas. Include one virtual locked row/column on each side.
    // O(W*H) time, one UInt16 plane plus O(W) scratch and a small weight LUT.
    struct Blend {
        let distance: [UInt16]
        let weights: [Double]

        init(_ allowed: Data, _ w: Int, _ h: Int, _ feather: Int) {
            guard feather > 0 else { distance = []; weights = []; return }
            let reach = feather+1, cap = reach*reach
            weights = (0...cap).map { d in
                let t = min(1,max(0,(sqrt(Double(d))-0.5)/Double(feather)))
                return t*t*(3-2*t)
            }
            let squares = (0...reach).map { UInt16($0*$0) }
            var plane = [UInt16](repeating:0,count:w*h)
            var vertical = [Int](repeating:0,count:w)
            allowed.withUnsafeBytes { raw in
                let a = raw.bindMemory(to:UInt8.self)
                for i in stride(from:0,to:w*h,by:w) {
                    for x in 0..<w {
                        vertical[x] = a[i+x] == 0 ? 0 : min(reach,vertical[x]+1)
                        plane[i+x] = squares[vertical[x]]
                    }
                }
            }
            var sites = [Int](repeating:0,count:w+2)
            var starts = sites, costs = sites
            vertical = [Int](repeating:0,count:w)
            for i in stride(from:(h-1)*w,through:0,by:-w) {
                var last = 0
                sites[0] = -1
                starts[0] = 0
                costs[0] = 0
                for x in 0...w {
                    var cost = 0
                    if x < w {
                        vertical[x] = plane[i+x] == 0 ? 0 : min(reach,vertical[x]+1)
                        cost = Int(min(plane[i+x],squares[vertical[x]]))
                        if cost == cap { continue }
                    }
                    // First integer abscissa at which x beats the previous
                    // site, ceil(n/d). Ignore negative starts on this row.
                    var start = 0
                    while true {
                        let u = sites[last], den = 2*(x-u)
                        let num = cost+x*x-costs[last]-u*u
                        start = num <= 0 ? 0 : (num+den-1)/den
                        if start > starts[last] { last += 1; break }
                        if last == 0 { break }
                        last -= 1
                    }
                    sites[last] = x
                    starts[last] = start
                    costs[last] = cost
                }
                var k = 0
                for x in 0..<w {
                    if k < last && starts[k+1] <= x { k += 1 }
                    let dx = x-sites[k]
                    plane[i+x] = UInt16(min(cap,costs[k]+dx*dx))
                }
            }
            distance = plane
        }

        @inline(__always) func inside(_ i: Int) -> Double {
            distance.isEmpty ? 1 : weights[Int(distance[i])]
        }
    }

    private struct Selection {
        let allowed, protected: Data
        let message: String
    }

    // Shared by local preflight and submission. A normalized empty sequence
    // never grants permission to invert. Invalid drafts still show protection.
    private static func selection(_ source: CGImage, _ raw: AIGenMaskDraft) throws -> Selection {
        let w = source.width, h = source.height
        try checkCanvas(w,h)
        let d = try AIGenCodec.validateMask(["task":raw.task,"selection":raw.selection,
                                            "protection":raw.protection,"featherPx":raw.featherPx,
                                            "outsideProtection":raw.outsideProtection])
        var edit = try Mask(w,h), protection = try Mask(w,h)
        do {
            try edit.paint(d.selection)
            try protection.paint(d.protection)
        } catch { throw AIError.invalid }
        if d.task == "changeClothes" {
            let faces = try autoreleasepool { try faceBoxes(clean(source)) }
            for r in faces { protection.box(r,255,protectFace:true) }
        }
        let inverse = d.outsideProtection
        var editable = 0, unlocked = 0
        edit.bytes.withUnsafeMutableBytes { raw in
            protection.bytes.withUnsafeBytes { locked in
                let e = raw.bindMemory(to:UInt8.self), p = locked.bindMemory(to:UInt8.self)
                for i in 0..<w*h {
                    if p[i] != 0 { e[i] = 0; continue }
                    unlocked += 1
                    if inverse { e[i] = 255 }
                    if e[i] == 255 { editable += 1 }
                }
            }
        }
        let message: String
        if inverse && unlocked == w*h {
            edit.bytes.resetBytes(in:0..<w*h)
            message = "请先画出有效保护区。"
        } else if editable == 0 {
            message = unlocked == 0 ? "保护区已覆盖全部画面，请缩小保护区。" : "请先画出有效编辑区。"
        } else if !inverse && d.task == "backgroundGen" && editable == unlocked {
            message = "请明确选择保护区外整幅。"
        } else if editable == w*h || !Square(w,h).usable(edit.bytes,w,h) {
            message = "请保留部分画面或扩大选区。"
        } else { message = "" }
        return Selection(allowed:edit.bytes,protected:protection.bytes,message:message)
    }

    static func maskKey(width: Int, height: Int, featherPx: Int, allowed: Data) -> String {
        var hash = SHA256()
        hash.update(data:word(width)+word(height)+Data([UInt8(featherPx)]))
        hash.update(data:allowed)
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }

    static func previewMask(base: CGImage, draft: AIGenMaskDraft) throws -> Object {
        pixelWork.lock()
        defer { pixelWork.unlock() }
        let w = base.width, h = base.height, f = draft.featherPx
        try checkCanvas(w,h)
        // 4 B source, 2 B masks, 2 B distance, 4 B overlay per pixel.
        // Allow two extra full surfaces for Vision, and 128 MiB for PNG,
        // base64 copies, line scratch and the small ImageIO round trip.
        guard 20*w*h+128*mb <= 512*mb else { throw tooLarge }
        let m = try selection(base,draft)
        let valid = m.message.isEmpty
        let key: Any = valid ? maskKey(width:w,height:h,featherPx:f,allowed:m.allowed) as Any : NSNull()
        let overlay = try autoreleasepool { () throws -> Data in
            let blend = Blend(m.allowed,w,h,f)
            var pixels = try surface(4*w*h)
            pixels.withUnsafeMutableBytes { raw in
                m.protected.withUnsafeBytes { locked in
                    m.allowed.withUnsafeBytes { allowed in
                        let p = raw.bindMemory(to:UInt8.self)
                        for i in 0..<w*h {
                            let j = 4*i
                            if locked[i] != 0 {
                                p[j] = 10; p[j+1] = 126; p[j+2] = 111; p[j+3] = 152
                            } else if allowed[i] != 0 {
                                let weight = blend.inside(i)
                                if weight == 1 {
                                    p[j] = 77; p[j+1] = 39; p[j+2] = 127; p[j+3] = 136
                                } else {
                                    let alpha = UInt8((80+104*weight).rounded())
                                    p[j] = alpha; p[j+1] = UInt8((Double(alpha)*0.68).rounded())
                                    p[j+2] = alpha/8; p[j+3] = alpha
                                }
                            }
                        }
                    }
                }
            }
            return try png(pixels,w,h,limit:16*mb).data
        }
        return ["width":w,"height":h,"overlay":"data:image/png;base64,"+overlay.base64EncodedString(),
                "valid":valid,"message":m.message,"maskKey":key]
    }

    private static func framePixels(_ source: CGImage, _ spec: AIGenSpec) throws -> (Int,Int,Data,Data) {
        let sw = source.width, sh = source.height, m = spec.margins
        try checkCanvas(sw,sh)
        guard m.count == 4, m.allSatisfy({ (0...100).contains($0) }) else { throw AIError.invalid }
        // Source and clean copies, independent layers, scaled proxy, two
        // padded surfaces, Vision or PNG decode/encode and reference.
        guard 18*sw*sh+128*mb <= 512*mb else { throw tooLarge }
        if spec.task == "outpaint" {
            guard spec.selection.isEmpty, spec.protection.isEmpty, m.contains(where:{ $0 > 0 }),
                  spec.featherPx == 0, !spec.outsideProtection else { throw AIError.invalid }
            func span(_ n: Int, _ pct: Int) -> Int { pct == 0 ? 0 : max(1,(n*pct+50)/100) }
            let x = span(sw,m[3]), y = span(sh,m[0])
            let w = sw+x+span(sw,m[1]), h = sh+y+span(sh,m[2])
            try checkCanvas(w,h)
            guard 18*w*h+128*mb <= 512*mb else { throw tooLarge }
            let src = try raster(source,sw,sh)
            var base = try surface(w*h*4), mask = Data(repeating:255,count:w*h)
            src.withUnsafeBytes { s in
                base.withUnsafeMutableBytes { d in
                    mask.withUnsafeMutableBytes { a in
                        for row in 0..<sh {
                            let start = (y+row)*w+x
                            memcpy(d.baseAddress!+start*4,s.baseAddress!+row*sw*4,sw*4)
                            memset(a.baseAddress!+start,0,sw)
                        }
                    }
                }
            }
            return (w,h,base,mask)
        }
        guard m.allSatisfy({ $0 == 0 }) else { throw AIError.invalid }
        let draft = AIGenMaskDraft(task:spec.task,selection:spec.selection,protection:spec.protection,
                                   featherPx:spec.featherPx,outsideProtection:spec.outsideProtection)
        let msk = try selection(source,draft)
        guard msk.message.isEmpty else { throw AIError("INVALID_MASK",msk.message) }
        return (sw,sh,try raster(source,sw,sh),msk.allowed)
    }

    private struct Square {
        let w, h, left, top: Int
        init(_ width: Int, _ height: Int) {
            (w,h) = scaled(width,height,1024)
            left = (1024-w)/2
            top = (1024-h)/2
        }

        @inline(__always) func sample(_ i: Int, _ size: Int, _ span: Int) -> Int {
            (2*i+1)*size/(2*span)
        }

        // Padding is not evidence that a downsampled edit still has a lock.
        func usable(_ allowed: Data, _ width: Int, _ height: Int) -> Bool {
            allowed.withUnsafeBytes { a in
                let first = a[sample(0,height,h)*width+sample(0,width,w)]
                for y in 0..<h {
                    let row = sample(y,height,h)*width
                    for x in 0..<w where a[row+sample(x,width,w)] != first { return true }
                }
                return false
            }
        }

        func transport(_ base: Data, _ allowed: Data, _ width: Int, _ height: Int, alpha: Bool) throws -> (AIGenPNG,AIGenPNG) {
            let small = try raster(bitmap(base,width,height),w,h)
            var photo = try surface(1024*1024*4), mask = try surface(1024*1024*4)
            var any = false, locked = false
            small.withUnsafeBytes { src in
                photo.withUnsafeMutableBytes { out in
                    for y in 0..<h {
                        memcpy(out.baseAddress!+4*((top+y)*1024+left),src.baseAddress!+4*y*w,4*w)
                    }
                }
            }
            mask.withUnsafeMutableBytes { raw in
                allowed.withUnsafeBytes { data in
                    let p = raw.bindMemory(to:UInt8.self), a = data.bindMemory(to:UInt8.self)
                    for i in stride(from:3,to:p.count,by:4) { p[i] = 255 }
                    for y in 0..<h {
                        let row = sample(y,height,h)*width
                        for x in 0..<w {
                            let i = 4*((top+y)*1024+left+x)
                            if a[row+sample(x,width,w)] == 255 {
                                any = true
                                if alpha { p[i+3] = 0 } else { p[i] = 255; p[i+1] = 255; p[i+2] = 255 }
                            } else { locked = true }
                        }
                    }
                }
            }
            guard any, locked else { throw maskError }
            return try (png(photo,1024,1024,limit:5*mb),png(mask,1024,1024,limit:mb))
        }
    }

    static func prepare(base: CGImage, spec: AIGenSpec, reference: AIGenPNG?, kind: String) throws -> AIGenFrame {
        pixelWork.lock()
        defer { pixelWork.unlock() }
        guard tasks.contains(spec.task), ["openaiImage","agnesImage","geminiImage"].contains(kind) else { throw AIError.invalid }
        guard (reference != nil) == (spec.referenceId != nil),
              spec.task != "changeClothes" || reference != nil,
              reference == nil || ["changeClothes","backgroundGen"].contains(spec.task)
        else { throw AIError("REFERENCE_INVALID","本次参考图不可用，请重新选择。") }
        if let ref = reference {
            guard max(ref.width,ref.height) <= 1024, ref.data.count <= 5*mb,
                  (try? checkPNG(ref.data,width:ref.width,height:ref.height)) != nil
            else { throw AIError("REFERENCE_INVALID","参考图已失效，请重新选择。") }
        }
        let (w,h,pixels,allowed) = try framePixels(base,spec)
        let (photo,mask) = try autoreleasepool { try Square(w,h).transport(pixels,allowed,w,h,alpha:kind == "openaiImage") }
        return AIGenFrame(width:w,height:h,base:pixels,allowed:allowed,photo:photo,mask:mask,reference:reference,featherPx:spec.featherPx)
    }

    static func testFrame(kind: String) throws -> AIGenFrame {
        var bytes = Data(count:256*256*4)
        bytes.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to:UInt8.self)
            for y in 0..<256 {
                for x in 0..<256 {
                    let i = (y*256+x)*4
                    let red = (96..<160).contains(x) && (96..<160).contains(y)
                    p[i] = red ? 232 : 50
                    p[i+1] = red ? 58 : UInt8(124+(x/32+y/32)%2*40)
                    p[i+2] = red ? 35 : 195
                    p[i+3] = 255
                }
            }
        }
        let spec = AIGenSpec(task:"generativeRemove",text:"移除中央色块并补全背景",margins:[0,0,0,0],
                             selection:["rects":[[0.375,0.375,0.25,0.25]],"strokes":[Object]()],
                             protection:[:],referenceId:nil)
        return try prepare(base:bitmap(bytes,256,256),spec:spec,reference:nil,kind:kind)
    }
}

extension AIGenImage {
    private static func merge(_ frame: AIGenFrame, _ image: Data, _ mime: String?) throws -> Data {
        let head = try header(image,mime:mime,reference:false)
        let w = frame.width, h = frame.height, n = head.w
        // Base, allowed, output, optional distance field (11 B/px), plus
        // one retained caller surface, two reply surfaces, proxy/encoded
        // inputs and bounded scratch. No full-size floating point map.
        guard w*h*15 + n*n*8 + 96*mb <= 512*mb else { throw tooLarge }
        let reply = try autoreleasepool { try raster(readImage(image,width:n,height:n),n,n) }
        let blend = Blend(frame.allowed,w,h,frame.featherPx)
        let geometry = Square(w,h)
        let input = try raster(readImage(frame.photo.data,width:1024,height:1024),1024,1024)
        var output = try surface(frame.base.count)
        output.withUnsafeMutableBytes { dst in _ = frame.base.copyBytes(to:dst) }
        // Map final pixel centres back through the *rounded* upload rectangle.
        // Disallow padding samples even if the model returned a smaller square.
        func axis(_ count: Int, _ offset: Int, _ span: Int) throws -> [Int] {
            let first = (offset*n+511)/1024, last = ((offset+span)*n+511)/1024-1
            guard first <= last else { throw bad }
            return (0..<count).map { i in
                let x = (2*offset*count + (2*i+1)*span)*n/(2048*count)
                return min(last,max(first,x))
            }
        }
        let xs = try axis(w,geometry.left,geometry.w), ys = try axis(h,geometry.top,geometry.h)
        var changed = false, locked = false
        try output.withUnsafeMutableBytes { dst in
            try frame.allowed.withUnsafeBytes { mask in
                try reply.withUnsafeBytes { src in
                    try input.withUnsafeBytes { original in
                        let b = dst.bindMemory(to:UInt8.self), a = mask.bindMemory(to:UInt8.self)
                        let r = src.bindMemory(to:UInt8.self), p = original.bindMemory(to:UInt8.self)
                        for y in 0..<h {
                            for x in 0..<w {
                                let i = y*w+x
                                if a[i] == 0 { locked = true; continue }
                                guard a[i] == 255 else { throw maskError }
                                let j = 4*(ys[y]*n+xs[x])
                                let weight = blend.inside(i)
                                let dstOffset = 4*i
                                var local = false
                                for c in 0..<4 {
                                    let before = b[dstOffset+c], proposal = r[j+c]
                                    let after: UInt8
                                    if weight == 1 { after = proposal }
                                    else {
                                        let v = Double(before)+(Double(proposal)-Double(before))*weight
                                        after = UInt8(v.rounded(.toNearestOrAwayFromZero))
                                    }
                                    local = local || after != before
                                    b[dstOffset+c] = after
                                }
                                // A visible, quantized local change must also differ from
                                // the upload. A resized echo alone must never pass.
                                if !changed, local, r[j+3] != 0, b[dstOffset+3] != 0 {
                                    let u = ((2*xs[x]+1)*1024)/(2*n)
                                    let v = ((2*ys[y]+1)*1024)/(2*n)
                                    let k = 4*(v*1024+u)
                                    changed = (0..<4).contains { c in p[k+c] != r[j+c] }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard changed, locked else { throw bad }
        let matches = frame.allowed.withUnsafeBytes { mask in
            frame.base.withUnsafeBytes { before in
                output.withUnsafeBytes { after -> Bool in
                    for i in 0..<w*h where mask[i] == 0 {
                        if before.loadUnaligned(fromByteOffset:i*4,as:UInt32.self) !=
                            after.loadUnaligned(fromByteOffset:i*4,as:UInt32.self) { return false }
                    }
                    return true
                }
            }
        }
        guard matches else { throw bad }
        return output
    }

    static func compose(frame: AIGenFrame, image: Data, mime: String?) throws -> AIGenResult {
        pixelWork.lock()
        defer { pixelWork.unlock() }
        do {
            let w = frame.width, h = frame.height
            try checkCanvas(w,h)
            guard (0...64).contains(frame.featherPx), frame.base.count == 4*w*h, frame.allowed.count == w*h,
                  frame.mask.data.count <= mb, (frame.reference?.data.count ?? 0) <= 5*mb,
                  frame.photo.width == 1024, frame.photo.height == 1024,
                  frame.photo.data.count <= 5*mb else { throw bad }
            try checkPNG(frame.photo.data,width:1024,height:1024)
            let result = try autoreleasepool { try merge(frame,image,mime) }
            // Decoder released. Base, output, mask, one compressed stream,
            // encoder/reader scanlines, preview surfaces and two data URIs.
            // Include the caller surface, a possible CFData bitmap copy,
            // encoded inputs, two preview URIs and their transient copies.
            guard w*h*17+8*w+Int(compressBound(UInt(4*w*h+h)))+112*mb <= 512*mb else { throw tooLarge }
            let full = try autoreleasepool { try png(result,w,h,limit:96*mb).data }
            func preview(_ pixels: Data, _ encoded: Data? = nil) throws -> String {
                try autoreleasepool {
                    let data: Data
                    if let encoded, max(w,h) <= 1600 { data = encoded }
                    else {
                        let (a,b) = scaled(w,h,min(1600,max(w,h)))
                        let small = try raster(bitmap(pixels,w,h),a,b)
                        data = try png(small,a,b,limit:16*mb).data
                    }
                    return "data:image/png;base64,"+data.base64EncodedString()
                }
            }
            return try AIGenResult(png:full,before:preview(frame.base),after:preview(result,full),width:w,height:h)
        } catch let e as AIError where e.code == "TOO_LARGE" { throw e }
        catch { throw bad }
    }
}
