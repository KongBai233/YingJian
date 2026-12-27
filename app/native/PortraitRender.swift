import Foundation
import CoreGraphics

private typealias XY = SIMD2<Float>
@inline(__always) private func norm2(_ p: XY) -> Float { p.x*p.x+p.y*p.y }
@inline(__always) private func ease(_ x: Float) -> Float {
    let t = clamp(x)
    return t*t*(3-2*t)
}
@inline(__always) private func oval(_ p: XY, _ x: Float, _ y: Float, _ w: Float, _ h: Float) -> Float {
    let t = (p - XY(x,y))/XY(w,h)
    return ease((1-norm2(t))*1.7)
}

struct PersonEdit {
    let label: String
    let box: CGRect?
    let enabled, manual: Bool
    let smooth, blemish, darkCircle, teeth, eyeBright, skinTone: Float
    let lipColor, lipHue, blush, hairTidy, clothSmooth: Float
    let faceSlim, jaw, left, right, noseSlim, lipFull, neckShoulder: Float
    var retouch: Bool {
        smooth+blemish+darkCircle+teeth+eyeBright+skinTone+lipColor+blush+hairTidy+clothSmooth > 0 || lipHue != 0
    }
    var reshape: Bool {
        faceSlim != 0 || jaw != 0 || left != 0 || right != 0 || noseSlim != 0 || lipFull != 0 || neckShoulder != 0
    }
    var active: Bool { retouch || reshape }

    init(_ key: String, _ raw: Any) throws {
        guard EditInput.label(key) else { throw Failure("人物编号无效。") }
        label = key
        let p = try EditInput.object(raw, ["enabled","manual","box","skin","makeup","reshape"],"人物")
        enabled = try EditInput.flag(p["enabled"],true)
        manual = try EditInput.flag(p["manual"],key.hasPrefix("m"))
        box = try EditInput.box(p["box"])
        guard manual == key.hasPrefix("m"), !manual || box != nil else { throw Failure("手动选区与人物编号不符或缺少选框。") }
        let skin = try EditInput.object(p["skin"],["smooth","blemish","darkCircle","teeth","eyeBright","skinTone"],"皮肤")
        let makeup = try EditInput.object(p["makeup"],["lipColor","lipHue","blush","hairTidy","clothSmooth"],"妆容")
        let shape = try EditInput.object(p["reshape"],["linkLR","faceSlim","jaw","eyeSize","eyeLeft","eyeRight",
                                                          "noseSlim","lipFull","neckShoulder"],"五官")
        func s(_ k: String) throws -> Float { try EditInput.scale(skin[k],k) }
        func m(_ k: String) throws -> Float { try EditInput.scale(makeup[k],k,signed:k=="lipHue") }
        func f(_ k: String) throws -> Float { try EditInput.scale(shape[k],k,signed:true) }
        smooth = try s("smooth")
        blemish = try s("blemish")
        darkCircle = try s("darkCircle")
        teeth = try s("teeth")
        eyeBright = try s("eyeBright")
        skinTone = try s("skinTone")
        lipColor = try m("lipColor")
        lipHue = try m("lipHue")
        blush = try m("blush")
        hairTidy = try m("hairTidy")
        clothSmooth = try m("clothSmooth")
        faceSlim = try f("faceSlim")
        jaw = try f("jaw")
        let shared = try f("eyeSize"), a = try f("eyeLeft"), b = try f("eyeRight")
        let linked = try EditInput.flag(shape["linkLR"],true)
        left = linked ? shared : a
        right = linked ? shared : b
        noseSlim = try f("noseSlim")
        lipFull = try f("lipFull")
        neckShoulder = try f("neckShoulder")
    }
}

private struct Drag {
    enum Mode: String { case push, pinch, bloat, restore }
    let mode: Mode
    let stroke: Brush
    let strength: Float
    init(_ raw: Object) throws {
        let s = try EditInput.object(raw,["mode","r","strength","pts"],"液化")
        guard let name = s["mode"] as? String, let type = Mode(rawValue:name) else { throw Failure("未知的液化模式。") }
        mode = type
        stroke = try Brush.parse(s,0.008...0.25)
        strength = Float(try number(s["strength"],1...100,"液化强度")) / 100
    }
}

struct PortraitStage {
    let people: [PersonEdit]
    private let freeze: [Brush], strokes: [Drag]
    var active: Bool { !strokes.isEmpty || people.contains{ $0.enabled && $0.active } }

    init(_ raw: Any?, _ liquid: Any?) throws {
        let portrait = try EditInput.object(raw,["selected","people"],"人像设置")
        if let selected = portrait["selected"], !(selected is NSNull) {
            guard let key = selected as? String, key.isEmpty || EditInput.label(key) else { throw Failure("所选人物无效。") }
        }
        guard let entries = (portrait["people"] ?? Object()) as? Object, entries.count<=32
        else { throw Failure("人物设置格式错误或超过 32 人。") }
        people = try entries.keys.sorted().map { try PersonEdit($0,entries[$0]!) }
        let liq = try EditInput.object(liquid,["strokes","freeze"],"液化")
        freeze = try Brush.strokes(liq["freeze"],limit:128,radius:0.008...0.25)
        guard let paths = (liq["strokes"] ?? [Object]()) as? [Object], paths.count<=128
        else { throw Failure("液化笔划格式错误或超过 128 笔。") }
        strokes = try paths.map(Drag.init)
    }

    func apply(_ image: Raster, scene: PortraitScene, protected: EditMask?) throws -> Raster {
        if !active { return image }
        var result = image
        let edits = scene.faces.filter { $0.edit?.enabled == true && $0.edit?.retouch == true }
        if !edits.isEmpty {
            let output = try image.duplicate()
            for f in edits { f.retouch(image, output, scene, protected) }
            result = output
        }
        if !strokes.isEmpty || scene.faces.contains(where:{ $0.edit?.enabled == true && $0.edit?.reshape == true }) {
            let frozen = try EditMask.lock(image,freeze)
            result = try warp(result,scene,protected,frozen)
        }
        return result
    }
}

// All landmarks below are in the face's own [0,1] square; the face box is
// still an absolute clip even when an analysed landmark lies beyond the box.
private struct Region {
    let points: [XY]
    let center, radius: XY
    init(_ points: [XY], _ fallback: XY, _ extent: XY) {
        self.points = points
        guard let first = points.first else { center=fallback; radius=extent; return }
        var a = first, b = first
        for p in points {
            a = XY(min(a.x,p.x),min(a.y,p.y))
            b = XY(max(b.x,p.x),max(b.y,p.y))
        }
        center = (a+b)*0.5
        radius = XY(max(extent.x*0.45,(b.x-a.x)*0.5),max(extent.y*0.45,(b.y-a.y)*0.5))
    }
    func weight(_ p: XY, _ sx: Float = 1, _ sy: Float = 1) -> Float {
        oval(p,center.x,center.y,radius.x*sx,radius.y*sy)
    }
    func contains(_ p: XY) -> Bool {
        if points.count < 3 { return weight(p)>0 }
        if abs(p.x-center.x)>radius.x || abs(p.y-center.y)>radius.y { return false }
        var inside = false, a = points[points.count-1]
        for b in points {
            if (a.y>p.y) != (b.y>p.y) && p.x < (b.x-a.x)*(p.y-a.y)/(b.y-a.y)+a.x { inside.toggle() }
            a = b
        }
        return inside
    }

    func underEye(_ p: XY) -> Float {
        let dx = (p.x-center.x)/max(0.07,1.34*radius.x)
        if abs(dx)>=1 || p.y<=center.y-radius.y || p.y>center.y+radius.y+0.15 { return 0 }
        // Follow the lower lid, including tilted eyes. Beyond the corners,
        // taper the arc toward the nominal ellipse.
        var lower: Float?
        if points.count>=3 {
            var a = points[points.count-1]
            for b in points {
                if (a.x>p.x) != (b.x>p.x) {
                    let y = a.y + (p.x-a.x)*(b.y-a.y)/(b.x-a.x)
                    lower = max(lower ?? y,y)
                }
                a = b
            }
        }
        let dy = p.y - (lower ?? (center.y+radius.y))
        if dy<=0 { return 0 }
        let arc = dy - 0.067 + 0.035*dx*dx
        return ease(1-dx*dx)*ease(1-arc*arc/0.0056)*ease(dy/0.022)
    }
}

private struct FaceRegion {
    let key: String
    let edit: PersonEdit?
    let origin, size: XY
    let xSpan, ySpan: Range<Int>
    let eyeA, eyeB, browA, browB, nose, lips, mouth: Region
    let pupils: [XY]
    let contour: Region?
    let manual: Bool

    init?(_ data: FaceData?, _ person: PersonEdit?, _ image: Raster) {
        guard let rect = person?.box ?? data?.box, rect.width>0, rect.height>0 else { return nil }
        let rect2 = rect.intersection(CGRect(x:0,y:0,width:1,height:1))
        guard !rect2.isNull, rect2.width>0, rect2.height>0 else { return nil }
        key = person?.label ?? data!.label
        edit = person
        manual = person?.manual == true || data == nil
        let o = XY(Float(rect2.minX)*Float(image.width),Float(rect2.minY)*Float(image.height))
        let dims = XY(Float(rect2.width)*Float(image.width),Float(rect2.height)*Float(image.height))
        guard dims.x>0.0001, dims.y>0.0001 else { return nil }
        origin = o
        size = dims
        xSpan = max(0,Int(o.x))..<min(image.width,Int(ceil(o.x+dims.x)))
        ySpan = max(0,Int(o.y))..<min(image.height,Int(ceil(o.y+dims.y)))
        func local(_ points: [CGPoint]?) -> [XY] {
            (points ?? []).compactMap { pt in
                guard pt.x.isFinite && pt.y.isFinite else { return nil }
                let u = Float((pt.x-rect2.minX)/rect2.width)
                let v = Float((pt.y-rect2.minY)/rect2.height)
                return abs(u)<3 && abs(v)<3 ? XY(u,v) : nil
            }
        }
        let a = local(data?.leftEye), b = local(data?.rightEye)
        eyeA = Region(a,XY(0.31,0.38),XY(0.104,0.044))
        eyeB = Region(b,XY(0.69,0.38),XY(0.104,0.044))
        browA = Region(local(data?.leftBrow),eyeA.center-XY(0,0.096),XY(0.13,0.042))
        browB = Region(local(data?.rightBrow),eyeB.center-XY(0,0.096),XY(0.13,0.042))
        nose = Region(local(data?.nose),XY(0.5,0.56),XY(0.096,0.105))
        lips = Region(local(data?.outerLips),XY(0.5,0.713),XY(0.165,0.067))
        mouth = Region(local(data?.innerLips),lips.center,XY(0.113,0.027))
        pupils = local([data?.leftPupil,data?.rightPupil].compactMap{$0})
        let outline = local(data?.contour)
        // Vision's face contour is normally open above the temples.
        if outline.count >= 5 {
            let ltr = outline.first!.x < outline.last!.x
            let top = [XY(0.85,0.1),XY(0.5,0.025),XY(0.15,0.1)]
            contour = Region(outline + (ltr ? top : Array(top.reversed())),XY(0.5,0.5),XY(0.5,0.5))
        } else { contour = nil }
    }

    @inline(__always) func local(_ p: XY) -> XY { (p-origin)/size }
    @inline(__always) func includes(_ pt: XY) -> Bool {
        let p = pt-origin
        return p.x>=0 && p.y>=0 && p.x<size.x && p.y<size.y
    }
    func boundary(_ p: XY) -> Float {
        ease(min(min(p.x,1-p.x),min(p.y,1-p.y))/0.085)
    }
    func skinShape(_ p: XY) -> Float {
        let w = manual ? oval(p,0.5,0.5,0.415,0.457) : oval(p,0.5,0.49,0.485,0.5)
        if let contour, !contour.contains(p) { return 0 }
        return w
    }
    func eyeGuard(_ p: XY) -> Bool {
        eyeA.weight(p,1.23,1.39)>0 || eyeB.weight(p,1.23,1.39)>0 ||
        browA.weight(p,1.16,1.65)>0 || browB.weight(p,1.16,1.65)>0 ||
        browA.contains(p) || browB.contains(p) || eyeA.contains(p) || eyeB.contains(p) || pupils.contains{norm2(p-$0)<0.0016}
    }
    func protectedFeature(_ p: XY) -> Bool {
        eyeGuard(p) || lips.contains(p) || lips.weight(p,1.15,1.35)>0
    }
}

struct PortraitScene {
    fileprivate let faces: [FaceRegion]
    let mask: MaskPlane?

    init(image: Raster, analysis: PortraitAnalysis?, people: [PersonEdit]) throws {
        mask = analysis?.personMask
        if let m = mask {
            guard m.width>0, m.height>0, m.width<=65500, m.height<=65500,
                  m.bytes.count==m.width*m.height else { throw Failure("人物蒙版尺寸与数据不符。") }
        }
        var regions = [FaceRegion]()
        let detected = analysis?.faces ?? []
        for f in detected {
            let person = people.first { $0.label==f.label && !$0.manual }
            if let r = FaceRegion(f,person,image) { regions.append(r) }
        }
        for p in people where !detected.contains(where: { $0.label == p.label }) {
            if let r = FaceRegion(nil,p,image) { regions.append(r) }
        }
        faces = regions
    }

    fileprivate func other(_ key: String, _ pos: XY) -> Bool {
        faces.contains { $0.key != key && $0.includes(pos) }
    }

    func faceMask(_ key: String, _ image: Raster, _ result: EditMask) {
        guard let face = faces.first(where: { $0.key==key }) else { return }
        image.rows { range in
            for y in range.clamped(to:face.ySpan) {
                for x in face.xSpan {
                    let pos = XY(Float(x)+0.5,Float(y)+0.5)
                    if !face.includes(pos) || other(key,pos) { continue }
                    let amount = face.skinShape(face.local(pos))
                    result.bytes[y*image.width+x] = UInt8((255*amount).rounded())
                }
            }
        }
    }
}

private extension Raster {
    @inline(__always) func sample(_ x: Int, _ y: Int, _ fallback: RGB) -> RGB {
        let raw = read(min(height-1,max(0,y))*width+min(width-1,max(0,x)))
        return raw.w == 0 ? fallback : straight(raw)
    }

    // A dark line with bright sides is a feature as well as a step edge.
    func strongLine(_ x: Int, _ y: Int, _ center: RGB) -> Bool {
        let a = luminance(sample(x-1,y,center)), b = luminance(sample(x+1,y,center))
        let c = luminance(sample(x,y-1,center)), d = luminance(sample(x,y+1,center))
        let lum = luminance(center)
        if max(abs(a-b),abs(c-d))>0.155 { return true }
        let dx = max(abs(a-lum),abs(b-lum)), dy = max(abs(c-lum),abs(d-lum))
        if max(dx,dy)<=0.17 { return false }
        if min(dx,dy)<0.08 { return true }
        // A diagonal spectacle frame may have four lighter axial neighbours,
        // just like an isolated spot. Check for continuation along the frame.
        func matches(_ u: Int,_ v: Int) -> Bool { abs(luminance(sample(u,v,center))-lum)<0.08 }
        return (matches(x-1,y-1) && matches(x+1,y+1)) || (matches(x-1,y+1) && matches(x+1,y-1))
    }
}

private extension FaceRegion {
    func complexion(_ image: Raster, _ scene: PortraitScene, _ protected: EditMask?) -> RGB? {
        var sum = RGB.zero, n: Float = 0
        for j in 0..<12 {
            for side: Float in [0.26,0.74] {
                for i in 0..<12 {
                    let pos = origin + size*XY(side+Float(i-6)*0.011,0.56+Float(j)*0.008)
                    let x = Int(pos.x), y = Int(pos.y)
                    if x>=image.width || y>=image.height || scene.other(key,pos) { continue }
                    if (protected?.bytes[y*image.width+x] ?? 0)>0 { continue }
                    let raw = image.read(y*image.width+x)
                    if raw.w<16 { continue }
                    let p = straight(raw)
                    if p.x+0.06>=p.z && luminance(p)>0.09 { sum += p; n += 1 }
                }
            }
        }
        return n>0 ? sum/n : nil
    }

    func retouch(_ source: Raster, _ output: Raster, _ scene: PortraitScene, _ protected: EditMask?) {
        guard let e = edit else { return }
        let shade = e.skinTone>0 ? complexion(source,scene,protected) : nil
        let radius = max(2,min(36,Int((min(size.x,size.y)*0.023).rounded())))
        let needsDetail = e.smooth>0 || e.blemish>0 || e.clothSmooth>0 || e.hairTidy>0
        source.rows { rows in
            for y in rows.clamped(to:ySpan) {
                for x in xSpan {
                    let i = y*source.width+x
                    if (protected?.bytes[i] ?? 0)>0 { continue }
                    let pos = XY(Float(x)+0.5,Float(y)+0.5)
                    if !includes(pos) || scene.other(key,pos) { continue }
                    let p = local(pos)
                    var amount = boundary(p)
                    if let mask = scene.mask, !manual {
                        amount *= ease(Float(mask.value(x,y,source.width,source.height))/255)
                    }
                    let raw = source.read(i)
                    if amount==0 || raw.w==0 { continue }
                    let rgb = straight(raw), lum = luminance(rgb)
                    let eyes = eyeGuard(p)
                    let lip = lips.contains(p), inner = mouth.points.count >= 3 && mouth.contains(p)
                    let edge = source.strongLine(x,y,rgb)
                    let features = eyes || lip || lips.weight(p,1.15,1.35)>0
                    let face = skinShape(p)
                    let skin = face * ease((rgb.x-rgb.z+0.14)/0.145)
                    var change = RGB.zero
                    if !features && !edge {
                        let hair = max(ease((0.23-p.y)/0.12),ease((abs(p.x-0.5)-0.36)/0.1)*ease((0.58-p.y)/0.2))
                        let cloth = ease((p.y-0.835)/0.11)
                        if needsDetail {
                            change += detail(source,x,y,rgb,radius,e,skin,hair,cloth)
                        }
                        if e.darkCircle>0 {
                            let w = max(eyeA.underEye(p),eyeB.underEye(p))*face*e.darkCircle
                            let light = RGB(0.21,0.18,0.125)*(1-lum)
                            change += (light+(RGB(repeating:lum)-rgb)*0.23)*w
                        }
                        if let shade {
                            let neck = oval(p,0.5,0.855,0.36,0.18)
                            let zone = max(skin*0.46,neck)
                            let delta = shade-rgb
                            let colorCast = delta - luminance(delta)
                            let level = 0.28*luminance(delta)
                            change += (colorCast*0.49 + level) * (e.skinTone*zone)
                        }
                        if e.blush>0 {
                            let a = oval(p,eyeA.center.x,eyeA.center.y+0.21,0.18,0.106)
                            let b = oval(p,eyeB.center.x,eyeB.center.y+0.21,0.18,0.106)
                            change += RGB(0.098,-0.029,0.002)*(max(a,b)*e.blush*skin)
                        }
                    }
                    if e.teeth>0 && inner && lip {
                        let bright = ease((lum-0.46)/0.23)
                        let neutral = ease((0.34-(rgb.max()-rgb.min()))/0.2)
                        let lift = RGB(repeating:lum)-rgb + RGB(0.08,0.09,0.14)
                        change += lift*(bright*neutral*e.teeth*0.62)
                    }
                    if e.eyeBright>0 {
                        let w = max(eyeA.weight(p,1.18,1.23),eyeB.weight(p,1.18,1.23))
                        let pupil = pupils.contains{ norm2(p-$0)<0.00058 }
                        let contrast: Float = pupil ? -0.035 : 0.05+0.08*(lum-0.42)
                        change += (RGB(repeating:contrast)+(RGB(repeating:lum)-rgb)*0.09)*(e.eyeBright*w)
                    }
                    if lip && !inner && (e.lipColor>0 || e.lipHue != 0) {
                        // Rotate chroma around the grey axis while preserving brightness.
                        let angle = e.lipHue * Float.pi/4
                        let cross = RGB(rgb.z-rgb.y,rgb.x-rgb.z,rgb.y-rgb.x) * 0.57735027
                        let chroma = rgb - (rgb.x+rgb.y+rgb.z)/3
                        let rotated = cross*sin(angle) + chroma*(cos(angle)-1)
                        change += rotated - luminance(rotated) + RGB(0.095,-0.045,-0.018)*e.lipColor
                    }
                    if change != .zero { output.write(i,rgb+change*amount,raw.w) }
                }
            }
        }
    }

    // Separate a one-pixel residual (pores) from a lower-frequency band.
    // Estimate the surround only from neighbours of similar colour. For spots
    // require a consistent ring and reject lines running across the centre.
    func detail(_ source: Raster, _ x: Int, _ y: Int, _ p: RGB, _ r: Int, _ e: PersonEdit,
                _ skin: Float, _ hair: Float, _ cloth: Float) -> RGB {
        let fine = (source.sample(x-1,y,p)+source.sample(x+1,y,p)
                    + source.sample(x,y-1,p)+source.sample(x,y+1,p)+p*4)*0.125
        var ring = RGB.zero, low = RGB.zero
        var weight: Float = 0, highY: Float = 0, lowY: Float = 1
        let diagonal = max(1,Int(Float(r)*0.707))
        for n in 0..<8 {
            let dx = n<4 ? (n==0 ? r : n==1 ? -r : 0) : (n%2==0 ? diagonal : -diagonal)
            let dy = n<4 ? (n==2 ? r : n==3 ? -r : 0) : (n<6 ? diagonal : -diagonal)
            let q = source.sample(x+dx,y+dy,p)
            let d = luminance(q)
            highY = max(highY,d)
            lowY = min(lowY,d)
            ring += q
            let diff = d-luminance(fine)
            let w = 1/(1+120*diff*diff)
            low += q*w
            weight += w
        }
        ring /= 8
        let band = low/weight-fine
        let texture = p-fine
        let contrast = abs(luminance(band))
        let gate = ease((0.17-contrast)/0.115)
        let amount = skin*e.smooth*0.53 + e.hairTidy*hair*0.57 + e.clothSmooth*cloth*0.62
        var delta = (band-texture*0.19)*(min(0.75,amount)*gate)
        if e.blemish>0 && skin>0 && highY-lowY < 0.16 {
            let red = (p.x-p.y)-(ring.x-ring.y)
            let outlier = max(abs(luminance(p-ring)),red)
            let confidence = ease((outlier-0.065)/0.115)*ease((0.16-highY+lowY)/0.1)
            let correction = (ring-p)*(0.82*skin*e.blemish*confidence)
            delta = delta*(1-confidence*e.blemish)+correction
        }
        return delta
    }

    func displacement(_ pos: XY, _ e: PersonEdit) -> XY {
        let p = local(pos)
        let x = p.x-0.5
        var d = XY.zero
        if e.faceSlim != 0 {
            let w = oval(p,0.5,0.615,0.51,0.40)
            d.x += e.faceSlim * x * 0.14 * w
        }
        if e.jaw != 0 {
            let w = oval(p,0.5,0.816,0.35,0.182)
            d += XY(x*0.106,0.034)*(e.jaw*w)
        }
        if e.left != 0 { d -= (p-eyeA.center)*(eyeA.weight(p,1.74,2.67)*0.22*e.left) }
        if e.right != 0 { d -= (p-eyeB.center)*(eyeB.weight(p,1.74,2.67)*0.22*e.right) }
        if e.noseSlim != 0 {
            let w = oval(p,nose.center.x,nose.center.y+0.035,0.157,0.133)
            d.x += (p.x-nose.center.x)*e.noseSlim*0.24*w
        }
        if e.lipFull != 0 {
            d.y -= (p.y-lips.center.y)*e.lipFull*0.25*lips.weight(p,1.3,1.8)
        }
        if e.neckShoulder != 0 {
            let w = ease((p.y-0.742)/0.17)
            d += XY(x*0.10,0.026*abs(x)*2)*(e.neckShoulder*w)
        }
        return d*size*boundary(p)
    }
}


// Only one displacement scanline per worker. A stroke visits its swept
// capsules, not the Cartesian product of all image pixels and path samples.
private struct FlowPath {
    struct Segment {
        let start, delta: XY
        let inverseLength2: Float
        let yMin, yMax: Float
        let xs: Range<Int>
    }
    let mode: Drag.Mode
    let radius, strength: Float
    let segments: [Segment]
    let ys: Range<Int>
    let owner: FaceRegion?

    init(_ drag: Drag, _ image: Raster, _ scene: PortraitScene) {
        let r = Float(drag.stroke.r)*Float(min(image.width,image.height))
        radius = r
        mode = drag.mode
        strength = drag.strength
        let path = drag.stroke.pts.map { XY(Float($0.x)*Float(image.width),Float($0.y)*Float(image.height)) }
        owner = scene.faces.first(where: { $0.includes(path[0]) })
        var pieces = [Segment]()
        var a = path[0], lo = a.y, hi = a.y
        for b in path.dropFirst(path.count==1 ? 0 : 1) {
            let d = b-a
            let left = max(0,Int(min(a.x,b.x)-r)), right = min(image.width,Int(ceil(max(a.x,b.x)+r)))
            let segment = Segment(start:a,delta:d,inverseLength2:1/max(0.000001,norm2(d)),
                                  yMin:min(a.y,b.y)-r,yMax:max(a.y,b.y)+r,xs:left..<right)
            pieces.append(segment)
            lo = min(lo,b.y)
            hi = max(hi,b.y)
            a = b
        }
        segments = pieces
        ys = max(0,Int(lo-r))..<min(image.height,Int(ceil(hi+r)))
    }

    func accumulate(_ y: Int, _ field: inout [XY], _ tmp: inout [XY], _ best: inout [Float],
                    _ scene: PortraitScene, _ height: Int) {
        let cy = Float(y)+0.5
        var left = field.count, right = 0
        for s in segments where cy>=s.yMin && cy<=s.yMax {
            left = min(left,s.xs.lowerBound)
            right = max(right,s.xs.upperBound)
            for x in s.xs {
                let offset = XY(Float(x)+0.5,cy)-s.start
                let dot = offset.x*s.delta.x + offset.y*s.delta.y
                let radial = offset-s.delta*clamp(dot*s.inverseLength2)
                let t = 1-norm2(radial)/(radius*radius)
                if t<=0 { continue }
                let w = t*t*strength
                if mode == .push { tmp[x] -= s.delta*w }
                else if w>best[x] { tmp[x] = radial*w }
                best[x] = max(best[x],w)
            }
        }
        if left>=right { return }
        for x in left..<right where best[x]>0 {
            let p = XY(Float(x)+0.5,cy)
            if mode == .restore { field[x] *= 1-best[x] }
            else {
                // A brush starting on a face cannot spill into another face or the background.
                let weight: Float
                if let owner {
                    let subject = owner.manual ? 1 : Float(scene.mask?.value(x,y,field.count,height) ?? 255)/255
                    weight = owner.includes(p) && !scene.other(owner.key,p) ? owner.boundary(owner.local(p))*subject : 0
                } else { weight = scene.faces.contains { $0.includes(p) } ? 0 : 1 }
                switch mode {
                case .push:
                    let denominator = max(radius*0.55,sqrt(norm2(tmp[x])))
                    field[x] += tmp[x]*(weight*radius*0.55/denominator)
                case .pinch: field[x] += tmp[x]*(0.5*weight)
                case .bloat: field[x] -= tmp[x]*(0.5*weight)
                case .restore: break
                }
            }
            tmp[x] = .zero
            best[x] = 0
        }
    }
}

private extension PortraitStage {
    func warp(_ image: Raster, _ scene: PortraitScene, _ protected: EditMask?, _ frozen: EditMask?) throws -> Raster {
        let output = try image.duplicate()
        let faces = scene.faces.filter { $0.edit?.enabled == true && $0.edit?.reshape == true }
        let paths = strokes.map { FlowPath($0,image,scene) }
        image.rows { rows in
            var field = [XY](repeating:.zero,count:image.width)
            var tmp = [XY](repeating:.zero,count:paths.isEmpty ? 0 : image.width)
            var best = [Float](repeating:0,count:tmp.count)
            for y in rows {
                var active = false
                for face in faces where face.ySpan.contains(y) {
                    guard let e = face.edit else { continue }
                    active = true
                    for x in face.xSpan {
                        let pos = XY(Float(x)+0.5,Float(y)+0.5)
                        if !face.includes(pos) || scene.other(face.key,pos) { continue }
                        let w = face.manual ? 1 : Float(scene.mask?.value(x,y,image.width,image.height) ?? 255)/255
                        field[x] = face.displacement(pos,e)*w
                    }
                }
                for path in paths where path.ys.contains(y) {
                    path.accumulate(y,&field,&tmp,&best,scene,image.height)
                    active = true
                }
                if !active { continue }
                for x in field.indices where field[x] != .zero {
                    let i = y*image.width+x
                    let freezeWeight = Float(frozen?.bytes[i] ?? 0)/255
                    let guardWeight = Float(protected?.bytes[i] ?? 0)/255
                    let d = field[x]*((1-freezeWeight)*(1-guardWeight))
                    field[x] = .zero
                    if norm2(d)<0.000001 { continue }
                    let to = XY(Float(x)+0.5,Float(y)+0.5)
                    let from = to+d
                    // No cross-face borrowing, even when a large brush touches a neighbour.
                    if scene.faces.contains(where: { $0.includes(from) != $0.includes(to) }) { continue }
                    let value = image.bilinear(Double(from.x)-0.5,Double(from.y)-0.5,
                                               transparentEdges:false).rounded(.toNearestOrEven)
                    let a = UInt8(value.w)
                    for c in 0..<3 { output.bytes[4*i+c] = min(a,UInt8(value[c])) }
                    output.bytes[4*i+3] = a
                }
            }
        }
        return output
    }
}


struct RepairStatus {
    let ratio: Double
    let hitsPerson: Bool
    let usedPersonMask: Bool
    let warnings: [String]
    var reason: String? = nil
    var reliable: Bool { ratio > 0 && warnings.isEmpty }
}

// A segmentation request returns one matte for everyone. For side-by-side
// subjects follow the last gap between shoulders as they touch. A single,
// persistent vertical edge can separate abutting regions even below that gap.
private struct BodyDivider {
    let lo, hi, middle: Int
    let seam: Int?
    var last: Int
    var joinedRows = 0

    init(_ a: FaceRegion, _ b: FaceRegion, image: Raster, lock: EditMask?, protected: EditMask?) {
        let first = a.origin.x + a.size.x/2, second = b.origin.x + b.size.x/2
        lo = max(1,Int(first + (second-first)*0.22),Int(ceil(a.origin.x+a.size.x)))
        hi = min(image.width-1,Int(second - (second-first)*0.22),Int(b.origin.x))
        middle = Int(((a.origin.x+a.size.x+b.origin.x)/2).rounded())
        last = middle
        // Reject isolated edges and repetitive stripes. Never use a locked
        // sample even for boundary estimation. Sampling is bounded per column.
        let strideY = max(1,image.height/160)
        var best = 0, runner = 0, column = middle
        if hi >= lo {
            for x in lo...hi {
                var n = 0
                for y in stride(from:0,to:image.height,by:strideY) {
                    let i = y*image.width+x
                    if (lock?.bytes[i] ?? 0) != 0 || (lock?.bytes[i-1] ?? 0) != 0 ||
                        (protected?.bytes[i] ?? 0) != 0 || (protected?.bytes[i-1] ?? 0) != 0 { continue }
                    let d = image.read(i) - image.read(i-1)
                    if max(d.max(),-d.min()) >= 7 { n += 1 }
                }
                if n > best { runner = best; best = n; column = x }
                else { runner = max(runner,n) }
            }
        }
        seam = best*strideY*5 >= image.height*3 && best*4 > runner*5 ? column : nil
    }

    mutating func split(_ row: UnsafePointer<UInt8>) -> Int {
        guard lo < hi else { return middle }
        // A background post must not cut through a shoulder while a clear
        // gap is visible elsewhere. Use the edge only if the gap supports
        // it or the two silhouettes have already merged.
        if let seam, row[seam] <= 16 { last = seam; return seam }
        let x = min(hi,max(lo,last))
        if row[x] <= 16 {
            // Keep the same cut across a wide band of empty background.
            return x
        }
        var l = x, r = x
        while l > lo && row[l] > 16 { l -= 1 }
        while r < hi && row[r] > 16 { r += 1 }
        if row[l] > 16 && row[r] > 16 {
            if let seam, abs(seam-last) < max(3,(hi-lo)/12) { last = seam }
            else { joinedRows += 1 }
        } else {
            let gap = row[l] > 16 || (row[r] <= 16 && r-x < x-l) ? r : l
            l = gap; r = gap
            while l > lo && row[l-1] <= 16 { l -= 1 }
            while r < hi && row[r+1] <= 16 { r += 1 }
            let center = (l+r+1)/2
            // The matte often gets a few pixels wider than the actual
            // subject where the two soft edges meet. Avoid a jagged switch.
            if let seam, abs(center-seam) < max(3,(hi-lo)/24) { last = seam }
            else { last = center }
        }
        return last
    }
}

private struct PersonSelection {
    // Reserve foreground for the kept person even against an oversized brush.
    // A low-confidence fringe cannot be used as background texture either.
    let excluded: EditMask
    let used: Bool
    let warnings: [String]
    static let kept: UInt8 = 255
    static let fringe: UInt8 = 2
    static let otherSide: UInt8 = 1
    static let missing = "未获取到完整的目标人物分割蒙版，可能残留头发、耳朵或肩部衣物。建议手动补选或仅保留第一步。"

    init(_ image: Raster, scene: PortraitScene, allowed: Set<String>, alpha: EditMask,
         lock: EditMask?, protected: EditMask?) throws {
        let w = image.width, h = image.height
        let reserve = try EditMask(image)
        let faces = scene.faces.sorted { $0.origin.x+$0.size.x/2 < $1.origin.x+$1.size.x/2 }
        let keep = faces.filter { !allowed.contains($0.key) }
        // A kept face remains off limits even where segmentation missed it.
        for f in keep {
            for y in f.ySpan {
                for x in f.xSpan where f.includes(XY(Float(x)+0.5,Float(y)+0.5)) {
                    reserve.bytes[y*w+x] = Self.kept
                }
            }
        }
        excluded = reserve
        guard let plane = scene.mask else {
            used = false; warnings = [Self.missing]; return
        }
        let matte = try EditMask(image)
        matte.person(plane,background:false,image:image)
        var targets = faces.map { allowed.contains($0.key) }
        var faceArea = 0.0
        var matched = 0
        for (i,f) in faces.enumerated() where targets[i] {
            var n = 0
            for y in f.ySpan {
                for x in f.xSpan where matte.bytes[y*w+x] > 16 && reserve.bytes[y*w+x] == 0 { n += 1 }
            }
            let area = Double(f.size.x*f.size.y)
            faceArea += area
            if Double(n) > area*0.25 { matched += 1 }
            else { targets[i] = false }
        }
        guard matched > 0 else {
            for i in 0..<(w*h) where matte.bytes[i] > 0 {
                reserve.bytes[i] = Self.kept
            }
            used = false; warnings = [Self.missing]; return
        }
        let pairs = zip(faces,faces.dropFirst())
        let aligned = pairs.allSatisfy { a,b in
            let dy = abs((a.origin.y+a.size.y/2)-(b.origin.y+b.size.y/2))
            return a.origin.x+a.size.x <= b.origin.x && dy < max(a.size.y,b.size.y)
        }
        var cuts = aligned ? pairs.map { BodyDivider($0,$1,image:image,lock:lock,protected:protected) } : []
        let centers = faces.map { $0.origin + $0.size*0.5 }
        var count = 0
        var split = [Int](repeating:0,count:cuts.count)
        for y in 0..<h {
            let row = matte.bytes + y*w
            for j in cuts.indices { split[j] = cuts[j].split(row) }
            var k = 0
            for x in 0..<w {
                let i = y*w+x, a = row[x]
                row[x] = 0
                if reserve.bytes[i] == Self.kept { continue }
                if aligned {
                    while k < split.count && x >= split[k] { k += 1 }
                } else {
                    // Overlapping or vertically stacked boxes need a spatial
                    // distance rather than a left/right cut. Ties favour safety.
                    let p = XY(Float(x)+0.5,Float(y)+0.5)
                    var best = Float.infinity
                    for j in faces.indices {
                        let d = p-centers[j]
                        let dx = max(0,abs(d.x)-0.25*faces[j].size.x)
                        let score = dx*dx + 0.22*d.y*d.y
                        if score < best || (score == best && !targets[j]) { best = score; k = j }
                    }
                }
                if !targets[k] {
                    reserve.bytes[i] = a > 0 ? Self.kept : Self.otherSide
                } else if a > 16 {
                    row[x] = 255
                    count += 1
                } else if a > 0 {
                    reserve.bytes[i] = Self.fringe
                }
            }
        }
        var notes = [String]()
        if matched != allowed.count || Double(count) < 1.15*faceArea { notes.append(Self.missing) }
        if (!aligned && !keep.isEmpty) ||
            cuts.indices.contains(where:{ targets[$0] != targets[$0+1] && cuts[$0].joinedRows > h/20 }) {
            notes.append("人物轮廓相连，肩部边界可能不准确。请检查保留人物并手动补选，或仅保留第一步。")
        }
        if count > 0 {
            // EditMask uses 1/2000 of the short edge per unit (44 ≈ 2.2%).
            let edge = min(w,h)
            try matte.refine(image,expand:max(44,(4000+edge-1)/edge),feather:0)
            for i in 0..<(w*h) where matte.bytes[i] > 0 {
                let b = reserve.bytes[i]
                if b != Self.otherSide && b != Self.kept { alpha.bytes[i] = 255 }
            }
        }
        used = count > 0
        warnings = notes
    }
}

// Raw moments of the complete boundary ring, before low-contrast grain
// rejection. A handful of smooth samples must not hide a patterned background.
private struct BackgroundRing {
    var sum = SIMD3<Double>.zero, squared = SIMD3<Double>.zero
    var count = 0, edges = 0, donors = 0

    mutating func add(_ rgb: RGB, contrast: Float) {
        let p = SIMD3<Double>(rgb)
        sum += p
        squared += p*p
        count += 1
        if contrast > 0.1 { edges += 1 }
    }

    func warning(area: Double, total: Int) -> String? {
        let n = Double(max(1,count))
        let mean = sum/n
        let variance = (squared/n - mean*mean).max()
        var causes = [String]()
        if area > Double(total)*0.42 { causes.append("消除区域过大") }
        if donors < 64 || n < max(16,area.squareRoot()*0.5) { causes.append("可用的背景像素过少") }
        if variance > 0.13*0.13 || Double(edges)/n > 0.08 { causes.append("背景纹理复杂或反差较高") }
        guard !causes.isEmpty else { return nil }
        return causes.joined(separator:"、")+"，本地修补可能产生模糊或涂抹痕迹。建议手动补选或仅保留第一步。"
    }
}

struct Repair {
    let target, protect: [Brush]
    let allowFaces: Set<String>
    let usePersonMask: Bool
    let opacity: Float
    let blend: LayerBlend

    init(target: Any?, protect: Any?, points: Any?, opacity: Float = 1, blend: LayerBlend = .normal,
         allowFaces: Any? = nil, usePersonMask: Any? = nil) throws {
        self.usePersonMask = try EditInput.flag(usePersonMask is NSNull ? nil : usePersonMask)
        self.target = try Brush.strokes(target)
        guard !self.target.isEmpty else { throw Failure("请先用红笔涂抹需要消除的目标区域。") }
        self.protect = try Brush.strokes(protect) + Brush.points(points)
        if let allowFaces, !(allowFaces is NSNull) {
            guard let labels = allowFaces as? [String], labels.count <= 16,
                  labels.allSatisfy(EditInput.label) else {
                throw Failure("允许消除的人物须为有效编号组成的字符串数组，最多 16 项。")
            }
            self.allowFaces = Set(labels)
        } else {
            self.allowFaces = []
        }
        self.opacity = opacity
        self.blend = blend
    }

    func apply(_ image: Raster, scene: PortraitScene, protected: EditMask?) throws -> RepairStatus {
        let alpha = try EditMask(image)
        alpha.paint(target)
        var lock = try EditMask.lock(image,protect)
        let selection = try usePersonMask ? PersonSelection(image,scene:scene,allowed:allowFaces,
            alpha:alpha,lock:lock,protected:protected) : nil
        let reserve = selection?.excluded
        let used = selection?.used ?? false
        var warnings = selection?.warnings ?? []
        let w = image.width, h = image.height
        var x0 = w, y0 = h, x1 = 0, y1 = 0
        var selected = 0, remaining = 0, hit = false
        // Keep weights at their native precision, including faint one-code
        // antialiasing. Protected samples cannot be used as texture donors.
        for y in 0..<h {
            for x in 0..<w {
                let i = y*w+x
                let a = Int(alpha.bytes[i])
                if a == 0 { continue }
                selected += a
                if (lock?.bytes[i] ?? 0)>0 || (protected?.bytes[i] ?? 0)>0 ||
                    reserve?.bytes[i] == PersonSelection.kept {
                    alpha.bytes[i] = 0
                    continue
                }
                let pos = XY(Float(x)+0.5,Float(y)+0.5)
                var person = (scene.mask?.value(x,y,w,h) ?? 0)>0
                for f in scene.faces where f.includes(pos) {
                    person = true
                    // Explicit locks already won above. Skip only this face's
                    // automatic lock, never another face sharing the pixel.
                    if allowFaces.contains(f.key) { continue }
                    let p = f.local(pos)
                    let raw = image.read(i)
                    let eyeLevel = max(f.eyeA.center.y,f.eyeB.center.y)+0.18
                    if f.protectedFeature(p) ||
                        (p.y<eyeLevel && raw.w>0 && image.strongLine(x,y,straight(raw))) {
                        if lock == nil { lock = try EditMask(image) }
                        lock?.bytes[i] = 255
                        alpha.bytes[i] = 0
                        break
                    }
                }
                if alpha.bytes[i]==0 { continue }
                hit = hit || person
                remaining += a
                x0 = min(x0,x)
                y0 = min(y0,y)
                x1 = max(x1,x)
                y1 = max(y1,y)
            }
        }
        guard remaining>0 else {
            return RepairStatus(ratio:0,hitsPerson:false,usedPersonMask:used,warnings:warnings)
        }
        if used && selected-remaining > selected/20 {
            warnings.append("保护区与选区重叠较多，受保护的部分将保留。请检查人物轮廓，手动补选或仅保留第一步。")
        }
        let span = max(x1-x0,y1-y0)
        let margin = used ? max(12,min(280,span/2,min(w,h)/4)) : max(6,min(160,span/3))
        let left = max(0,x0-margin), top = max(0,y0-margin)
        let right = min(w,x1+margin+1), bottom = min(h,y1+margin+1)
        // Keep the same relative grid pitch across preview and export. Integer
        // decimation is retained exactly for the legacy hand-drawn mode.
        let longest = max(right-left,bottom-top)
        let step = max(1,(longest+767)/768)
        let scale = used ? min(1,512.0/Double(longest)) : 1/Double(step)
        let cols = used ? max(1,Int((Double(right-left)*scale).rounded())) : (right-left+step-1)/step
        let rows = used ? max(1,Int((Double(bottom-top)*scale).rounded())) : (bottom-top+step-1)/step
        let dx = Float(cols)/Float(right-left), dy = Float(rows)/Float(bottom-top)
        var field = Harmonic(width:cols,height:rows)
        var texture = [RGB]()
        var background = BackgroundRing()
        func donor(_ i: Int) -> Bool {
            alpha.bytes[i] == 0 && (lock?.bytes[i] ?? 0)==0 && (protected?.bytes[i] ?? 0)==0 &&
                (reserve?.bytes[i] ?? 0) == 0
        }
        for y in top..<bottom {
            for x in left..<right {
                let i = y*w+x
                if !donor(i) { continue }
                let raw = image.read(i)
                if raw.w == 0 { continue }
                let j = used ? min(rows-1,Int((Float(y-top)+0.5)*dy))*cols + min(cols-1,Int((Float(x-left)+0.5)*dx))
                             : (y-top)/step*cols + (x-left)/step
                field.values[j] += raw
                if usePersonMask {
                    background.donors += 1
                    if (x>=2 && alpha.bytes[i-2]>0) || (x+2<w && alpha.bytes[i+2]>0) ||
                        (y>=2 && alpha.bytes[i-2*w]>0) || (y+2<h && alpha.bytes[i+2*w]>0) {
                        let p = straight(raw)
                        var contrast: Float = 0
                        for next in [x+1<w ? i+1 : i, y+1<h ? i+w : i] where donor(next) {
                            let q = image.read(next)
                            if q.w == 0 { continue }
                            let diff = p - straight(q)
                            contrast = max(contrast,diff.max(),-diff.min())
                        }
                        background.add(p,contrast:contrast)
                    }
                }
                // Sample only a two-pixel ring around the target. This avoids
                // importing unrelated texture from the top of a large rectangle.
                if texture.count < 4096 && x>=2 && x+2<w && y>=2 && y+2<h &&
                    (alpha.bytes[i-2]>0 || alpha.bytes[i+2]>0 || alpha.bytes[i-2*w]>0 || alpha.bytes[i+2*w]>0) &&
                    donor(i-1) && donor(i+1) && donor(i-w) && donor(i+w) {
                    let p = straight(raw)
                    let ring = image.sample(x-1,y,p)+image.sample(x+1,y,p)
                        + image.sample(x,y-1,p)+image.sample(x,y+1,p)
                    let grain = p - ring*0.25
                    if grain.max()<0.053 && grain.min() > -0.053 { texture.append(grain) }
                }
            }
        }
        if usePersonMask, let warning = background.warning(area:Double(remaining)/255,total:w*h) {
            warnings.append(warning)
        }
        guard field.values.contains(where: { $0.w>0 }) else {
            if usePersonMask {
                return RepairStatus(ratio:0,hitsPerson:hit,usedPersonMask:used,warnings:warnings,
                                    reason:"周围没有可用于填补的纯背景，已阻止执行。请缩小选区或仅保留第一步。")
            }
            throw Failure("目标周围没有足够的可用像素，请缩小涂抹范围。")
        }
        field.solve(iterations: used && span >= 96 ? 28 : 12)
        let solution = field, samples = texture
        let xs = x0...x1, ys = y0..<(y1+1)
        image.rows { stripe in
            for y in stripe.clamped(to:ys) {
                for x in xs {
                    let i = y*w+x
                    if alpha.bytes[i]==0 { continue }
                    let original = image.read(i)
                    if original.w == 0 { continue }
                    let u = (used ? (Float(x-left)+0.5)*dx : (Float(x-left)+0.5)/Float(step))-0.5
                    let v = (used ? (Float(y-top)+0.5)*dy : (Float(y-top)+0.5)/Float(step))-0.5
                    var fill = solution.at(u,v)
                    if !samples.isEmpty {
                        var hash = UInt32(i) &* 0x9e3779b9
                        hash ^= hash >> 16
                        fill += samples[Int(hash)%samples.count]*0.56
                    }
                    let amount = Float(alpha.bytes[i])*opacity/255
                    if used && amount == 1 && blend == .normal {
                        // Full replacement must be independent of the erased
                        // source even at a half-code rounding boundary.
                        image.write(i,clamp(fill),original.w)
                        continue
                    }
                    let rgb = straight(original)
                    image.write(i,rgb+(blend.color(rgb,clamp(fill))-rgb)*amount,original.w)
                }
            }
        }
        return RepairStatus(ratio:Double(remaining)/Double(selected),hitsPerson:hit,
                            usedPersonMask:used,warnings:warnings)
    }
}

// Multiresolution harmonic extension, with known samples fixed at every
// resolution. The grid is bounded independently of the full-resolution matte.
private struct Harmonic {
    let width, height: Int
    var values: [RGBA]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        values = Array(repeating:.zero,count:width*height)
    }

    mutating func solve(iterations: Int) {
        solve(iterations:iterations,check:{})
    }

    mutating func solve(iterations: Int, check: () throws -> Void) rethrows {
        try check()
        var holes = [Int]()
        for i in values.indices {
            if i%16384 == 0 { try check() }
            if values[i].w == 0 { holes.append(i) }
            else { values[i] /= values[i].w }
        }
        if holes.isEmpty { return }
        var coarse = Harmonic(width:(width+1)/2,height:(height+1)/2)
        for y in 0..<height {
            if y%32 == 0 { try check() }
            for x in 0..<width { coarse.values[(y/2)*coarse.width+x/2] += values[y*width+x] }
        }
        try coarse.solve(iterations:iterations,check:check)
        for (j,i) in holes.enumerated() {
            if j%16384 == 0 { try check() }
            let p = coarse.at(Float(i%width)*0.5-0.25,Float(i/width)*0.5-0.25)
            values[i] = RGBA(p.x,p.y,p.z,1)
        }
        for _ in 0..<iterations {
            try check()
            for (j,i) in holes.enumerated() {
                if j%16384 == 0 { try check() }
                let x = i%width
                let a = values[x==0 ? i : i-1]+values[x+1==width ? i : i+1]
                let b = values[i<width ? i : i-width]+values[i+width>=values.count ? i : i+width]
                values[i] = (a+b)*0.25
            }
        }
    }

    func at(_ u: Float, _ v: Float) -> RGB {
        let x = min(Float(width-1),max(0,u)), y = min(Float(height-1),max(0,v))
        let a = Int(x), b = Int(y), c = min(a+1,width-1), d = min(b+1,height-1)
        let i = b*width, j = d*width
        let t = x-Float(a)
        let top = values[i+a]+(values[i+c]-values[i+a])*t
        let bottom = values[j+a]+(values[j+c]-values[j+a])*t
        let p = top+(bottom-top)*(y-Float(b))
        return RGB(p.x,p.y,p.z)
    }
}


extension PortraitStage {
    var localFreeze: [Brush] { freeze }
    var deforms: Bool { !strokes.isEmpty || people.contains { $0.enabled && $0.reshape } }
}

extension Repair {
    static func local(
        _ source: LocalPixels, write: Data, forbidden: Data, bounds: CGRect, check: LocalCheck,
        trace: ((Int, RGBA) -> Void)? = nil
    ) throws -> (Int, Int) -> RGB {
        let w = source.width
        let h = source.height
        let margin = max(6, min(160, (Int(max(bounds.width, bounds.height)) - 1) / 3))
        let l = max(0, Int(bounds.minX) - margin)
        let r = min(w, Int(bounds.maxX) + margin)
        let t = max(0, Int(bounds.minY) - margin)
        let b = min(h, Int(bounds.maxY) + margin)
        let stride = max(1, (max(r - l, b - t) + 767) / 768)
        let cols = (r - l + stride - 1) / stride
        var grid = Harmonic(width: cols, height: (b - t + stride - 1) / stride)
        var samples = [(Int, Int, RGB)]()
        var jumps = [(Double, Double, RGB, RGB)]()
        var offsets = [[(Int, Int)]](repeating: [], count: 3)
        var plane = [(Double, Double, Double)?](repeating: nil, count: 3)
        var edge: (Double, Double, RGB, RGB)?
        let width = Int(bounds.width)
        let height = Int(bounds.height)
        let x0 = Int(bounds.minX)
        let y0 = Int(bounds.minY)
        // Store only the occupied span of each row, with O(1) random access for blending.
        var rows = [(start: Int, end: Int, base: Int)](repeating: (width + x0, x0, 0), count: height)
        var grains = [RGB]()
        var output = [SIMD4<UInt8>]()
        var fallback = false
        try check()
        try source.rgba.withUnsafeBytes { raw in
            try forbidden.withUnsafeBytes { mask in
                try write.withUnsafeBytes { edit in
                    let p = raw.bindMemory(to: UInt8.self)
                    let d = mask.bindMemory(to: UInt8.self)
                    let e = edit.bindMemory(to: UInt8.self)
                    @inline(__always) func donor(_ i: Int) -> RGB? {
                        guard d[i] == 0, e[i] == 0, p[4 * i + 3] == 255 else { return nil }
                        let q = RGB(Float(p[4 * i]), Float(p[4 * i + 1]), Float(p[4 * i + 2]))
                        trace?(i, RGBA(q.x, q.y, q.z, 255) / 255)
                        return q
                    }
                    func read(_ x: Int, _ y: Int) -> RGB? {
                        guard x >= l, x < r, y >= t, y < b else { return nil }
                        return donor(y * w + x)
                    }
                    // Reservoir sampling bounds the fit and period search independently of image size.
                    var seed: UInt32 = 7103
                    var count = 0
                    for y in t..<b {
                        if y % 8 == 0 { try check() }
                        var prev: RGB?
                        for x in l..<r {
                            if x % 8192 == 0 { try check() }
                            let i = y * w + x
                            if e[i] != 0 {
                                rows[y - y0].start = min(rows[y - y0].start, x)
                                rows[y - y0].end = x + 1
                            }
                            guard let q = read(x, y) else {
                                prev = nil
                                continue
                            }
                            grid.values[(y - t) / stride * cols + (x - l) / stride] += RGBA(q.x, q.y, q.z, 255) / 255
                            if grains.count < 4096, x >= 2, x + 2 < w, y >= 2, y + 2 < h,
                                e[i - 2] > 0 || e[i + 2] > 0 || e[i - 2 * w] > 0 || e[i + 2 * w] > 0,
                                let a = donor(i - 1), let z = donor(i + 1), let u = donor(i - w), let v = donor(i + w)
                            {
                                let g = q / 255 - (a / 255 + z / 255 + u / 255 + v / 255) * 0.25
                                if g.max() < 0.053 && g.min() > -0.053 { grains.append(g) }
                            }
                            if let a = prev, jumps.count < 4096, max((q - a).max(), (a - q).max()) > 40 {
                                jumps.append((Double(x), Double(y), a, q))
                            }
                            prev = q
                            count += 1
                            if count <= 2048 {
                                samples.append((x, y, q))
                            } else {
                                seed = seed &* 1_664_525 &+ 1_013_904_223
                                let j = Int((UInt64(seed) * UInt64(count)) >> 32)
                                if j < 2048 { samples[j] = (x, y, q) }
                            }
                        }
                    }
                    guard count > 0 else { throw LocalRaster.noContext }
                    // Continue a single straight transition only if both sides agree with the samples.
                    if jumps.count >= 12 && jumps.count < 4096 {
                        let n = Double(jumps.count)
                        let mx = jumps.reduce(0) { $0 + $1.0 } / n
                        let my = jumps.reduce(0) { $0 + $1.1 } / n
                        var yy = 0.0
                        var xy = 0.0
                        for (x, y, _, _) in jumps {
                            yy += (y - my) * (y - my)
                            xy += (x - mx) * (y - my)
                        }
                        if yy > 0 {
                            let m = xy / yy
                            let k = mx - m * my
                            let a = jumps[0].2
                            let z = jumps[0].3
                            if jumps.allSatisfy({ abs($0.0 - m * $0.1 - k) < 0.65 })
                                && samples.allSatisfy({ x, y, q in
                                    let delta = q - (Double(x) + 0.5 >= m * Double(y) + k ? z : a)
                                    return max(delta.max(), (-delta).max()) < 3
                                })
                            {
                                edge = (m, k, a, z)
                            }
                        }
                    }
                    let n = Double(samples.count)
                    let mx = Double(samples.reduce(0) { $0 + $1.0 }) / n
                    let my = Double(samples.reduce(0) { $0 + $1.1 }) / n
                    // A smooth plane takes precedence over short accidental repeats.
                    for c in 0..<3 where edge == nil {
                        let mz = samples.reduce(0) { $0 + Double($1.2[c]) } / n
                        var xx = 0.0
                        var xy = 0.0
                        var yy = 0.0
                        var xz = 0.0
                        var yz = 0.0
                        for (x, y, q) in samples {
                            let u = Double(x) - mx
                            let v = Double(y) - my
                            let z = Double(q[c]) - mz
                            xx += u * u
                            xy += u * v
                            yy += v * v
                            xz += u * z
                            yz += v * z
                        }
                        let det = xx * yy - xy * xy
                        if det > 0 && n >= 24 {
                            let a = (xz * yy - yz * xy) / det
                            let beta = (yz * xx - xz * xy) / det
                            let k = mz - a * mx - beta * my
                            if samples.allSatisfy({ x, y, q in
                                abs(Double(q[c]) - a * Double(x) - beta * Double(y) - k) < 1.6
                            }) {
                                plane[c] = (a, beta, k)
                                continue
                            }
                        }
                        // A slowly varying photo also matches its immediate neighbour.
                        // Require exact repetition or a lower error than that one-pixel baseline.
                        for axis in 0...1 {
                            var adjacent: Float = 0
                            for dist in 1..<(1 + min(128, (axis == 0 ? r - l : b - t) / 2)) {
                                if dist % 8 == 1 { try check() }
                                let dx = axis == 0 ? dist : 0
                                let dy = axis == 1 ? dist : 0
                                var hits = 0
                                var loss: Float = 0
                                for (x, y, q) in samples {
                                    if let other = read(x + dx, y + dy) {
                                        hits += 1
                                        loss += abs(other[c] - q[c])
                                        if loss > Float(samples.count) * 0.25 { break }
                                    }
                                }
                                if dist == 1 && hits > 0 { adjacent = loss / Float(hits) }
                                if hits >= max(32, samples.count / 5), loss <= Float(hits) * 0.25,
                                    loss == 0 || (dist > 1 && loss < Float(hits) * adjacent)
                                {
                                    offsets[c].append((dx, dy))
                                    break
                                }
                            }
                        }
                    }
                    if edge == nil && plane.allSatisfy({ $0 == nil }) && offsets.allSatisfy({ $0.isEmpty }) {
                        try grid.solve(iterations: 12, check: check)
                        fallback = true
                        return
                    }
                    var size = 0
                    for j in rows.indices {
                        rows[j].base = size
                        size += max(0, rows[j].end - rows[j].start)
                    }
                    try LocalRaster.budget(w * h * 22 + 128 * 1024 * 1024 + size * 4 + height * 24)
                    output = [SIMD4<UInt8>](repeating: .zero, count: size)
                    var solved = false
                    for y in y0..<(y0 + height) {
                        try check()
                        let row = rows[y - y0]
                        guard row.start < row.end else { continue }
                        for x in row.start..<row.end {
                            if x % 512 == 0 { try check() }
                            guard e[y * w + x] != 0 else { continue }
                            var color = RGB.zero
                            if let (m, k, a, z) = edge {
                                color = Double(x) + 0.5 >= m * Double(y) + k ? z : a
                            } else {
                                for c in 0..<3 {
                                    if let (a, beta, k) = plane[c] {
                                        color[c] = Float(a * Double(x) + beta * Double(y) + k)
                                        continue
                                    }
                                    var found = false
                                    search: for (dx, dy) in offsets[c] {
                                        for j in 1...min(128, max(r - l, b - t) / max(dx, dy)) {
                                            if let q = read(x - dx * j, y - dy * j) ?? read(x + dx * j, y + dy * j) {
                                                color[c] = q[c]
                                                found = true
                                                break search
                                            }
                                        }
                                    }
                                    if !found {
                                        if !solved {
                                            try grid.solve(iterations: 12, check: check)
                                            solved = true
                                        }
                                        color[c] =
                                            grid.at(
                                                (Float(x - l) + 0.5) / Float(stride) - 0.5,
                                                (Float(y - t) + 0.5) / Float(stride) - 0.5)[c] * 255
                                    }
                                }
                            }
                            var value = SIMD4<UInt8>.zero
                            for c in 0..<3 { value[c] = UInt8(clamping: Int(color[c].rounded(.toNearestOrEven))) }
                            output[row.base + x - row.start] = value
                        }
                    }
                }
            }
        }
        if fallback {
            // Keep the original float precision through alpha and feather blending.
            return { x, y in
                let u = (Float(x - l) + 0.5) / Float(stride) - 0.5
                let v = (Float(y - t) + 0.5) / Float(stride) - 0.5
                var fill = grid.at(u, v)
                if !grains.isEmpty {
                    var hash = UInt32(y * w + x) &* 0x9e37_79b9
                    hash ^= hash >> 16
                    fill += grains[Int(hash) % grains.count] * 0.56
                }
                return clamp(fill)
            }
        }
        return { x, y in
            let row = rows[y - y0]
            let q = output[row.base + x - row.start]
            return RGB(Float(q.x), Float(q.y), Float(q.z)) / 255
        }
    }
}
