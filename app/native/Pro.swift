import Foundation
import CoreGraphics
import Dispatch
import ImageIO

struct RGBColor: Equatable {
    let r, g, b: UInt8
    static let white = RGBColor(r: 255, g: 255, b: 255)
}

struct BackgroundAssetRef: Equatable {
    let id: String
    let name: String
    let sha256: String
}

// Upright coordinates until the final composition step. The same pipeline serves
// thumbnails, accepted layers, temporary repair candidates and full exports.
enum Pro {
    static func parseHexColor(_ raw: Any?) throws -> RGBColor? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let s = raw as? String, s.utf8.count == 7, s.first == "#",
              s.dropFirst().allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let n = UInt32(s.dropFirst(), radix: 16) else {
            throw Failure("填充色须为 #RRGGBB 格式的六位十六进制颜色。")
        }
        return RGBColor(r: UInt8(n >> 16), g: UInt8((n >> 8) & 255), b: UInt8(n & 255))
    }

    static func watermarkAsset(_ raw: Any?) throws -> BackgroundAssetRef? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let o = raw as? Object, let kind = o["kind"] as? String, ["text","image"].contains(kind)
        else { throw Failure("水印类型无效。") }
        guard kind == "image" else { return nil }
        guard let id = o["assetId"], let sha = o["sha256"], let name = o["name"] else {
            throw Failure("图片水印引用不完整，请重新选择图片。")
        }
        return try BackgroundAssetRef.parse(["id":id,"name":name,"sha256":sha])
    }

    static func backgroundAsset(_ pro: Any?) throws -> BackgroundAssetRef? {
        guard let raw = (pro as? Object)?["cutout"], !(raw is NSNull) else { return nil }
        return try Cutout(raw).asset
    }

    static func stickers(_ pro: Any?) throws -> [StickerItem] {
        try StickerRender.parseList((pro as? Object)?["stickers"])
    }

    static func isCutoutTransparent(_ pro: Any?) -> Bool {
        guard let raw = (pro as? Object)?["cutout"], let cut = try? Cutout(raw) else { return false }
        return cut.enabled && cut.transparent
    }

    static func needsPortraitAnalysis(_ pro: Any?) -> Bool {
        guard let dict = pro as? Object, let plan = try? LayerPlan(dict) else { return false }
        return plan.needsAnalysis
    }

    static func mayWarnExpand(_ pro: Any?) -> Bool {
        guard let raw = (pro as? Object)?["expand"], !(raw is NSNull),
              let exp = try? CanvasExpansion(raw), exp.enabled, exp.color == nil else { return false }
        let corner = exp.direction == .topLeft || exp.direction == .topRight ||
                     exp.direction == .bottomLeft || exp.direction == .bottomRight
        return exp.ratio >= (corner ? 1.25 : 1.5)
    }

    static func validate(_ pro: Any?) throws { _ = try Adjustments(pro) }

    static func preservesLayers(v: Any?, pro: Any?) throws -> Bool {
        _ = try Color(v)
        let a = try Adjustments(pro)
        let plan = a.local
        return (v as? [NSNumber])?.allSatisfy { $0.doubleValue == 0 } == true &&
            !a.tone.active && !a.detail.active && a.grain == 0 && a.vignette == 0 && a.frame.identity &&
            plan?.beforeColor != true && plan?.layers.isEmpty != false &&
            plan?.outfit == nil && plan?.expand == nil && plan?.cutout == nil
    }

    // Never run precision output through the 8-bit Raster pipeline.
    static func precise(_ image: CGImage, v: Any?, pro: Any?, output: String, preview: Bool) throws -> CGImage {
        let a = try Adjustments(pro)
        let plan = a.local
        guard !a.tone.active, !a.detail.active, a.grain == 0, a.vignette == 0, a.frame.identity,
              plan?.beforeColor != true, plan?.layers.isEmpty != false,
              plan?.outfit == nil, plan?.expand == nil, plan?.cutout == nil else {
            throw Failure("高精度处理目前仅支持基础调色。请先关闭专业调整或局部图层，未自动降为 8 位。")
        }
        _ = try Color(v)
        return try HighPrecision.render(image, v: v, pro: nil, output: output, preview: preview)
    }

    static func render(_ image: CGImage, v: Any?, pro: Any?, jpeg: Bool,
                       bg: RGBColor? = nil, analysis: PortraitAnalysis? = nil,
                       bgImage: CGImage? = nil, outfitImage: CGImage? = nil,
                       missingBgFallback: Bool = false, preview: Bool = false) throws -> CGImage {
        try compose(image, base: Color(v), settings: Adjustments(pro), jpeg: jpeg,
                    bg: bg, analysis: analysis, candidate: nil,
                    bgImage: bgImage, outfitImage: outfitImage,
                    missingBgFallback: missingBgFallback, preview: preview).0
    }

    // Preserve callers that passed analysis before allowFaces in the first 0.4 build.
    static func previewInpaint(_ image: CGImage, v: Any?, pro: Any?,
                               target: Any?, protect: Any?, protectPoints: Any?,
                               analysis: PortraitAnalysis?, allowFaces: Any?, usePersonMask: Any? = nil,
                               bgImage: CGImage? = nil, outfitImage: CGImage? = nil,
                               missingBgFallback: Bool = true) throws -> Object {
        try previewInpaint(image, v: v, pro: pro, target: target, protect: protect, protectPoints: protectPoints,
                           allowFaces: allowFaces, usePersonMask: usePersonMask, analysis: analysis,
                           bgImage: bgImage, outfitImage: outfitImage, missingBgFallback: missingBgFallback)
    }

    static func previewInpaint(_ image: CGImage, v: Any?, pro: Any?,
                               target: Any?, protect: Any?, protectPoints: Any?, allowFaces: Any? = nil,
                               usePersonMask: Any? = nil, analysis: PortraitAnalysis? = nil,
                               bgImage: CGImage? = nil, outfitImage: CGImage? = nil,
                               missingBgFallback: Bool = true) throws -> Object {
        let patch = try Repair(target: target, protect: protect, points: protectPoints,
                               allowFaces: allowFaces, usePersonMask: usePersonMask)
        let (result, status) = try compose(image, base: Color(v), settings: Adjustments(pro),
                                          jpeg: false, bg: nil, analysis: analysis, candidate: patch,
                                          bgImage: bgImage, outfitImage: outfitImage,
                                          missingBgFallback: missingBgFallback, preview: true)
        guard let status else { throw Failure("未生成修补结果。") }
        if status.ratio == 0 {
            return ["blocked":true, "reason":status.reason ?? "目标区域与特征保护区完全重叠，已阻止执行。",
                    "usedPersonMask":status.usedPersonMask, "reliable":false, "warnings":status.warnings]
        }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        else { throw Failure("无法创建修补候选预览。") }
        CGImageDestinationAddImage(dst, result, nil)
        guard CGImageDestinationFinalize(dst) else { throw Failure("无法生成修补候选预览。") }
        return ["blocked":false, "partialOverlap":status.ratio < 1, "effectiveRatio":status.ratio,
                "usedPersonMask":status.usedPersonMask, "reliable":status.reliable, "warnings":status.warnings,
                "hitsPerson":status.hitsPerson, "width":result.width, "height":result.height,
                "src":"data:image/png;base64," + (data as Data).base64EncodedString()]
    }

    private static func compose(_ image: CGImage, base: Color, settings: Adjustments, jpeg: Bool,
                                bg: RGBColor?, analysis: PortraitAnalysis?, candidate: Repair?,
                                bgImage: CGImage?, outfitImage: CGImage?,
                                missingBgFallback: Bool, preview: Bool)
        throws -> (CGImage, RepairStatus?) {
        let plan = settings.local
        let missingCutout = plan?.cutout?.asset != nil && bgImage == nil
        let missingOutfit = plan?.outfit?.asset != nil && outfitImage == nil
        let missing = missingCutout || missingOutfit
        if missingOutfit, !missingBgFallback, let ref = plan?.outfit?.asset {
            throw Failure("换装参考图「\(ref.name)」缺失或内容已变更，请重新定位参考图或关闭换装层后再导出。")
        }
        if missingCutout, !missingBgFallback, let ref = plan?.cutout?.asset {
            throw Failure("背景图片「\(ref.name)」缺失或内容已变更，请重新定位背景图或改用纯色/透明底后再导出。")
        }
        if jpeg, bg == nil, plan?.cutout?.transparent == true {
            throw Failure("透明图像导出 JPEG 前必须先选择填充底色，或改用 PNG 保留透明通道。")
        }
        var pixels = try Raster(image.width, image.height)
        pixels.context.setBlendMode(.copy)
        pixels.context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        var stats: RepairStatus?
        if plan?.beforeColor == true || candidate != nil {
            let scene = try PortraitScene(image: pixels, analysis: analysis, people: plan?.portrait.people ?? [])
            if let plan {
                let guardMask = try plan.protection.mask(pixels)
                for patch in plan.repairs {
                    _ = try patch.apply(pixels, scene: scene, protected: guardMask)
                }
                stats = try candidate?.apply(pixels, scene: scene, protected: guardMask)
                if stats?.ratio == 0 { return (image,stats) }
                pixels = try plan.portrait.apply(pixels, scene: scene, protected: guardMask)
            } else if let candidate {
                stats = try candidate.apply(pixels, scene: scene, protected: nil)
                if stats?.ratio == 0 { return (image,stats) }
            }
        }
        pixels.apply(base, settings.tone)
        if settings.detail.active { pixels = try pixels.filter(settings.detail) }
        if settings.grain != 0 || settings.vignette != 0 {
            pixels.finish(grain: settings.grain, vignette: settings.vignette)
        }
        if let plan, !plan.layers.isEmpty || plan.cutout != nil || plan.outfit != nil {
            pixels = try plan.finish(pixels, analysis: analysis, bgImage: bgImage,
                                     outfitImage: outfitImage, missingBgFallback: missingBgFallback)
        }
        if !settings.frame.identity { pixels = try pixels.transform(settings.frame) }
        if let expand = plan?.expand { pixels = try expand.apply(pixels, preview: preview) }
        if jpeg && !missing { pixels.composite(bg ?? .white) }
        guard let result = pixels.context.makeImage() else { throw Failure("无法生成成片。") }
        return (result,stats)
    }
}

typealias RGB = SIMD3<Float>
typealias RGBA = SIMD4<Float>
private let neutralCurve = [0, 64, 128, 192, 255]

func number(_ raw: Any?, _ range: ClosedRange<Double>, _ key: String,
                    integer: Bool = true) throws -> Double {
    guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
          range.contains(n.doubleValue), !integer || n.doubleValue.rounded() == n.doubleValue
    else { throw Failure("专业调整参数 \(key) 超出范围或类型不正确。") }
    return n.doubleValue
}

private struct Adjustments {
    let tone: Tone
    let detail: Detail
    let grain, vignette: Float
    let frame: Frame
    let local: LayerPlan?

    init(_ raw: Any?) throws {
        let obj: Object
        if raw == nil || raw is NSNull { obj = [:] }
        else if let dict = raw as? Object { obj = dict }
        else { throw Failure("专业调整参数须为对象。") }
        let keys: Set<String> = ["whites","blacks","vibrance","texture","clarity","sharpen",
            "lumaNoise","chromaNoise","dehaze","grain","vignette","curves","hsl","lut",
            "turn","flipX","flipY","angle","tiltX","tiltY","crop",
            "portrait","protect","liquify","retouchLayers","cutout","expand","outfit","psdLayers","stickers"]
        guard keys.isSuperset(of: obj.keys) else { throw Failure("含有无法识别的专业调整参数。") }
        try StickerRender.validate(obj["stickers"])
        func scale(_ key: String, positive: Bool = false) throws -> Float {
            Float(try number(obj[key] ?? 0, positive ? 0...100 : -100...100, key)) / 100
        }
        tone = try Tone(whites: scale("whites"), blacks: scale("blacks"), vibrance: scale("vibrance"),
                        curves: obj["curves"], hsl: obj["hsl"], lut: obj["lut"])
        detail = try Detail(texture: scale("texture"), clarity: scale("clarity"),
                            sharpen: scale("sharpen", positive: true),
                            luma: scale("lumaNoise", positive: true),
                            chroma: scale("chromaNoise", positive: true), dehaze: scale("dehaze"))
        grain = try scale("grain", positive: true)
        vignette = try scale("vignette")
        frame = try Frame(obj)
        local = try LayerPlan(obj)
    }
}

private struct Cube {
    let size: Int
    let rgb: [RGB]

    init?(_ raw: Any?) throws {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let lut = raw as? Object else { throw Failure("查找表格式不正确。") }
        size = Int(try number(lut["size"], 2...65, "LUT"))
        let count = size * size * size
        guard let values = lut["values"] as? [NSNumber], values.count == count * 3 else {
            throw Failure("查找表数据长度与尺寸不符。")
        }
        var data = [RGB]()
        data.reserveCapacity(count)
        for i in stride(from: 0, to: values.count, by: 3) {
            var point = RGB.zero
            for c in 0..<3 {
                let n = values[i+c]
                guard CFGetTypeID(n) != CFBooleanGetTypeID(), (0.0...1.0).contains(n.doubleValue)
                else { throw Failure("查找表的通道值须为 0 至 1 的有效数字。") }
                point[c] = n.floatValue
            }
            data.append(point)
        }
        rgb = data
    }

    func map(_ input: RGB) -> RGB {
        let p = clamp(input) * Float(size - 1)
        let r = min(Int(p.x), size-2), g = min(Int(p.y), size-2), b = min(Int(p.z), size-2)
        let f = p - RGB(Float(r), Float(g), Float(b))
        let i = (b * size + g) * size + r
        func plane(_ j: Int) -> RGB {
            let a = rgb[j] + (rgb[j+1] - rgb[j]) * f.x
            let b = rgb[j+size] + (rgb[j+size+1] - rgb[j+size]) * f.x
            return a + (b-a) * f.y
        }
        let low = plane(i)
        return low + (plane(i+size*size) - low) * f.z
    }
}

@inline(__always) func clamp(_ x: Float) -> Float { min(1, max(0, x)) }
@inline(__always) func clamp(_ p: RGB) -> RGB { RGB(clamp(p.x), clamp(p.y), clamp(p.z)) }
@inline(__always) func luminance(_ p: RGB) -> Float { 0.2126*p.x + 0.7152*p.y + 0.0722*p.z }

struct Tone {
    let whites, blacks, vibrance: Float
    let curves, bands: [RGB]
    private let cube: Cube?
    var active: Bool {
        whites != 0 || blacks != 0 || vibrance != 0 || !curves.isEmpty || !bands.isEmpty || cube != nil
    }

    init(whites: Float, blacks: Float, vibrance: Float, curves: Any?, hsl: Any?, lut: Any?) throws {
        self.whites = whites
        self.blacks = blacks
        self.vibrance = vibrance
        cube = try Cube(lut)
        var table = [RGB]()
        if let curves {
            guard let rows = curves as? [[NSNumber]], rows.count == 4, rows.allSatisfy({ $0.count == 5 })
            else { throw Failure("曲线须为总、红、绿、蓝各五个点。") }
            let values = try rows.map { row in try row.map { Float(try number($0, 0...255, "curves")) } }
            if values.contains(where: { $0 != neutralCurve.map(Float.init) }) {
                // Compose master and channel curves once. Keep both endpoints exact.
                func sample(_ row: [Float], _ x: Float) -> Float {
                    let k = min(3, Int(x) / 64)
                    let t = (x - Float(neutralCurve[k])) / Float(neutralCurve[k+1] - neutralCurve[k])
                    return row[k] + (row[k+1] - row[k]) * t
                }
                for x in 0...255 {
                    let y = sample(values[0], Float(x))
                    table.append(RGB(sample(values[1],y), sample(values[2],y), sample(values[3],y)) / 255)
                }
            }
        }
        self.curves = table
        var sliders = [RGB]()
        if let hsl {
            guard let rows = hsl as? [[NSNumber]], rows.count == 8, rows.allSatisfy({ $0.count == 3 })
            else { throw Failure("分色须为八组色相、饱和度和明度。") }
            for row in rows {
                let t = try row.map { Float(try number($0, -100...100, "hsl")) / 100 }
                sliders.append(RGB(t[0],t[1],t[2]))
            }
        }
        bands = sliders.allSatisfy({ $0 == .zero }) ? [] : sliders
    }

    func map(_ input: RGB) -> RGB {
        var p = input
        if whites != 0 || blacks != 0 || vibrance != 0 {
            let y = luminance(p)
            let bright = max(0, 2*y-1), dark = max(0, 1-2*y)
            // Maximum slope correction is 4 × 0.24. Keep the ramp monotone
            // even at both slider limits, with no change at middle grey.
            let shift = 0.24 * (whites*bright*bright + blacks*dark*dark)
            let chroma = p.max() - p.min()
            p = clamp(p + shift + (p - y) * (vibrance * (1-chroma)))
        }
        if !curves.isEmpty {
            let x = (p * 255).rounded(.toNearestOrEven)
            p = RGB(curves[Int(x.x)].x, curves[Int(x.y)].y, curves[Int(x.z)].z)
        }
        if !bands.isEmpty { p = splitColor(p) }
        return cube?.map(p) ?? p
    }

    // Hue is measured in 60° sectors. Interpolate between adjacent controls,
    // including across red. The lightness mask fades near achromatic pixels.
    private func splitColor(_ p: RGB) -> RGB {
        let hi = p.max(), lo = p.min(), d = hi-lo
        if d <= 0.000001 { return p }
        var h: Float
        if hi == p.x { h = (p.y-p.z)/d }
        else if hi == p.y { h = (p.z-p.x)/d + 2 }
        else { h = (p.x-p.y)/d + 4 }
        if h < 0 { h += 6 }
        let index: Float
        if h < 1 { index = h*2 }
        else if h < 4 { index = h+1 }
        else if h < 5 { index = 5+(h-4)*2 }
        else { index = h+2 }
        let i = min(7, Int(index))
        let slider = bands[i] + (bands[(i+1)%8]-bands[i]) * (index-Float(i))
        if slider == .zero { return p }
        h += slider.x * 0.5
        if h < 0 { h += 6 }
        if h >= 6 { h -= 6 }
        let light = (hi+lo) * 0.5
        let sat = clamp(d / max(0.000001, 1-abs(2*light-1)) * (1+slider.y))
        let lum = light + (slider.z > 0 ? 1-light : light) * slider.z * 0.6 * min(1, d*12)
        let span = (1-abs(2*lum-1)) * sat
        let wheel = RGB(abs(h-3)-1, 2-abs(h-2), 2-abs(h-4))
        return clamp((clamp(wheel) - 0.5) * span + lum)
    }
}

// A pass is synchronous. Only non-overlapping destination rows are given to
// workers. For a neighbourhood operation the source is always a separate image.
struct Raster: @unchecked Sendable {
    let width, height: Int
    let context: CGContext
    let bytes: UnsafeMutablePointer<UInt8>

    init(_ width: Int, _ height: Int) throws {
        let format = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard width > 0, height > 0, max(width,height) <= 65500, width*height <= 80_000_000,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width*4, space: space, bitmapInfo: format),
              let data = context.data else { throw Failure("图像过大或无法分配图像内存。") }
        self.width = width
        self.height = height
        self.context = context
        bytes = data.assumingMemoryBound(to: UInt8.self)
    }

    func rows(_ body: @Sendable (Range<Int>) -> Void) {
        let chunks = min(height, min(24, 1 + width*height / 65536))
        withExtendedLifetime(context) {
            DispatchQueue.concurrentPerform(iterations: chunks) { i in
                body((height*i/chunks)..<(height*(i+1)/chunks))
            }
        }
    }

    @inline(__always) func read(_ i: Int) -> RGBA {
        let j = 4*i
        return RGBA(Float(bytes[j]),Float(bytes[j+1]),Float(bytes[j+2]),Float(bytes[j+3]))
    }

    @inline(__always) func write(_ i: Int, _ value: RGB, _ alpha: Float) {
        let j = 4*i
        let q = (clamp(value) * alpha).rounded(.toNearestOrEven)
        bytes[j] = UInt8(q.x)
        bytes[j+1] = UInt8(q.y)
        bytes[j+2] = UInt8(q.z)
        bytes[j+3] = UInt8(alpha)
    }

    func apply(_ base: Color, _ tone: Tone) {
        rows { range in
            base.apply(bytes + 4*width*range.lowerBound, count: width*range.count, jpeg: false)
            guard tone.active else { return }
            for i in (range.lowerBound*width)..<(range.upperBound*width) {
                let q = read(i)
                if q.w > 0 { write(i, tone.map(straight(q)), q.w) }
            }
        }
    }

    func finish(grain: Float, vignette: Float) {
        rows { range in
            for y in range {
                let v = (Float(y)+0.5) * 2 / Float(height) - 1
                for x in 0..<width {
                    let i = y*width+x
                    let raw = read(i)
                    if raw.w == 0 { continue }
                    var rgb = straight(raw)
                    if vignette != 0 {
                        let u = (Float(x)+0.5) * 2 / Float(width) - 1
                        let r2 = (u*u+v*v) * 0.5
                        let gain = vignette * r2 * (0.45 + 0.45*r2)
                        rgb += (vignette > 0 ? 1-rgb : rgb) * gain
                    }
                    if grain > 0 {
                        // Deterministic triangular monochrome noise, independent of task order.
                        var hash = UInt32(i) &+ 0x9e3779b9
                        hash = (hash ^ (hash >> 16)) &* 0x7feb352d
                        hash = (hash ^ (hash >> 15)) &* 0x846ca68b
                        hash ^= hash >> 16
                        let noise = Float((hash & 65535) + (hash >> 16)) / 65535 - 1
                        rgb += noise * (0.115 * grain)
                    }
                    write(i, rgb, raw.w)
                }
            }
        }
    }

    func composite(_ bg: RGBColor) {
        rows { range in
            for i in (range.lowerBound*width)..<(range.upperBound*width) {
                let j = i*4, white = 255 - bytes[j+3]
                if white > 0 {
                    let remainder = Int(white)
                    bytes[j] += UInt8((Int(bg.r)*remainder + 127)/255)
                    bytes[j+1] += UInt8((Int(bg.g)*remainder + 127)/255)
                    bytes[j+2] += UInt8((Int(bg.b)*remainder + 127)/255)
                    bytes[j+3] = 255
                }
            }
        }
    }
}

@inline(__always) func straight(_ p: RGBA) -> RGB {
    RGB(p.x,p.y,p.z) / p.w
}

struct Detail {
    let texture, clarity, sharpen, luma, chroma, dehaze: Float
    var fine: Bool { texture != 0 || sharpen != 0 || luma != 0 }
    var medium: Bool { texture != 0 || chroma != 0 }
    var wide: Bool { clarity != 0 || dehaze != 0 }
    var active: Bool { fine || medium || wide }

    // The window sums include the centre. Sums of alpha are therefore nonzero
    // for a visible centre, and an invisible neighbour has zero colour weight.
    func map(_ p: RGB, _ small: RGBA, _ mid: RGBA, _ large: RGBA) -> RGB {
        let y = luminance(p)
        let high = fine ? y - luminance(straight(small)) : 0
        let local = medium ? straight(mid) : p
        let distance = y - luminance(local)
        let surround = wide ? straight(large) : p
        var result = p
        if chroma > 0 {
            // Subtract the luminance component of the colour difference.
            let diff = local - p + distance
            result += diff * (0.94 * chroma / (1 + 32*distance*distance))
        }
        // Limit smoothing across strong edges. Bound contrast gains at each
        // scale so that a black/white step cannot generate an unbounded halo.
        let smooth = luma * 0.94 / (1 + 42*high*high)
        let residual = high * (1 - smooth)
        var change = residual - high
        if sharpen > 0 { change += sharpen * 1.45 * limited(residual, 0.085) }
        if texture != 0 { change += texture * limited(distance - 0.65*high, 0.115) }
        if clarity != 0 { change += clarity * 0.85 * limited(y - luminance(surround), 0.17) }
        result += change
        if dehaze != 0 {
            // Invert a local veil of near-white airlight, estimated from the
            // darkest channel in the neighbourhood mean. Negative adds a veil.
            let veil = dehaze * (0.08 + 0.52*surround.min())
            result += (result - 0.96) * (veil / (1 - veil))
        }
        return result
    }

    @inline(__always) private func limited(_ x: Float, _ bound: Float) -> Float {
        x / (1 + abs(x)/bound)
    }
}

// Running vertical column sums plus one horizontal sum. No full-size float
// images. Windows are clipped to the image, not to worker boundaries.
private struct Window {
    let radius: Int
    var columns: [RGBA]
    var sum = RGBA.zero

    init(_ source: Raster, _ start: Int, _ radius: Int) {
        self.radius = radius
        columns = Array(repeating: .zero, count: radius == 0 ? 0 : source.width)
        if radius == 0 { return }
        for y in max(0,start-radius)...min(source.height-1,start+radius) {
            for x in columns.indices { columns[x] += source.read(y*source.width+x) }
        }
    }

    mutating func begin(_ source: Raster, _ y: Int, _ start: Int) {
        if radius == 0 { return }
        if y != start {
            let remove = y-radius-1, add = y+radius
            if remove >= 0 {
                for x in columns.indices { columns[x] -= source.read(remove*source.width+x) }
            }
            if add < source.height {
                for x in columns.indices { columns[x] += source.read(add*source.width+x) }
            }
        }
        sum = .zero
        for x in 0..<min(radius, columns.count) { sum += columns[x] }
    }

    @inline(__always) mutating func next(_ x: Int) -> RGBA {
        if radius == 0 { return .zero }
        if x > radius { sum -= columns[x-radius-1] }
        if x+radius < columns.count { sum += columns[x+radius] }
        return sum
    }
}

extension Raster {
    // Two separable box passes approximate a Gaussian at a canvas-relative scale.
    // Reuse the opaque background for the second output; no full-size float planes.
    func blurBackdrop(_ amount: Float) throws {
        guard amount > 0 else { return }
        let radius = max(1, Int((Float(min(width,height)) * amount * 0.016).rounded()))
        let temp = try Raster(width,height)
        func pass(_ input: Raster, _ output: Raster) {
            output.rows { range in
                let first = range.lowerBound
                var window = Window(input,first,radius)
                for y in range {
                    window.begin(input,y,first)
                    for x in 0..<width {
                        output.write(y*width+x, straight(window.next(x)), 255)
                    }
                }
            }
        }
        pass(self,temp)
        pass(temp,self)
    }

    func filter(_ detail: Detail) throws -> Raster {
        let out = try Raster(width, height)
        let edge = max(width,height)
        out.rows { range in
            let first = range.lowerBound
            var fine = Window(self, first, detail.fine ? 1 : 0)
            var mid = Window(self, first, detail.medium ? min(6, max(2, edge/1000)) : 0)
            var wide = Window(self, first, detail.wide ? min(32, max(5, edge/200)) : 0)
            for y in range {
                fine.begin(self, y, first)
                mid.begin(self, y, first)
                wide.begin(self, y, first)
                for x in 0..<width {
                    let a = fine.next(x), b = mid.next(x), c = wide.next(x)
                    let i = y*width+x, raw = read(i)
                    let value = raw.w > 0 ? detail.map(straight(raw), a,b,c) : .zero
                    out.write(i, value, raw.w)
                }
            }
        }
        return out
    }
}

private struct Frame {
    let turn: Int
    let flipX, flipY: Bool
    let cosine, sine, k, l: Double
    let x, y, w, h: Double
    var warp: Bool { sine != 0 || k != 0 || l != 0 }
    var identity: Bool {
        !warp && turn == 0 && !flipX && !flipY && x == 0 && y == 0 && w == 1 && h == 1
    }

    init(_ obj: Object) throws {
        func flag(_ key: String) throws -> Bool {
            guard let raw = obj[key] else { return false }
            guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID()
            else { throw Failure("翻转参数须为布尔值。") }
            return n.boolValue
        }
        turn = Int(try number(obj["turn"] ?? 0, 0...3, "turn"))
        flipX = try flag("flipX")
        flipY = try flag("flipY")
        let a = try number(obj["angle"] ?? 0, -15...15, "angle", integer: false) * .pi / 180
        cosine = cos(a)
        sine = sin(a)
        k = try number(obj["tiltX"] ?? 0, -100...100, "tiltX", integer: false) * 0.0035
        l = try number(obj["tiltY"] ?? 0, -100...100, "tiltY", integer: false) * 0.0035
        guard let crop = (obj["crop"] ?? [0,0,1,1]) as? [NSNumber], crop.count == 4
        else { throw Failure("裁剪参数须为左、上、宽、高四项。") }
        let t = try crop.map { try number($0, 0...1, "crop", integer: false) }
        (x,y,w,h) = (t[0],t[1],t[2],t[3])
        guard x < 1, y < 1, x+w > x, y+h > y, x+w <= 1+1e-12, y+h <= 1+1e-12
        else { throw Failure("裁剪框为空或超出画布。") }
    }
}

extension Raster {
    fileprivate func transform(_ f: Frame) throws -> Raster {
        let w = f.turn % 2 == 0 ? width : height, h = f.turn % 2 == 0 ? height : width
        let cw = Double(w) * f.w, ch = Double(h) * f.h
        let out = try Raster(max(1,Int(cw.rounded())), max(1,Int(ch.rounded())))
        let left = f.x * Double(w), top = f.y * Double(h)
        func integral(_ x: Double) -> Bool { abs(x.rounded() - x) < 1e-9 }
        if !f.warp && integral(left) && integral(top) && integral(cw) && integral(ch)
            && cw >= 0.5 && ch >= 0.5 {
            // Exact permutations, including 1-pixel images, never resample.
            let x0 = Int(left.rounded()), y0 = Int(top.rounded())
            out.rows { range in
                for y in range {
                    let v = f.flipY ? h-1-y0-y : y0+y
                    for x in 0..<out.width {
                        let u = f.flipX ? w-1-x0-x : x0+x
                        let src: Int
                        switch f.turn {
                        case 0: src = v*width + u
                        case 1: src = (height-1-u)*width + v
                        case 2: src = (height-1-v)*width + width-1-u
                        default: src = u*width + width-1-v
                        }
                        let dst = (y*out.width+x)*4
                        for c in 0..<4 { out.bytes[dst+c] = bytes[src*4+c] }
                    }
                }
            }
            return out
        }

        // Inverse of: clockwise turns, display-axis flips, rotation in pixels,
        // centred perspective (p,q)/(1+k*p+l*q), continuous normalised crop.
        // The inverse denominator stays >= 0.65 everywhere on the canvas.
        out.rows { range in
            for y in range {
                let q = f.y + (Double(y)+0.5)*f.h/Double(out.height) - 0.5
                for x in 0..<out.width {
                    let p = f.x + (Double(x)+0.5)*f.w/Double(out.width) - 0.5
                    let t = 1 - f.k*p - f.l*q
                    let dx = p*Double(w)/t, dy = q*Double(h)/t
                    let u = (f.cosine*dx + f.sine*dy) * (f.flipX ? -1 : 1)
                    let v = (-f.sine*dx + f.cosine*dy) * (f.flipY ? -1 : 1)
                    let rx, ry: Double
                    switch f.turn {
                    case 0: (rx,ry) = (u,v)
                    case 1: (rx,ry) = (v,-u)
                    case 2: (rx,ry) = (-u,-v)
                    default: (rx,ry) = (-v,u)
                    }
                    let sx = rx + Double(width-1)*0.5, sy = ry + Double(height-1)*0.5
                    let color = bilinear(sx, sy, transparentEdges: f.warp).rounded(.toNearestOrEven)
                    let dst = 4*(y*out.width+x)
                    let alpha = UInt8(color.w)
                    for c in 0..<3 { out.bytes[dst+c] = min(alpha,UInt8(color[c])) }
                    out.bytes[dst+3] = alpha
                }
            }
        }
        return out
    }

    func bilinear(_ x: Double, _ y: Double, transparentEdges: Bool) -> RGBA {
        let x0 = Int(floor(x)), y0 = Int(floor(y))
        let fx = Float(x - Double(x0)), fy = Float(y - Double(y0))
        func sample(_ i: Int, _ j: Int) -> RGBA {
            if i >= 0 && i < width && j >= 0 && j < height { return read(j*width+i) }
            if transparentEdges { return .zero }
            return read(max(0,min(height-1,j))*width + max(0,min(width-1,i)))
        }
        let a = sample(x0,y0), b = sample(x0,y0+1)
        let top = a + (sample(x0+1,y0)-a)*fx
        let bottom = b + (sample(x0+1,y0+1)-b)*fx
        return top + (bottom-top)*fy
    }
}

struct LocalScene {
    let automatic,persistent:Data
    let boxes:[[Int]]
    let labels:[String]
    let persons:[String]
    let matte:Data
    let owners:Data
    let faceTargets:[String:[Int]]
}

extension Pro {
    // Transform half-open edges exactly once, using the forward equivalent
    // of Raster.transform's integer permutation. No interpolation of locks.
    static func localScene(_ source:CGImage,pro:Object,analysis:PortraitAnalysis,detected:[CGRect],
                           inherited:Data,check:LocalCheck) throws -> LocalScene {
        let settings = try Adjustments(pro), frame = settings.frame
        let w = source.width, h = source.height, n = try LocalRaster.count(w,h)
        let tw = frame.turn%2 == 0 ? w:h, th = frame.turn%2 == 0 ? h:w
        let rect = [frame.x*Double(tw),frame.y*Double(th),frame.w*Double(tw),frame.h*Double(th)]
        guard !frame.warp,rect.allSatisfy({ abs($0.rounded()-$0)<1e-9 }) else { throw LocalRaster.unsupported }
        let r = rect.map { Int($0.rounded()) }, ow = r[2], oh = r[3]
        guard ow>0, oh>0, r[0]+ow<=tw, r[1]+oh<=th else { throw LocalRaster.unsupported }
        if !inherited.isEmpty { try LocalRaster.validate(inherited,n,1,check:check) }
        let canvas = try Raster(w,h)
        let locks = try settings.local?.localLocks(canvas,analysis:analysis)
        let manual = settings.local?.portrait.people.filter { $0.manual && $0.enabled } ?? []
        func box(_ b:CGRect)->[Int]? {
            let x = max(0,Int(floor(b.minX*Double(w)))), y = max(0,Int(floor(b.minY*Double(h))))
            let u = min(w,Int(ceil(b.maxX*Double(w)))), v = min(h,Int(ceil(b.maxY*Double(h))))
            guard u>x,v>y else { return nil }
            var a:Int, t:Int, c:Int, d:Int
            switch frame.turn {
            case 0: (a,t,c,d) = (x,y,u,v)
            case 1: (a,t,c,d) = (h-v,x,h-y,u)
            case 2: (a,t,c,d) = (w-u,h-v,w-x,h-y)
            default: (a,t,c,d) = (y,w-u,v,w-x)
            }
            if frame.flipX { (a,c) = (tw-c,tw-a) }
            if frame.flipY { (t,d) = (th-d,th-t) }
            a = max(0,a-r[0]); t = max(0,t-r[1])
            c = min(ow,c-r[0]); d = min(oh,d-r[1])
            return a<c && t<d ? [a,t,c-a,d-t]:nil
        }
        let all = detected + analysis.faces.map(\.box) + (locks?.2 ?? [])
        let boxes = all.compactMap(box)
        var automatic = Data(count:ow*oh), persistent = Data(count:ow*oh)
        for b in boxes { try LocalRaster.fill(&automatic,ow,b,check) }
        for b in (locks?.1 ?? []).compactMap(box) { try LocalRaster.fill(&persistent,ow,b,check) }
        var people = analysis.faces.map { ($0.label,$0.box) }
        for person in manual { if let b = person.box { people.append((person.label,b)) } }
        var labels = [String](), faceTargets = [String:[Int]]()
        for (label,b) in people where labels.count<32 {
            if let bounds = box(b) { labels.append(label); faceTargets[label] = bounds }
        }
        // A single Vision matte is not an instance mask. Only assign an
        // isolated connected component with one unambiguous face anchor.
        let plane = analysis.personMask
        var ids = [UInt8]()
        if let m = plane {
            let mw = m.width, mh = m.height
            ids = [UInt8](repeating:0,count:mw*mh)
            var seeds = [Int:[String]]()
            for (key,b) in people {
                let x = Int(b.midX*Double(mw)), y = Int(b.midY*Double(mh))
                if x>=0,y>=0,x<mw,y<mh { seeds[y*mw+x,default:[]].append(key) }
            }
            for start in seeds.keys where m.bytes[start]>=192 && ids[start]==0 {
                var queue = [start], cursor = 0, hits = [String]()
                ids[start] = 255
                while cursor<queue.count {
                    if cursor%8192 == 0 { try check() }
                    let i = queue[cursor]; cursor += 1
                    if let keys = seeds[i] { hits += keys }
                    for j in [i-1,i+1,i-mw,i+mw] where j>=0 && j<ids.count && abs(i%mw-j%mw)<=1 &&
                        ids[j]==0 && m.bytes[j]>=128 {
                        if abs(i-j)==1 && i/mw != j/mw && mw>1 { continue }
                        ids[j] = 255; queue.append(j)
                    }
                }
                let keys = hits.filter { !$0.hasPrefix("m") }
                let hand = hits.filter { $0.hasPrefix("m") }
                if keys.count<=1, hand.count<=1, let name = (keys.first ?? hand.first),
                   let id = labels.firstIndex(of:name) {
                    for i in queue { ids[i] = UInt8(id+1) }
                }
            }
        }
        var matte = Data(count:plane == nil ? 0:ow*oh), owners = matte
        var present = Set<UInt8>(), hasSubject = false
        for y in 0..<oh {
            if y%16 == 0 { try check() }
            let v = frame.flipY ? th-1-r[1]-y:r[1]+y
            for x in 0..<ow {
                let u = frame.flipX ? tw-1-r[0]-x:r[0]+x
                let i:Int, j = y*ow+x
                switch frame.turn {
                case 0: i = v*w+u
                case 1: i = (h-1-u)*w+v
                case 2: i = (h-1-v)*w+w-1-u
                default: i = u*w+w-1-v
                }
                if (!inherited.isEmpty && inherited[inherited.startIndex+i]>0) || (locks?.0?.bytes[i] ?? 0)>0 { persistent[j] = 255 }
                if let m = plane {
                    let a = m.value(i%w,i/w,w,h)
                    matte[j] = a
                    if a>=192 {
                        hasSubject = true
                        let mx = (2*(i%w)+1)*m.width/(2*w), my = (2*(i/w)+1)*m.height/(2*h)
                        let id = ids[my*m.width+mx]
                        if id>0 && id<255 { owners[j] = id; present.insert(id) }
                    }
                }
            }
        }
        var persons = labels.enumerated().compactMap { present.contains(UInt8($0.offset+1)) ? $0.element:nil }
        // A manual label overlapping the same detected subject may use that
        // proven component. An unrelated manual box never grants body access.
        for person in manual {
            guard let b = faceTargets[person.label], !persons.contains(person.label) else { continue }
            let i = (b[1]+b[3]/2)*ow+b[0]+b[2]/2
            if !owners.isEmpty, owners[i]>0, person.box != nil { persons.append(person.label) }
        }
        return LocalScene(automatic:automatic,persistent:persistent,boxes:boxes,labels:labels,persons:persons,
                          matte:hasSubject ? matte:Data(),owners:owners,faceTargets:faceTargets)
    }
}
