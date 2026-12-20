import Foundation
import CoreGraphics
import CoreText

enum WatermarkRender {
    private enum Content {
        case image(CGFloat)
        case text(String, String, CGFloat, UInt32)
    }

    private struct Options {
        let content: Content
        let opacity: Int
        let position: String
        let x, y, margin, angle: CGFloat
        let tile: Bool

        init?(_ raw: Any?) throws {
            guard let raw, !(raw is NSNull) else { return nil }
            guard let o = raw as? Object, let kind = o["kind"] as? String,
                  kind == "text" || kind == "image" else { throw Failure("水印类型须为文字或图片。") }
            func string(_ key: String, _ fallback: String? = nil) throws -> String {
                if o[key] == nil, let fallback { return fallback }
                guard let value = o[key] as? String else { throw Failure("水印 \(key) 须为字符串。") }
                return value
            }
            func value(_ key: String, _ range: ClosedRange<Double>, _ fallback: Double? = nil) throws -> CGFloat {
                if o[key] == nil, let fallback { return CGFloat(fallback) }
                guard let n = o[key] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, range.contains(n.doubleValue) else {
                    throw Failure("水印 \(key) 数值类型不正确或超出范围。")
                }
                return CGFloat(n.doubleValue)
            }
            var allowed: Set<String> = ["kind","opacity","position","margin","rotation","tile"]
            let percent = try value("opacity",0...100,60)
            guard percent.rounded() == percent else { throw Failure("水印不透明度须为 0 至 100 的整数。") }
            opacity = Int(percent)
            margin = try value("margin",0...0.4,0.03)
            angle = try value("rotation",-180...180,0)*CGFloat.pi/180
            position = try string("position","br")
            guard ["tl","tc","tr","ml","mc","mr","bl","bc","br","custom"].contains(position) else {
                throw Failure("水印位置无效。")
            }
            if position == "custom" {
                allowed.formUnion(["x","y"])
                x = try value("x",0...1)
                y = try value("y",0...1)
            } else {
                x = position.hasSuffix("l") ? 0 : position.hasSuffix("r") ? 1 : 0.5
                y = position.hasPrefix("t") ? 0 : position.hasPrefix("b") ? 1 : 0.5
            }
            if let field = o["tile"] {
                guard let n = field as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                    throw Failure("水印平铺须为布尔值。")
                }
                tile = n.boolValue
            } else { tile = false }
            if kind == "image" {
                allowed.formUnion(["assetId","sha256","name","scale"])
                // Same id, name and digest rules as BackgroundAssetRef. No file access here.
                for (key,maxBytes) in [("assetId",128),("name",256)] {
                    let s = try string(key)
                    guard s.utf8.count <= maxBytes, !s.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                          s != ".", s != "..",
                          s.rangeOfCharacter(from:CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/\\:"))) == nil
                    else { throw Failure("水印图片编号或名称无效。") }
                }
                let hash = try string("sha256")
                guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) })
                else { throw Failure("水印图片指纹须为 64 位十六进制字符。") }
                content = .image(try value("scale",0.01...1,0.2))
            } else {
                allowed.formUnion(["text","font","size","color"])
                let text = try string("text"), font = try string("font","Helvetica"), color = try string("color","#FFFFFF")
                guard text.unicodeScalars.count <= 128, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
                      text.rangeOfCharacter(from:CharacterSet.controlCharacters.union(.newlines)) == nil
                else { throw Failure("水印文字限一行、1 至 128 个 Unicode 标量，不能包含控制符或仅有空白。") }
                guard ["Helvetica","Helvetica-Bold","Times-Roman","Courier"].contains(font) else {
                    throw Failure("水印字体不支持，请选择列表中的本地字体。")
                }
                guard color.utf8.count == 7, color.first == "#",
                      color.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      let rgb = UInt32(color.dropFirst(),radix:16) else { throw Failure("水印颜色须为 #RRGGBB。") }
                content = .text(text,font,try value("size",0.01...0.5,0.05),rgb)
            }
            guard allowed.isSuperset(of:o.keys) else { throw Failure("水印包含未知字段或不适用于此类型、位置的设置。") }
        }
    }

    static func validate(_ raw: Any?) throws { _ = try Options(raw) }

    // Shape once at a fixed logical em. Align the ink box, not a guessed baseline.
    private struct Stamp {
        let draw: (CGContext) -> Void
        let natural: CGSize

        init(_ content: Content, _ canvas: CGSize, _ asset: CGImage?, _ target: CGColorSpace) throws {
            switch content {
            case let .image(scale):
                guard let asset, !asset.isMask, let source = asset.colorSpace,
                      source.model == .rgb || source.model == .monochrome else {
                    throw Failure("水印图片缺失或不可读，请重新定位图片。")
                }
                guard HighPrecision.canRender(source, to: target) else {
                    throw Failure("无法转换水印图片的颜色空间。")
                }
                let width = scale*canvas.width, height = width*CGFloat(asset.height)/CGFloat(asset.width)
                natural = CGSize(width:width,height:height)
                draw = { ctx in
                    ctx.draw(asset,in:CGRect(x:-width/2,y:-height/2,width:width,height:height))
                }
            case let .text(text,font,size,rgb):
                let em: CGFloat = 256
                let face = CTFontCreateWithName(font as CFString,em,nil)
                let attrs: [NSAttributedString.Key:Any] = [
                    NSAttributedString.Key(kCTFontAttributeName as String):face,
                    NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String):true
                ]
                let line = CTLineCreateWithAttributedString(NSAttributedString(string:text,attributes:attrs))
                let missing = Failure("本机字体缺少水印字形或文字没有可绘制内容，请更换文字。")
                for case let run as CTRun in CTLineGetGlyphRuns(line) as NSArray {
                    var glyphs = [CGGlyph](repeating:0,count:CTRunGetGlyphCount(run))
                    CTRunGetGlyphs(run,CFRange(location:0,length:0),&glyphs)
                    let attrs = CTRunGetAttributes(run) as NSDictionary
                    guard !glyphs.contains(0), let f = attrs[kCTFontAttributeName],
                          CFGetTypeID(f as CFTypeRef) == CTFontGetTypeID(),
                          !(CTFontCopyPostScriptName(f as! CTFont) as String).lowercased().contains("lastresort")
                    else { throw missing }
                }
                let bounds = CTLineGetBoundsWithOptions(line,.useGlyphPathBounds)
                guard !bounds.isEmpty, !bounds.isInfinite else { throw missing }
                let factor = size*min(canvas.width,canvas.height)/em
                natural = CGSize(width:bounds.width*factor,height:bounds.height*factor)
                let values: [CGFloat] = [CGFloat(rgb>>16)/255, CGFloat((rgb>>8)&255)/255, CGFloat(rgb&255)/255, 1]
                guard let s = CGColorSpace(name:CGColorSpace.sRGB), let color = CGColor(colorSpace:s,components:values),
                      let fill = color.converted(to:target,intent:.relativeColorimetric,options:nil) else {
                    throw Failure("无法转换水印文字颜色。")
                }
                draw = { ctx in
                    ctx.scaleBy(x:factor,y:factor)
                    ctx.setFillColor(fill)
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x:-bounds.midX,y:-bounds.midY)
                    CTLineDraw(line,ctx)
                }
            }
        }
    }

    private struct Layout {
        let scale: CGFloat
        let centers: [CGPoint]

        init(_ canvas: CGSize, _ size: CGSize, _ o: Options) throws {
            let w = canvas.width, h = canvas.height, side = min(w,h)
            let pad = o.margin*side, gap = max(0.05,o.margin)*side
            let c = abs(cos(o.angle)), s = abs(sin(o.angle))
            let bw = size.width*c+size.height*s, bh = size.width*s+size.height*c
            let fit = min(1,(w-2*pad)/bw,(h-2*pad)/bh)
            scale = fit
            let dx = bw*fit, dy = bh*fit
            func center(_ value: CGFloat, _ length: CGFloat, _ span: CGFloat) -> CGFloat {
                let inset = pad+span/2
                return max(inset,min(length-inset,value*length))
            }
            let cx = center(o.x,w,dx), cy = center(o.y,h,dy)
            guard o.tile else { centers = [CGPoint(x:cx,y:cy)]; return }
            // Count precisely the boxes with positive area inside the final canvas.
            func copies(_ base: CGFloat, _ span: CGFloat, _ length: CGFloat) -> ClosedRange<Int> {
                let step = span+gap
                let lo = Int(floor((-base-span/2)/step))+1
                let hi = Int(ceil((length+span/2-base)/step))-1
                return min(0,lo)...max(0,hi)
            }
            let xs = copies(cx,dx,w), ys = copies(cy,dy,h)
            guard xs.count <= 4096/ys.count else { throw Failure("水印平铺超过 4096 枚，请增大尺寸、间距或关闭平铺。") }
            centers = ys.flatMap { j in xs.map { i in CGPoint(x:cx+CGFloat(i)*(dx+gap),y:cy+CGFloat(j)*(dy+gap)) } }
        }
    }

    // Draw the mark at full alpha into 16-bit premultiplied strips. Multiply
    // opacity exactly once in integer source-over, rounding only at the target.
    private static func over<T: FixedWidthInteger & UnsignedInteger>(_ row: UnsafeMutablePointer<T>,
                _ ink: UnsafePointer<UInt16>, _ count: Int, _ opacity: Int, _ opaque: Bool) {
        let peak = Int(T.max), denominator = 65535*100
        for i in stride(from:0,to:4*count,by:4) where ink[i+3] != 0 {
            let remainder = denominator - Int(ink[i+3])*opacity
            for c in 0..<(opaque ? 3 : 4) {
                let v = Int(ink[i+c])*opacity*peak + Int(row[i+c])*remainder
                row[i+c] = T(clamping:(v+denominator/2)/denominator)
            }
        }
    }

    private static func paint(_ base: CGImage?, width w: Int, height h: Int, space: CGColorSpace,
                              options: Options?, asset: CGImage?) throws -> CGImage {
        guard (1...65500).contains(w), (1...65500).contains(h), w*h <= 80_000_000, space.model == .rgb else {
            throw Failure("水印需要不超过 8000 万像素、单边 65500 的 RGB 画布。")
        }
        let depth = base?.bitsPerComponent ?? 8
        guard (depth == 8 || depth == 16), base?.bitmapInfo.contains(.floatComponents) != true else {
            throw Failure("仅支持在 8 或 16 位整数 RGB 成片上加水印。")
        }
        let canvas = CGSize(width:w,height:h)
        let stamp = try options.map { try Stamp($0.content,canvas,asset,space) }
        let layout = try options.flatMap { o in try stamp.map { try Layout(canvas,$0.natural,o) } }
        if options?.opacity == 0, let base { return base }
        let opaque = base.map { [.none,.noneSkipLast,.noneSkipFirst].contains($0.alphaInfo) } ?? false
        let order = depth == 16 ? CGBitmapInfo.byteOrder16Little : .byteOrder32Big
        let flags = order.rawValue | (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        let error = Failure("无法分配水印合成缓冲区，请减小画布。")
        guard let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:depth,bytesPerRow:w*depth/2,
                                  space:space,bitmapInfo:flags), let destination = ctx.data else { throw error }
        let rect = CGRect(origin:.zero,size:canvas)
        if let base {
            ctx.setBlendMode(.copy)
            ctx.interpolationQuality = .none
            ctx.draw(base,in:rect)
        } else { ctx.clear(rect) }
        ctx.flush()
        if let o = options, o.opacity > 0, let stamp, let layout {
            let rows = min(h,max(1,1048576/w))
            let inkFlags = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            guard let ink = CGContext(data:nil,width:w,height:rows,bitsPerComponent:16,bytesPerRow:w*8,space:space,
                                      bitmapInfo:inkFlags), let source = ink.data else { throw error }
            ink.setRenderingIntent(.relativeColorimetric)
            ink.interpolationQuality = .high
            ink.setShouldSmoothFonts(false)
            ink.setShouldSubpixelPositionFonts(true)
            ink.setShouldSubpixelQuantizeFonts(false)
            for y in stride(from:0,to:h,by:rows) {
                let n = min(rows,h-y)
                ink.clear(CGRect(x:0,y:0,width:w,height:rows))
                for center in layout.centers {
                    ink.saveGState()
                    ink.translateBy(x:center.x,y:CGFloat(rows+y)-center.y)
                    ink.rotate(by:-o.angle)
                    ink.scaleBy(x:layout.scale,y:layout.scale)
                    stamp.draw(ink)
                    ink.restoreGState()
                }
                ink.flush()
                let at = destination.advanced(by:y*ctx.bytesPerRow)
                let p = source.assumingMemoryBound(to:UInt16.self)
                if depth == 16 { over(at.assumingMemoryBound(to:UInt16.self),p,w*n,o.opacity,opaque) }
                else { over(at.assumingMemoryBound(to:UInt8.self),p,w*n,o.opacity,opaque) }
            }
        }
        guard let result = ctx.makeImage() else { throw error }
        return result
    }

    static func apply(_ image: CGImage, watermark: Any?, asset: CGImage?) throws -> CGImage {
        guard let options = try Options(watermark) else { return image }
        guard let space = image.colorSpace else { throw Failure("水印成片缺少颜色空间。") }
        return try paint(image,width:image.width,height:image.height,space:space,options:options,asset:asset)
    }

    static func overlay(width: Int, height: Int, space: CGColorSpace, watermark: Any?, asset: CGImage?) throws -> CGImage {
        try paint(nil,width:width,height:height,space:space,options:try Options(watermark),asset:asset)
    }
}
