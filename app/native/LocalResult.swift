import Foundation
import CryptoKit

struct LocalPixels {
    let width: Int
    let height: Int
    let rgba: Data
}
struct LocalBase {
    let pixels: LocalPixels
    let originDigest: String
    let protection: Data   // W*H, nonzero is locked. Empty only for upscale.
}
struct LocalOutput {
    let pixels: LocalPixels
    let mask: Data         // W*H binary eligible area, empty for upscale
    let selected: Int
    let warnings: [String]
}
struct LocalProduct {
    let reference: Object
    let files: [String: Data] // canonical raster bytes keyed by digest
    let label: String
}
typealias LocalCheck = () throws -> Void
typealias LocalPredict = (Data) throws -> Data
typealias LocalResolve = (String, Object) throws -> LocalPixels

struct LocalFrame {
    let base: LocalBase
    let automatic: Data
    let locked: Data
    let persistent: Data
    let boxes: [[Int]]
    let targets: [String:Data]
    var keepRules:[String] = []
}
struct LocalStepResult {
    let output: LocalOutput
    let details: Object
    let texture: Object?
}
struct LocalStepFailure: Error {
    let code: String
    let details: Object
}

enum LocalResult {
    static let bad = AIError("ASSET_INVALID","结果资产损坏。")
    static func integer(_ value: Any?, _ range: ClosedRange<Int>) -> Int? {
        guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              !(n is NSDecimalNumber), let i = Int(exactly:n.doubleValue), range.contains(i) else { return nil }
        return i
    }
    static func validSize(_ w: Int, _ h: Int) -> Bool {
        (1...65500).contains(w) && (1...65500).contains(h) && w*h <= 80_000_000
    }
    static func sha(_ bytes: Data) -> String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }
    private static func digest(_ value: Any?) throws -> String {
        guard let s = value as? String, s.utf8.count == 64,
              s.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { throw bad }
        return s
    }
    static func rect(_ raw: Any?, width: Int, height: Int, maxEdge: Int = 65500) throws -> [Int] {
        guard let a = raw as? [Any], a.count == 4,
              let x = integer(a[0],0...65500), let y = integer(a[1],0...65500),
              let w = integer(a[2],1...maxEdge), let h = integer(a[3],1...maxEdge),
              x+w <= width, y+h <= height else { throw bad }
        return [x,y,w,h]
    }
    static let adjustments:Set<String> = ["global-color","adjust-face","portrait-skin","portrait-reshape"]

    // A reference records only bounded facts, never a command or a replayable model invocation.
    static func summary(_ step:Object) throws -> Object {
        guard let task = step["task"] as? String else { throw bad }
        if task == "adjust" {
            guard let kind = step["kind"] as? String, adjustments.contains(kind) else { throw bad }
            return ["task":task,"kind":kind]
        }
        guard let params = step["params"] as? Object, let mode = params["mode"] as? String,
              let strength = integer(params["strength"],1...100), step["engine"] as? String == "classic",
              step["modelId"] == nil, step["modelVersion"] == nil else { throw bad }
        let algorithm:String
        switch (task,mode) {
        case ("denoise","balanced"),("denoise","luma"),("denoise","chroma"): algorithm = "denoise-v1"
        case ("restore","scratch"),("restore","deblur"): algorithm = mode + "-v1"
        default: throw bad
        }
        return ["task":task,"mode":mode,"strength":strength,"engine":"classic","algorithm":algorithm]
    }

    private static func checkSteps(_ value:Any?) throws {
        guard let steps = value as? [Object], (1...12).contains(steps.count) else { throw bad }
        for item in steps {
            var step = item
            step["params"] = item
            let expected = try summary(step)
            guard Set(item.keys) == Set(expected.keys),
                  item["algorithm"] as? String == expected["algorithm"] as? String else { throw bad }
        }
    }

    static func validate(_ r: Object) throws -> [String:Object] {
        var keys:Set<String> = ["version","kind","originDigest","baseDigest","baseWidth","baseHeight","width","height","resultDigest"]
        guard let version = integer(r["version"],1...2), let kind = r["kind"] as? String,
              let bw = integer(r["baseWidth"],1...65500), let bh = integer(r["baseHeight"],1...65500),
              let w = integer(r["width"],1...65500), let h = integer(r["height"],1...65500),
              validSize(bw,bh), validSize(w,h) else { throw bad }
        _ = try digest(r["originDigest"])
        let base = try digest(r["baseDigest"]), result = try digest(r["resultDigest"])
        var files: [String:Object] = [:]
        func add(_ key: String, _ x: Int, _ y: Int, _ c: Int) throws {
            keys.insert(key)
            let id = try digest(r[key])
            let info: Object = ["width":x,"height":y,"channels":c,"bytes":32+x*y*c]
            if let old = files[id], !NSDictionary(dictionary:old).isEqual(to:info) { throw bad }
            files[id] = info
        }
        if version == 2, r["lockAsset"] != nil { try add("lockAsset",w,h,1) }
        switch (version,kind) {
        case (2,"enhance"):
            guard bw == w, bh == h, r["frameAsset"] as? String == result, base != result else { throw bad }
            keys.insert("steps")
            try checkSteps(r["steps"])
            try add("frameAsset",w,h,4)
        case (1,"patch"),(2,"patch"),(1,"upscale"):
            keys.formUnion(["engine","algorithm"])
            guard let engine = r["engine"] as? String, ["classic","model"].contains(engine) else { throw bad }
            let model = engine == "model"
            if model {
                keys.insert("modelVersion")
                guard r["modelVersion"] as? String == "1.0.0" else { throw bad }
            }
            if kind == "patch" {
                guard r["algorithm"] as? String == (model ? "migan-512-fp16" : "repair-v1"),
                      bw == w, bh == h, r["baseAsset"] as? String == base else { throw bad }
                if version == 2 {
                    keys.insert("adapter")
                    guard model, r["adapter"] as? String == "periodic-v1", base != result else { throw bad }
                }
                keys.insert("rect")
                let box = try rect(r["rect"],width:w,height:h)
                try add("baseAsset",w,h,4)
                try add("maskAsset",box[2],box[3],1)
                try add("patchAsset",box[2],box[3],4)
            } else {
                keys.insert("scale")
                guard r["algorithm"] as? String == (model ? "espcn-3x-fp16" : "lanczos3-v1"),
                      let s = integer(r["scale"],2...4), !model || s == 3, bw*s == w, bh*s == h,
                      r["frameAsset"] as? String == result else { throw bad }
                try add("frameAsset",w,h,4)
            }
        default: throw bad
        }
        guard Set(r.keys) == keys else { throw bad }
        return files
    }

    static func algorithm(_ r:Object) throws -> String {
        if let steps = r["steps"] as? [Object], let first = steps.first {
            return steps.count > 1 ? "plan-v1" : (first["algorithm"] as? String ?? "adjust-v1")
        }
        guard let value = r["algorithm"] as? String else { throw bad }
        return value
    }
    static func label(_ reference: Object) throws -> String {
        _ = try validate(reference)
        switch try algorithm(reference) {
        case "repair-v1": return "经典算法：基础消除 Repair"
        case "migan-512-fp16": return "本地模型：MI-GAN-512 FP16" + (reference["adapter"] == nil ? "" : " + 周期校正")
        case "espcn-3x-fp16": return "本地模型：ESPCN 3× FP16"
        case "lanczos3-v1":
            guard let scale = integer(reference["scale"],2...4) else { throw bad }
            return "经典算法：经典插值 Lanczos \(scale)×"
        case "denoise-v1": return "经典算法：纹理保留降噪"
        case "deblur-v1": return "经典算法：轻度去模糊"
        case "scratch-v1": return "经典算法：划痕与污点修复"
        case "plan-v1","adjust-v1":
            guard let steps = reference["steps"] as? [Object], let first = steps.first else { throw bad }
            if steps.count > 1 { return "组合处理（\(steps.count) 步）" }
            return (first["kind"] as? String)?.hasPrefix("portrait-") == true ? "内置人像调整" : "内置调色"
        default: throw bad
        }
    }

    private static func header(_ w: Int, _ h: Int, _ c: Int) -> Data {
        var bytes = Data("YJ-raster-1".utf8)
        bytes.append(contentsOf:[UInt8(c),c == 4 ? 1 : 0,0,0,0])
        for value in [UInt32(w),UInt32(h)] {
            withUnsafeBytes(of:value.bigEndian) { bytes.append(contentsOf:$0) }
        }
        withUnsafeBytes(of:UInt64(w*h*c).bigEndian) { bytes.append(contentsOf:$0) }
        return bytes
    }
    private static func checkBody(_ bytes: Data, _ w: Int, _ h: Int, _ c: Int) throws {
        guard validSize(w,h), bytes.count == w*h*c else { throw bad }
        try bytes.withUnsafeBytes { (a:UnsafeRawBufferPointer) in
            if c == 1 {
                guard a.allSatisfy({ $0 == 0 || $0 == 255 }) else { throw bad }
            } else {
                for i in stride(from:0,to:a.count,by:4) {
                    let alpha = a[i+3]
                    guard a[i] <= alpha, a[i+1] <= alpha, a[i+2] <= alpha else { throw bad }
                }
            }
        }
    }
    static func pixelDigest(_ p: LocalPixels) throws -> String {
        try checkBody(p.rgba,p.width,p.height,4)
        var hash = SHA256()
        hash.update(data:header(p.width,p.height,4))
        hash.update(data:p.rgba)
        return hash.finalize().map { String(format:"%02x",$0) }.joined()
    }

    // One pass over both full planes. No unlocked output byte outside E can enter a patch.
    private static func bounds(_ mask: Data, _ w: Int, _ h: Int) throws -> (box:[Int], count:Int) {
        try checkBody(mask,w,h,1)
        var l = w, r = -1, t = h, b = -1, count = 0
        for (i,v) in mask.enumerated() where v == 255 {
            let x = i%w, y = i/w
            l = min(l,x); r = max(r,x); t = min(t,y); b = max(b,y); count += 1
        }
        guard count > 0 else { throw bad }
        return ([l,t,r-l+1,b-t+1],count)
    }
    static func make(base: LocalBase, output: LocalOutput, request: Object) throws -> LocalProduct {
        let p = base.pixels, q = output.pixels, w = p.width, h = p.height
        guard let task = request["task"] as? String, task == "remove" || task == "upscale",
              let params = request["params"] as? Object, let engine = request["engine"] as? String,
              engine == "classic" || engine == "model" else { throw bad }
        let fields = request.filter { !LocalSchema.base.contains($0.key) }
        guard (try? LocalSchema.pixel(fields)) != nil else { throw bad }
        let patch = task == "remove", model = engine == "model"
        let algorithm = patch ? (model ? "migan-512-fp16" : "repair-v1") : (model ? "espcn-3x-fp16" : "lanczos3-v1")
        guard model ? (request["modelId"] as? String == algorithm && request["modelVersion"] as? String == "1.0.0")
                    : (request["modelId"] == nil && request["modelVersion"] == nil) else { throw bad }
        let bd = try pixelDigest(p), rd = try pixelDigest(q)
        var r: Object = ["version":1,"kind":patch ? "patch" : "upscale","engine":engine,"algorithm":algorithm,
                         "originDigest":base.originDigest,"baseDigest":bd,"resultDigest":rd,
                         "baseWidth":w,"baseHeight":h,"width":q.width,"height":q.height]
        if model { r["modelVersion"] = "1.0.0" }
        var files: [String:Data] = [:]
        func store(_ name: String, _ width: Int, _ height: Int, _ c: Int, _ body: Data) {
            var bytes = header(width,height,c)
            bytes.append(body)
            let key = sha(bytes)
            r[name] = key
            files[key] = bytes
        }
        if patch {
            guard w == q.width, h == q.height else { throw bad }
            try checkBody(base.protection,w,h,1)
            guard Set(params.keys) == ["selection","protection","featherPx"] else { throw bad }
            var fields = params
            fields["task"] = "generativeRemove"
            fields["outsideProtection"] = false
            let draft = try AIGenCodec.validateMask(fields)
            var selection = try AIGenImage.Mask(w,h), protection = try AIGenImage.Mask(w,h)
            try selection.paint(draft.selection)
            try protection.paint(draft.protection)
            guard selection.bytes.count == w*h, protection.bytes.count == w*h,
                  selection.bytes.reduce(0,{ $0 + ($1 == 0 ? 0 : 1) }) == output.selected else { throw bad }
            let (box,n) = try bounds(output.mask,w,h)
            guard (n...w*h).contains(output.selected) else { throw bad }
            let x = box[0], y = box[1], a = box[2], b = box[3]
            var mask = try AIGenImage.surface(a*b), colors = try AIGenImage.surface(a*b*4)
            try p.rgba.withUnsafeBytes { (src:UnsafeRawBufferPointer) in
                try q.rgba.withUnsafeBytes { (dst:UnsafeRawBufferPointer) in
                    try colors.withUnsafeMutableBytes { (rgb:UnsafeMutableRawBufferPointer) in
                        for i in 0..<w*h {
                            let j = 4*i
                            guard src[j+3] == dst[j+3] else { throw bad }
                            let editable = selection.bytes[i] != 0 && protection.bytes[i] == 0 &&
                                base.protection[base.protection.startIndex+i] == 0 && src[j+3] != 0
                            guard (output.mask[output.mask.startIndex+i] == 255) == editable else { throw bad }
                            if !editable {
                                guard src[j] == dst[j], src[j+1] == dst[j+1], src[j+2] == dst[j+2] else { throw bad }
                                continue
                            }
                            guard src[j+3] > 0, base.protection[base.protection.startIndex+i] == 0 else { throw bad }
                            let k = (i/w-y)*a + i%w-x
                            mask[k] = 255
                            for ch in 0..<4 { rgb[4*k+ch] = dst[j+ch] }
                        }
                    }
                }
            }
            r["rect"] = box
            store("baseAsset",w,h,4,p.rgba)
            store("maskAsset",a,b,1,mask)
            store("patchAsset",a,b,4,colors)
        } else {
            guard Set(params.keys) == ["scale"], output.mask.isEmpty, output.selected == 0, base.protection.isEmpty,
                  let s = integer(params["scale"],2...4), q.width == w*s, q.height == h*s else { throw bad }
            r["scale"] = s
            store("frameAsset",q.width,q.height,4,q.rgba)
        }
        return LocalProduct(reference:r,files:files,label:try label(r))
    }

    static func replay(_ r: Object, read: (String) throws -> Data) throws -> LocalPixels {
        let meta = try validate(r)
        func load(_ key: String) throws -> Data {
            guard let id = r[key] as? String, let info = meta[id],
                  let w = info["width"] as? Int, let h = info["height"] as? Int,
                  let c = info["channels"] as? Int, let count = info["bytes"] as? Int else { throw bad }
            let file = try read(id)
            guard file.count == count, file.starts(with:header(w,h,c)), sha(file) == id else { throw bad }
            let bytes = Data(file.dropFirst(32))
            try checkBody(bytes,w,h,c)
            return bytes
        }
        let w = integer(r["width"],1...65500)!, h = integer(r["height"],1...65500)!
        let lock = try r["lockAsset"] == nil ? Data() : load("lockAsset")
        if r["lockAsset"] != nil && !lock.contains(255) { throw bad }
        if r["kind"] as? String == "upscale" || r["kind"] as? String == "enhance" {
            return LocalPixels(width:w,height:h,rgba:try load("frameAsset"))
        }
        let box = try rect(r["rect"],width:w,height:h), a = box[2], b = box[3]
        let mask = try load("maskAsset"), colors = try load("patchAsset")
        guard try bounds(mask,a,b).box == [0,0,a,b] else { throw bad }
        var pixels = try load("baseAsset")
        try pixels.withUnsafeMutableBytes { (buf:UnsafeMutableRawBufferPointer) in
            for i in 0..<a*b {
                let j = i*4, k = ((box[1]+i/a)*w+box[0]+i%a)*4
                if mask[i] == 0 {
                    guard colors[j] == 0, colors[j+1] == 0, colors[j+2] == 0, colors[j+3] == 0 else { throw bad }
                } else {
                    guard (lock.isEmpty || lock[k/4] == 0), buf[k+3] != 0, buf[k+3] == colors[j+3] else { throw bad }
                    for c in 0..<4 { buf[k+c] = colors[j+c] }
                }
            }
        }
        let result = LocalPixels(width:w,height:h,rgba:pixels)
        guard try pixelDigest(result) == r["resultDigest"] as? String else { throw bad }
        return result
    }
}

extension LocalResult {
    static func boolean(_ raw:Any?) -> Bool? {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { return nil }
        return n.boolValue
    }

    static func corrected(_ step:Object,_ value:Object?) throws -> Bool {
        guard (step["params"] as? Object)?["textureMode"] as? String == "periodic" else {
            guard value == nil else { throw bad }
            return false
        }
        guard step["task"] as? String == "remove",step["modelId"] as? String == "migan-512-fp16",
              step["modelVersion"] as? String == "1.0.0",step["engine"] as? String == "model",
              let value,let applied = boolean(value["applied"]) else { throw bad }
        if applied {
            guard Set(value.keys) == ["applied","periodX","periodY","support"],
                  integer(value["periodX"],4...32) != nil,integer(value["periodY"],4...32) != nil,
                  integer(value["support"],16...80_000_000) != nil else { throw bad }
        } else {
            guard Set(value.keys) == ["applied","skipReason"],let reason = value["skipReason"] as? String,
                  ["insufficientSupport","notPeriodic","poorFit"].contains(reason) else { throw bad }
        }
        return applied
    }

    static func makeV2(frame:LocalFrame,final:LocalStepResult,plan:Object) throws -> LocalProduct {
        let base = frame.base, p = base.pixels, q = final.output.pixels, w = p.width,h = p.height
        guard validSize(w,h), w == q.width,h == q.height,
              Set(plan.keys) == ["version","steps","keepRules"],integer(plan["version"],1...1) == 1,
              plan["keepRules"] as? [String] == frame.keepRules,
              let steps = plan["steps"] as? [Object],(1...12).contains(steps.count),let step = steps.last
        else { throw bad }
        if step["task"] as? String == "remove" {
            guard steps.count == 1, frame.keepRules.isEmpty, (try? LocalSchema.pixel(step)) != nil else { throw bad }
        } else {
            guard (try? LocalSchema.validated(plan)) != nil else { throw bad }
        }
        let bd = try pixelDigest(p), rd = try pixelDigest(q)
        guard bd != rd else { throw AIError("NO_CONTEXT","没有可见变化。") }
        try checkBody(frame.persistent,w,h,1)
        try checkBody(base.protection,w,h,1)
        try checkBody(final.output.mask,w,h,1)
        guard final.output.mask.contains(255),let manual = frame.targets["manual"] else { throw bad }
        try checkBody(manual,w,h,1)
        try p.rgba.withUnsafeBytes { (a:UnsafeRawBufferPointer) in
            try q.rgba.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                try base.protection.withUnsafeBytes { (hard:UnsafeRawBufferPointer) in
                    try frame.persistent.withUnsafeBytes { (lock:UnsafeRawBufferPointer) in
                        for i in 0..<w*h {
                            let j = i*4
                            guard a[j+3] == b[j+3],lock[i] <= hard[i] else { throw bad }
                            if steps.count == 1 && final.output.mask[final.output.mask.startIndex+i] == 0 {
                                guard a[j] == b[j],a[j+1] == b[j+1],a[j+2] == b[j+2] else { throw bad }
                            }
                            if hard[i] != 0 || manual[manual.startIndex+i] != 0 || (a[j+3] != 255 && step["task"] as? String != "remove") {
                                guard a[j] == b[j],a[j+1] == b[j+1],a[j+2] == b[j+2],
                                      final.output.mask[final.output.mask.startIndex+i] == 0 else { throw bad }
                            }
                        }
                    }
                }
            }
        }
        var reference:Object, files:[String:Data]
        if try corrected(step,final.texture) {
            guard steps.count == 1, var params = step["params"] as? Object else { throw bad }
            params.removeValue(forKey:"textureMode")
            var request = step
            request["params"] = params
            let patch = try make(base:base,output:final.output,request:request)
            reference = patch.reference
            reference["version"] = 2
            reference["adapter"] = "periodic-v1"
            files = patch.files
        } else {
            let facts = try steps.map(summary)
            reference = ["version":2,"kind":"enhance","originDigest":base.originDigest,"baseDigest":bd,
                         "resultDigest":rd,"baseWidth":w,"baseHeight":h,"width":w,"height":h,"frameAsset":rd,"steps":facts]
            var bytes = header(w,h,4)
            bytes.append(q.rgba)
            files = [rd:bytes]
        }
        if frame.persistent.contains(255) {
            var bytes = header(w,h,1)
            bytes.append(frame.persistent)
            let id = sha(bytes)
            reference["lockAsset"] = id
            files[id] = bytes
        }
        return LocalProduct(reference:reference,files:files,label:try label(reference))
    }
}


enum LocalSchema {
    static let base = Set(["photoId","baseIdx","projectEpoch","revision","requestId","v","pro"])
    static let keep = ["reshape","background","otherPeople","features","skinTone","clothes","geometry",
                       "faces","noDenoise","noRestore","noBrighten","noSmooth","scratchOnly","dustOnly","skinTexture"]
    static let colors = ["brightness","temperature","saturation","contrast","highlights","shadows","exposure","vibrance","clarity"]
    static let skin = ["darkCircle","smooth","blemish","teeth","eyeBright","skinTone"]
    static let shape = ["faceSlim","jaw","eyeSize","noseSlim","lipFull","neckShoulder"]
    static func canonical(_ value:Object) throws -> Data {
        guard JSONSerialization.isValidJSONObject(value) else { throw AIError.invalid }
        let bytes = try JSONSerialization.data(withJSONObject:value,options:[.sortedKeys,.withoutEscapingSlashes])
        guard bytes.count <= 32*1024*1024 else { throw AIError("LIMIT","数据超出限制。") }
        return bytes
    }
    static func label(_ name:String) -> Bool {
        name.range(of:"^(?:0[1-9]|1[0-6]|m[1-9][0-9]{0,8})\\z",options:.regularExpression) != nil
    }
    static func values(_ object:Object) throws -> [Int] {
        guard let values = object["v"] as? [Any],values.count == 10 else { throw AIError.invalid }
        return try values.map {
            guard let n = LocalResult.integer($0,-100...100) else { throw AIError.invalid }
            return n
        }
    }
    static func masks(_ params:Object) throws {
        for field in ["selection","protection"] {
            guard let layer = params[field] as? Object,layer.isEmpty || Set(layer.keys) == ["ops"] else { throw AIError.invalid }
        }
        let input:Object = ["task":"generativeRemove","outsideProtection":false,
                            "selection":params["selection"] as Any,"protection":params["protection"] as Any,
                            "featherPx":params["featherPx"] as Any]
        guard (try? AIGenCodec.validateMask(input)) != nil else { throw AIError.invalid }
    }
    static func pixel(_ step:Object) throws -> Object {
        guard let task = step["task"] as? String,let engine = step["engine"] as? String,
              var params = step["params"] as? Object,["classic","model"].contains(engine) else { throw AIError.invalid }
        let model = engine == "model"
        var fields:Set<String> = ["task","params","engine"]
        if model {
            fields.formUnion(["modelId","modelVersion"])
            guard ["remove","upscale"].contains(task),step["modelVersion"] as? String == "1.0.0",
                  step["modelId"] as? String == (task == "remove" ? "migan-512-fp16" : "espcn-3x-fp16") else { throw AIError.invalid }
        }
        guard Set(step.keys) == fields else { throw AIError.invalid }
        if task == "upscale" {
            guard Set(params.keys) == ["scale"],let scale = LocalResult.integer(params["scale"],2...4),
                  !model || scale == 3 else { throw AIError.invalid }
            return step
        }
        var keys:Set<String> = ["selection","protection","featherPx"]
        if task == "remove" {
            if let mode = params["textureMode"] {
                guard model, let text = mode as? String,["off","periodic"].contains(text) else { throw AIError.invalid }
                keys.insert("textureMode")
            }
        } else {
            guard ["denoise","restore"].contains(task),let scope = params["scope"] as? String,
                  ["full","selection","shadows","person","background"].contains(scope),
                  (try? LocalResult.summary(step)) != nil else { throw AIError.invalid }
            keys.formUnion(["mode","scope","strength"])
            if task == "denoise" {
                for key in ["preserveTexture","preserveEdges"] {
                    keys.insert(key)
                    if params[key] == nil { params[key] = true }
                    guard LocalResult.boolean(params[key]) != nil else { throw AIError.invalid }
                }
            }
            if scope == "shadows" {
                guard task == "denoise",let policy = params["shadowPolicy"] as? String,
                      ["only","prefer"].contains(policy) else { throw AIError.invalid }
                keys.insert("shadowPolicy")
            }
            if scope == "person" {
                guard let target = params["targetLabel"] as? String,label(target) else { throw AIError.invalid }
                keys.insert("targetLabel")
            }
            if scope != "selection" {
                guard (params["selection"] as? Object)?.isEmpty == true,
                      LocalResult.integer(params["featherPx"],0...0) != nil else { throw AIError.invalid }
            }
        }
        guard Set(params.keys) == keys else { throw AIError.invalid }
        try masks(params)
        var result = step
        result["params"] = params
        return result
    }

    // A refinement is a single edit to a previously authorised plan, never a new
    // command silently applied to the pre-commit image.
    static func isRefinement(of old:Object,by new:Object,focus:Int?) throws -> Bool {
        guard let a = old["steps"] as? [Object],let b = new["steps"] as? [Object],
              a.count == b.count, old["keepRules"] as? [String] == new["keepRules"] as? [String] else { return false }
        var changed = false
        for i in a.indices {
            if try canonical(a[i]) == canonical(b[i]) { continue }
            guard !changed, focus == nil || focus == i+1 else { return false }
            changed = true
            var expected = a[i]
            if var params = a[i]["params"] as? Object, let next = b[i]["params"] as? Object {
                if params["strength"] as? Int != next["strength"] as? Int {
                    params["strength"] = next["strength"]
                } else {
                    guard a.count == 1, next["scope"] as? String == "person",
                          !["selection","shadows"].contains(params["scope"] as? String ?? "") else { return false }
                    params["scope"] = "person"
                    params["targetLabel"] = next["targetLabel"]
                }
                expected["params"] = params
            } else if a[i]["task"] as? String == "adjust" {
                if a[i]["targetLabel"] as? String != b[i]["targetLabel"] as? String {
                    guard a.count == 1, b[i]["targetLabel"] as? String != "global" else { return false }
                    expected["targetLabel"] = b[i]["targetLabel"]
                    if a[i]["kind"] as? String == "global-color" { expected["kind"] = "adjust-face" }
                } else {
                    guard var controls = expected["controls"] as? [Object], controls.count == 1,
                          let next = b[i]["controls"] as? [Object], next.count == 1 else { return false }
                    controls[0]["value"] = next[0]["value"]
                    expected["controls"] = controls
                }
            } else { return false }
            guard try canonical(expected) == canonical(b[i]) else { return false }
        }
        return changed
    }

    static func validated(_ p:Object) throws -> [Object] {
        guard Set(p.keys) == ["version","steps","keepRules"],LocalResult.integer(p["version"],1...1) == 1,
              let steps = p["steps"] as? [Object],(1...12).contains(steps.count),
              let rules = p["keepRules"] as? [String],rules == keep.filter({rules.contains($0)}),
              !(rules.contains("scratchOnly") && rules.contains("dustOnly")) else { throw AIError.invalid }
        var seen = Set<String>(), people = Set<String>(), count = 0, scratch = false
        for step in steps {
            guard let task = step["task"] as? String else { throw AIError.invalid }
            if task != "adjust" {
                guard ["denoise","restore"].contains(task),!rules.contains(task == "denoise" ? "noDenoise":"noRestore"),
                      try canonical(pixel(step)) == canonical(step), let params = step["params"] as? Object,
                      let mode = params["mode"] as? String,let scope = params["scope"] as? String,
                      seen.insert(task + "/" + mode + "/" + scope).inserted else { throw AIError.invalid }
                if let target = params["targetLabel"] as? String { people.insert(target) }
                guard !(rules.contains("background") && scope == "background") else { throw AIError.invalid }
                if task == "denoise" && rules.contains("skinTexture") {
                    guard LocalResult.boolean(params["preserveTexture"]) == true,
                          LocalResult.boolean(params["preserveEdges"]) == true else { throw AIError.invalid }
                }
                scratch = scratch || mode == "scratch"
                count += 1
                continue
            }
            guard Set(step.keys) == ["task","kind","targetLabel","controls"],
                  let kind = step["kind"] as? String,LocalResult.adjustments.contains(kind),
                  let target = step["targetLabel"] as? String,kind == "global-color" ? target == "global" : label(target),
                  let controls = step["controls"] as? [Object],(1...9).contains(controls.count),
                  !(kind == "portrait-reshape" && (rules.contains("reshape") || rules.contains("geometry"))),
                  !(kind.hasPrefix("portrait-") && rules.contains("faces")) else { throw AIError.invalid }
            if target != "global" { people.insert(target) }
            let allowed = kind == "portrait-skin" ? skin : kind == "portrait-reshape" ? shape : colors
            for control in controls {
                guard Set(control.keys) == ["key","value"],let key = control["key"] as? String,allowed.contains(key),
                      seen.insert(kind + "/" + target + "/" + key).inserted,
                      LocalResult.integer(control["value"],(kind == "portrait-skin" ? 0 : -100)...100) != nil,
                      !(rules.contains("skinTone") && ["skinTone","temperature","saturation","vibrance"].contains(key)),
                      !(rules.contains("features") && ["eyeBright","eyeSize"].contains(key)),
                      !(rules.contains("noSmooth") && key == "smooth"),
                      !(rules.contains("noBrighten") && ["exposure","brightness","highlights","shadows"].contains(key)) else { throw AIError.invalid }
                count += 1
            }
        }
        guard count <= 32,people.count <= 1,
              scratch || (!rules.contains("scratchOnly") && !rules.contains("dustOnly")) else { throw AIError.invalid }
        return steps
    }
}

