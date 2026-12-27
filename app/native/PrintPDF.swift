import Foundation
import CoreGraphics
import ImageIO

/// Fixed-layout photo pages. Only the caller owns source authorization and publication.
enum PrintPDF {
    static func checkSource(_ item:Object) throws {
        if (item["pro"] as? Object)?["localResult"] != nil {
            throw Failure("本地结果暂不支持印刷 PDF，请导出 sRGB PNG 或 JPEG。")
        }
    }

    private static let mm = 72.0 / 25.4
    private static let pdfLimit = 512 * 1024 * 1024
    private static let tooLarge = Failure("印刷 PDF 超过 512 MiB，请拆批导出。")
    private static let profiles: [String: CFString] = [
        "srgb": CGColorSpace.sRGB, "displayP3": CGColorSpace.displayP3,
        "adobeRGB": CGColorSpace.adobeRGB1998, "genericCMYK": CGColorSpace.genericCMYK
    ]

    // One immutable validation and layout pass, including when restoring a project.
    private struct Layout {
        let media, trim, bleed, clip: CGRect
        let fill, marks: Bool
        let dpi: Int
        let icc: String
        let space: CGColorSpace
        let profile: Data
        let whiteEdges: [String]

        init(_ options: Object) throws {
            func choice(_ key: String, _ fallback: String, _ values: [String]) throws -> String {
                guard let s = (options[key] ?? fallback) as? String, values.contains(s) else {
                    throw Failure("印刷参数 \(key) 选项无效。")
                }
                return s
            }
            func number(_ value: Any?, _ key: String, _ range: ClosedRange<Double>) throws -> Double {
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, range.contains(n.doubleValue) else {
                    throw Failure("印刷参数 \(key) 须为有效范围内的数字。")
                }
                return n.doubleValue
            }
            let presets: [String: (Double, Double)] = [
                "a3": (297,420), "a4": (210,297), "a5": (148,210),
                "4x6": (4*25.4,6*25.4), "5x7": (5*25.4,7*25.4),
                "8x10": (8*25.4,10*25.4), "letter": (8.5*25.4,11*25.4)
            ]
            let paper = try choice("paper", "a4", Array(presets.keys) + ["custom"])
            var allowed: Set<String> = ["paper","orientation","dpi","margins","scale","bleed","cropMarks","icc"]
            let w, h: Double
            if let preset = presets[paper] {
                (w,h) = preset
            } else {
                allowed.formUnion(["unit","width","height"])
                let factor = try choice("unit", "", ["mm","inch"]) == "inch" ? 25.4 : 1
                let bounds = (10 / factor)...(1000 / factor)
                w = try number(options["width"], "width", bounds) * factor
                h = try number(options["height"], "height", bounds) * factor
            }
            guard allowed.isSuperset(of: options.keys) else { throw Failure("印刷设置包含未知字段或预设纸型附带了自定义尺寸。") }
            let portrait = try choice("orientation", "portrait", ["portrait","landscape"]) == "portrait"
            let width = portrait ? min(w,h) : max(w,h)
            let height = portrait ? max(w,h) : min(w,h)
            let resolution = try number(options["dpi"] ?? 300, "dpi", 72...600)
            guard resolution.rounded() == resolution else { throw Failure("印刷 DPI 须为 72 至 600 的整数。") }
            dpi = Int(resolution)
            fill = try choice("scale", "fit", ["fit","fill"]) == "fill"
            let sides = ["top","right","bottom","left"]
            let standard = Dictionary(uniqueKeysWithValues: sides.map { ($0,10) })
            guard let margins = (options["margins"] ?? standard) as? Object,
                  Set(margins.keys) == Set(sides) else { throw Failure("印刷边距仅支持上、右、下、左四边，且必须填全。") }
            let m = try sides.map { try number(margins[$0], $0, 0...500) }
            let (top,right,bottom,left) = (m[0],m[1],m[2],m[3])
            // Compare sums in mm before changing units. Allow at most one floating-point step at equality.
            guard left + right + 1 <= width.nextUp, top + bottom + 1 <= height.nextUp else {
                throw Failure("转向后的纸张扣除边距须至少保留 1 × 1 毫米。")
            }
            let outset = try number(options["bleed"] ?? 0, "bleed", 0...20)
            guard let flag = (options["cropMarks"] ?? false) as? NSNumber,
                  CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Failure("裁切标记须为布尔值。") }
            marks = flag.boolValue
            let border = (outset + (marks ? 7 : 0)) * mm
            trim = CGRect(x:border, y:border, width:width*mm, height:height*mm)
            media = CGRect(x:0, y:0, width:width*mm+2*border, height:height*mm+2*border)
            bleed = trim.insetBy(dx:-outset*mm, dy:-outset*mm)
            let extend = fill
            func inset(_ margin: Double) -> Double { (extend && margin == 0 ? -outset : margin)*mm }
            clip = CGRect(x:trim.minX+inset(left), y:trim.minY+inset(bottom),
                          width:trim.width-inset(left)-inset(right), height:trim.height-inset(bottom)-inset(top))
            whiteEdges = zip(["上","右","下","左"],m).compactMap { edge, margin in
                outset > 0 && (!extend || margin > 0) ? edge : nil
            }
            icc = try choice("icc", "srgb", Array(profiles.keys))
            let cmyk = icc == "genericCMYK"
            guard let name = profiles[icc], let target = CGColorSpace(name:name),
                  target.model == (cmyk ? .cmyk : .rgb), target.numberOfComponents == (cmyk ? 4 : 3),
                  let data = target.copyICCData() as Data?, !data.isEmpty else {
                throw Failure("本机缺少指定的印刷 ICC 配置，请更换色彩空间。")
            }
            space = target
            profile = data
        }

        func photo(_ w: Int, _ h: Int) throws -> (rect: CGRect, page: Object) {
            guard (1...65500).contains(w), (1...65500).contains(h), w*h <= 80_000_000 else {
                throw Failure("印刷照片最多 8000 万像素，长边不超过 65500。")
            }
            let sx = clip.width / Double(w), sy = clip.height / Double(h)
            let k = fill ? max(sx,sy) : min(sx,sy)
            let width = Double(w)*k, height = Double(h)*k
            let rect = CGRect(x:clip.midX-width/2, y:clip.midY-height/2, width:width, height:height)
            let effective = min(72*Double(w)/width,72*Double(h)/height)
            let low = effective < Double(dpi)-1e-6
            var warnings = low ? ["有效分辨率低于目标 \(dpi) DPI。"] : []
            if !whiteEdges.isEmpty {
                warnings.append("出血未铺满：\(whiteEdges.joined(separator:"、"))边留白。")
            }
            func values(_ r: CGRect) -> [Double] { [r.minX,r.minY,r.width,r.height] }
            return (rect, ["mediaBox":values(media), "trimBox":values(trim), "bleedBox":values(bleed),
                           "clipRect":values(clip), "imageRect":values(rect), "pixelWidth":w, "pixelHeight":h,
                           "targetDPI":dpi, "effectiveDPI":Double(effective), "lowDPI":low, "icc":icc, "warnings":warnings])
        }

        func draw(_ image: CGImage, at rect: CGRect, in context: CGContext) {
            func box(_ value: CGRect) -> Data {
                var copy = value
                return Data(bytes:&copy, count:MemoryLayout<CGRect>.size)
            }
            let info = [kCGPDFContextMediaBox:box(media), kCGPDFContextTrimBox:box(trim), kCGPDFContextBleedBox:box(bleed)]
            context.beginPDFPage(info as CFDictionary)
            context.saveGState()
            context.clip(to:clip)
            context.draw(image, in:rect)
            context.restoreGState()
            if marks {
                context.setLineCap(.butt)
                context.setLineWidth(0.5)
                context.setStrokeColor(gray:0, alpha:1)
                for dx: Double in [-1,1] {
                    for dy: Double in [-1,1] {
                        let x = dx < 0 ? trim.minX : trim.maxX, y = dy < 0 ? trim.minY : trim.maxY
                        let bx = dx < 0 ? bleed.minX : bleed.maxX, by = dy < 0 ? bleed.minY : bleed.maxY
                        context.move(to:CGPoint(x:bx+dx*2*mm, y:y))
                        context.addLine(to:CGPoint(x:bx+dx*6*mm, y:y))
                        context.move(to:CGPoint(x:x, y:by+dy*2*mm))
                        context.addLine(to:CGPoint(x:x, y:by+dy*6*mm))
                    }
                }
                context.strokePath()
            }
            context.endPDFPage()
        }
    }

    static func validate(_ settings: Object) throws { _ = try Layout(settings) }

    private static func converted(_ image: CGImage, to target: CGColorSpace) throws -> CGImage {
        guard !image.isMask, image.bitsPerComponent == 8, !image.bitmapInfo.contains(.floatComponents),
              let source = image.colorSpace, source.model == .rgb, source.copyICCData() != nil else {
            throw Failure("印刷须使用带 ICC 配置的 8 位 RGB 照片。")
        }
        let same = CFEqual(source,target)
        guard same || CGColorConversionInfo(src:source,dst:target) != nil ||
                CGColor(colorSpace:source, components:[0.25,0.5,0.75,1])?.converted(to:target, intent:.relativeColorimetric, options:nil) != nil
        else { throw Failure("照片无法转换到指定印刷 ICC 配置。") }
        let w = image.width, h = image.height
        let bounds = CGRect(x:0,y:0,width:w,height:h)
        func render(_ input: CGImage, _ space: CGColorSpace, onWhite: Bool) throws -> CGImage {
            let flags = space.model == .cmyk ? 0 : CGImageAlphaInfo.noneSkipLast.rawValue
            guard let ctx = CGContext(data:nil, width:w, height:h, bitsPerComponent:8, bytesPerRow:w*4,
                                      space:space, bitmapInfo:flags) else { throw Failure("内存不足或不支持此印刷色彩配置。") }
            ctx.setRenderingIntent(.relativeColorimetric)
            ctx.interpolationQuality = .none
            if onWhite {
                ctx.setFillColor(red:1,green:1,blue:1,alpha:1)
                ctx.fill(bounds)
            } else {
                ctx.setBlendMode(.copy)
            }
            ctx.draw(input,in:bounds)
            guard let result = ctx.makeImage(), result.colorSpace.map({ CFEqual($0,space) }) == true else {
                throw Failure("印刷照片颜色转换失败。")
            }
            return result
        }
        let hasAlpha = ![CGImageAlphaInfo.none,.noneSkipFirst,.noneSkipLast].contains(image.alphaInfo)
        // Flatten in source RGB before the (possibly nonlinear) target transform.
        if hasAlpha && !same {
            return try render(render(image,source,onWhite:true),target,onWhite:false)
        }
        return try render(image,target,onWhite:hasAlpha)
    }

    // Bound actual compressed writes, including the xref/trailer on close. A raw pixel
    // estimate would reject compressible, valid jobs and miss PDF container overhead.
    private final class Sink {
        var data = Data()
        var overflow = false

        func consumer() -> CGDataConsumer? {
            var callbacks = CGDataConsumerCallbacks(putBytes: { info, bytes, count in
                guard let info else { return 0 }
                let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
                guard !sink.overflow, count <= pdfLimit - sink.data.count else {
                    sink.overflow = true
                    return 0
                }
                sink.data.append(bytes.assumingMemoryBound(to:UInt8.self),count:count)
                return count
            }, releaseConsumer: { info in
                if let info { Unmanaged<Sink>.fromOpaque(info).release() }
            })
            let pointer = Unmanaged.passRetained(self).toOpaque()
            guard let output = CGDataConsumer(info:pointer, cbks:&callbacks) else {
                Unmanaged<Sink>.fromOpaque(pointer).release()
                return nil
            }
            return output
        }
    }

    static func encode(count: Int, settings: Object, image: (Int) throws -> CGImage) throws -> (data: Data, pages: [Object]) {
        let layout = try Layout(settings)
        guard (1...50).contains(count) else { throw Failure("印刷 PDF 每批须为 1 至 50 页，请拆批导出。") }
        let sink = Sink()
        guard let output = sink.consumer(), let pdf = CGContext(consumer:output,mediaBox:nil,nil) else {
            throw Failure("无法创建印刷 PDF。")
        }
        var pages = [Object]()
        do {
            for i in 0..<count {
                let page = try autoreleasepool { () throws -> Object in
                    let input = try image(i)
                    let (rect,meta) = try layout.photo(input.width,input.height)
                    let photo = try converted(input,to:layout.space)
                    layout.draw(photo,at:rect,in:pdf)
                    guard !sink.overflow else { throw tooLarge }
                    return meta
                }
                pages.append(page)
            }
        } catch {
            pdf.closePDF()
            throw Failure("第 \(pages.count+1) 页：\(error.localizedDescription)")
        }
        pdf.closePDF()
        guard !sink.overflow else { throw tooLarge }
        guard !sink.data.isEmpty else { throw Failure("印刷 PDF 写入失败。") }
        return (sink.data,pages)
    }

    private static func raster(_ page: CGPDFPage, edge: Int, visible: CGRect? = nil) throws -> CGImage {
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0, max(box.width,box.height) <= 3000 else {
            throw Failure("印刷页面尺寸异常。")
        }
        let scale = Double(edge) / max(box.width,box.height)
        let w = max(1,Int((box.width*scale).rounded())), h = max(1,Int((box.height*scale).rounded()))
        guard let rgb = CGColorSpace(name:CGColorSpace.sRGB),
              let ctx = CGContext(data:nil, width:w, height:h, bitsPerComponent:8, bytesPerRow:w*4,
                                  space:rgb, bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {
            throw Failure("无法创建印刷页面预览。")
        }
        let canvas = CGRect(x:0,y:0,width:w,height:h)
        if visible == nil {
            ctx.setFillColor(gray:1,alpha:1)
            ctx.fill(canvas)
        } else {
            ctx.clear(canvas)
        }
        let sx = Double(w)/box.width, sy = Double(h)/box.height
        ctx.scaleBy(x:sx, y:sy)
        ctx.drawPDFPage(page)
        if let visible {
            // The embedded photo is opaque, including on an all-white page.
            // A subpixel sliver may vanish in the thumbnail. For that case
            // also sample a magnified view centred on the visible photo.
            guard let data = ctx.data else { throw Failure("印刷页面无法取样。") }
            var x = Int(visible.midX*sx), y = Int(visible.midY*sy)
            if visible.width*sx < 2 || visible.height*sy < 2 {
                ctx.clear(box)
                x = w/2
                y = h/2
                ctx.translateBy(x:(Double(x)+0.5)/sx, y:(Double(y)+0.5)/sy)
                ctx.scaleBy(x:2/(sx*visible.width), y:2/(sy*visible.height))
                ctx.translateBy(x:-visible.midX, y:-visible.midY)
                ctx.drawPDFPage(page)
            }
            guard (0..<w).contains(x), (0..<h).contains(y),
                  data.load(fromByteOffset:((h-1-y)*w+x)*4+3, as:UInt8.self) > 0 else {
                throw Failure("印刷页面回绘时未找到可见照片。")
            }
        }
        guard let image = ctx.makeImage() else { throw Failure("印刷页面回绘失败。") }
        return image
    }

    static func preview(_ image: CGImage, settings: Object) throws -> Object {
        let (data,pages) = try encode(count:1,settings:settings) { _ in image }
        guard let provider = CGDataProvider(data:data as CFData), let doc = CGPDFDocument(provider),
              doc.numberOfPages == 1, let page = doc.page(at:1) else { throw Failure("印刷预览回读失败。") }
        let thumb = try raster(page,edge:1600)
        let bytes = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(bytes,"public.png" as CFString,1,nil) else {
            throw Failure("无法创建印刷预览 PNG。")
        }
        CGImageDestinationAddImage(dst,thumb,nil)
        guard CGImageDestinationFinalize(dst), bytes.length > 0, bytes.length <= 16*1024*1024 else {
            throw Failure("印刷预览编码失败或超过 16 MiB。")
        }
        return ["src":"data:image/png;base64,"+(bytes as Data).base64EncodedString(),
                "width":thumb.width, "height":thumb.height, "page":pages[0]]
    }

    // Quartz can repair a truncated trailer silently. Require a complete local
    // output with a real xref before asking Quartz to reopen and parse it.
    private static func checkFile(_ url: URL) throws {
        let invalid = Failure("印刷 PDF 文件不完整或已损坏。")
        guard url.isFileURL, let f = try? FileHandle(forReadingFrom:url) else { throw invalid }
        defer { try? f.close() }
        guard let size = try? f.seekToEnd(), size >= 32 else { throw invalid }
        guard size <= pdfLimit else { throw tooLarge }
        let start = size - min(128,size)
        guard (try? f.seek(toOffset:0)) != nil, (try? f.read(upToCount:5)) == Data("%PDF-".utf8),
              (try? f.seek(toOffset:start)) != nil, let bytes = try? f.readToEnd() else { throw invalid }
        let tail = String(decoding:bytes,as:UTF8.self)
        guard tail.hasSuffix("%%EOF\n") || tail.hasSuffix("%%EOF\r\n") else { throw invalid }
        let fields = tail.split(whereSeparator:\.isWhitespace).suffix(3)
        guard fields.count == 3, fields.first == "startxref", fields.last == "%%EOF",
              let offset = UInt64(fields[fields.startIndex+1]), offset < size-4,
              (try? f.seek(toOffset:offset)) != nil, (try? f.read(upToCount:4)) == Data("xref".utf8) else { throw invalid }
    }

    private static func matches(_ dict: CGPDFDictionaryRef, _ key: String, _ expected: CGRect) -> Bool {
        var a: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(dict,key,&a), let a, CGPDFArrayGetCount(a) == 4 else { return false }
        var values = [CGFloat](repeating:0,count:4)
        for i in 0..<4 {
            guard CGPDFArrayGetNumber(a,i,&values[i]), values[i].isFinite else { return false }
        }
        let actual = [values[0],values[1],values[2]-values[0],values[3]-values[1]]
        return zip(actual,[expected.minX,expected.minY,expected.width,expected.height]).allSatisfy { abs($0-$1) <= 0.01 }
    }

    // Only accept the single image actually invoked by the page. A leftover
    // resource on a page without a Do operator is not proof of a printed photo.
    private struct Invocation {
        var count = 0
        var stream: CGPDFStreamRef?
    }

    private static func inspect(_ page: CGPDFPage, _ layout: Layout, _ w: Int, _ h: Int, _ photo: CGRect) throws {
        guard let dict = page.dictionary, page.rotationAngle == 0,
              !CGPDFDictionaryGetObject(dict,"UserUnit",nil),
              matches(dict,"MediaBox",layout.media), matches(dict,"TrimBox",layout.trim),
              matches(dict,"BleedBox",layout.bleed), page.getBoxRect(.cropBox) == page.getBoxRect(.mediaBox)
        else { throw Failure("印刷 PDF 页面框缺失、尺寸不符或页面方向错误。") }
        guard let table = CGPDFOperatorTableCreate() else { throw Failure("无法检查印刷页面绘制指令。") }
        defer { CGPDFOperatorTableRelease(table) }
        CGPDFOperatorTableSetCallback(table,"Do") { scanner, info in
            guard let info else { return }
            let p = info.assumingMemoryBound(to:Invocation.self)
            p.pointee.count += 1
            var name: UnsafePointer<CChar>?
            if CGPDFScannerPopName(scanner,&name), let name,
               let obj = CGPDFContentStreamGetResource(CGPDFScannerGetContentStream(scanner),"XObject",name) {
                _ = CGPDFObjectGetValue(obj,.stream,&p.pointee.stream)
            }
        }
        let contents = CGPDFContentStreamCreateWithPage(page)
        defer { CGPDFContentStreamRelease(contents) }
        var call = Invocation()
        let scanned = withUnsafeMutablePointer(to:&call) { ptr in
            let scanner = CGPDFScannerCreate(contents,table,ptr)
            defer { CGPDFScannerRelease(scanner) }
            return CGPDFScannerScan(scanner)
        }
        var type, name: UnsafePointer<CChar>?
        var width = 0, height = 0, bpc = 0, n = 0
        guard scanned, call.count == 1, let stream = call.stream, let d = CGPDFStreamGetDictionary(stream),
              CGPDFDictionaryGetName(d,"Subtype",&type), let type, String(cString:type) == "Image",
              CGPDFDictionaryGetInteger(d,"Width",&width), width == w,
              CGPDFDictionaryGetInteger(d,"Height",&height), height == h,
              CGPDFDictionaryGetInteger(d,"BitsPerComponent",&bpc), bpc == 8 else {
            throw Failure("印刷 PDF 缺少照片或像素尺寸、位深不符。")
        }
        var colors: CGPDFArrayRef?, profile: CGPDFStreamRef?
        var format = CGPDFDataFormat.raw
        guard CGPDFDictionaryGetArray(d,"ColorSpace",&colors), let colors, CGPDFArrayGetCount(colors) == 2,
              CGPDFArrayGetName(colors,0,&name), let name, String(cString:name) == "ICCBased",
              CGPDFArrayGetStream(colors,1,&profile), let profile, let pd = CGPDFStreamGetDictionary(profile),
              CGPDFDictionaryGetInteger(pd,"N",&n), n == layout.space.numberOfComponents,
              let icc = CGPDFStreamCopyData(profile,&format) as Data?, format == .raw, icc == layout.profile else {
            throw Failure("印刷 PDF 的 ICC 通道或配置内容不符。")
        }
        guard let pixels = CGPDFStreamCopyData(stream,&format), format == .raw, CFDataGetLength(pixels) == w*h*n else {
            throw Failure("印刷 PDF 图片数据损坏。")
        }
        _ = try raster(page,edge:192,visible:photo.intersection(layout.clip))
    }

    static func verify(_ url: URL, settings: Object, pages: [Object]) throws {
        let layout = try Layout(settings)
        try checkFile(url)
        guard (1...50).contains(pages.count), let doc = CGPDFDocument(url as CFURL), !doc.isEncrypted,
              doc.numberOfPages == pages.count else { throw Failure("印刷 PDF 回读失败或页数不符。") }
        for (i,meta) in pages.enumerated() {
            do {
                try autoreleasepool {
                    guard let page = doc.page(at:i+1), let w = meta["pixelWidth"] as? Int,
                          let h = meta["pixelHeight"] as? Int, meta["icc"] as? String == layout.icc else {
                        throw Failure("印刷 PDF 缺页或页面记录不符。")
                    }
                    let (photo,expected) = try layout.photo(w,h)
                    for key in ["mediaBox","trimBox","bleedBox","imageRect","clipRect"] {
                        guard let values = meta[key] as? [Double], let coords = expected[key] as? [Double],
                              values.count == 4, zip(values,coords).allSatisfy({ abs($0-$1) <= 0.01 }) else {
                            throw Failure("印刷 PDF 页面记录与排版不符。")
                        }
                    }
                    try inspect(page,layout,w,h,photo)
                }
            } catch {
                throw Failure("第 \(i+1) 页：\(error.localizedDescription)")
            }
        }
    }
}
