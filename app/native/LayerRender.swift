import Foundation
import CoreGraphics
import Dispatch
import Vision

// All parsing is strict, including disabled layers. Never let an invalid Bool
// through NSNumber's implicit conversion to 0 or 1.
enum EditInput {
    static func object(_ raw: Any?, _ keys: Set<String>, _ name: String) throws -> Object {
        guard let obj = (raw ?? Object()) as? Object, keys.isSuperset(of: obj.keys)
        else { throw Failure("\(name)格式或字段不正确。") }
        return obj
    }

    static func flag(_ value: Any?, _ fallback: Bool = false) throws -> Bool {
        guard let value else { return fallback }
        guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID()
        else { throw Failure("开关参数必须为布尔值。") }
        return n.boolValue
    }

    static func scale(_ raw: Any?, _ name: String, signed: Bool = false) throws -> Float {
        Float(try number(raw ?? 0, signed ? -100...100 : 0...100, name)) / 100
    }

    static func label(_ s: String) -> Bool {
        if s.first == "m" {
            return s.dropFirst().first != "0" &&
                s.count > 1 && s.dropFirst().allSatisfy { $0.isASCII && $0.isNumber }
        }
        return s.count == 2 && s.allSatisfy { $0.isASCII && $0.isNumber } && (1...16).contains(Int(s) ?? 0)
    }

    static func pair(_ values: [Any]) throws -> CGPoint {
        CGPoint(x: try number(values[0], 0...1, "横坐标", integer: false),
                y: try number(values[1], 0...1, "纵坐标", integer: false))
    }

    static func box(_ raw: Any?) throws -> CGRect? {
        guard let raw else { return nil }
        guard let values = raw as? [Any], values.count == 4 else { throw Failure("人物选框格式错误。") }
        let a = try values.map { try number($0, 0...1, "人物选框", integer: false) }
        guard a[0]+a[2] <= 1+1e-12, a[1]+a[3] <= 1+1e-12,
              a[0]+a[2] > a[0], a[1]+a[3] > a[1], a[0]<1, a[1]<1
        else { throw Failure("人物选框为空或超出原图。") }
        return CGRect(x:a[0], y:a[1], width:a[2], height:a[3])
    }
}

struct Brush {
    let r: Double
    let pts: [CGPoint]

    static func strokes(_ raw: Any?, limit: Int = 64, radius: ClosedRange<Double> = 0.004...0.25) throws -> [Brush] {
        guard let list = (raw ?? [Object]()) as? [Object], list.count <= limit
        else { throw Failure("笔划格式错误或超过 \(limit) 笔。") }
        return try list.map { entry in
            let s = try EditInput.object(entry, ["r","pts"], "笔划")
            return try parse(s,radius)
        }
    }

    static func parse(_ s: Object, _ radius: ClosedRange<Double>) throws -> Brush {
        let r = try number(s["r"], radius, "笔刷半径", integer: false)
        guard let path = s["pts"] as? [[Any]], (1...512).contains(path.count),
              path.allSatisfy({ $0.count == 2 }) else { throw Failure("每笔须含 1 至 512 对坐标。") }
        return Brush(r:r, pts:try path.map(EditInput.pair))
    }

    static func points(_ raw: Any?) throws -> [Brush] {
        guard let list = (raw ?? [Any]()) as? [Any], list.count <= 64
        else { throw Failure("保护点格式错误或超过 64 个。") }
        return try list.map { item in
            let values: [Any], radius: Any
            if let a = item as? [Any], a.count == 2 || a.count == 3 {
                values = a
                radius = a.count == 3 ? a[2] : 0.018
            } else {
                let obj = try EditInput.object(item, ["r","x","y"], "保护点")
                guard let x = obj["x"], let y = obj["y"] else { throw Failure("保护点缺少坐标。") }
                values = [x,y]
                radius = obj["r"] ?? 0.018
            }
            let r = try number(radius, 0.004...0.15, "保护点半径", integer: false)
            return Brush(r:r, pts:[try EditInput.pair(values)])
        }
    }
}

struct Protection {
    let marks: [Brush]
    init(_ raw: Any?) throws {
        let obj = try EditInput.object(raw, ["points","strokes"], "特征保护")
        marks = try Brush.points(obj["points"]) + Brush.strokes(obj["strokes"],radius:0.004...0.15)
    }
    func mask(_ image: Raster) throws -> EditMask? { try EditMask.lock(image,marks) }
}

// A mask is mutable only while constructed or during disjoint row/column passes.
// Core Graphics is used only for rasterising paths on one thread, never concurrently.
final class EditMask: @unchecked Sendable {
    let width, height: Int
    let bytes: UnsafeMutablePointer<UInt8>
    private let context: CGContext
    init(_ image: Raster) throws {
        width = image.width
        height = image.height
        guard let ctx = CGContext(data:nil, width:width, height:height, bitsPerComponent:8, bytesPerRow:width,
                                  space:CGColorSpaceCreateDeviceGray(), bitmapInfo:CGImageAlphaInfo.none.rawValue),
              let base = ctx.data else { throw Failure("无法分配蒙版内存。") }
        bytes = base.assumingMemoryBound(to: UInt8.self)
        context = ctx
        bytes.initialize(repeating:0,count:width*height)
        // A path is measured from the top, just like a raw bitmap row.
        ctx.translateBy(x:0,y:CGFloat(height))
        ctx.scaleBy(x:1,y:-1)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
    }

    func paint(_ strokes: [Brush], add: Bool = true, hard: Bool = false) {
        let ink = add ? 1.0 : 0.0
        context.setFillColor(gray:ink,alpha:1)
        context.setStrokeColor(gray:ink,alpha:1)
        let w = Double(width), h = Double(height)
        for stroke in strokes {
            let r = max(0.8, stroke.r*min(w,h)) + (hard ? 0.8 : 0)
            let first = stroke.pts[0]
            let start = CGPoint(x:first.x*w,y:first.y*h)
            if stroke.pts.allSatisfy({ $0 == first }) {
                context.fillEllipse(in:CGRect(x:start.x-r,y:start.y-r,width:2*r,height:2*r))
            } else {
                context.setLineWidth(2*r)
                context.beginPath()
                context.move(to:start)
                for p in stroke.pts.dropFirst() { context.addLine(to:CGPoint(x:p.x*w,y:p.y*h)) }
                context.strokePath()
            }
        }
        context.flush()
    }

    static func lock(_ image: Raster, _ marks: [Brush]) throws -> EditMask? {
        if marks.isEmpty { return nil }
        let m = try EditMask(image)
        m.paint(marks,hard:true)
        return m
    }

    func person(_ plane: MaskPlane?, background: Bool, image: Raster) {
        guard let plane else { return }
        image.rows { range in
            for y in range {
                for x in 0..<width {
                    let a = plane.value(x,y,width,height)
                    bytes[y*width+x] = background ? 255-a : a
                }
            }
        }
    }

    // Rectangular min/max in linear time using a monotone queue per scanline.
    // The same separable passes implement a clipped box blur for feathering.
    func refine(_ image: Raster, expand: Int, feather: Int) throws {
        guard expand != 0 || feather != 0 else { return }
        let tmp = try EditMask(image)
        func axis(_ from: EditMask, _ to: EditMask, _ vertical: Bool, _ radius: Int, _ op: Int) {
            let count = vertical ? width : height, length = vertical ? height : width
            let step = vertical ? width : 1, pitch = vertical ? 1 : width
            let jobs = min(count,16)
            DispatchQueue.concurrentPerform(iterations:jobs) { chunk in
                var queue = [Int](repeating:0,count:op==0 ? 0 : length)
                for line in (count*chunk/jobs)..<(count*(chunk+1)/jobs) {
                    let src = from.bytes + line*pitch, dst = to.bytes + line*pitch
                    var start = 0, end = 0, sum = 0, head = 0, tail = 0
                    for x in 0..<length {
                        while end < min(length,x+radius+1) {
                            let a = src[end*step]
                            if op == 0 { sum += Int(a) }
                            else {
                                while head < tail {
                                    let b = src[queue[tail-1]*step]
                                    if op > 0 ? b > a : b < a { break }
                                    tail -= 1
                                }
                                queue[tail] = end
                                tail += 1
                            }
                            end += 1
                        }
                        if start < x-radius {
                            if op == 0 { sum -= Int(src[start*step]) }
                            else if queue[head] == start { head += 1 }
                            start += 1
                        }
                        let n = end-start
                        dst[x*step] = op == 0 ? UInt8((sum+n/2)/n) : src[queue[head]*step]
                    }
                }
            }
        }
        let edge = Double(min(width,height))
        if expand != 0 {
            let r = max(1,Int((edge*Double(abs(expand))/2000).rounded()))
            axis(self,tmp,false,r,expand)
            axis(tmp,self,true,r,expand)
        }
        if feather > 0 {
            let r = max(1,Int((edge*Double(feather)/4000).rounded()))
            axis(self,tmp,false,r,0)
            axis(tmp,self,true,r,0)
        }
    }
}

extension MaskPlane {
    // Sample between pixel centres; scale the analysis without changing orientation.
    @inline(__always) func value(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> UInt8 {
        if w == width && h == height { return bytes[y*w+x] }
        let u = min(Double(width-1),max(0,(Double(x)+0.5)*Double(width)/Double(w)-0.5))
        let v = min(Double(height-1),max(0,(Double(y)+0.5)*Double(height)/Double(h)-0.5))
        let a = Int(u), b = Int(v), c = min(width-1,a+1), d = min(height-1,b+1)
        let fx = u-Double(a), fy = v-Double(b)
        let low = Double(bytes[b*width+a])*(1-fx) + Double(bytes[b*width+c])*fx
        let high = Double(bytes[d*width+a])*(1-fx) + Double(bytes[d*width+c])*fx
        return UInt8((low*(1-fy)+high*fy).rounded())
    }
}

extension Raster {
    func duplicate() throws -> Raster {
        let copy = try Raster(width,height)
        copy.bytes.update(from:bytes,count:width*height*4)
        return copy
    }
}

private enum BackdropFit: String {
    case cover, contain, stretch

    func draw(_ source: CGImage, canvas: Raster, fill: RGBColor) throws -> Raster {
        let w = CGFloat(canvas.width), h = CGFloat(canvas.height)
        let sw = CGFloat(source.width), sh = CGFloat(source.height)
        guard sw > 0, sh > 0 else { throw Failure("背景图片尺寸无效。") }
        let scale = self == .cover ? max(w/sw,h/sh) : min(w/sw,h/sh)
        let dw = self == .stretch ? w : sw*scale
        let dh = self == .stretch ? h : sh*scale
        let out = try Raster(canvas.width,canvas.height)
        let ctx = out.context
        // Flatten transparent PNGs onto the same matte as the contain margins.
        ctx.setFillColor(red:CGFloat(fill.r)/255,green:CGFloat(fill.g)/255,blue:CGFloat(fill.b)/255,alpha:1)
        ctx.fill(CGRect(x:0,y:0,width:w,height:h))
        ctx.interpolationQuality = .high
        ctx.draw(source,in:CGRect(x:(w-dw)/2,y:(h-dh)/2,width:dw,height:dh))
        ctx.flush()
        return out
    }
}

extension BackgroundAssetRef {
    static func parse(_ raw: Any?) throws -> BackgroundAssetRef? {
        guard let raw, !(raw is NSNull) else { return nil }
        let obj = try EditInput.object(raw,["id","name","sha256","width","height"],"背景图片引用")
        func text(_ key: String, _ limit: Int) throws -> String {
            guard let s = obj[key] as? String, s.utf8.count <= limit,
                  !s.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, s != ".", s != "..",
                  s.rangeOfCharacter(from:CharacterSet.controlCharacters.union(CharacterSet(charactersIn:"/\\:"))) == nil
            else { throw Failure("背景图片编号或名称无效，请重新选择图片。") }
            return s
        }
        let id = try text("id",128), name = try text("name",256)
        guard let hash = obj["sha256"] as? String, hash.utf8.count == 64,
              hash.allSatisfy({ $0.isASCII && $0.isHexDigit })
        else { throw Failure("背景图片指纹须为 64 位十六进制字符。") }
        for key in ["width","height"] {
            if let n = obj[key] { _ = try number(n,1...Double(Int.max),"背景图片尺寸") }
        }
        return BackgroundAssetRef(id:id,name:name,sha256:hash.lowercased())
    }
}

private struct MatchLight {
    let auto: Bool
    let strength, brightness, temperature, skin, edge, shadow: Float

    init(_ raw: Any?) throws {
        let obj = try EditInput.object(raw,["enabled","auto","strength","brightness","temperature",
                                             "skinProtect","edgeBlend","shadow"],"光色匹配")
        let enabled = try EditInput.flag(obj["enabled"],true)
        auto = try EditInput.flag(obj["auto"],true)
        func amount(_ key: String, _ initial: Int, signed: Bool = false) throws -> Float {
            let value = try EditInput.scale(obj[key] ?? initial,key,signed:signed)
            return enabled ? value : 0
        }
        strength = try amount("strength",65)
        brightness = try amount("brightness",0,signed:true)
        temperature = try amount("temperature",0,signed:true)
        skin = try amount("skinProtect",70)
        edge = try amount("edgeBlend",40)
        shadow = try amount("shadow",0)
    }
}

// Location statistics use the same normalized samples at every render size.
// Guarded pixels do not influence either the estimate or the hair colour donors.
private struct LightBalance {
    let exposure: Float
    let chroma: RGB
    let skin: Float
    let faces: [SIMD4<Float>]
    var active: Bool { exposure != 0 || chroma != .zero }

    private static func difference(_ image: Raster, _ plate: Raster, _ matte: EditMask,
                                   _ guardMask: EditMask?) -> RGB {
        let w = image.width, h = image.height
        func features(_ p: RGB) -> RGB {
            RGB(luminance(p),p.x-p.z,p.y-(p.x+p.z)*0.5)
        }
        func mean(_ samples: [RGB]) -> RGB {
            let trim = samples.count / 10
            let range = trim..<(samples.count-trim)
            var result = RGB.zero
            for c in 0..<3 {
                let sorted = samples.map { $0[c] }.sorted()
                result[c] = sorted[range].reduce(0,+)/Float(range.count)
            }
            return result
        }
        var front = [RGB](), back = [RGB]()
        for row in 0..<48 {
            let y = max(0,min(Double(h-1),(Double(row)+0.5)*Double(h)/48-0.5))
            for col in 0..<48 {
                let x = max(0,min(Double(w-1),(Double(col)+0.5)*Double(w)/48-0.5))
                back.append(features(straight(plate.bilinear(x,y,transparentEdges:false))))
                let a = Int(x), b = Int(y), c = min(a+1,w-1), d = min(b+1,h-1)
                let fx = Float(x-Double(a)), fy = Float(y-Double(b))
                if let g = guardMask, g.bytes[b*w+a] != 0 || g.bytes[b*w+c] != 0 ||
                    g.bytes[d*w+a] != 0 || g.bytes[d*w+c] != 0 { continue }
                func value(_ i: Int) -> Float { Float(matte.bytes[i]) }
                let top = value(b*w+a)*(1-fx) + value(b*w+c)*fx
                let low = value(d*w+a)*(1-fx) + value(d*w+c)*fx
                if top*(1-fy)+low*fy > 200 {
                    let p = image.bilinear(x,y,transparentEdges:false)
                    if p.w > 200 { front.append(features(straight(p))) }
                }
            }
        }
        guard !front.isEmpty else { return .zero }
        return mean(back) - mean(front)
    }

    init(_ config: MatchLight, _ image: Raster, _ plate: Raster, _ matte: EditMask,
         _ guardMask: EditMask?, _ boxes: [CGRect]) {
        let delta = config.auto && config.strength > 0
            ? Self.difference(image,plate,matte,guardMask) : RGB.zero
        func bound(_ v: Float, _ limit: Float) -> Float { min(limit,max(-limit,v))*config.strength }
        exposure = bound(0.35*delta.x,0.15) + 0.26*config.brightness
        let warmth = bound(delta.y*0.17,0.11) + 0.18*config.temperature
        let tint = bound(delta.z*0.22,0.09)
        let shift = RGB(warmth,tint,-warmth)
        chroma = shift - luminance(shift)
        skin = config.skin * 0.72
        let w = Float(image.width), h = Float(image.height)
        faces = boxes.compactMap { box in
            let r = box.intersection(CGRect(x:0,y:0,width:1,height:1))
            guard !r.isEmpty else { return nil }
            return SIMD4(Float(r.midX)*w,Float(r.midY)*h,2/max(1,Float(r.width)*w),2/max(1,Float(r.height)*h))
        }
    }

    @inline(__always) private func smooth(_ v: Float) -> Float {
        let t = clamp(v)
        return t*t*(3-2*t)
    }

    private func skinWeight(_ p: RGB, _ x: Int, _ y: Int) -> Float {
        let l = 0.299*p.x + 0.587*p.y + 0.114*p.z
        let cb = (p.z-l)*0.564, cr = (p.x-l)*0.713
        var weight = smooth((0.125-abs(cb+0.078))*18) * smooth((0.11-abs(cr-0.125))*20)
        weight *= smooth(l*14) * smooth((1-l)*14)
        if weight == 1 { return 1 }
        for box in faces {
            let dx = abs(Float(x)+0.5-box.x)*box.z, dy = abs(Float(y)+0.5-box.y)*box.w
            // A short soft shoulder just outside the fitted face rectangle.
            weight = max(weight,smooth((1.18-max(dx,dy))/0.18))
            if weight == 1 { break }
        }
        return weight
    }

    func apply(_ p: RGB, _ x: Int, _ y: Int) -> RGB {
        let l = luminance(p)
        let lift = exposure * (0.32 + 2.72*l*(1-l))
        let attenuation: Float = skin > 0 && chroma != .zero ? 1 - skin*skinWeight(p,x,y) : 1
        return clamp(p + lift + chroma*attenuation)
    }
}

struct Cutout {
    let enabled: Bool
    let feather, expand: Int
    let background: RGBColor?
    let asset: BackgroundAssetRef?
    let add, sub: [Brush]
    private let fit: BackdropFit
    private let fill: RGBColor
    private let blur: Float
    private let lighting: MatchLight
    var transparent: Bool { background == nil && asset == nil }

    init(_ raw: Any) throws {
        let obj = try EditInput.object(raw,["enabled","feather","expand","bgMode","bgColor","add","sub",
                                           "bgAsset","bgFit","bgBlur","matchLight"],"抠图")
        enabled = try EditInput.flag(obj["enabled"])
        feather = Int(try number(obj["feather"] ?? 4,0...100,"羽化"))
        expand = Int(try number(obj["expand"] ?? 0,-50...50,"收放"))
        guard let mode = (obj["bgMode"] ?? "transparent") as? String, ["transparent","solid","image"].contains(mode)
        else { throw Failure("抠图背景类型无效。") }
        guard let color = try Pro.parseHexColor(obj["bgColor"] ?? "#ffffff") else { throw Failure("填充色无效。") }
        background = mode == "solid" ? color : nil
        add = try Brush.strokes(obj["add"])
        sub = try Brush.strokes(obj["sub"])
        let ref = try BackgroundAssetRef.parse(obj["bgAsset"])
        if enabled && mode == "image" && ref == nil { throw Failure("图片换景缺少背景图片引用，请重新选择背景图。") }
        asset = enabled && mode == "image" ? ref : nil
        guard let key = (obj["bgFit"] ?? "cover") as? String, let layout = BackdropFit(rawValue:key)
        else { throw Failure("背景适配方式无效。") }
        fit = layout
        fill = color
        blur = try EditInput.scale(obj["bgBlur"],"背景柔化")
        lighting = try MatchLight(obj["matchLight"])
    }

    @discardableResult
    func apply(_ image: Raster, _ scene: PortraitScene, guardMask: EditMask? = nil,
               bgImage: CGImage? = nil, boxes: [CGRect] = []) throws -> Raster {
        let mask = try EditMask(image)
        mask.person(scene.mask,background:false,image:image)
        mask.paint(add)
        mask.paint(sub,add:false)
        try mask.refine(image,expand:expand,feather:feather)
        if asset != nil {
            if let guardMask {
                // Union after the subtract/erode/feather passes. A hard lock always wins.
                image.rows { rows in
                    for i in rows.lowerBound*image.width..<rows.upperBound*image.width {
                        let a = Int(mask.bytes[i]), g = Int(guardMask.bytes[i])
                        mask.bytes[i] = UInt8(a + ((255-a)*g+127)/255)
                    }
                }
            }
            if let bgImage {
                return try replace(image,mask,guardMask,bgImage,boxes)
            }
        }
        // Unchanged 0.4.0 matte path, also used to preview a missing backdrop.
        image.rows { range in
            for i in range.lowerBound*image.width..<range.upperBound*image.width {
                let weight = Int(mask.bytes[i])
                if weight == 255 { continue }
                for j in (4*i)..<(4*i+4) {
                    image.bytes[j] = UInt8((Int(image.bytes[j])*weight+127)/255)
                }
            }
        }
        if let background { image.composite(background) }
        return image
    }

    private func shadowMask(_ image: Raster, _ matte: EditMask) throws -> EditMask? {
        guard lighting.shadow > 0 else { return nil }
        let shadow = try EditMask(image)
        let w = image.width, h = image.height
        let drop = max(1,Int((Double(min(w,h))*0.013).rounded()))
        image.rows { rows in
            for y in rows where y >= drop {
                for x in 0..<w {
                    let i = (y-drop)*w+x
                    shadow.bytes[y*w+x] = UInt8((Int(matte.bytes[i])*Int(image.bytes[4*i+3])+127)/255)
                }
            }
        }
        try shadow.refine(image,expand:0,feather:38)
        try shadow.refine(image,expand:0,feather:30)
        return shadow
    }

    // At most four rings, eight probes each. The old exterior colour helps
    // distinguish spill from genuine strands that differ from the interior.
    private func decontaminate(_ pixel: RGB, _ image: Raster, _ mask: EditMask, _ guardMask: EditMask?,
                               _ x: Int, _ y: Int, _ radii: [Int], _ t: Float) -> RGB {
        var inside = RGBA.zero, outside = RGBA.zero
        for r in radii {
            var inner = RGBA.zero, outer = RGBA.zero
            for dy in [-r,0,r] {
                let row = y+dy
                if row < 0 || row >= image.height { continue }
                for dx in [-r,0,r] where dx != 0 || dy != 0 {
                    let col = x+dx
                    if col < 0 || col >= image.width { continue }
                    let i = row*image.width+col
                    guard image.bytes[4*i+3] >= 248 && (guardMask?.bytes[i] ?? 0) == 0 else { continue }
                    if mask.bytes[i] >= 248 { inner += image.read(i) }
                    if mask.bytes[i] <= 4 { outer += image.read(i) }
                }
            }
            if inside.w == 0 { inside = inner }
            if outside.w == 0 { outside = outer }
            if inside.w > 0 && outside.w > 0 { break }
        }
        guard inside.w > 0 else { return pixel }
        let fg = straight(inside)
        var amount = t * (1.55-0.55*t) * 0.92
        if outside.w > 0 {
            let axis = straight(outside) - fg
            let distance = (axis*axis).sum()
            if distance > 0.018 {
                let offset = pixel-fg
                let projection = clamp((offset*axis).sum()/distance)
                let residue = offset-axis*projection
                let confidence = clamp(1 - (residue*residue).sum()/0.035)
                // Increase cleanup only for pixels near the original colour line.
                // Leave the high-frequency residual intact, especially on hair.
                let boost = clamp(projection*3) * confidence * min(1,t*8)
                amount += (1-amount)*boost
                return pixel - (offset-residue*confidence)*(lighting.edge*amount)
            }
        }
        return pixel + (fg-pixel)*(lighting.edge*amount)
    }

    private func replace(_ image: Raster, _ mask: EditMask, _ guardMask: EditMask?,
                         _ source: CGImage, _ boxes: [CGRect]) throws -> Raster {
        let plate = try fit.draw(source,canvas:image,fill:fill)
        try plate.blurBackdrop(blur)
        let balance = LightBalance(lighting,image,plate,mask,guardMask,boxes)
        let shadow = try shadowMask(image,mask)
        let edge = min(image.width,image.height)
        let radii = [max(1,edge/240),max(2,edge/120),max(3,edge/55),1]
        // Source and matte stay immutable. Once statistics are complete, each
        // worker consumes one backdrop pixel and writes its final value in place.
        plate.rows { rows in
            for y in rows {
                for x in 0..<image.width {
                    let i = y*image.width+x
                    let lock = guardMask?.bytes[i] ?? 0
                    let a = mask.bytes[i]
                    if lock == 255 {
                        (plate.bytes + 4*i).update(from:image.bytes + 4*i,count:4)
                        continue
                    }
                    let shade = lock > 0 ? 0 : Float(shadow?.bytes[i] ?? 0) * (lighting.shadow*0.26/255)
                    if a == 0 && shade == 0 { continue }
                    let bg = straight(plate.read(i)) * (1-shade)
                    let raw = image.read(i)
                    if raw.w == 0 || a == 0 {
                        plate.write(i,bg,255)
                        continue
                    }
                    let alpha = Float(a)/255
                    var fg = straight(raw)
                    if lock == 0 {
                        if lighting.edge > 0 && a > 4 && a < 248 {
                            // Lift the correction in the half-opaque band, then taper
                            // to zero at the inner boundary to preserve fine detail.
                            let t = Float(248-a)/244
                            let mix = lighting.edge*t
                            fg = decontaminate(fg,image,mask,guardMask,x,y,radii,t)
                            fg += (bg-fg) * (mix * 0.1)
                        }
                        if balance.active { fg = balance.apply(fg,x,y) }
                    }
                    plate.write(i,bg + (fg-bg)*(alpha*(raw.w/255)),255)
                }
            }
        }
        return plate
    }
}

enum LayerBlend: String {
    case normal, multiply, screen, softLight, overlay

    func color(_ a: RGB, _ b: RGB) -> RGB {
        switch self {
        case .normal: return b
        case .multiply: return a*b
        case .screen: return 1 - (1-a)*(1-b)
        case .overlay, .softLight:
            var result = RGB.zero
            for i in 0..<3 {
                let x = a[i], y = b[i]
                if self == .overlay { result[i] = x<0.5 ? 2*x*y : 1-2*(1-x)*(1-y) }
                else {
                    let d = x<=0.25 ? ((16*x-12)*x+4)*x : sqrt(x)
                    result[i] = y<=0.5 ? x-(1-2*y)*x*(1-x) : x+(2*y-1)*(d-x)
                }
            }
            return result
        }
    }
}

struct LocalLayer {
    let source: String
    let invert: Bool
    let feather: Int
    let add, sub: [Brush]
    let opacity: Float
    let blend: LayerBlend
    let color: Color
    let tone: Tone
    let detail: Detail
    let active: Bool

    init(_ mask: Any?, _ adjust: Any?, opacity: Float, blend: LayerBlend) throws {
        self.opacity = opacity
        self.blend = blend
        let m = try EditInput.object(mask,["source","invert","feather","add","sub"],"图层蒙版")
        guard let name = (m["source"] ?? "brush") as? String,
              ["brush","person","background"].contains(name) ||
              (name.hasPrefix("face:") && EditInput.label(String(name.dropFirst(5))))
        else { throw Failure("未知的图层蒙版来源。") }
        source = name
        invert = try EditInput.flag(m["invert"])
        feather = Int(try number(m["feather"] ?? 0,0...100,"羽化"))
        add = try Brush.strokes(m["add"])
        sub = try Brush.strokes(m["sub"])
        let props = try EditInput.object(adjust,["v","whites","blacks","vibrance","clarity","clothSmooth"],"局部调节")
        let v = props["v"] ?? [Int](repeating:0,count:10)
        color = try Color(v)
        func param(_ key: String) throws -> Float { try EditInput.scale(props[key],key,signed:true) }
        tone = try Tone(whites:param("whites"),blacks:param("blacks"),vibrance:param("vibrance"),
                        curves:nil,hsl:nil,lut:nil)
        let cloth = try EditInput.scale(props["clothSmooth"],"衣物除皱")
        detail = try Detail(texture:-cloth,clarity:param("clarity"),sharpen:0,luma:0.35*cloth,chroma:0,dehaze:0)
        let changed = (v as? [NSNumber])?.contains { $0.intValue != 0 } == true
        active = opacity > 0 && (changed || tone.active || detail.active || blend != .normal)
    }

    func apply(_ image: Raster, _ scene: PortraitScene) throws {
        let mask = try EditMask(image)
        if source == "person" || source == "background" {
            mask.person(scene.mask,background:source=="background",image:image)
        } else if source.hasPrefix("face:") {
            scene.faceMask(String(source.dropFirst(5)), image, mask)
        }
        mask.paint(add)
        mask.paint(sub,add:false)
        try mask.refine(image,expand:0,feather:feather)
        var filtered = try image.duplicate()
        filtered.apply(color,tone)
        if detail.active { filtered = try filtered.filter(detail) }
        let upper = filtered
        image.rows { rows in
            for i in (rows.lowerBound*image.width)..<(rows.upperBound*image.width) {
                let alpha = Float(invert ? 255-mask.bytes[i] : mask.bytes[i]) * opacity / 255
                if alpha == 0 { continue }
                let raw = image.read(i)
                if raw.w == 0 { continue }
                let a = straight(raw), b = straight(upper.read(i))
                image.write(i,a + (blend.color(a,b)-a)*alpha,raw.w)
            }
        }
    }
}

// C06. Expansion is the last operation in display coordinates. A reflected
// interval includes the boundary pixel, so the two samples at a join agree.
struct CanvasExpansion {
    enum Direction: String {
        case left, right, top, bottom, topLeft, topRight, bottomLeft, bottomRight
        var leftward: Bool { self == .left || self == .topLeft || self == .bottomLeft }
        var upward: Bool { self == .top || self == .topLeft || self == .topRight }
    }
    let enabled: Bool
    let direction: Direction
    let ratio: Double
    let color: RGBColor?

    init(_ raw: Any) throws {
        let o = try EditInput.object(raw,["enabled","direction","ratio","fill","color","lockOriginal"],"扩图")
        enabled = try EditInput.flag(o["enabled"])
        _ = try EditInput.flag(o["lockOriginal"],true) // Both fills always preserve the source.
        let rawDir: Any? = o["direction"] != nil ? o["direction"] : (enabled ? nil : "left")
        guard let key = rawDir as? String, let d = Direction(rawValue:key)
        else { throw Failure("扩图方向无效，请选择画布的一侧或一角。") }
        direction = d
        let rawRatio: Any? = o["ratio"] != nil ? o["ratio"] : (enabled ? nil : 1.0)
        ratio = try number(rawRatio,1...4,"扩图比例",integer:false)
        let fill = try Pro.parseHexColor(o["color"])
        switch (o["fill"] ?? "mirror") as? String {
        case "mirror": color = nil
        case "solid":
            if enabled && fill == nil { throw Failure("纯色扩图缺少填充颜色，请先选择颜色。") }
            color = fill
        default: throw Failure("扩图填充方式须为镜像或纯色。")
        }
    }

    private func reflected(_ i: Int, _ length: Int) -> Int {
        let k = (i < 0 ? -1-i : i) % (2*length)
        return k < length ? k : 2*length-1-k
    }

    func apply(_ original: Raster, preview: Bool = false) throws -> Raster {
        guard enabled else { return original }
        let wide = direction != .top && direction != .bottom
        let tall = direction != .left && direction != .right
        let w = wide ? Int((Double(original.width)*ratio).rounded()) : original.width
        let h = tall ? Int((Double(original.height)*ratio).rounded()) : original.height
        // Reduce the source once for a capped preview instead of allocating
        // a full 4×4 canvas. Export always uses the unscaled raster.
        let scale = preview ? min(1,1600/Double(max(w,h))) : 1
        func scaled(_ n: Int) -> Int { max(1,Int((Double(n)*scale).rounded())) }
        let width = scaled(w), height = scaled(h)
        guard max(width,height) <= 65500 && width*height <= 80_000_000 else {
            throw Failure("扩图后画布超过 8000 万像素或单边 65500 像素，请降低扩图比例。")
        }
        let src: Raster
        if scale < 1 {
            guard let input = original.context.makeImage() else { throw Failure("无法生成扩图预览。") }
            src = try Raster(scaled(original.width),scaled(original.height))
            src.context.interpolationQuality = .high
            src.context.setBlendMode(.copy)
            src.context.draw(input,in:CGRect(x:0,y:0,width:src.width,height:src.height))
        } else { src = original }
        guard src.width != width || src.height != height else { return src }
        let left = direction.leftward ? width-src.width : 0
        let top = direction.upward ? height-src.height : 0
        let end = left+src.width
        let dst = try Raster(width,height)
        let columns = (0..<width).map { reflected($0-left,src.width)*4 }
        dst.rows { rows in
            for y in rows {
                let row = dst.bytes + y*width*4
                let from = src.bytes + reflected(y-top,src.height)*src.width*4
                func margin(_ range: Range<Int>) {
                    if let fill = color {
                        for x in range {
                            row[4*x] = fill.r
                            row[4*x+1] = fill.g
                            row[4*x+2] = fill.b
                            row[4*x+3] = 255
                        }
                    } else {
                        for x in range {
                            (row+4*x).update(from:from+columns[x],count:4)
                        }
                    }
                }
                if color != nil && (y<top || y>=top+src.height) { margin(0..<width) }
                else {
                    margin(0..<left)
                    (row+4*left).update(from:from,count:src.width*4)
                    margin(end..<width)
                }
            }
        }
        return dst
    }
}

extension Pro {
    static func outfitAsset(_ pro: Any?) throws -> BackgroundAssetRef? {
        guard let raw = (pro as? Object)?["outfit"], !(raw is NSNull) else { return nil }
        return try OutfitLayer(raw).asset
    }

    // Advisory warning for large mirror expansion on portraits (detected faces
    // or high foreground share). Solid fill or small ratios return nil.
    static func expandWarning(_ pro: Any?, analysis: PortraitAnalysis?) -> String? {
        guard let raw = (pro as? Object)?["expand"], !(raw is NSNull),
              let exp = try? CanvasExpansion(raw), exp.enabled, exp.color == nil else { return nil }
        let corner = exp.direction == .topLeft || exp.direction == .topRight ||
                     exp.direction == .bottomLeft || exp.direction == .bottomRight
        guard exp.ratio >= (corner ? 1.25 : 1.5) else { return nil }
        var portrait = !(analysis?.faces.isEmpty ?? true)
        if !portrait, let mask = analysis?.personMask, !mask.bytes.isEmpty {
            let fg = mask.bytes.reduce(0) { $0 + ($1 >= 128 ? 1 : 0) }
            portrait = Double(fg) / Double(mask.bytes.count) >= 0.25
        }
        guard portrait else { return nil }
        return "镜像可能复制人物（当前为非生成式镜像扩边），大幅扩图建议改用纯色填充或减小扩展倍数。"
    }
}

// C06 is a local, masked reference composite. No synthesized body parts,
// depth estimation or external services. Coordinates are upright, pre-frame.
struct OutfitLayer {
    let enabled, matchLight: Bool
    let asset: BackgroundAssetRef?
    let add, sub: [Brush]
    let threshold: Float
    let expand, feather: Int

    init(_ raw: Any) throws {
        let o = try EditInput.object(raw,["enabled","add","sub","threshold","expand","feather",
                                          "matchLight","bgAsset"],"换装选区")
        enabled = try EditInput.flag(o["enabled"])
        add = try Brush.strokes(o["add"],limit:128)
        sub = try Brush.strokes(o["sub"],limit:128)
        guard add.count+sub.count <= 128 else { throw Failure("换装红绿笔划合计不能超过 128 笔。") }
        threshold = try EditInput.scale(o["threshold"] ?? 40,"衣物扩选阈值")
        expand = Int(try number(o["expand"] ?? 0,-50...50,"衣物选区收放"))
        feather = Int(try number(o["feather"] ?? 6,0...100,"衣物选区羽化"))
        matchLight = try EditInput.flag(o["matchLight"])
        let ref = try BackgroundAssetRef.parse(o["bgAsset"])
        if enabled && ref == nil { throw Failure("换装缺少参考图片，请先选择本地服装图。") }
        if enabled && add.isEmpty { throw Failure("换装缺少衣物选区，请先用红笔标记衣物。") }
        asset = enabled ? ref : nil
    }

    // Built-in, on-device hand poses. Bound the analysis bitmap independently
    // of export size; fingers and the wrist are locked even for gloves.
    private func handBoxes(_ image: Raster) throws -> [CGRect] {
        let s = min(1,768/Double(max(image.width,image.height)))
        let scan = try Raster(max(1,Int((s*Double(image.width)).rounded())),
                              max(1,Int((s*Double(image.height)).rounded())))
        guard min(scan.width,scan.height) >= 16 else { return [] }
        guard let source = image.context.makeImage() else { throw Failure("无法读取手部保护区域。") }
        scan.context.interpolationQuality = .high
        scan.context.draw(source,in:CGRect(x:0,y:0,width:scan.width,height:scan.height))
        guard let input = scan.context.makeImage() else { throw Failure("无法生成手部保护预览。") }
        let request = VNDetectHumanHandPoseRequest()
        request.maximumHandCount = 8
        do {
            try VNImageRequestHandler(cgImage:input,options:[:]).perform([request])
            return try (request.results ?? []).compactMap { hand in
                let visible = try hand.recognizedPoints(.all).values.filter { $0.confidence >= 0.25 }
                guard visible.count >= 4 else { return nil }
                var box = CGRect.null
                for p in visible {
                    box = box.union(CGRect(x:p.location.x,y:1-p.location.y,width:0,height:0))
                }
                let span = max(box.width*Double(scan.width),box.height*Double(scan.height))
                let pad = max(3,span*0.16)
                return box.insetBy(dx:-pad/Double(scan.width),dy:-pad/Double(scan.height))
            }
        } catch {
            throw Failure("无法完成本机手部保护检测，请重试或关闭换装层。")
        }
    }

    // Conservative fallback for skin at a cuff when the wrist or part of a
    // finger is occluded. Require real luminance and redness so warm-lit dark
    // cloth folds (Y < 0.20 or near-neutral Cr) do not punch pinholes in fabric.
    private func skin(_ p: RGB) -> Bool {
        guard p.x > p.y, p.x-p.z > 0.055, p.y >= p.z-0.035 else { return false }
        let y = 0.299*p.x + 0.587*p.y + 0.114*p.z
        guard y >= 0.20 else { return false }
        let cb = (p.z-y)*0.564, cr = (p.x-y)*0.713
        return cb >= -0.205 && cb <= 0.015 && cr >= 0.036 && cr <= 0.205
    }

    // A hard exclusion is never a seed, a route across a gap, a sample for
    // colour matching or a destination, even after dilation and feathering.
    private func locks(_ image: Raster, _ person: MaskPlane?, _ faces: [CGRect],
                       _ protection: Protection) throws -> EditMask {
        let w = image.width, h = image.height
        let lock = try EditMask(image)
        lock.paint(protection.marks+sub,hard:true)
        let boxes = faces.map { $0.insetBy(dx:-0.08*$0.width,dy:-0.08*$0.height) }
        for rect in boxes + (try handBoxes(image)) {
            let r = rect.intersection(CGRect(x:0,y:0,width:1,height:1))
            guard !r.isEmpty else { continue }
            let x0 = max(0,Int(floor(r.minX*Double(w)))), x1 = min(w,Int(ceil(r.maxX*Double(w))))
            let y0 = max(0,Int(floor(r.minY*Double(h)))), y1 = min(h,Int(ceil(r.maxY*Double(h))))
            for y in y0..<y1 {
                (lock.bytes + y*w+x0).update(repeating:255,count:x1-x0)
            }
        }
        image.rows { rows in
            for y in rows {
                for x in 0..<w {
                    let i = y*w+x
                    if image.bytes[i*4+3] == 0 || (person?.value(x,y,w,h) ?? 255) < 128
                        || skin(straight(image.read(i))) {
                        lock.bytes[i] = 255
                    }
                }
            }
        }
        return lock
    }

    // Hue on the unit circle, saturation weighted towards neutral in deep
    // shadows. A red at 359 degrees is next to a red at 1 degree.
    private func hs(_ image: Raster, _ i: Int) -> SIMD2<Float> {
        let p = straight(image.read(i))
        let top = max(p.x,p.y,p.z), d = top-min(p.x,p.y,p.z)
        guard d > 0 else { return .zero }
        var h: Float
        if top == p.x { h = (p.y-p.z)/d }
        else if top == p.y { h = (p.z-p.x)/d+2 }
        else { h = (p.x-p.y)/d+4 }
        return SIMD2(h < 0 ? h+6 : h,d/max(0.12,top))
    }

    // Four-connected flood. Bound both the local step and the distance
    // to the painted palette. A shadow at the first seed must not block a
    // highlight at the last seed. Quantization (3° × 1/32) only affects
    // palette membership; the local step uses the full colour precision.
    private func grow(_ image: Raster, _ mask: EditMask, _ lock: EditMask) {
        let w = image.width, n = w*image.height
        let tolerance = 0.72*threshold
        func close(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> Bool {
            let dh = abs(a.x-b.x)
            let hue = min(dh,6-dh)*min(a.y,b.y)
            let sat = a.y-b.y
            return hue*hue + sat*sat <= tolerance*tolerance
        }
        func bin(_ p: SIMD2<Float>) -> Int {
            let h = Int((20*p.x).rounded())%120
            return Int((32*p.y).rounded())*120+h
        }
        func representative(_ k: Int) -> SIMD2<Float> {
            SIMD2(Float(k%120)/20,Float(k/120)/32)
        }
        // Combine luma and channel peak so strong blue/red studio light on skin
        // cannot bypass the luminance stop across a dark collar boundary.
        @inline(__always) func level(_ i: Int) -> Float {
            let p = straight(image.read(i))
            return 0.5*(luminance(p)+p.max())
        }
        var accepted = [Bool](repeating:false,count:33*120)
        var minY: Float = 1, maxY: Float = 0
        for i in 0..<n where mask.bytes[i] == 1 {
            accepted[bin(hs(image,i))] = true
            let yv = level(i)
            minY = min(minY,yv)
            maxY = max(maxY,yv)
        }
        let yBand = 0.08 + 0.16*threshold
        let yStep = 0.08 + 0.10*threshold
        let palette = accepted.indices.filter { accepted[$0] }.map(representative)
        for i in accepted.indices where !accepted[i] {
            let candidate = representative(i)
            accepted[i] = palette.contains { close(candidate,$0) }
        }
        var stack = [Int32]()
        for seed in 0..<n where mask.bytes[seed] == 1 {
            mask.bytes[seed] = 255
            stack.append(Int32(seed))
            while let next = stack.popLast() {
                let i = Int(next), x = i%w
                let here = hs(image,i)
                let hereY = level(i)
                func visit(_ j: Int) {
                    if mask.bytes[j] != 0 || lock.bytes[j] != 0 { return }
                    let yj = level(j)
                    guard yj >= minY-yBand && yj <= maxY+yBand && abs(yj-hereY) <= yStep else { return }
                    let pixel = hs(image,j)
                    if accepted[bin(pixel)] && close(pixel,here) {
                        mask.bytes[j] = 255
                        stack.append(Int32(j))
                    }
                }
                if x > 0 { visit(i-1) }
                if x+1 < w { visit(i+1) }
                if i >= w { visit(i-w) }
                if i+w < n { visit(i+w) }
            }
        }
    }

    private func selection(_ image: Raster, _ person: MaskPlane?, _ faces: [CGRect],
                           _ protection: Protection) throws -> (EditMask,Int,Int,Int,Int) {
        let lock = try locks(image,person,faces,protection)
        let mask = try EditMask(image)
        let w = image.width, h = image.height
        mask.paint(add)
        // Without segmentation there is no safe automatic expansion into
        // unmarked space. Retain only explicitly painted, unlocked pixels.
        let auto = person != nil && threshold > 0
        for i in 0..<(w*h) {
            if lock.bytes[i] != 0 { mask.bytes[i] = 0 }
            else if auto { mask.bytes[i] = mask.bytes[i] >= 128 ? 1 : 0 }
            if person == nil && mask.bytes[i] == 0 { lock.bytes[i] = 255 }
        }
        if auto { grow(image,mask,lock) }
        if expand != 0 {
            try mask.refine(image,expand:expand,feather:0)
            for i in 0..<(w*h) where lock.bytes[i] != 0 { mask.bytes[i] = 0 }
        }
        if feather > 0 {
            if auto {
                let r = max(1,Int((Double(min(w,h))*Double(feather)/4000).rounded()))
                // Guided filter applies two cascaded box means (support 2*r), so
                // half-radius matches the visual feather width of EditMask.refine.
                guidedRefine(image,mask,radius:max(1,(r+1)/2))
            } else {
                try mask.refine(image,expand:0,feather:feather)
            }
        }
        var x0 = w, y0 = h, x1 = 0, y1 = 0
        for y in 0..<h {
            for x in 0..<w {
                let i = y*w+x
                if lock.bytes[i] != 0 {
                    mask.bytes[i] = 0
                    continue
                }
                if let person, mask.bytes[i] != 0 {
                    let pv = Int(person.value(x,y,w,h))
                    if pv < 255 {
                        // Ramp smoothly across Vision's semi-transparent silhouette band
                        // [128..255] so outer collar/shoulder/sleeve edges never cliff at 128.
                        let fg = max(0,pv-128)
                        mask.bytes[i] = UInt8((Int(mask.bytes[i])*fg+63)/127)
                    }
                }
                if mask.bytes[i] == 0 { continue }
                x0 = min(x0,x)
                y0 = min(y0,y)
                x1 = max(x1,x+1)
                y1 = y+1
            }
        }
        guard x0 < x1 && y0 < y1 else {
            throw Failure("换装选区为空或与保护区重叠，请在衣物上重画红笔或减小选区收缩。")
        }
        return (mask,x0,y0,x1-x0,y1-y0)
    }

    // Separable O(N) sliding-window box mean over a single-channel float plane.
    private func boxMean(_ src: [Float], _ w: Int, _ h: Int, _ r: Int,
                         _ tmp: inout [Float], _ dst: inout [Float]) {
        for y in 0..<h {
            let row = y*w
            var sum: Float = 0
            var end = 0
            let limit = min(w,r+1)
            while end < limit { sum += src[row+end]; end += 1 }
            for x in 0..<w {
                let next = x+r+1
                if next < w { sum += src[row+next]; end += 1 }
                let prev = x-r-1
                if prev >= 0 { sum -= src[row+prev] }
                let start = max(0,x-r)
                tmp[row+x] = sum/Float(end-start)
            }
        }
        for x in 0..<w {
            var sum: Float = 0
            var end = 0
            let limit = min(h,r+1)
            while end < limit { sum += tmp[end*w+x]; end += 1 }
            for y in 0..<h {
                let next = y+r+1
                if next < h { sum += tmp[next*w+x]; end += 1 }
                let prev = y-r-1
                if prev >= 0 { sum -= tmp[prev*w+x] }
                let start = max(0,y-r)
                dst[y*w+x] = sum/Float(end-start)
            }
        }
    }

    // Edge-aligned 3-channel RGB Fast Guided Filter on the padded mask ROI.
    // Snaps feathered alpha to the true optical collar/shoulder/sleeve edges in
    // the photo instead of bleeding across neck skin or silhouette boundaries,
    // while smoothly reducing to standard feathering inside flat regions.
    private func guidedRefine(_ image: Raster, _ mask: EditMask, radius: Int) {
        let w = image.width, h = image.height
        var bx0 = w, by0 = h, bx1 = 0, by1 = 0
        for y in 0..<h {
            for x in 0..<w where mask.bytes[y*w+x] != 0 {
                if x < bx0 { bx0 = x }
                if y < by0 { by0 = y }
                if x+1 > bx1 { bx1 = x+1 }
                if y+1 > by1 { by1 = y+1 }
            }
        }
        guard bx0 < bx1 && by0 < by1 else { return }
        let pad = radius*2+2
        bx0 = max(0,bx0-pad); by0 = max(0,by0-pad)
        bx1 = min(w,bx1+pad); by1 = min(h,by1+pad)
        let bw = bx1-bx0, bh = by1-by0
        let s = min(max(1,radius/2),max(1,Int(ceil(sqrt(Double(bw*bh)/600_000)))))
        let sw = max(1,(bw+s-1)/s), sh = max(1,(bh+s-1)/s), sn = sw*sh
        let sr = max(1,Int((Double(radius)/Double(s)).rounded()))
        var ir = [Float](repeating:0,count:sn), ig = ir, ib = ir, ip = ir
        if s == 1 {
            for ly in 0..<bh {
                let sy = by0+ly
                for lx in 0..<bw {
                    let si = sy*w+bx0+lx, di = ly*sw+lx
                    let rgb = straight(image.read(si))
                    ir[di] = rgb.x; ig[di] = rgb.y; ib[di] = rgb.z
                    ip[di] = Float(mask.bytes[si])/255
                }
            }
        } else {
            for gy in 0..<sh {
                let y0 = gy*s, y1 = min(bh,y0+s)
                for gx in 0..<sw {
                    let x0 = gx*s, x1 = min(bw,x0+s)
                    var srSum: Float = 0, sgSum: Float = 0, sbSum: Float = 0, spSum: Float = 0
                    let count = Float((y1-y0)*(x1-x0))
                    for ly in y0..<y1 {
                        let sy = by0+ly
                        for lx in x0..<x1 {
                            let si = sy*w+bx0+lx
                            let rgb = straight(image.read(si))
                            srSum += rgb.x; sgSum += rgb.y; sbSum += rgb.z
                            spSum += Float(mask.bytes[si])/255
                        }
                    }
                    let di = gy*sw+gx
                    ir[di] = srSum/count; ig[di] = sgSum/count
                    ib[di] = sbSum/count; ip[di] = spSum/count
                }
            }
        }
        var tmp = [Float](repeating:0,count:sn)
        func mean(_ src: [Float]) -> [Float] {
            var dst = [Float](repeating:0,count:sn)
            boxMean(src,sw,sh,sr,&tmp,&dst)
            return dst
        }
        func prod(_ a: [Float], _ b: [Float]) -> [Float] {
            var out = [Float](repeating:0,count:sn)
            for i in 0..<sn { out[i] = a[i]*b[i] }
            return out
        }
        let mR = mean(ir), mG = mean(ig), mB = mean(ib), mP = mean(ip)
        let mRR = mean(prod(ir,ir)), mRG = mean(prod(ir,ig)), mRB = mean(prod(ir,ib))
        let mGG = mean(prod(ig,ig)), mGB = mean(prod(ig,ib)), mBB = mean(prod(ib,ib))
        let mRP = mean(prod(ir,ip)), mGP = mean(prod(ig,ip)), mBP = mean(prod(ib,ip))
        let eps: Double = 0.0002
        var aR = [Float](repeating:0,count:sn), aG = aR, aB = aR, bK = aR
        for i in 0..<sn {
            let mr = Double(mR[i]), mg = Double(mG[i]), mb = Double(mB[i]), mp = Double(mP[i])
            let rr = Double(mRR[i])-mr*mr+eps
            let rg = Double(mRG[i])-mr*mg
            let rb = Double(mRB[i])-mr*mb
            let gg = Double(mGG[i])-mg*mg+eps
            let gb = Double(mGB[i])-mg*mb
            let bb = Double(mBB[i])-mb*mb+eps
            let rp = Double(mRP[i])-mr*mp
            let gp = Double(mGP[i])-mg*mp
            let bp = Double(mBP[i])-mb*mp
            let c00 = gg*bb-gb*gb, c01 = rb*gb-rg*bb, c02 = rg*gb-rb*gg
            let c11 = rr*bb-rb*rb, c12 = rg*rb-rr*gb, c22 = rr*gg-rg*rg
            let det = rr*c00+rg*c01+rb*c02
            if det > 1e-18 {
                let ar = (c00*rp+c01*gp+c02*bp)/det
                let ag = (c01*rp+c11*gp+c12*bp)/det
                let ab = (c02*rp+c12*gp+c22*bp)/det
                aR[i] = Float(ar); aG[i] = Float(ag); aB[i] = Float(ab)
                bK[i] = Float(mp-(ar*mr+ag*mg+ab*mb))
            } else {
                bK[i] = Float(mp)
            }
        }
        let maR = mean(aR), maG = mean(aG), maB = mean(aB), mbK = mean(bK)
        let jobs = min(bh,16)
        DispatchQueue.concurrentPerform(iterations:jobs) { chunk in
            let r0 = bh*chunk/jobs, r1 = bh*(chunk+1)/jobs
            for ly in r0..<r1 {
                let sy = by0+ly
                if s == 1 {
                    let row = ly*sw
                    for lx in 0..<bw {
                        let si = sy*w+bx0+lx, gi = row+lx
                        let rgb = straight(image.read(si))
                        let q = min(1,max(0,maR[gi]*rgb.x+maG[gi]*rgb.y+maB[gi]*rgb.z+mbK[gi]))
                        mask.bytes[si] = UInt8((q*255).rounded())
                    }
                } else {
                    let v = min(Double(sh-1),max(0,(Double(ly)+0.5)/Double(s)-0.5))
                    let y0 = Int(v), y1 = min(sh-1,y0+1), fy = Float(v-Double(y0))
                    for lx in 0..<bw {
                        let u = min(Double(sw-1),max(0,(Double(lx)+0.5)/Double(s)-0.5))
                        let x0 = Int(u), x1 = min(sw-1,x0+1), fx = Float(u-Double(x0))
                        let i00 = y0*sw+x0, i10 = y0*sw+x1, i01 = y1*sw+x0, i11 = y1*sw+x1
                        let w00 = (1-fx)*(1-fy), w10 = fx*(1-fy), w01 = (1-fx)*fy, w11 = fx*fy
                        let ar = maR[i00]*w00+maR[i10]*w10+maR[i01]*w01+maR[i11]*w11
                        let ag = maG[i00]*w00+maG[i10]*w10+maG[i01]*w01+maG[i11]*w11
                        let ab = maB[i00]*w00+maB[i10]*w10+maB[i01]*w01+maB[i11]*w11
                        let bk = mbK[i00]*w00+mbK[i10]*w10+mbK[i01]*w01+mbK[i11]*w11
                        let si = sy*w+bx0+lx
                        let rgb = straight(image.read(si))
                        let q = min(1,max(0,ar*rgb.x+ag*rgb.y+ab*rgb.z+bk))
                        mask.bytes[si] = UInt8((q*255).rounded())
                    }
                }
            }
        }
    }

    // Same 40×40 centre samples, alpha gates, luma percentiles, median
    // (R-B)/2 and clipping limits as match.js. Only two offsets are needed
    // here; no saturation, tint or contrast changes to the chosen fabric.
    func correction(_ image: Raster, _ plate: Raster, _ mask: EditMask, _ x0: Int, _ y0: Int) -> RGB {
        let w = plate.width, h = plate.height
        guard w*h >= 10 else { return .zero }
        var light = [Float](), fabric = [Float](), warm = [Float](), tint = [Float]()
        for row in 0..<40 {
            let v = min(Double(h-1),max(0,(Double(row)+0.5)*Double(h)/40-0.5))
            let y = Int(v), fy = Float(v-Double(y))
            for col in 0..<40 {
                let u = min(Double(w-1),max(0,(Double(col)+0.5)*Double(w)/40-0.5))
                let x = Int(u), fx = Float(u-Double(x))
                var a = RGB.zero, b = RGB.zero, weight: Float = 0
                func take(_ x: Int, _ y: Int, _ t: Float) {
                    let i = (y+y0)*image.width+x+x0
                    guard mask.bytes[i] >= 128 else { return }
                    let src = image.read(i), ref = plate.read(y*w+x)
                    if src.w < 128 || ref.w < 128 { return }
                    a += straight(src)*t
                    b += straight(ref)*t
                    weight += t
                }
                take(x,y,(1-fx)*(1-fy))
                take(min(x+1,w-1),y,fx*(1-fy))
                take(x,min(y+1,h-1),(1-fx)*fy)
                take(min(x+1,w-1),min(y+1,h-1),fx*fy)
                guard weight >= 0.75 else { continue }
                light.append(luminance(a)/weight)
                fabric.append(luminance(b)/weight)
                warm.append((a.x-a.z)/(2*weight))
                tint.append((b.x-b.z)/(2*weight))
            }
        }
        guard light.count >= 32 else { return .zero }
        light.sort()
        fabric.sort()
        warm.sort()
        tint.sort()
        func quantile(_ sorted: [Float], _ level: Float) -> Float {
            let i = level*Float(sorted.count-1)
            let lo = Int(i)
            return sorted[lo]+(sorted[Int(ceil(i))]-sorted[lo])*(i-Float(lo))
        }
        var lift: Float = 0
        for p: Float in [0.05,0.15,0.3,0.5,0.7,0.85,0.95] {
            let d = quantile(light,p)-quantile(fabric,p)
            lift += min(65/255,max(-65/255,d))*(p == 0.5 ? 2 : 1)
        }
        let temp = min(30/255,max(-30/255,quantile(warm,0.5)-quantile(tint,0.5)))
        let cast = RGB(temp,0,-temp)
        return cast + (lift/8-luminance(cast))
    }

    func missingMask(_ image: Raster, person: MaskPlane?,
                     faces: [CGRect], protection: Protection) throws -> EditMask {
        try selection(image,person,faces,protection).0
    }

    private struct GarmentTone {
        let midY, loY, hiY: Float
        let midC: RGB
        let maxC: Float
        let relief: Bool
    }

    // Measure original garment luminance spread and chroma strictly inside the
    // interior mask core so real collar ribbing, chest folds and studio rim light
    // carry over onto the fabric without blowing up on anti-aliased skin/bg edges
    // or altering flat synthetic fixtures.
    private func garmentTone(_ image: Raster, _ mask: EditMask,
                             _ x0: Int, _ y0: Int, _ w: Int, _ h: Int) -> GarmentTone {
        func collect(_ minMask: UInt8, _ requireNeighbors: Bool) -> ([Float], [RGB]) {
            var lumas = [Float](), chromas = [RGB]()
            let iw = image.width, ih = image.height
            for row in 0..<40 {
                let y = min(h-1,max(0,Int(((Double(row)+0.5)*Double(h)/40).rounded(.down))))
                let sy = y+y0
                for col in 0..<40 {
                    let x = min(w-1,max(0,Int(((Double(col)+0.5)*Double(w)/40).rounded(.down))))
                    let sx = x+x0, i = sy*iw+sx
                    guard mask.bytes[i] >= minMask else { continue }
                    if requireNeighbors && sx > 0 && sx+1 < iw && sy > 0 && sy+1 < ih {
                        if mask.bytes[i-1] < 200 || mask.bytes[i+1] < 200 ||
                           mask.bytes[i-iw] < 200 || mask.bytes[i+iw] < 200 { continue }
                    }
                    let src = image.read(i)
                    guard src.w >= 128 else { continue }
                    let rgb = straight(src)
                    let yv = luminance(rgb)
                    lumas.append(yv)
                    chromas.append(rgb - yv)
                }
            }
            return (lumas,chromas)
        }
        var (lumas,chromas) = collect(240,true)
        if lumas.count < 16 { (lumas,chromas) = collect(128,false) }
        guard lumas.count >= 16 else { return GarmentTone(midY:0.5,loY:0,hiY:1,midC:.zero,maxC:0.04,relief:false) }
        lumas.sort()
        let n = lumas.count
        let q05 = lumas[Int(Float(n-1)*0.05)]
        let q10 = lumas[Int(Float(n-1)*0.10)]
        let q50 = lumas[n/2]
        let q90 = lumas[Int(Float(n-1)*0.90)]
        let q95 = lumas[Int(Float(n-1)*0.95)]
        var chromaSum = RGB.zero
        for c in chromas { chromaSum += c }
        let midC = chromaSum/Float(n)
        var dev = [Float]()
        dev.reserveCapacity(n)
        for c in chromas {
            let d = c - midC
            dev.append(max(abs(d.x),max(abs(d.y),abs(d.z))))
        }
        dev.sort()
        let maxC = max(0.04,dev[Int(Float(n-1)*0.95)])
        return GarmentTone(midY:q50,loY:q05,hiY:q95,midC:midC,maxC:maxC,relief:(q90-q10) > 0.002)
    }

    func apply(_ image: Raster, _ reference: CGImage, person: MaskPlane?,
               faces: [CGRect], protection: Protection) throws {
        let (mask,x0,y0,w,h) = try selection(image,person,faces,protection)
        let plate = try Raster(w,h)
        let cover = max(Double(w)/Double(reference.width),Double(h)/Double(reference.height))
        let cropW = Double(w)/cover, cropH = Double(h)/cover
        let cropX = (Double(reference.width)-cropW)/2, cropY = (Double(reference.height)-cropH)/2
        plate.context.setBlendMode(.copy)
        plate.context.interpolationQuality = .high
        let cropRect = CGRect(x:cropX,y:cropY,width:cropW,height:cropH)
        guard let cropped = reference.cropping(to:cropRect) else {
            throw Failure("换装参考图无法裁切到选区包围框。")
        }
        let scaleW = Int((Double(cropped.width)*cover).rounded()), scaleH = Int((Double(cropped.height)*cover).rounded())
        guard scaleW > 0, scaleH > 0 else { throw Failure("换装参考图过小，无法覆盖选区。") }
        plate.context.draw(cropped,in:CGRect(x:0,y:0,width:Double(scaleW),height:Double(scaleH)))
        let delta = matchLight ? correction(image,plate,mask,x0,y0) : .zero
        let deltaL = luminance(delta), deltaC = delta - deltaL
        let hasDelta = delta != .zero
        let tone = garmentTone(image,mask,x0,y0,w,h)
        let reliefGain: Float = tone.midY < 0.25 ? 1.35 : 1.0
        plate.rows { rows in
            for y in rows {
                for x in 0..<w {
                    let i = (y+y0)*image.width+x+x0
                    if mask.bytes[i] == 0 { continue }
                    let p = image.read(i), ref = plate.read(y*w+x)
                    if ref.w == 0 { continue }
                    let m = Float(mask.bytes[i])/255
                    let amount = m*ref.w/255
                    let base = straight(p)
                    var fabric = straight(ref)
                    if hasDelta {
                        // Soft-toe light match preserves weave contrast in dark stripes
                        // instead of crushing dark plaid bands to flat black.
                        let rl = luminance(fabric)
                        let curve = 0.35 + 2.6*rl*(1-rl)
                        let targetL = max(rl*0.42,min(1-(1-rl)*0.25,rl + deltaL*curve))
                        let mul = rl > 1e-4 ? targetL/rl : 1
                        fabric = clamp(fabric*mul + deltaC*min(1,rl*4))
                    }
                    if tone.relief {
                        // Seam-free boundary-aligned transfer: the transfer weight
                        // ramps from 0 at the feathered collar/cuff/shoulder edge
                        // to full strength at the mask interior, so shade and
                        // ambient blend out instead of stepping, and no 1.65x
                        // luma blow-up lands on blended skin/background pixels.
                        let t2 = m*m, t3 = t2*m, t4 = t2*t2
                        let wTone = 4*t3 - 3*t4
                        let baseL = luminance(base)
                        let clampedY = min(tone.hiY,max(tone.loY,baseL))
                        let rel = (clampedY+0.035)/(tone.midY+0.035)
                        let rawShade = min(1.65,max(0.45,1+(rel-1)*reliefGain))
                        let shade = 1+(rawShade-1)*wTone
                        let rawC = (base-baseL)-tone.midC
                        let clampedC = RGB(min(tone.maxC,max(-tone.maxC,rawC.x)),
                                           min(tone.maxC,max(-tone.maxC,rawC.y)),
                                           min(tone.maxC,max(-tone.maxC,rawC.z)))
                        let ambient = clampedC*(0.45*wTone)
                        fabric = clamp(fabric*shade + ambient)
                    }
                    image.write(i,base+(fabric-base)*amount,p.w)
                }
            }
        }
    }
}

// Source pixel layers retain their byte opacity independently of local edit percentages.
struct PSDLayerEdit {
    let id: String
    let visible: Bool
    let opacity: Int

    static func parse(_ raw: Any?) throws -> [PSDLayerEdit]? {
        guard let raw else { return nil }
        guard let list = raw as? [Object], (1...64).contains(list.count)
        else { throw Failure("PSD 源图层列表须为 1 至 64 层。") }
        var ids = Set<String>()
        return try list.map { o in
            guard o.count == 3, let id = o["id"] as? String, id.utf8.count <= 6,
                  let i = Int(id.dropFirst(4)), (0..<64).contains(i), id == "psd-\(i)",
                  ids.insert(id).inserted, let visible = o["visible"]
            else { throw Failure("PSD 源图层编号重复或字段不完整。") }
            return PSDLayerEdit(id:id, visible:try EditInput.flag(visible),
                                opacity:Int(try number(o["opacity"],0...255,"PSD 图层不透明度")))
        }
    }
}

struct LayerPlan {
    let expand: CanvasExpansion?
    let outfit: OutfitLayer?
    let portrait: PortraitStage
    let protection: Protection
    let cutout: Cutout?
    let layers: [LocalLayer]
    let repairs: [Repair]
    let needsAnalysis: Bool
    var beforeColor: Bool { portrait.active || !repairs.isEmpty }

    init?(_ obj: Object) throws {
        _ = try PSDLayerEdit.parse(obj["psdLayers"])
        func value(_ key: String) -> Any? { obj[key] is NSNull ? nil : obj[key] }
        guard value("protect") != nil || value("portrait") != nil || value("cutout") != nil ||
              value("liquify") != nil || value("retouchLayers") != nil ||
              value("expand") != nil || value("outfit") != nil else { return nil }
        let canvas = try value("expand").map { try CanvasExpansion($0) }
        expand = canvas?.enabled == true ? canvas : nil
        let clothing = try value("outfit").map { try OutfitLayer($0) }
        outfit = clothing?.enabled == true ? clothing : nil
        protection = try Protection(value("protect"))
        portrait = try PortraitStage(value("portrait"),value("liquify"))
        let cut = try value("cutout").map { try Cutout($0) }
        cutout = cut?.enabled == true ? cut : nil
        var analysis = portrait.active || cutout != nil || outfit != nil
        guard let list = (value("retouchLayers") ?? [Object]()) as? [Object], list.count <= 32
        else { throw Failure("局部图层格式错误或超过 32 层。") }
        var edits = [LocalLayer](), patches = [Repair]()
        for raw in list {
            let o = try EditInput.object(raw,["kind","id","name","visible","opacity","blend","mask","adjust","inpaint"],"图层")
            for key in ["id","name"] where o[key] != nil && !(o[key] is String) { throw Failure("图层信息无效。") }
            let visible = try EditInput.flag(o["visible"],true)
            let opacity = try EditInput.scale(o["opacity"] ?? 100,"图层不透明度")
            guard let mode = (o["blend"] ?? "normal") as? String, let blend = LayerBlend(rawValue:mode)
            else { throw Failure("图层混合模式无效。") }
            switch o["kind"] as? String {
            case "adjust":
                guard o["inpaint"] == nil else { throw Failure("调整层不能含修补参数。") }
                let layer = try LocalLayer(o["mask"],o["adjust"],opacity:opacity,blend:blend)
                if visible && layer.active {
                    if layer.source != "brush" { analysis = true }
                    edits.append(layer)
                }
            case "inpaint":
                guard o["mask"] == nil, o["adjust"] == nil else { throw Failure("消除层格式有误。") }
                let m = try EditInput.object(o["inpaint"],["target","protect","protectPoints","allowFaces","usePersonMask"],"消除层")
                let patch = try Repair(target:m["target"],protect:m["protect"],points:m["protectPoints"],
                                       opacity:opacity,blend:blend,allowFaces:m["allowFaces"],usePersonMask:m["usePersonMask"])
                if visible && opacity > 0 { patches.append(patch); analysis = true }
            default: throw Failure("图层类型无效。")
            }
        }
        layers = edits
        repairs = patches
        needsAnalysis = analysis
    }

    // Compatibility entry for unmodified 0.4.1 Pro.swift (which enforces cutout
    // missingBgFallback before calling finish). Still rejects missing outfitImage.
    @discardableResult
    func finish(_ image: Raster, analysis: PortraitAnalysis?, bgImage: CGImage? = nil) throws -> Raster {
        try renderFinish(image,analysis:analysis,bgImage:bgImage,outfitImage:nil,
                         allowMissingCutout:true,allowMissingOutfit:false)
    }

    @discardableResult
    func finish(_ image: Raster, analysis: PortraitAnalysis?, bgImage: CGImage? = nil,
                outfitImage: CGImage?) throws -> Raster {
        try renderFinish(image,analysis:analysis,bgImage:bgImage,outfitImage:outfitImage,
                         allowMissingCutout:false,allowMissingOutfit:false)
    }

    @discardableResult
    func finish(_ image: Raster, analysis: PortraitAnalysis?, bgImage: CGImage? = nil,
                outfitImage: CGImage? = nil, missingBgFallback: Bool) throws -> Raster {
        try renderFinish(image,analysis:analysis,bgImage:bgImage,outfitImage:outfitImage,
                         allowMissingCutout:missingBgFallback,allowMissingOutfit:missingBgFallback)
    }

    private func renderFinish(_ image: Raster, analysis: PortraitAnalysis?, bgImage: CGImage?,
                              outfitImage: CGImage?, allowMissingCutout: Bool,
                              allowMissingOutfit: Bool) throws -> Raster {
        if let ref = outfit?.asset, outfitImage == nil && !allowMissingOutfit {
            throw Failure("换装参考图「\(ref.name)」缺失或内容已变更，请重新定位参考图或关闭换装层后再导出。")
        }
        if let ref = cutout?.asset, bgImage == nil && !allowMissingCutout {
            throw Failure("背景图片「\(ref.name)」缺失或内容已变更，请重新定位背景图或改用纯色/透明底后再导出。")
        }
        let scene = try PortraitScene(image:image,analysis:analysis,people:portrait.people)
        for layer in layers { try layer.apply(image,scene) }
        var missingOutfitMask: EditMask?
        if let outfit {
            let faces = portrait.people.compactMap(\.box) + (analysis?.faces ?? []).map(\.box)
            if let outfitImage {
                try outfit.apply(image,outfitImage,person:scene.mask,faces:faces,protection:protection)
            } else {
                // Explicit missingBgFallback preview only: punch the selected garment
                // to transparent instead of falling back to the original garment.
                missingOutfitMask = try outfit.missingMask(image,person:scene.mask,faces:faces,protection:protection)
            }
        }
        var output = image
        if let cutout {
            if cutout.asset != nil {
                // PortraitScene's regions are file-private. Mirror its box precedence,
                // including manual people and overrides for detected labels.
                let boxes = portrait.people.compactMap(\.box) + (analysis?.faces ?? []).compactMap { face in
                    portrait.people.contains { $0.label == face.label && $0.box != nil } ? nil : face.box
                }
                output = try cutout.apply(image,scene,guardMask:protection.mask(image),bgImage:bgImage,boxes:boxes)
            } else {
                output = try cutout.apply(image,scene)
            }
        }
        let target = output
        if let missingOutfitMask {
            target.rows { rows in
                for i in (rows.lowerBound*target.width)..<(rows.upperBound*target.width) {
                    let m = Int(missingOutfitMask.bytes[i])
                    if m == 0 { continue }
                    let keep = 255 - m
                    for j in (4*i)..<(4*i+4) {
                        target.bytes[j] = UInt8((Int(target.bytes[j])*keep + 127)/255)
                    }
                }
            }
        }
        return target
    }
}

extension LayerPlan {
    func localLocks(_ image:Raster, analysis:PortraitAnalysis) throws -> (EditMask?,[CGRect],[CGRect]) {
        guard !portrait.deforms, expand == nil else { throw LocalRaster.unsupported }
        var marks = protection.marks + portrait.localFreeze
        for repair in repairs { marks += repair.protect }
        var boxes = [CGRect](), automatic = [CGRect]()
        var labels = Set(analysis.faces.map(\.label))
        for person in portrait.people where person.enabled {
            if person.manual {
                guard person.label.utf8.count<=10, let box = person.box, box.maxX<=1,box.maxY<=1,
                      labels.insert(person.label).inserted else { throw LocalRaster.unsupported }
                boxes.append(box)
            } else {
                guard labels.contains(person.label) else { throw LocalRaster.unsupported }
                if let box = person.box { automatic.append(box) }
            }
        }
        for layer in layers where layer.source.hasPrefix("face:") {
            guard labels.contains(String(layer.source.dropFirst(5))) else { throw LocalRaster.unsupported }
        }
        guard repairs.allSatisfy({ $0.allowFaces.isSubset(of:labels) }) else { throw LocalRaster.unsupported }
        return (try EditMask.lock(image,marks),boxes,automatic)
    }
}
