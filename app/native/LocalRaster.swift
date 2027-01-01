import Foundation
import CoreGraphics
import Darwin
import Dispatch

enum LocalRaster {
    static let noContext = AIError("NO_CONTEXT","没有可用背景，请缩小选区或调整保护范围。")
    static let limit = AIError("LIMIT","画布超出 65500 像素边长或 8000 万像素，请缩小尺寸。")
    static let unsupported = AIError("UNSUPPORTED","当前组合无法保留本地结果或保护范围，请退回兼容步骤。")
    static let invalid = AIError("ASSET_INVALID","本地结果像素损坏，请恢复工程资产。")
    private static let badModel = AIError("MODEL_INVALID","模型输出无效，请检查模型或使用经典算法重新预览。")
    private static let empty = AIError("EMPTY_SELECTION","没有可编辑像素，请调整选区或保护。")
    private typealias V = SIMD4<Double>
    private typealias C = SIMD3<Double>

    // Both bounds precede every product. Even a full RGBA plane is <= 320 MB.
    @discardableResult static func count(_ w:Int,_ h:Int) throws -> Int {
        guard (1...65500).contains(w), (1...65500).contains(h), w*h <= 80_000_000 else { throw limit }
        return w*h
    }

    static func budget(_ bytes:Int) throws {
        var info = vm_statistics64()
        var size = mach_msg_type_number_t(MemoryLayout.size(ofValue:info)/4)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_,host) }
        let status = withUnsafeMutablePointer(to:&info) {
            $0.withMemoryRebound(to:integer_t.self,capacity:Int(size)) {
                host_statistics64(host,HOST_VM_INFO64,$0,&size)
            }
        }
        guard status == KERN_SUCCESS,
              (UInt64(info.free_count)+UInt64(info.inactive_count))*UInt64(vm_page_size) >
                UInt64(bytes)+128*1024*1024 else { throw AIError("RESOURCE","内存不足，请释放内存后重试。") }
    }

    static func validate(_ body:Data,_ n:Int,_ channels:Int,check:LocalCheck = {}) throws {
        guard (1...80_000_000).contains(n), channels == 1 || channels == 4, body.count == n*channels else { throw invalid }
        try body.withUnsafeBytes { raw in
            let b = raw.bindMemory(to:UInt8.self)
            if channels == 1 {
                guard !b.contains(where:{$0 != 0 && $0 != 255}) else { throw invalid }
            } else {
                for i in stride(from:0,to:b.count,by:4) {
                    if i%262144 == 0 { try check() }
                    guard max(b[i],b[i+1],b[i+2]) <= b[i+3] else { throw invalid }
                }
            }
        }
    }

    static func encode(width:Int,height:Int,channels:Int,body:Data) throws -> Data {
        let n = try count(width,height)
        try validate(body,n,channels)
        try budget(body.count)
        var data = Data("YJ-raster-1".utf8)
        data.reserveCapacity(32+body.count)
        data.append(contentsOf:[UInt8(channels),channels == 4 ? 1 : 0,0,0,0])
        for value in [width,height,0,body.count] {
            withUnsafeBytes(of:UInt32(value).bigEndian) { data.append(contentsOf:$0) }
        }
        data.append(body)
        return data
    }

    static func decode(_ data:Data) throws -> (width:Int,height:Int,channels:Int,body:Data) {
        guard (32...320000032).contains(data.count), data.starts(with:"YJ-raster-1".utf8) else { throw invalid }
        let a = Array(data.prefix(32)), c = Int(a[11])
        func word(_ i:Int)->Int { a[i..<i+4].reduce(0){ $0*256+Int($1) } }
        let w = word(16), h = word(20)
        guard c == 1 || c == 4, word(12) == (c == 4 ? 1<<24 : 0), word(24) == 0,
              word(28) == data.count-32, let n = try? count(w,h), n*c == word(28) else { throw invalid }
        try budget(n*c)
        let body = Data(data.dropFirst(32))
        try validate(body,n,c)
        return (w,h,c,body)
    }

    static func run(base:LocalBase,request:Object,predict:LocalPredict?,check:LocalCheck) throws -> LocalOutput {
        try check()
        let p = base.pixels, n = try count(p.width,p.height)
        guard let task = request["task"] as? String, let params = request["params"] as? Object,
              request["engine"] as? String == (predict == nil ? "classic":"model"),
              request["confirm8bit"] == nil else { throw AIError.invalid }
        if predict != nil {
            guard request["modelId"] as? String == (task == "remove" ? "migan-512-fp16":"espcn-3x-fp16"),
                  request["modelVersion"] as? String == "1.0.0" else { throw AIError.invalid }
        } else if request["modelId"] != nil || request["modelVersion"] != nil { throw AIError.invalid }
        let result: LocalOutput
        switch task {
        case "remove":
            result = try remove(base,params,predict,check)
        case "upscale":
            guard base.protection.isEmpty, params.count == 1,
                  let value = try? number(params["scale"],2...4,"倍率") else { throw AIError.invalid }
            let s = Int(value)
            guard predict == nil || s == 3 else { throw unsupported }
            let m = try count(p.width*s,p.height*s)
            try validate(p.rgba,n,4)
            try budget(m*13+n*(predict == nil ? 8:20)+96*1024*1024)
            result = try upscale(p,s,predict,check)
        default: throw AIError.invalid
        }
        try check()
        return result
    }

    private static func byte(_ x:Double)->UInt8 { UInt8(min(255,max(0,x)).rounded(.toNearestOrEven)) }

    static func remove(_ base:LocalBase,_ params:Object,_ predict:LocalPredict?,_ check:LocalCheck,
                       trace: ((Int,RGBA)->Void)? = nil, periodic: ((Object)->Void)? = nil) throws -> LocalOutput {
        guard Set(params.keys) == ["selection","protection","featherPx"] else { throw AIError.invalid }
        for key in ["selection","protection"] {
            guard let layer = params[key] as? Object, layer.isEmpty || Set(layer.keys) == ["ops"] else { throw AIError.invalid }
        }
        var input = params
        input["task"] = "generativeRemove"
        input["outsideProtection"] = false
        guard let draft = try? AIGenCodec.validateMask(input) else { throw AIError.invalid }
        let p = base.pixels, w = p.width, h = p.height
        let n = try count(w,h)
        try validate(p.rgba,n,4)
        try validate(base.protection,n,1)
        try budget(n*22+128*1024*1024)
        var edit = try AIGenImage.Mask(w,h), lock = try AIGenImage.Mask(w,h)
        try edit.paint(draft.selection)
        try check()
        try lock.paint(draft.protection)
        let hard = try union(base.protection,lock.bytes,check)
        var selected = 0, x0 = w, y0 = h, x1 = -1, y1 = -1
        try edit.bytes.withUnsafeMutableBytes { raw in
            let e = raw.bindMemory(to:UInt8.self)
            try lock.bytes.withUnsafeMutableBytes { mask in
                let d = mask.bindMemory(to:UInt8.self)
                for y in 0..<h {
                    if y%128 == 0 { try check() }
                    for x in 0..<w {
                        let i = y*w+x, a = p.rgba[p.rgba.startIndex+4*i+3]
                        let protected = d[i] != 0 || base.protection[base.protection.startIndex+i] != 0
                        if e[i] != 0 { selected += 1 }
                        d[i] = protected || e[i] != 0 || a<255 ? 255:0
                        if protected || a == 0 { e[i] = 0 }
                        if e[i] != 0 { x0 = min(x0,x); y0 = min(y0,y); x1 = max(x1,x); y1 = max(y1,y) }
                    }
                }
            }
        }
        guard x1 >= x0 else { throw empty }
        // The host plane combines face and persistent locks. Its immediate
        // 8-neighbour fringe is donor-only, never subtracted from E.
        if hard.contains(255) {
            try lock.bytes.withUnsafeMutableBytes { raw in
                let d = raw.bindMemory(to:UInt8.self)
                try hard.withUnsafeBytes { src in
                    let a = src.bindMemory(to:UInt8.self)
                    for y in 0..<h {
                        if y%128 == 0 { try check() }
                        let lo = max(0,y-1)*w, hi = min(h-1,y+1)*w
                        for x in 0..<w where d[y*w+x] == 0 {
                            for u in max(0,x-1)...min(w-1,x+1) {
                                if a[lo+u] != 0 || a[y*w+u] != 0 || a[hi+u] != 0 {
                                    d[y*w+x] = 255
                                    break
                                }
                            }
                        }
                    }
                }
            }
        }
        let box = CGRect(x:x0,y:y0,width:x1-x0+1,height:y1-y0+1)
        let candidate: (Int,Int)->C
        if let predict {
            let model = try migan(p,lock.bytes,box,predict,check)
            if let periodic, let phase = try periodicReference(p,lock.bytes,box,check,periodic) {
                candidate = { (model($0,$1)+phase($0,$1))*0.5 }
            } else { candidate = model }
        } else {
            let fill = try Repair.local(p,write:edit.bytes,forbidden:lock.bytes,bounds:box,check:check,trace:trace)
            candidate = { C(fill($0,$1))*255 }
        }
        try check()
        let blend = AIGenImage.Blend(edit.bytes,w,h,draft.featherPx)
        var output = try AIGenImage.surface(4*w*h)
        var changed = false
        try output.withUnsafeMutableBytes { raw in
            _ = p.rgba.copyBytes(to:raw)
            let b = raw.bindMemory(to:UInt8.self)
            for y in y0...y1 {
                if y%64 == 0 { try check() }
                for x in x0...x1 {
                    let i = y*w+x
                    if edit.bytes[i] == 0 { continue }
                    let start = 4*i, a = Double(b[start+3])
                    let dst = candidate(x,y)*(a/255), amount = blend.inside(i)
                    for c in 0..<3 {
                        let old = b[start+c], v = Double(old)
                        let new = byte(v+(dst[c]-v)*amount)
                        changed = changed || old != new
                        b[start+c] = new
                    }
                }
            }
        }
        guard changed else { throw AIError("NO_CONTEXT","选区内没有可见变化，请调整选区或柔化范围。") }
        return LocalOutput(pixels:LocalPixels(width:w,height:h,rgba:output),mask:edit.bytes,selected:selected,warnings:[])
    }

    private static func prediction(_ tensor:[Float],_ length:Int,_ predict:LocalPredict,_ check:LocalCheck) throws -> [Float] {
        try check()
        let response = try predict(tensor.withUnsafeBytes { Data($0) })
        try check()
        guard response.count == length*4 else { throw badModel }
        var result = [Float](repeating:0,count:length)
        _ = result.withUnsafeMutableBytes { response.copyBytes(to:$0) }
        guard result.allSatisfy({ $0.isFinite && abs($0)<=8 }) else { throw badModel }
        return result
    }

    // Integer support endpoints: an exactly zero tap must never invalidate K.
    private static func migan(_ p:LocalPixels,_ d:Data,_ box:CGRect,_ predict:LocalPredict,_ check:LocalCheck) throws -> (Int,Int)->C {
        let length = Int(max(box.width,box.height))*2
        var fit = length > min(p.width,p.height)
        let context = max(512, length/2+255)
        var width = fit ? min(p.width,context) : length
        var height = fit ? min(p.height,context) : length
        var left = min(p.width-width,max(0,Int(floor(box.midX))-width/2))
        var top = min(p.height-height,max(0,Int(floor(box.midY))-height/2))
        // Scan only legal donors (d[i] == 0) in a candidate ROI for coverage and RGB gamut.
        func donorStats(_ l:Int,_ t:Int,_ rw:Int,_ rh:Int) throws -> (samples:Int,hist:[[Int]]) {
            var hist = [[Int]](repeating:[Int](repeating:0,count:256),count:3)
            var samples = 0
            try d.withUnsafeBytes { mask in
                let d = mask.bindMemory(to:UInt8.self)
                try p.rgba.withUnsafeBytes { raw in
                    let b = raw.bindMemory(to:UInt8.self)
                    for y in t..<t+rh {
                        if y%8 == 0 { try check() }
                        let row = y*p.width
                        for x in l..<l+rw {
                            let i = row+x
                            guard d[i]==0 else { continue }
                            for c in 0..<3 { hist[c][Int(b[4*i+c])] += 1 }
                            samples += 1
                        }
                    }
                }
            }
            return (samples,hist)
        }
        var stats = try donorStats(left,top,width,height)
        let starved = !fit && stats.samples*100 < width*height*45
        if starved {
            let expanded = max(context,length*2)
            let fw = min(p.width,expanded), fh = min(p.height,expanded)
            if fw != width || fh != height {
                let fl = min(p.width-fw,max(0,Int(floor(box.midX))-fw/2))
                let ft = min(p.height-fh,max(0,Int(floor(box.midY))-fh/2))
                let wide = try donorStats(fl,ft,fw,fh)
                if wide.samples > 0 &&
                    (stats.samples == 0 ||
                     Double(wide.samples)/Double(fw*fh) > Double(stats.samples)/Double(width*height)) {
                    fit = true
                    width = fw; height = fh; left = fl; top = ft
                    stats = wide
                }
            }
        }
        guard stats.samples > 0 else { throw noContext }
        func axisTaps(_ length:Int) -> [[(Int,Double)]] { (0..<512).map { j in
            let lo = j*length, hi = lo+length
            if length >= 512 {
                return (lo/512...((hi-1)/512)).map { i in
                    (i,Double(min(hi,(i+1)*512)-max(lo,i*512))/Double(length))
                }
            }
            let center = 2*lo+length-512
            let i = Int(floor(Double(center)/1024)), t = Double(center-i*1024)/1024
            return t == 0 ? [(i,1)] : [(i,1-t),(i+1,t)]
        }
        }
        let xt = axisTaps(width), yt = axisTaps(height)
        func resolve(_ coord:Int, _ limit:Int) -> Int {
            fit ? min(limit-1,max(0,coord)) : mirror(coord,limit)
        }
        let n = 512*512
        var tensor = [Float](repeating:0,count:4*n), known = 0
        try d.withUnsafeBytes { mask in
            let d = mask.bindMemory(to:UInt8.self)
            try p.rgba.withUnsafeBytes { raw in
                let b = raw.bindMemory(to:UInt8.self)
                for y in 0..<512 {
                    try check()
                    for x in 0..<512 {
                        let j = y*512+x
                        tensor[j] = -0.5
                        var color = C.zero
                        var valid = true
                        support: for (dy,wy) in yt[y] {
                            let sy = resolve(dy+top,p.height)
                            for (dx,wx) in xt[x] {
                                let sx = resolve(dx+left,p.width)
                                let i = sy*p.width+sx
                                guard d[i] == 0 else { valid = false; break support }
                                color += C(Double(b[4*i]),Double(b[4*i+1]),Double(b[4*i+2]))*(wx*wy)
                            }
                        }
                        if valid {
                            known += 1
                            tensor[j] = 0.5
                            for c in 0..<3 { tensor[j+(c+1)*n] = Float(color[c]/127.5-1) }
                        }
                    }
                }
            }
        }
        guard known>0,known<n else { throw noContext }
        let out = try prediction(tensor,n*3,predict,check)
        let samples = stats.samples, hist = stats.hist
        func quantile(_ histogram:[Int],_ probability:Double)->Double {
            let rank = Double(samples-1)*probability
            let index = Int(rank)
            var first:Int?
            var seen = 0
            for b in 0..<256 {
                seen += histogram[b]
                if first == nil && seen > index { first = b }
                if seen > index+1, let first {
                    return Double(first)+Double(b-first)*(rank-Double(index))
                }
            }
            return Double(first ?? 0)
        }
        let robust = fit || starved
        let pLo = robust ? 0.01 : 0.0, pHi = robust ? 0.99 : 1.0
        var lower = C.zero, upper = C(repeating:255)
        for c in 0..<3 {
            lower[c] = max(0,quantile(hist[c],pLo)-3)
            upper[c] = min(255,quantile(hist[c],pHi)+3)
        }
        let minimum = lower, maximum = upper
        return { x,y in
            let u = min(511,max(0,(Double(x-left)+0.5)*512/Double(width)-0.5))
            let v = min(511,max(0,(Double(y-top)+0.5)*512/Double(height)-0.5))
            let a = Int(u), b = Int(v), r = min(511,a+1), s = min(511,b+1)
            let fx = u-Double(a), fy = v-Double(b)
            var rgb = C.zero
            for c in 0..<3 {
                func at(_ i:Int,_ j:Int)->Double { min(255,max(0,(Double(out[c*n+j*512+i])+1)*127.5)) }
                let upper = at(a,b)*(1-fx)+at(r,b)*fx
                let lower = at(a,s)*(1-fx)+at(r,s)*fx
                rgb[c] = min(maximum[c],max(minimum[c],upper*(1-fy)+lower*fy))
            }
            return rgb
        }
    }

    private static func mirror(_ x:Int,_ n:Int)->Int {
        if n == 1 { return 0 }
        let t = abs(x)%(2*n-2)
        return min(t,2*n-2-t)
    }

    private struct Kernel {
        let first, second: Int
        var index = SIMD8<Int>(repeating:0)
        var weight = SIMD8<Double>(repeating:0)
        init(_ j:Int,_ n:Int,_ s:Int) {
            let u = (Double(j)+0.5)/Double(s)-0.5
            let a = Int(floor(u))-2
            first = max(0,a+2)
            second = min(n-1,a+3)
            func sinc(_ x:Double)->Double {
                if x == 0 { return 1 }
                if x.rounded() == x { return 0 }
                return sin(.pi*x)/(.pi*x)
            }
            var sum = 0.0
            for k in 0..<6 {
                index[k] = mirror(a+k,n)
                let t = u-Double(a+k)
                weight[k] = abs(t)<3 ? sinc(t)*sinc(t/3) : 0
                sum += weight[k]
            }
            weight /= sum
        }
    }

    // Summed area of translucent pixels. Mirroring beyond an edge adds
    // duplicates only; clamping the support bounds gives the same predicate.
    private struct Safety {
        var prefix: [Int32] = []
        let w,h:Int
        init(_ p:LocalPixels,_ check:LocalCheck) throws {
            w = p.width; h = p.height
            prefix = [Int32](repeating:0,count:(w+1)*(h+1))
            for y in 0..<h {
                if y%64 == 0 { try check() }
                var row:Int32 = 0
                for x in 0..<w {
                    if p.rgba[p.rgba.startIndex+4*(y*w+x)+3] < 255 { row += 1 }
                    let i = (y+1)*(w+1)+x+1
                    prefix[i] = prefix[i-w-1]+row
                }
            }
        }
        func safe(_ x:Int,_ y:Int)->Bool {
            let l = max(0,x-8), r = min(w,x+9)
            let t = max(0,y-8)*(w+1), b = min(h,y+9)*(w+1)
            return prefix[b+r]-prefix[b+l] == prefix[t+r]-prefix[t+l]
        }
    }

    private static func luma(_ r:Double,_ g:Double,_ b:Double)->Double {
        0.299*r+0.587*g+0.114*b
    }

    // espcn-3x-fp16 1.0.0 only. DC error at 0,8,...,248,255, phase (y%3,x%3).
    // Regenerate from constant tiles whenever the model weights change.
    private static let phaseDC: [[Double]] = [
        [-0.5291748046875, -1.5252685546875, 0.256805419921875, -0.412445068359375, -1.486358642578125, 0.5797576904296875, -1.875457763671875, -2.4552154541015625, -0.435791015625],
        [-1.19854736328125, -1.3736419677734375, -0.630462646484375, -0.5798797607421875, -0.241363525390625, 0.4979248046875, -0.895050048828125, -1.16741943359375, -0.505950927734375],
        [0.1553955078125, -0.26483154296875, 0.2799072265625, 0.35772705078125, 0.45111083984375, 0.85577392578125, 0.51336669921875, 0.10870361328125, 0.435546875],
        [0.4354248046875, 0.342041015625, 0.1864013671875, 0.2486572265625, 0.840087890625, 0.52880859375, 1.26031494140625, 0.90234375, 0.591064453125],
        [-0.0316162109375, -0.0938720703125, -0.125, -0.0938720703125, 0.2174072265625, -0.00048828125, 0.9022216796875, 0.559814453125, 0.2174072265625],
        [0.21728515625, 0.1861572265625, -0.03173828125, -0.15625, 0.030517578125, -0.1873779296875, 0.83984375, 0.4351806640625, 0.3106689453125],
        [0.1549072265625, -0.0318603515625, -0.06298828125, -0.1875, -0.1875, -0.2808837890625, 0.497314453125, 0.0926513671875, -0.1563720703125],
        [0.1859130859375, 0.40380859375, -0.1876220703125, 0.217041015625, 0.466064453125, 0.1859130859375, 1.0263671875, 0.466064453125, 0.15478515625],
        [0.37255859375, 0.185791015625, 0.061279296875, 0.061279296875, 0.4970703125, 0.12353515625, 0.87060546875, 0.37255859375, -0.187744140625],
        [1.026123046875, 0.403564453125, 0.279052734375, 0.777099609375, 0.652587890625, 0.216796875, 0.83935546875, 0.59033203125, 0.59033203125],
        [0.55908203125, 0.80810546875, 0.870361328125, 1.243896484375, 1.368408203125, 0.994873046875, 1.368408203125, 0.9326171875, 0.80810546875],
        [0.963623046875, 0.590087890625, 0.4033203125, 0.65234375, 0.590087890625, 0.77685546875, 1.02587890625, 0.52783203125, 0.02978515625],
        [0.683349609375, 0.49658203125, 0.49658203125, 0.62109375, 0.558837890625, -0.00146484375, 0.74560546875, 0.49658203125, 0.309814453125],
        [0.96337890625, 0.71435546875, 0.154052734375, 0.8388671875, 0.403076171875, 0.403076171875, 1.399169921875, 0.652099609375, 0.3408203125],
        [0.18505859375, -0.31298828125, -0.126220703125, 0.060546875, 0.55859375, 0.371826171875, 0.994384765625, 0.43408203125, 0.496337890625],
        [0.465087890625, -0.2197265625, -0.2197265625, 0.15380859375, 0.52734375, 0.340576171875, 1.14990234375, 0.589599609375, 0.465087890625],
        [0.37158203125, 0.2470703125, 0.12255859375, 0.49609375, 0.86962890625, 0.37158203125, 1.61669921875, 0.62060546875, 0.37158203125],
        [0.34033203125, 0.46484375, -0.15771484375, 1.2119140625, 0.46484375, 0.2158203125, 1.33642578125, 0.34033203125, 0.34033203125],
        [0.80712890625, 0.6826171875, 0.55810546875, 0.80712890625, 1.55419921875, 1.4296875, 1.927734375, 1.05615234375, 0.6826171875],
        [0.6513671875, 0.900390625, 0.27783203125, 0.27783203125, 1.02490234375, 0.1533203125, 1.52294921875, 0.900390625, 1.1494140625],
        [0.37109375, 0.1220703125, -0.00244140625, -0.25146484375, 0.869140625, 0.6201171875, 1.24267578125, 1.24267578125, 0.49560546875],
        [-0.03369140625, 0.33984375, 0.0908203125, 1.21142578125, 0.96240234375, 0.33984375, 1.3359375, 1.0869140625, 0.837890625],
        [0.18408203125, -0.06494140625, 0.5576171875, 0.68212890625, 1.18017578125, -0.189453125, 1.3046875, 0.5576171875, 1.0556640625],
        [0.40185546875, 0.0283203125, -0.4697265625, 1.14892578125, 1.0244140625, 0.89990234375, 2.0205078125, 1.14892578125, 0.5263671875],
        [0.86865234375, -0.0029296875, 0.61962890625, 1.2421875, 0.4951171875, 0.61962890625, 2.36279296875, 1.4912109375, 0.4951171875],
        [0.9619140625, 0.83740234375, 1.2109375, 0.9619140625, 0.83740234375, 1.33544921875, 2.08251953125, 1.33544921875, 0.58837890625],
        [0.4326171875, 0.681640625, 0.681640625, 1.05517578125, 1.30419921875, 0.9306640625, 1.4287109375, 1.30419921875, 1.4287109375],
        [0.8994140625, 1.27294921875, 0.4013671875, 2.14453125, 1.646484375, 1.27294921875, 2.3935546875, 2.26904296875, 2.14453125],
        [1.24169921875, 0.74365234375, -0.1279296875, 1.49072265625, 2.11328125, 0.49462890625, 1.98876953125, 2.48681640625, 0.49462890625],
        [0.71240234375, 0.96142578125, -0.03466796875, 1.95751953125, 1.95751953125, 1.0859375, 1.70849609375, 2.3310546875, 0.587890625],
        [0.8056640625, 0.556640625, 0.3076171875, 1.17919921875, 1.92626953125, 0.8056640625, 2.05078125, 1.552734375, 0.18310546875],
        [0.89892578125, 1.0234375, 0.02734375, 1.14794921875, 1.89501953125, 1.14794921875, 2.7666015625, 2.14404296875, -0.2216796875],
        [-0.12451171875, -0.62255859375, -0.7470703125, 0.498046875, 1.2451171875, 0.2490234375, 1.2451171875, 1.494140625, -0.12451171875]
    ]

    private static func upscale(_ p:LocalPixels,_ s:Int,_ predict:LocalPredict?,_ check:LocalCheck) throws -> LocalOutput {
        let w = p.width, h = p.height, width = s*w, height = s*h
        let safety = try predict == nil ? nil : Safety(p,check)
        var lum = [Double]()
        var mixed = false, changed = false
        if let safety {
            lum.reserveCapacity(w*h)
            var any = false
            for y in 0..<h {
                if y%64 == 0 { try check() }
                for x in 0..<w {
                    let i = p.rgba.startIndex+4*(y*w+x)
                    let a = Double(p.rgba[i+3])
                    let value = Self.luma(Double(p.rgba[i]),Double(p.rgba[i+1]),Double(p.rgba[i+2]))
                    lum.append(a>0 ? value*(255/a):0)
                    let ok = safety.safe(x,y)
                    any = any || ok
                    mixed = mixed || !ok
                }
            }
            guard any else { throw AIError("UNSUPPORTED","没有可用的不透明区域，请使用经典算法重新预览。") }
        }
        let horizontal = (0..<width).map { Kernel($0,w,s) }
        let vertical = (0..<height).map { Kernel($0,h,s) }
        var result = try AIGenImage.surface(width*height*4)
        try result.withUnsafeMutableBytes { dst in
            let target = dst.bindMemory(to:UInt8.self)
            try p.rgba.withUnsafeBytes { src in
                let b = src.bindMemory(to:UInt8.self)
                for top in stride(from:0,to:h,by:208) {
                    for left in stride(from:0,to:w,by:208) {
                        try check()
                        let cols = min(w-left,208)*s, rows = min(h-top,208)*s
                        var tile = [Float]()
                        if let predict {
                            var yPlane = [Float](repeating:0,count:224*224)
                            for r in 0..<224 {
                                let start = mirror(top+r-8,h)*w
                                for c in 0..<224 {
                                    yPlane[r*224+c] = Float(lum[start+mirror(left+c-8,w)]/255)
                                }
                            }
                            tile = try prediction(yPlane,672*672,predict,check)
                        }
                        // Six consecutive rows, keyed by global source y. Reflection
                        // cannot produce distinct colliding rows inside a six-tap span.
                        var tags = [Int](repeating:-1,count:6)
                        var cache = [V](repeating:.zero,count:cols*6)
                        // One source row shared by all nine phases. Unsafe owners have zero range.
                        var ranges = [(Double,Double)](repeating:(0,0),count:cols/s)
                        for r in 0..<rows {
                            if let safety, r%s == 0 {
                                let sy = top+r/s
                                for owner in ranges.indices {
                                    let sx = left+owner
                                    guard safety.safe(sx,sy) else { ranges[owner] = (0,0); continue }
                                    var low = Double.infinity, high = -Double.infinity
                                    for dy in -1...1 {
                                        let line = mirror(sy+dy,h)*w
                                        for dx in -1...1 {
                                            let value = lum[line+mirror(sx+dx,w)]
                                            low = min(low,value)
                                            high = max(high,value)
                                        }
                                    }
                                    ranges[owner] = (low,high)
                                }
                            }
                            if r%128 == 0 { try check() }
                            let y = top*s+r, ky = vertical[y]
                            for k in 0..<6 {
                                let sy = ky.index[k], slot = sy%6
                                if tags[slot] == sy { continue }
                                tags[slot] = sy
                                for c in 0..<cols {
                                    let x = left*s+c, kx = horizontal[x]
                                    var v = V.zero
                                    for j in 0..<6 {
                                        let i = sy*w+kx.index[j]
                                        let q = V(Double(b[4*i]),Double(b[4*i+1]),Double(b[4*i+2]),Double(b[4*i+3]))
                                        v += q*kx.weight[j]
                                    }
                                    cache[slot*cols+c] = v
                                }
                            }
                            for c in 0..<cols {
                                let x = left*s+c, i = (y*width+x)*4
                                var v = V.zero
                                for j in 0..<6 { v += cache[(ky.index[j]%6)*cols+c]*ky.weight[j] }
                                // Constrain negative lobes in premultiplied space before applying any residual.
                                let x1 = horizontal[x].first, x2 = horizontal[x].second
                                let y1 = ky.first, y2 = ky.second
                                func load(_ x:Int,_ y:Int)->SIMD4<UInt8> {
                                    src.loadUnaligned(fromByteOffset:(y*w+x)*4,as:SIMD4<UInt8>.self)
                                }
                                let a0 = load(x1,y1), a1 = load(x2,y1), a2 = load(x1,y2), a3 = load(x2,y2)
                                let lo = pointwiseMin(pointwiseMin(a0,a1),pointwiseMin(a2,a3))
                                let hi = pointwiseMax(pointwiseMax(a0,a1),pointwiseMax(a2,a3))
                                let lower = V(lo), upper = V(hi)
                                v.replace(with:lower,where:v .< lower)
                                v.replace(with:upper,where:v .> upper)
                                let base = v
                                if safety != nil {
                                    let (low,high) = ranges[c/s]
                                    let weight = 0.42*min(1,max(0,(high-low-3)/24))
                                    if weight > 0 {
                                        let guide = min(255,max(0,Self.luma(v.x,v.y,v.z)))
                                        let phase = (y%3)*3+(x%3)
                                        let index = min(Int(guide/8),31)
                                        let bin = index*8
                                        let t = (guide-Double(bin))/Double(index==31 ? 7:8)
                                        let bias = Self.phaseDC[index][phase]*(1-t)+Self.phaseDC[index+1][phase]*t
                                        let prediction = Double(tile[(r+24)*672+c+24]*255)-bias
                                        let constrained = min(high+2,max(low-2,prediction))
                                        let delta = weight*min(12,max(-12,constrained-guide))
                                        v.x += delta
                                        v.y += delta
                                        v.z += delta
                                    }
                                }
                                let a = byte(v.w)
                                for channel in 0..<3 {
                                    let value = min(a,byte(v[channel]))
                                    if predict != nil && !changed && value != min(a,byte(base[channel])) { changed = true }
                                    target[i+channel] = value
                                }
                                target[i+3] = a
                            }
                        }
                    }
                }
            }
        }
        var warnings = mixed ? ["透明边缘使用经典插值"] : []
        if predict != nil && !changed {
            warnings.append("该图的模型增强未产生可见变化，预览像素与 Lanczos 一致")
        }
        return LocalOutput(pixels:LocalPixels(width:width,height:height,rgba:result),mask:Data(),
                           selected:0,warnings:warnings)
    }

    static func compare(base:LocalBase,output:LocalOutput,region:[Int]?,check:LocalCheck = {}) throws -> Object {
        try check()
        let a = base.pixels, b = output.pixels
        try validate(a.rgba,count(a.width,a.height),4,check:check)
        try validate(b.rgba,count(b.width,b.height),4,check:check)
        let s = b.width/a.width
        guard (1...4).contains(s), s*a.width == b.width, s*a.height == b.height else { throw invalid }
        let edge = max(b.width,b.height)
        func side(_ n:Int)->Int { max(1,(n*min(1600,edge)+edge/2)/edge) }
        var w = side(b.width), h = side(b.height), x0 = 0, y0 = 0
        if let r = region {
            guard r.count == 4,(1...1024).contains(r[2]),(1...1024).contains(r[3]),
                  r[0]>=0,r[1]>=0,r[0]<=b.width-r[2],r[1]<=b.height-r[3] else { throw AIError.invalid }
            x0 = r[0]; y0 = r[1]; w = r[2]; h = r[3]
        }
        func url(_ p:LocalPixels,_ factor:Int) throws -> String {
            var view = Data(count:w*h*4)
            try view.withUnsafeMutableBytes { dst in
                try p.rgba.withUnsafeBytes { src in
                    for y in 0..<h {
                        if y%16 == 0 { try check() }
                        let sy = (region == nil ? (2*y+1)*b.height/(2*h):y0+y)/factor
                        for x in 0..<w {
                            let sx = (region == nil ? (2*x+1)*b.width/(2*w):x0+x)/factor
                            let v = src.loadUnaligned(fromByteOffset:4*(sy*p.width+sx),as:UInt32.self)
                            dst.storeBytes(of:v,toByteOffset:4*(y*w+x),as:UInt32.self)
                        }
                    }
                }
            }
            let png = try AIGenImage.encodePixels(view,w,h,limit:16<<20,compressionLevel:1,check:check)
            try check()
            let encoded = png.base64EncodedString()
            try check()
            return "data:image/png;base64," + encoded
        }
        return ["before":try url(a,s),"after":try url(b,1)]
    }
}

extension LocalRaster {
    static func union(_ a:Data,_ b:Data,_ check:LocalCheck) throws -> Data {
        guard a.count == b.count else { throw invalid }
        var result = a
        try result.withUnsafeMutableBytes { dst in
            try b.withUnsafeBytes { src in
                let x = dst.bindMemory(to:UInt8.self), y = src.bindMemory(to:UInt8.self)
                for i in x.indices {
                    if i%65536 == 0 { try check() }
                    x[i] |= y[i]
                }
            }
        }
        return result
    }

    // The same exclusion plane drives CNN sampling and phase fitting.
    // Only the small phase table and two slopes escape the pixel buffers.
    private static func periodicReference(_ p:LocalPixels,_ forbidden:Data,_ box:CGRect,_ check:LocalCheck,
                                          _ report:(Object)->Void) throws -> ((Int,Int)->C)? {
        func skip(_ reason:String)->((Int,Int)->C)? {
            report(["applied":false,"skipReason":reason])
            return nil
        }
        let w = p.width, h = p.height
        guard min(w,h)>64 else { return skip("insufficientSupport") }
        return try p.rgba.withUnsafeBytes { raw -> ((Int,Int)->C)? in
            try forbidden.withUnsafeBytes { mask -> ((Int,Int)->C)? in
                let b = raw.bindMemory(to:UInt8.self), ban = mask.bindMemory(to:UInt8.self)
                @inline(__always) func read(_ i:Int)->C {
                    C(Double(b[i*4]),Double(b[i*4+1]),Double(b[i*4+2]))
                }
                @inline(__always) func error(_ c:C)->Double { abs(c.x)+abs(c.y)+abs(c.z) }
                var periods = [Int](), slopes = [C]()
                for axis in 0...1 {
                    var scores = [Double](repeating:0,count:65)
                    var trend = [C](repeating:.zero,count:65)
                    for t in 1...64 {
                        let dx = axis == 0 ? t:0, dy = axis == 1 ? t:0
                        let offset = dy*w+dx
                        var total = C.zero, samples = 0, loss = 0.0
                        for pass in 0...1 {
                            for y in dy..<h {
                                if (y-dy)%32 == 0 { try check() }
                                // 137*x + 47*y == 0 (mod 19), 137^-1 == 5.
                                let start = dx+(19-(dx+45*y)%19)%19
                                for x in stride(from:start,to:w,by:19) {
                                    let i = y*w+x
                                    if ban[i] != 0 || ban[i-offset] != 0 { continue }
                                    let diff = read(i)-read(i-offset)
                                    if pass == 0 { total += diff; samples += 1 }
                                    else { loss += error(diff-total) }
                                }
                            }
                            guard samples >= 500 else { return skip("insufficientSupport") }
                            if pass == 0 { total /= Double(samples) }
                        }
                        trend[t] = total/Double(t)
                        scores[t] = loss/Double(samples*3)
                    }
                    guard scores[1]>3, let t = (4...32).first(where:{scores[$0]<0.75 && scores[2*$0]<1})
                    else { return skip("notPeriodic") }
                    periods.append(t); slopes.append(trend[t])
                }
                let px = periods[0], py = periods[1], sx = slopes[0], sy = slopes[1]
                var means = [C](repeating:.zero,count:px*py), counts = [Int](repeating:0,count:px*py)
                var loss = 0.0, samples = 0
                for pass in 0...1 {
                    for y in 0..<h {
                        if y%16 == 0 { try check() }
                        for x in 0..<w where ban[y*w+x] == 0 {
                            let i = (y%py)*px+x%px
                            let q = read(y*w+x)-(sx*Double(x)+sy*Double(y))
                            if pass == 0 { means[i] += q; counts[i] += 1; samples += 1 }
                            else { loss += error(q-means[i]) }
                        }
                    }
                    if pass == 0 {
                        guard counts.min()! >= 16 else { return skip("insufficientSupport") }
                        for i in means.indices { means[i] /= Double(counts[i]) }
                    }
                }
                guard loss <= Double(samples*3) else { return skip("poorFit") }
                // Local hole-collar and 4-side phase consistency gate (legal donors only).
                let pad = max(px, py)
                let bx0 = Int(box.minX), by0 = Int(box.minY), bx1 = Int(box.maxX), by1 = Int(box.maxY)
                let cx0 = max(0, bx0 - pad), cy0 = max(0, by0 - pad)
                let cx1 = min(w, bx1 + pad), cy1 = min(h, by1 + pad)
                var collarLoss = 0.0, collarCount = 0
                var sideLoss = [0.0, 0.0, 0.0, 0.0], sideCount = [0, 0, 0, 0]
                for y in cy0..<cy1 {
                    if (y - cy0) % 16 == 0 { try check() }
                    for x in cx0..<cx1 where ban[y*w+x] == 0 {
                        let i = (y%py)*px+x%px
                        let q = read(y*w+x)-(sx*Double(x)+sy*Double(y))
                        let e = error(q-means[i])
                        collarLoss += e; collarCount += 1
                        if x < bx0 { sideLoss[0] += e; sideCount[0] += 1 }
                        else if x >= bx1 { sideLoss[1] += e; sideCount[1] += 1 }
                        if y < by0 { sideLoss[2] += e; sideCount[2] += 1 }
                        else if y >= by1 { sideLoss[3] += e; sideCount[3] += 1 }
                    }
                }
                guard collarCount >= max(64, (px * py) / 2) else { return skip("insufficientSupport") }
                let globalMAE = loss / Double(samples * 3)
                let collarMAE = collarLoss / Double(collarCount * 3)
                guard collarMAE <= max(2.0, globalMAE * 2.5) else { return skip("poorFit") }
                for s in 0..<4 where sideCount[s] >= 32 {
                    if sideLoss[s] / Double(sideCount[s] * 3) > max(3.0, globalMAE * 3.5) {
                        return skip("poorFit")
                    }
                }
                report(["applied":true,"periodX":px,"periodY":py,"support":counts.min()!])
                return { x,y in means[(y%py)*px+x%px]+sx*Double(x)+sy*Double(y) }
            }
        }
    }
}

extension LocalRaster {
    static let analysisFailed = AIError("ANALYSIS_FAILED","无法核实人脸或保护范围，请重新分析。")

    static func runStep(frame f:LocalFrame,pixels p:LocalPixels,step:Object,index:Int,
                        predict:LocalPredict?,check:LocalCheck) throws -> LocalStepResult {
        try check()
        let w = p.width, h = p.height, n = try count(w,h)
        guard w == f.base.pixels.width, h == f.base.pixels.height, (1...12).contains(index),
              let target = f.targets[String(index)], let manual = f.targets["manual"],
              let task = step["task"] as? String else { throw AIError.invalid }
        try budget(n*26+128*1024*1024)
        for plane in [target,manual,f.automatic,f.locked,f.persistent,f.base.protection] {
            guard plane.startIndex == 0 else { throw invalid }
            try validate(plane,n,1,check:check)
        }
        guard p.rgba.startIndex == 0, f.base.pixels.rgba.startIndex == 0 else { throw invalid }
        try validate(p.rgba,n,4,check:check)
        try validate(f.base.pixels.rgba,n,4,check:check)
        let removeTask = task == "remove"
        let params = step["params"] as? Object ?? [:]
        let hard = try union(f.base.protection,manual,check)
        var edit = Data(count:n)
        var selected = 0, editable = 0, transparent = 0, semi = 0, drawn = 0
        var locked = 0, auto = 0, overlap = 0
        for i in 0..<n {
            if i%65536 == 0 { try check() }
            guard f.base.protection[i] == (f.automatic[i] | f.locked[i]), f.persistent[i] <= f.locked[i]
            else { throw analysisFailed }
            let a = p.rgba[4*i+3]
            guard a == f.base.pixels.rgba[4*i+3] else { throw analysisFailed }
            if hard[i] != 0 {
                for k in 0..<3 where p.rgba[i*4+k] != f.base.pixels.rgba[i*4+k] { throw analysisFailed }
            }
            if target[i] == 0 { continue }
            selected += 1
            if f.automatic[i] != 0 { overlap += 1 }
            if a == 0 { transparent += 1 }
            else if !removeTask && a<255 { semi += 1 }
            else if manual[i] != 0 { drawn += 1 }
            else if f.locked[i] != 0 { locked += 1 }
            else if f.automatic[i] != 0 { auto += 1 }
            else { edit[i] = 255; editable += 1 }
        }
        var boxes = [Object]()
        for r in f.boxes {
            guard r.count == 4, (0..<w).contains(r[0]), (0..<h).contains(r[1]),
                  (1...w-r[0]).contains(r[2]), (1...h-r[1]).contains(r[3]) else { throw analysisFailed }
        }
        for r in Set(f.boxes).sorted(by:{ [$0[1],$0[0],$0[2],$0[3]].lexicographicallyPrecedes([$1[1],$1[0],$1[2],$1[3]]) }) {
            var size = 0
            for y in r[1]..<r[1]+r[3] {
                if y%32 == 0 { try check() }
                for x in r[0]..<r[0]+r[2] where target[y*w+x] != 0 { size += 1 }
            }
            if size>0 { boxes.append(["x":r[0],"y":r[1],"w":r[2],"h":r[3],"overlapPixels":size]) }
            if boxes.count>32 { break }
        }
        let partial = editable>0 && editable<selected
        var details:Object = ["step":index,"width":w,"height":h,"selected":selected,"editable":editable,
            "partial":partial,"transparentPixels":transparent,"semiTransparentBlockedPixels":semi,
            "manualBlockedPixels":drawn,"lockedPixels":locked,"autoFaceBlockedPixels":auto,
            "autoFaceOverlapPixels":overlap,"autoFaceBoxes":Array(boxes.prefix(32)),"boxesTruncated":boxes.count>32,
            "reason":partial ? "partial":"clear"]
        guard editable>0 else {
            details["reason"] = selected == 0 ? "empty":overlap == selected ? "autoFaceAll":overlap>0 ? "mixedAll":"otherAll"
            throw LocalStepFailure(code:"EMPTY_SELECTION",details:details)
        }
        var texture:Object?
        let out: LocalOutput
        do {
            if removeTask {
                var clean = params
                let option = clean.removeValue(forKey:"textureMode")
                let periodic = option as? String == "periodic"
                guard (step["engine"] as? String == (predict == nil ? "classic":"model")),
                      option == nil || (predict != nil && (periodic || option as? String == "off")),
                      predict == nil || (step["modelId"] as? String == "migan-512-fp16" && step["modelVersion"] as? String == "1.0.0")
                else { throw AIError.invalid }
                let base = LocalBase(pixels:p,originDigest:f.base.originDigest,protection:hard)
                let report:((Object)->Void)? = periodic ? { texture = $0 } : nil
                out = try remove(base,clean,predict,check,periodic:report)
            } else {
                guard predict == nil else { throw AIError.invalid }
                var advisory = false
                let bytes = try enhance(f,p,step,edit,hard,&advisory,check)
                if advisory { details["advisory"] = "adjacentContact" }
                guard bytes != p.rgba else { throw noContext }
                out = LocalOutput(pixels:LocalPixels(width:w,height:h,rgba:bytes),mask:edit,selected:selected,warnings:[])
            }
        } catch let e as AIError where e.code == "NO_CONTEXT" {
            details["reason"] = "noContext"
            throw LocalStepFailure(code:e.code,details:details)
        }
        guard out.mask == edit, out.selected == selected else { throw analysisFailed }
        let result = out.pixels.rgba
        try validate(result,n,4,check:check)
        for i in 0..<n {
            if i%65536 == 0 { try check() }
            guard result[4*i+3] == p.rgba[4*i+3] else { throw analysisFailed }
            if edit[i] == 0 {
                for k in 0..<3 where result[i*4+k] != p.rgba[i*4+k] { throw analysisFailed }
            }
        }
        try check()
        return LocalStepResult(output:out,details:details,texture:texture)
    }

    @inline(__always) private static func luma709(_ r:Double,_ g:Double,_ b:Double)->Double {
        0.2126*r+0.7152*g+0.0722*b
    }

    private static func enhance(_ f:LocalFrame,_ p:LocalPixels,_ step:Object,_ edit:Data,
                                _ hard:Data,_ advisory:inout Bool,_ check:LocalCheck) throws -> Data {
        let w = p.width, h = p.height, n = w*h
        let params = step["params"] as? Object ?? [:]
        let task = step["task"] as? String
        let mode = params["mode"] as? String ?? ""
        let scratch = mode == "scratch", manual = params["scope"] as? String == "selection"
        // The one-pixel guard band is a donor exclusion, not a change to E.
        var legal = edit
        if scratch && manual {
            for i in 0..<n {
                if i%65536 == 0 { try check() }
                legal[i] = hard[i] == 0 && p.rgba[4*i+3] == 255 ? 255:0
            }
        }
        if hard.contains(255) {
            for y in 0..<h {
                if y%16 == 0 { try check() }
                for x in 0..<w where hard[y*w+x] != 0 {
                    for j in max(0,y-1)...min(h-1,y+1) {
                        for u in max(0,x-1)...min(w-1,x+1) { legal[j*w+u] = 0 }
                    }
                }
            }
        }
        if task == "adjust" { return try adjust(p,step,edit,legal,check) }
        guard step["engine"] as? String == "classic",
              (task == "denoise" && ["luma","chroma","balanced"].contains(mode)) ||
              (task == "restore" && (scratch || mode == "deblur")),
              let strength = LocalResult.integer(params["strength"],1...100),
              let feather = LocalResult.integer(params["featherPx"],0...64) else { throw AIError.invalid }
        let blend = AIGenImage.Blend(edit,w,h,feather)
        let level = Double(strength)/100
        let texture = f.keepRules.contains("skinTexture") || (params["preserveTexture"] as? Bool ?? true)
        let edges = f.keepRules.contains("skinTexture") || (params["preserveEdges"] as? Bool ?? true)
        let prefer = params["shadowPolicy"] as? String == "prefer"
        var output = p.rgba

        // Classic denoise-v1: exact Rec.709 Y/C decoupling + strip-based 3x3 patch-NLM luma
        // and clean-luma-guided chroma filtering, strictly masked by legal[].
        if task == "denoise" {
            var yIn = [Float](repeating:0,count:n)
            var yOut = [Float](repeating:0,count:n)
            try p.rgba.withUnsafeBytes { raw in
                let b = raw.bindMemory(to:UInt8.self)
                for i in 0..<n {
                    if i%65536 == 0 { try check() }
                    let q = i*4
                    let yv = Float(luma709(Double(b[q]),Double(b[q+1]),Double(b[q+2])))
                    yIn[i] = yv; yOut[i] = yv
                }
            }
            let doLuma = mode == "luma" || mode == "balanced"
            let doChroma = mode == "chroma" || mode == "balanced"
            let expN = 4096
            let expScale: Float = Float(expN - 1) / 12.0
            let expLut = (0..<expN).map { Float(exp(-Double($0) / Double(expScale))) }
            @inline(__always) func baseLuma(_ bb:UnsafeBufferPointer<UInt8>,_ i:Int)->Float {
                let q = i*4
                return 0.2126*Float(bb[q]) + 0.7152*Float(bb[q+1]) + 0.0722*Float(bb[q+2])
            }
            try f.base.pixels.rgba.withUnsafeBytes { baseRaw in
                let bb = baseRaw.bindMemory(to:UInt8.self)
                try legal.withUnsafeBytes { lRaw in
                    let leg = lRaw.bindMemory(to:UInt8.self)
                    if doLuma {
                        // O(n) legal-only Immerkaer 3x3 Laplacian histograms for dark/bright noise floors (checkerboard-safe)
                        var histDark = [Int](repeating:0,count:256)
                        var histBright = [Int](repeating:0,count:256)
                        var cntDark = 0, cntBright = 0
                        if w >= 3 && h >= 3 {
                            for y in 1..<h-1 {
                                if y%32 == 0 { try check() }
                                let r0 = (y - 1)*w, r1 = y*w, r2 = (y + 1)*w
                                for x in 1..<w-1 {
                                    let i = r1 + x
                                    if leg[r0+x-1] == 0 || leg[r0+x] == 0 || leg[r0+x+1] == 0 ||
                                       leg[r1+x-1] == 0 || leg[i] == 0    || leg[r1+x+1] == 0 ||
                                       leg[r2+x-1] == 0 || leg[r2+x] == 0 || leg[r2+x+1] == 0 { continue }
                                    let lap = abs(yIn[r0+x-1] - 2.0*yIn[r0+x] + yIn[r0+x+1]
                                                - 2.0*yIn[r1+x-1] + 4.0*yIn[i] - 2.0*yIn[r1+x+1]
                                                + yIn[r2+x-1] - 2.0*yIn[r2+x] + yIn[r2+x+1]) * (1.0 / 6.0)
                                    let bin = min(255, Int(lap * 4.0))
                                    if baseLuma(bb, i) < 100.0 { histDark[bin] += 1; cntDark += 1 }
                                    else { histBright[bin] += 1; cntBright += 1 }
                                }
                            }
                        }
                        func histMedianSigma(_ hist: [Int], _ total: Int) -> Float {
                            guard total > 0 else { return -1.0 }
                            let half = total / 2
                            var acc = 0
                            for b in 0..<256 {
                                acc += hist[b]
                                if acc >= half { return (Float(b) + 0.5) * 0.25 / 0.6745 }
                            }
                            return 64.0 / 0.6745
                        }
                        var sigDark = histMedianSigma(histDark, cntDark)
                        var sigBright = histMedianSigma(histBright, cntBright)
                        if sigDark < 0 { sigDark = sigBright >= 0 ? sigBright : 3.5 }
                        if sigBright < 0 { sigBright = sigDark }
                        let sCurve = Float(0.68 + 0.44 * level)
                        let hBright: Float = edges
                            ? min(Float(6.0 + 7.0*level), max(Float(3.0 + 1.4*level), 2.45 * max(sigBright, 1.0) * sCurve))
                            : Float(12.0 + 12.0*level)
                        let hDark: Float = edges
                            ? min(Float(10.0 + 8.0*level), max(Float(4.0 + 2.0*level), 2.42 * max(sigDark, 1.2) * sCurve))
                            : Float(15.0 + 14.0*level)
                        let sigC = Float(edges ? (15.0 + 13.5*level) : 44.0)
                        let rad = level > 0.75 ? 3 : 2
                        let spDen: Float = rad == 3 ? 8.0 : 4.5
                        let baseKy = Float(0.20*level + 0.80*(1.0 - (1.0 - level)*(1.0 - level)))
                        let stripH = 128
                        let maxSH = stripH + 2
                        var num = [Float](repeating:0,count:stripH*w)
                        var den = [Float](repeating:0,count:stripH*w)
                        var inv2hv2Strip = [Float](repeating:0,count:stripH*w)
                        var inv2sc2Strip = [Float](repeating:0,count:stripH*w)
                        var d2H = [Float](repeating:0,count:maxSH*w)
                        var cntH = [UInt8](repeating:0,count:maxSH*w)
                        for s0 in stride(from:0,to:h,by:stripH) {
                            try check()
                            let s1 = min(h, s0 + stripH)
                            let rows = s1 - s0
                            for r in 0..<rows {
                                let y = s0 + r
                                let ym = max(0, y - 1), yp = min(h - 1, y + 1)
                                let r0 = ym * w, rowOff = y * w, r2 = yp * w, dstOff = r * w
                                for x in 0..<w {
                                    let i = rowOff + x
                                    num[dstOff+x] = yIn[i]
                                    den[dstOff+x] = 1.0
                                    guard leg[i] > 0 else { continue }
                                    var ew: Float = 0.0
                                    if edges {
                                        let yc = yIn[i]
                                        let xm = max(0, x - 1), xp = min(w - 1, x + 1)
                                        @inline(__always) func ly(_ idx: Int) -> Float { leg[idx] > 0 ? yIn[idx] : yc }
                                        let tl = ly(r0 + xm), tc = ly(r0 + x), tr = ly(r0 + xp)
                                        let ml = ly(rowOff + xm),              mr = ly(rowOff + xp)
                                        let bl = ly(r2 + xm), bc = ly(r2 + x), br = ly(r2 + xp)
                                        let gx = (tr + 2.0*mr + br - tl - 2.0*ml - bl) * 0.125
                                        let gy = (bl + 2.0*bc + br - tl - 2.0*tc - tr) * 0.125
                                        let g = sqrt(gx*gx + gy*gy)
                                        ew = min(Float(1.0), max(Float(0.0), (g - 8.2) / 13.8))
                                    }
                                    let shadow = min(Float(1), max(Float(0), (160.0 - baseLuma(bb, i)) / 120.0))
                                    let hv = max(Float(1.4), (hBright + (hDark - hBright) * shadow) * (1.0 - 0.72 * ew))
                                    let sc = max(Float(2.8), sigC * (1.0 - 0.72 * ew))
                                    inv2hv2Strip[dstOff+x] = 1.0 / (2.0 * hv * hv)
                                    inv2sc2Strip[dstOff+x] = 1.0 / (2.0 * sc * sc)
                                }
                            }
                            let p0 = max(0, s0 - 1), p1 = min(h, s1 + 1)
                            let pRows = p1 - p0
                            for dy in -rad...rad {
                                for dx in -rad...rad where !(dx == 0 && dy == 0) {
                                    let xStart = max(0, -dx), xEnd = min(w, w - dx)
                                    guard xStart < xEnd else { continue }
                                    let sp = Float(exp(-Double(dx*dx + dy*dy) / Double(spDen)))
                                    for pr in 0..<pRows {
                                        let y = p0 + pr
                                        let ny = y + dy
                                        let dstRow = pr * w
                                        if ny < 0 || ny >= h {
                                            for x in 0..<w { d2H[dstRow+x] = 0; cntH[dstRow+x] = 0 }
                                            continue
                                        }
                                        let rowA = y * w, rowB = ny * w
                                        var prevD: Float = 0, prevC: UInt8 = 0
                                        var curD: Float = 0, curC: UInt8 = 0
                                        @inline(__always) func pairVal(_ xx:Int)->(Float,UInt8) {
                                            let nx = xx + dx
                                            if nx < 0 || nx >= w { return (0,0) }
                                            if leg[rowA+xx] == 0 || leg[rowB+nx] == 0 { return (0,0) }
                                            let diff = yIn[rowA+xx] - yIn[rowB+nx]
                                            return (diff*diff, 1)
                                        }
                                        (curD, curC) = pairVal(0)
                                        for x in 0..<w {
                                            let (nextD, nextC): (Float, UInt8) = (x + 1 < w) ? pairVal(x + 1) : (0, 0)
                                            d2H[dstRow+x] = prevD + curD + nextD
                                            cntH[dstRow+x] = prevC &+ curC &+ nextC
                                            prevD = curD; prevC = curC
                                            curD = nextD; curC = nextC
                                        }
                                    }
                                    for r in 0..<rows {
                                        let y = s0 + r
                                        let ny = y + dy
                                        if ny < 0 || ny >= h { continue }
                                        let pr = y - p0
                                        let r0 = max(0, pr - 1) * w, r1 = pr * w, r2 = min(pRows - 1, pr + 1) * w
                                        let rowA = y * w, rowB = ny * w, outOff = r * w
                                        for x in xStart..<xEnd {
                                            let i = rowA + x, j = rowB + x + dx
                                            if leg[i] == 0 || leg[j] == 0 { continue }
                                            let c = Int(cntH[r0+x]) + Int(cntH[r1+x]) + Int(cntH[r2+x])
                                            if c == 0 { continue }
                                            let d2p = (d2H[r0+x] + d2H[r1+x] + d2H[r2+x]) / Float(c)
                                            let dc = yIn[i] - yIn[j]
                                            let arg = d2p * inv2hv2Strip[outOff+x] + dc * dc * inv2sc2Strip[outOff+x]
                                            let wgt: Float = arg >= 12.0 ? 0 : (arg <= 0 ? sp : sp * expLut[Int(arg * expScale)])
                                            num[outOff+x] += yIn[j] * wgt
                                            den[outOff+x] += wgt
                                        }
                                    }
                                }
                            }
                            for r in 0..<rows {
                                let y = s0 + r, rowOff = y * w, srcOff = r * w
                                for x in 0..<w {
                                    let i = rowOff + x
                                    guard edit[i] > 0, leg[i] > 0 else { continue }
                                    let shadow = min(Float(1), max(Float(0), (160.0 - baseLuma(bb, i)) / 120.0))
                                    let gainY = (prefer ? 0.35 + 0.65 * shadow : 1.0) * baseKy * (texture ? (0.84 + 0.16 * shadow) : 1.0)
                                    let yFilt = num[srcOff+x] / den[srcOff+x]
                                    yOut[i] = yIn[i] + (yFilt - yIn[i]) * gainY * Float(blend.inside(i))
                                }
                            }
                        }
                    }
                    try p.rgba.withUnsafeBytes { raw in
                        let b = raw.bindMemory(to:UInt8.self)
                        try edit.withUnsafeBytes { eRaw in
                            let ed = eRaw.bindMemory(to:UInt8.self)
                            try output.withUnsafeMutableBytes { dst in
                                let dest = dst.bindMemory(to:UInt8.self)
                                let radC = level > 0.70 ? 4 : 3
                                let sigYC = Float(10.0 + 6.0 * level)
                                let sigCC = Float(32.0 + 30.0 * level)
                                let inv2yc2: Float = 1.0 / (2.0 * sigYC * sigYC)
                                let inv2cc2: Float = 1.0 / (2.0 * sigCC * sigCC)
                                let spCDen = Float(2.0 * pow(Double(radC) * 0.65, 2))
                                let baseKc = Float(0.55*level + 0.45*(1.0 - (1.0 - level)*(1.0 - level)))
                                let stripH = 128
                                let bPtr = b.baseAddress!
                                let bbPtr = bb.baseAddress!
                                let legPtr = leg.baseAddress!
                                let edPtr = ed.baseAddress!
                                let destPtr = dest.baseAddress!
                                for s0 in stride(from:0,to:h,by:stripH) {
                                    try check()
                                    let s1 = min(h, s0 + stripH)
                                    let rows = s1 - s0
                                    let chunks = min(rows, 8)
                                    yIn.withUnsafeBufferPointer { yInBuf in
                                        yOut.withUnsafeBufferPointer { yOutBuf in
                                            expLut.withUnsafeBufferPointer { lutBuf in
                                                let yInP = yInBuf.baseAddress!
                                                let yOutP = yOutBuf.baseAddress!
                                                let lutP = lutBuf.baseAddress!
                                                DispatchQueue.concurrentPerform(iterations: chunks) { chunk in
                                                    let r0 = s0 + rows * chunk / chunks
                                                    let r1 = s0 + rows * (chunk + 1) / chunks
                                                    for y in r0..<r1 {
                                                        let rowOff = y * w
                                                        for x in 0..<w {
                                                            let i = rowOff + x
                                                            guard edPtr[i] > 0 else { continue }
                                                            let q = i * 4
                                                            let r0v = Float(bPtr[q]), g0v = Float(bPtr[q+1]), b0v = Float(bPtr[q+2])
                                                            let yi = yInP[i]
                                                            var cr = r0v - yi, cg = g0v - yi, cb = b0v - yi
                                                            if doChroma && legPtr[i] > 0 {
                                                                let yg = yOutP[i]
                                                                var sr = cr, sg = cg, sb = cb, mass: Float = 1.0
                                                                let yLo = max(0, y - radC), yHi = min(h - 1, y + radC)
                                                                let xLo = max(0, x - radC), xHi = min(w - 1, x + radC)
                                                                for row in yLo...yHi {
                                                                    let dy = row - y, dy2sp = Float(dy*dy)
                                                                    let rOff = row * w
                                                                    for col in xLo...xHi {
                                                                        let j = rOff + col
                                                                        if j == i || legPtr[j] == 0 { continue }
                                                                        let dx = col - x
                                                                        let dyg = yOutP[j] - yg
                                                                        let jq = j * 4, yj = yInP[j]
                                                                        let nr = Float(bPtr[jq]) - yj, ng = Float(bPtr[jq+1]) - yj, nb = Float(bPtr[jq+2]) - yj
                                                                        let dr = nr - cr, dg = ng - cg, db = nb - cb
                                                                        let dc2 = (dr*dr + dg*dg + db*db) * (1.0 / 3.0)
                                                                        let arg = (dy2sp + Float(dx*dx)) / spCDen + dyg*dyg*inv2yc2 + dc2*inv2cc2
                                                                        let wgt: Float = arg >= 12.0 ? 0 : (arg <= 0 ? 1 : lutP[Int(arg * expScale)])
                                                                        sr += nr*wgt; sg += ng*wgt; sb += nb*wgt; mass += wgt
                                                                    }
                                                                }
                                                                let yb = 0.2126*Float(bbPtr[q]) + 0.7152*Float(bbPtr[q+1]) + 0.0722*Float(bbPtr[q+2])
                                                                let shadow = min(Float(1), max(Float(0), (160.0 - yb) / 120.0))
                                                                let gainC = (prefer ? 0.35 + 0.65 * shadow : 1.0)
                                                                let kc = min(Float(1.0), baseKc * (0.78 + 0.25 * shadow)) * gainC * Float(blend.inside(i))
                                                                cr += (sr / mass - cr) * kc
                                                                cg += (sg / mass - cg) * kc
                                                                cb += (sb / mass - cb) * kc
                                                            }
                                                            let yo = yOutP[i]
                                                            destPtr[q] = byte(Double(yo + cr))
                                                            destPtr[q+1] = byte(Double(yo + cg))
                                                            destPtr[q+2] = byte(Double(yo + cb))
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            return output
        }

        // Classic deblur-v1: strip-based multi-scale 3x3+5x5 gradient-coherence-gated Rec.709 sharpening.
        if mode == "deblur" {
            let range3 = (0...1020).map { exp(-Double($0*$0)/(32.0*45.0*45.0)) }
            let range5 = (0...1020).map { exp(-Double($0*$0)/(32.0*50.0*50.0)) }
            let sp3 = (0...2).map { exp(-Double($0)/2.0) }
            let sp5 = (0...8).map { exp(-Double($0)/4.5) }
            let gain = 3.40 * (0.48 * level + 0.52 * pow(level, 0.84))
            let stripH = 128
            var yStrip = [Double](repeating:0,count:(stripH + 4) * w)
            try p.rgba.withUnsafeBytes { raw in
                let b = raw.bindMemory(to:UInt8.self)
                try legal.withUnsafeBytes { lRaw in
                    let leg = lRaw.bindMemory(to:UInt8.self)
                    try output.withUnsafeMutableBytes { dst in
                        let dest = dst.bindMemory(to:UInt8.self)
                        for s0 in stride(from:0,to:h,by:stripH) {
                            try check()
                            let s1 = min(h, s0 + stripH)
                            let p0 = max(0, s0 - 2), p1 = min(h, s1 + 2)
                            for py in p0..<p1 {
                                let dstRow = (py - p0) * w, srcRow = py * w
                                for x in 0..<w {
                                    let q = (srcRow + x) * 4
                                    yStrip[dstRow + x] = luma709(Double(b[q]), Double(b[q+1]), Double(b[q+2]))
                                }
                            }
                            for y in s0..<s1 {
                                if y%8 == 0 { try check() }
                                let ym = max(0, y - 1), yp = min(h - 1, y + 1)
                                let yLo5 = max(0, y - 2), yHi5 = min(h - 1, y + 2)
                                let r0 = ym * w, r1 = y * w, r2 = yp * w
                                let sr0 = (ym - p0) * w, sr1 = (y - p0) * w, sr2 = (yp - p0) * w
                                for x in 0..<w {
                                    let i = r1 + x
                                    guard edit[i] > 0 else { continue }
                                    let l = yStrip[sr1 + x]
                                    var sum3 = 0.0, mass3 = 0.0, lo = l, hi = l
                                    let xm = max(0, x - 1), xp = min(w - 1, x + 1)
                                    for row in ym...yp {
                                        let dy = row - y, dy2 = dy * dy, rOff = row * w, sOff = (row - p0) * w
                                        for col in xm...xp {
                                            guard leg[rOff + col] > 0 else { continue }
                                            let z = yStrip[sOff + col]
                                            let dx = col - x
                                            let idx = min(1020, Int((abs(z - l) * 4.0).rounded()))
                                            let wgt = range3[idx] * sp3[dx*dx + dy2]
                                            sum3 += z * wgt; mass3 += wgt
                                            if z < lo { lo = z }
                                            if z > hi { hi = z }
                                        }
                                    }
                                    guard mass3 > 0.001 else { continue }
                                    var sum5 = 0.0, mass5 = 0.0
                                    let xLo5 = max(0, x - 2), xHi5 = min(w - 1, x + 2)
                                    for row in yLo5...yHi5 {
                                        let dy = row - y, dy2 = dy * dy, rOff = row * w, sOff = (row - p0) * w
                                        for col in xLo5...xHi5 {
                                            guard leg[rOff + col] > 0 else { continue }
                                            let z = yStrip[sOff + col]
                                            let dx = col - x
                                            let idx = min(1020, Int((abs(z - l) * 4.0).rounded()))
                                            let wgt = range5[idx] * sp5[dx*dx + dy2]
                                            sum5 += z * wgt; mass5 += wgt
                                        }
                                    }
                                    @inline(__always) func ly(_ fIdx: Int, _ sIdx: Int) -> Double { leg[fIdx] > 0 ? yStrip[sIdx] : l }
                                    let tl = ly(r0 + xm, sr0 + xm), tc = ly(r0 + x, sr0 + x), tr = ly(r0 + xp, sr0 + xp)
                                    let ml = ly(r1 + xm, sr1 + xm),                           mr = ly(r1 + xp, sr1 + xp)
                                    let bl = ly(r2 + xm, sr2 + xm), bc = ly(r2 + x, sr2 + x), br = ly(r2 + xp, sr2 + xp)
                                    let gx = (tr + 2.0*mr + br - tl - 2.0*ml - bl) * 0.125
                                    let gy = (bl + 2.0*bc + br - tl - 2.0*tc - tr) * 0.125
                                    let grad = hypot(gx, gy)
                                    let rng = hi - lo
                                    let mono = min(1.0, max(0.0, grad / (rng * 0.45 + 1e-6)))
                                    let tEdge = min(1.0, max(0.0, (rng - 5.0) / 12.0))
                                    let coh = min(1.0, max(0.0, (mono - 0.45) / 0.35))
                                    let gate = (0.10 + 0.90 * tEdge) * (0.05 + 0.95 * coh)
                                    let coreThr = 0.35 * (1.0 - 0.85 * tEdge * coh)
                                    let hp3 = l - sum3 / mass3
                                    let hp5 = mass5 > 0.001 ? (l - sum5 / mass5) : hp3
                                    let hp = 0.58 * hp3 + 0.42 * hp5
                                    let mag = abs(hp)
                                    let cored = mag > coreThr ? (hp > 0 ? mag - coreThr : -(mag - coreThr)) : 0.0
                                    let rawDelta = gain * gate * cored
                                    let hf = 0.22 + 0.72 * (tEdge * coh)
                                    let up = max(0.0, hi - l) * hf
                                    let dn = max(0.0, l - lo) * hf
                                    let d = min(up, max(-dn, rawDelta)) * blend.inside(i)
                                    let q = i*4
                                    dest[q] = byte(Double(b[q]) + d)
                                    dest[q+1] = byte(Double(b[q+1]) + d)
                                    dest[q+2] = byte(Double(b[q+2]) + d)
                                }
                            }
                        }
                    }
                }
            }
            return output
        }

        // Classic scratch-v1: exact discrete-circle spot geometry, dark-adaptive & desaturated-chroma contrast,
        // straight-ridge backbone bridging, endpoint discontinuity separation, and 0-px adjacentContact advisory.
        guard w>=5, h>=5 else { throw noContext }
        try p.rgba.withUnsafeBytes { raw in
            let b = raw.bindMemory(to:UInt8.self)
            @inline(__always) func rgb(_ i:Int)->C { C(Double(b[i*4]),Double(b[i*4+1]),Double(b[i*4+2])) }
            @inline(__always) func light(_ c:C)->Double { luma709(c.x,c.y,c.z) }
            @inline(__always) func sat(_ c:C)->Double { c.max() - c.min() }
            @inline(__always) func spotThr(_ bgL:Double)->Double {
                max(6.5, min(22.0, 0.19 * bgL + 0.4))
            }
            @inline(__always) func desatDarkDist(_ a:C,_ bg:C)->Double {
                let sa = sat(a), sb = sat(bg)
                guard sa <= 24.0, sb >= 45.0, sa < sb * 0.45, light(a) < light(bg) - 2.0 else { return 0.0 }
                let dx = a.x - bg.x, dy = a.y - bg.y, dz = a.z - bg.z
                return sqrt(dx*dx + dy*dy + dz*dz) * 0.42
            }
            var candidates = [UInt8](repeating:0,count:n)
            var spanH = [UInt8](repeating:0,count:n)
            var spanV = [UInt8](repeating:0,count:n)
            for (stride,along,size,rows,flag) in [(1,w,w,h,UInt8(1)),(w,1,h,w,UInt8(2))] {
                for row in 0..<rows {
                    if row%16 == 0 { try check() }
                    for x in 1..<size-1 {
                        let i = row*along+x*stride
                        guard legal[i]>0, legal[i-stride]>0 else { continue }
                        let a = rgb(i), u = rgb(i-stride), l = light(a), lu = light(u)
                        let aSat = sat(a)
                        guard aSat <= 60 else { continue }
                        let d0 = l - lu
                        let eff0 = max(abs(d0), desatDarkDist(a, u))
                        guard eff0 >= spotThr(lu) else { continue }
                        let innerTol = min(14.0, max(3.5, eff0 * 0.45))
                        for width in 1...min(13, size-x-1) {
                            let j = i + width*stride
                            guard legal[j]>0 else { break }
                            let v = rgb(j), lv = light(v)
                            let desatV = desatDarkDist(a, v)
                            if desatV < spotThr(lv) && abs(l - lv) <= innerTol && abs(v.x-a.x)+abs(v.y-a.y)+abs(v.z-a.z) < 55 { continue }
                            let bgL = (lu + lv) * 0.5
                            let thr = spotThr(bgL)
                            let dU = l - lu, dV = l - lv
                            let effU = max(abs(dU), desatDarkDist(a, u))
                            let effV = max(abs(dV), desatV)
                            guard dU * dV > 0, effU >= thr, effV >= thr else { break }
                            let bgDiff = abs(lu - lv)
                            guard bgDiff <= 36.0 else { break }
                            let bg = (u + v) * 0.5
                            let avgBgSat = (sat(u) + sat(v)) * 0.5
                            let meanBgSat = sat(bg)
                            let okSpotSat = aSat < avgBgSat * 0.85 + 4.0 || (aSat < 8.0 && abs(l - bgL) > 95.0)
                            guard okSpotSat else { break }
                            let okRidge = width <= 4 && abs(dU) >= 23.0 && abs(dV) >= 23.0 && bgDiff <= 26.0 &&
                                aSat <= 42.0 && (aSat < meanBgSat * 0.85 + 4.0 || (aSat < 8.0 && abs(l - bgL) > 95.0))
                            let bit: UInt8 = okRidge ? flag : (flag << 4)
                            for k in 0..<width {
                                let idx = i + k*stride
                                candidates[idx] |= bit
                                if flag == 1 {
                                    if spanH[idx] == 0 || UInt8(width) < spanH[idx] { spanH[idx] = UInt8(width) }
                                } else {
                                    if spanV[idx] == 0 || UInt8(width) < spanV[idx] { spanV[idx] = UInt8(width) }
                                }
                            }
                            break
                        }
                    }
                }
            }

            // Pass 2A: Verify elongated scratches (bit 4) and straight ridge backbones.
            var backbone = [UInt8](repeating:0,count:n)
            for y in 1..<h-1 {
                if y%16 == 0 { try check() }
                for x in 1..<w-1 {
                    let i = y*w+x
                    guard candidates[i] != 0 else { continue }
                    let l = light(rgb(i))
                    for (dx,dy,flag) in [(0,1,UInt8(1)),(1,0,UInt8(2))] where candidates[i]&(flag | (flag<<4)) != 0 {
                        var straight = 1, thinNeg = 0, thinPos = 0
                        let selfThin = (candidates[i] & flag) != 0
                        for sign in [-1,1] {
                            for step in 1...18 {
                                let xx = x + dx*sign*step, yy = y + dy*sign*step
                                guard xx>=0, yy>=0, xx<w, yy<h else { break }
                                let j = yy*w+xx
                                let cj = candidates[j]
                                if cj & (flag | (flag<<4)) != 0 && abs(light(rgb(j))-l) < 24 {
                                    straight += 1
                                    if cj & flag != 0 {
                                        if sign < 0 { thinNeg += 1 } else { thinPos += 1 }
                                    }
                                } else { break }
                            }
                        }
                        let bridged = selfThin ? (thinNeg + thinPos + 1 >= 15) : (thinNeg >= 3 && thinPos >= 3 && thinNeg + thinPos >= 12)
                        if straight >= 15 && bridged {
                            backbone[i] |= flag
                            candidates[i] |= 4
                            break
                        }
                        guard candidates[i] & flag != 0 else { continue }
                        let curSpan = flag == 1 ? Int(spanH[i]) : Int(spanV[i])
                        var length = 1, spanSum = curSpan, matched = 1
                        for sign in [-1,1] {
                            var drift = 0
                            for step in 1...18 {
                                var hit = false
                                for change in [0,-1,1] {
                                    let xx = x+dx*sign*step+dy*(drift+change)
                                    let yy = y+dy*sign*step+dx*(drift+change)
                                    guard xx>=0, yy>=0, xx<w, yy<h else { continue }
                                    let j = yy*w+xx
                                    if candidates[j]&flag != 0 && abs(light(rgb(j))-l)<32 {
                                        drift += change; hit = true
                                        let sp = flag == 1 ? Int(spanH[j]) : Int(spanV[j])
                                        spanSum += sp; matched += 1
                                        break
                                    }
                                }
                                if !hit { break }
                                length += 1
                            }
                        }
                        if length >= 15 {
                            let avgSpan = Double(spanSum) / Double(matched)
                            if Double(curSpan) <= avgSpan + 1.2 {
                                candidates[i] |= 4
                            }
                            break
                        }
                    }
                }
            }

            var hadContactAmbiguity = false
            // Pass 2A-End: Detect cross-section widening, lateral shifts, or abrupt narrow nubs
            // at straight-backbone endpoints; detach compact endpoint lobes before circular spot recovery.
            for (vertical, flag) in [(true, UInt8(1)), (false, UInt8(2))] {
                let alongSize = vertical ? h : w
                let perpSize = vertical ? w : h
                @inline(__always) func idxAt(_ a: Int, _ c: Int) -> Int {
                    vertical ? (a * w + c) : (c * w + a)
                }
                func crossBounds(_ a: Int, _ seed: Int, _ refL: Double) -> (Int, Int)? {
                    guard a >= 0, a < alongSize, seed >= 0, seed < perpSize else { return nil }
                    let sIdx = idxAt(a, seed)
                    guard legal[sIdx] > 0, candidates[sIdx] != 0, abs(light(rgb(sIdx)) - refL) < 20 else { return nil }
                    var lo = seed, hi = seed
                    while lo > 0 && seed - lo < 14 {
                        let k = idxAt(a, lo - 1)
                        if legal[k] > 0 && candidates[k] != 0 && abs(light(rgb(k)) - refL) < 20 { lo -= 1 } else { break }
                    }
                    while hi + 1 < perpSize && hi - seed < 14 {
                        let k = idxAt(a, hi + 1)
                        if legal[k] > 0 && candidates[k] != 0 && abs(light(rgb(k)) - refL) < 20 { hi += 1 } else { break }
                    }
                    return (lo, hi)
                }
                for a0 in 1..<alongSize-1 {
                    if a0 % 16 == 0 { try check() }
                    var c = 1
                    while c < perpSize - 1 {
                        let p0 = idxAt(a0, c)
                        guard backbone[p0] & flag != 0, legal[p0] > 0 else { c += 1; continue }
                        let refL = light(rgb(p0))
                        guard let (bLo, bHi) = crossBounds(a0, c, refL) else { c += 1; continue }
                        let bW = bHi - bLo + 1
                        c = bHi + 1
                        guard bW >= 1 && bW <= 4 else { continue }
                        var allBackbone = true
                        for cc in bLo...bHi {
                            if backbone[idxAt(a0, cc)] & flag == 0 { allBackbone = false; break }
                        }
                        guard allBackbone else { continue }
                        for endSign in [-1, 1] {
                            let aNext = a0 + endSign
                            guard aNext >= 0, aNext < alongSize else { continue }
                            var seeds = [(Int, Int)]()
                            var nextSameExact = true
                            for cc in bLo...bHi {
                                let k = idxAt(aNext, cc)
                                if legal[k] > 0 && candidates[k] != 0 && abs(light(rgb(k)) - refL) < 20 {
                                    seeds.append((aNext, cc))
                                } else {
                                    nextSameExact = false
                                }
                            }
                            guard !seeds.isEmpty else { continue }
                            if nextSameExact {
                                var widened = false
                                if bLo > 0 {
                                    let kl = idxAt(aNext, bLo - 1)
                                    if legal[kl] > 0 && candidates[kl] != 0 && abs(light(rgb(kl)) - refL) < 20 { widened = true }
                                }
                                if !widened && bHi + 1 < perpSize {
                                    let kr = idxAt(aNext, bHi + 1)
                                    if legal[kr] > 0 && candidates[kr] != 0 && abs(light(rgb(kr)) - refL) < 20 { widened = true }
                                }
                                guard widened else { continue }
                            }
                            var uniformOk = true
                            for step in 1...10 {
                                let aa = a0 - endSign * step
                                guard aa >= 0, aa < alongSize else { uniformOk = false; break }
                                guard let (sLo, sHi) = crossBounds(aa, bLo, refL), sLo == bLo, sHi == bHi else {
                                    uniformOk = false; break
                                }
                                for cc in bLo...bHi {
                                    if backbone[idxAt(aa, cc)] & flag == 0 { uniformOk = false; break }
                                }
                                if !uniformOk { break }
                            }
                            guard uniformOk else { continue }
                            var queue = seeds
                            var visited = Set<Int>(seeds.map { idxAt($0.0, $0.1) })
                            var tipPixels = [Int]()
                            var head = 0
                            var maxStep = 1, minPerp = bHi, maxPerp = bLo, aNextCount = 0
                            var overflow = false
                            while head < queue.count {
                                let (aa, cc) = queue[head]; head += 1
                                let step = (aa - a0) * endSign
                                if step > 11 || cc < bLo - 12 || cc > bHi + 12 || visited.count > 196 {
                                    overflow = true; break
                                }
                                let idx = idxAt(aa, cc)
                                tipPixels.append(idx)
                                if step > maxStep { maxStep = step }
                                if step == 1 { aNextCount += 1 }
                                if cc < minPerp { minPerp = cc }
                                if cc > maxPerp { maxPerp = cc }
                                for (da, dc) in [(endSign, 0), (-endSign, 0), (0, -1), (0, 1)] {
                                    let na = aa + da, nc = cc + dc
                                    guard na >= 0, na < alongSize, nc >= 0, nc < perpSize else { continue }
                                    let nStep = (na - a0) * endSign
                                    guard nStep >= 1 else { continue }
                                    let nIdx = idxAt(na, nc)
                                    guard !visited.contains(nIdx), legal[nIdx] > 0, candidates[nIdx] != 0,
                                          abs(light(rgb(nIdx)) - refL) < 20 else { continue }
                                    visited.insert(nIdx)
                                    queue.append((na, nc))
                                }
                            }
                            guard !overflow, !tipPixels.isEmpty else { continue }
                            let tipSpan = maxPerp - minPerp + 1
                            let widenedLobe = tipSpan > bW && maxStep <= tipSpan + 2 && maxStep <= 11
                            var shiftedLobe = false
                            if !widenedLobe && tipSpan == bW && bW >= 3 && (minPerp < bLo || maxPerp > bHi) && maxStep >= 2 && maxStep <= bW {
                                let shiftDir = minPerp < bLo ? -1 : 1
                                var slantedLine = false
                                for step in 11...40 {
                                    let aa = a0 - endSign * step
                                    guard aa >= 0, aa < alongSize else { break }
                                    guard let (sLo, sHi) = crossBounds(aa, bLo, refL) else { break }
                                    if sLo == bLo && sHi == bHi { continue }
                                    if sLo == bLo - shiftDir && sHi == bHi - shiftDir { slantedLine = true }
                                    break
                                }
                                if !slantedLine { shiftedLobe = true }
                            }
                            let narrowNub = bW >= 2 && maxStep <= 2 && minPerp >= bLo && maxPerp <= bHi && aNextCount < bW && tipPixels.count <= bW
                            guard widenedLobe || shiftedLobe || narrowNub else { continue }
                            var tipEdited = false
                            for idx in tipPixels {
                                backbone[idx] &= ~flag
                                candidates[idx] &= ~UInt8(4)
                                if edit[idx] > 0 { tipEdited = true }
                            }
                            if tipEdited { hadContactAmbiguity = true }
                        }
                    }
                }
            }

            // Pass 2B: Trim short non-backbone side protrusions attached to a straight ridge.
            var trimMark = [UInt8](repeating:0,count:n)
            for y in 1..<h-1 {
                for x in 1..<w-1 {
                    let i = y*w+x
                    guard candidates[i] & 4 != 0, backbone[i] == 0 else { continue }
                    let l = light(rgb(i))
                    if candidates[i] & 1 != 0 {
                        var adjBackbone = false
                        for sx in [-1, 1] {
                            if x+sx >= 0 && x+sx < w && backbone[y*w+x+sx] & 1 != 0 { adjBackbone = true; break }
                        }
                        if adjBackbone {
                            var vRun = 1
                            for sgn in [-1, 1] {
                                for k in 1...6 {
                                    let ny = y + sgn*k
                                    if ny >= 0 && ny < h && candidates[ny*w+x] != 0 && abs(light(rgb(ny*w+x))-l)<20 { vRun += 1 }
                                    else { break }
                                }
                            }
                            if vRun <= 3 { trimMark[i] = 1 }
                        }
                    }
                    if candidates[i] & 2 != 0 && trimMark[i] == 0 {
                        var adjBackbone = false
                        for sy in [-1, 1] {
                            if y+sy >= 0 && y+sy < h && backbone[(y+sy)*w+x] & 2 != 0 { adjBackbone = true; break }
                        }
                        if adjBackbone {
                            var hRun = 1
                            for sgn in [-1, 1] {
                                for k in 1...6 {
                                    let nx = x + sgn*k
                                    if nx >= 0 && nx < w && candidates[y*w+nx] != 0 && abs(light(rgb(y*w+nx))-l)<20 { hRun += 1 }
                                    else { break }
                                }
                            }
                            if hRun <= 3 { trimMark[i] = 1 }
                        }
                    }
                }
            }
            for i in 0..<n where trimMark[i] != 0 {
                candidates[i] &= ~UInt8(4)
                if edit[i] > 0 { hadContactAmbiguity = true }
            }

            // Pass 2C: Compact circular dust spot detection (bit 8) + 0-px ridge-occluded lobe handling.
            let dirs8 = [(1,0),(-1,0),(0,1),(0,-1),(1,1),(-1,-1),(1,-1),(-1,1)]
            for y in 1..<h-1 {
                if y%16 == 0 { try check() }
                for x in 1..<w-1 {
                    let i = y*w+x
                    guard candidates[i] != 0 else { continue }
                    let a = rgb(i), l = light(a)
                    let aSat = sat(a)
                    var radii = [Int](repeating:0,count:8)
                    var extL = [Double](repeating:0,count:8)
                    var extSat = [Double](repeating:0,count:8)
                    var intSpread = 0.0
                    var hitRidge = [Bool](repeating:false,count:8)
                    var closed = 0, ridgeHits = 0
                    var posCount = 0, negCount = 0
                    let centerIsRidge = (candidates[i] & 4 != 0) || (backbone[i] != 0)
                    for (di, (dx, dy)) in dirs8.enumerated() {
                        var maxIntDiff = 0.0
                        for r in 1...7 {
                            let xx = x + r*dx, yy = y + r*dy
                            guard xx>=0, yy>=0, xx<w, yy<h, legal[yy*w+xx]>0 else { break }
                            let j = yy*w+xx
                            let c = rgb(j), z = light(c)
                            let dz = abs(l - z)
                            if !centerIsRidge && backbone[j] != 0 && dz < 15.0 {
                                hitRidge[di] = true
                                break
                            }
                            let thr = spotThr(z)
                            let desatD = desatDarkDist(a, c)
                            let effDz = max(dz, desatD)
                            if desatD < thr && dz <= 14.0 && candidates[j] != 0 && (candidates[j] & 4 == 0) {
                                maxIntDiff = max(maxIntDiff, dz)
                                continue
                            }
                            if effDz >= thr && maxIntDiff <= max(5.0, effDz * 0.44) {
                                let prevJ = (yy - dy)*w + (xx - dx)
                                let prevC = rgb(prevJ)
                                let stepJump = max(abs(z - light(prevC)), desatDarkDist(prevC, c))
                                if stepJump >= max(6.0, effDz * 0.62) {
                                    radii[di] = r; extL[di] = z; extSat[di] = sat(c); closed += 1
                                    if l > z { posCount += 1 } else { negCount += 1 }
                                    intSpread = max(intSpread, maxIntDiff)
                                }
                                break
                            }
                            if dz <= 14.0 {
                                maxIntDiff = max(maxIntDiff, dz)
                                if !centerIsRidge && candidates[j] & 4 != 0 { hitRidge[di] = true }
                                continue
                            }
                            break
                        }
                        if radii[di] == 0 && hitRidge[di] { ridgeHits += 1 }
                    }
                    if closed == 8 && (posCount == 8 || negCount == 8) {
                        let r = radii[0]
                        guard r >= 1, r <= 6 else { continue }
                        guard radii[1] == r && radii[2] == r && radii[3] == r else { continue }
                        let rd = radii[4]
                        guard radii[5] == rd && radii[6] == rd && radii[7] == rd else { continue }
                        let dLo = max(1, Int(floor(Double(max(1, r - 1)) / sqrt(2.0))) + 1)
                        let dHi = max(dLo, Int(ceil(Double(r) / sqrt(2.0))))
                        guard rd >= dLo && rd <= dHi else { continue }
                        let sortedExt = extL.sorted()
                        let medExt = (sortedExt[3] + sortedExt[4]) * 0.5
                        let minJump = min(abs(l - sortedExt[0]), abs(l - sortedExt[7]))
                        let extRange = sortedExt[7] - sortedExt[0]
                        let coreSpread = min(sortedExt[5] - sortedExt[0], min(sortedExt[6] - sortedExt[1], sortedExt[7] - sortedExt[2]))
                        let trim7Spread = min(sortedExt[6] - sortedExt[0], sortedExt[7] - sortedExt[1])
                        let medSat = extSat.sorted()[4]
                        let strongDesat = aSat <= 24.0 && medSat >= 45.0 && aSat < medSat * 0.45 && negCount == 8 && extRange < 12.0 && intSpread <= 4.0
                        guard strongDesat || extRange < 26 || (coreSpread < 26 && minJump >= 18) || (extRange < 40 && minJump >= 26 && intSpread <= 14) || (r >= 3 && trim7Spread < 8.0 && minJump >= 9.0 && intSpread <= 2.0) else { continue }
                        guard aSat < medSat * 0.88 + 4.0 || (aSat < 8.0 && abs(l - medExt) > 95.0) else { continue }
                        guard r > 1 || (abs(l - medExt) > 95 && (l <= 12 || l >= 243)) else { continue }
                        if minJump < 16 && !strongDesat {
                            guard (extRange < 14 || (r >= 3 && trim7Spread < 8.0 && intSpread <= 2.0)) && intSpread <= 4.0 else { continue }
                        }
                        let rad2 = Double(r - 1) + 0.55
                        let lim2 = rad2 * rad2
                        for v in (1-r)..<r {
                            for u in (1-r)..<r where Double(u*u + v*v) <= lim2 {
                                let xx = x + u, yy = y + v
                                guard xx>=0, yy>=0, xx<w, yy<h else { continue }
                                let j = yy*w+xx
                                if candidates[j] != 0 && abs(light(rgb(j)) - l) <= max(5.0, minJump * 0.45) {
                                    candidates[j] |= 8
                                }
                            }
                        }
                    } else if !centerIsRidge && ridgeHits >= 1 && closed >= 5 && closed + ridgeHits == 8 && (posCount == closed || negCount == closed) {
                        var cRadii = [Int]()
                        for k in 0..<4 where radii[k] > 0 { cRadii.append(radii[k]) }
                        guard cRadii.count >= 3 else { continue }
                        let r = cRadii[0]
                        guard r >= 2, r <= 6, cRadii.allSatisfy({ $0 == r }) else { continue }
                        let dLo = max(1, Int(floor(Double(r - 1) / sqrt(2.0))) + 1)
                        let dHi = max(dLo, Int(ceil(Double(r) / sqrt(2.0))))
                        var dVals = [Int]()
                        for k in 4..<8 where radii[k] > 0 { dVals.append(radii[k]) }
                        guard !dVals.isEmpty, dVals.allSatisfy({ $0 == dVals[0] && $0 >= dLo && $0 <= dHi }) else { continue }
                        var closedExt = [Double]()
                        for k in 0..<8 where radii[k] > 0 { closedExt.append(extL[k]) }
                        closedExt.sort()
                        guard closedExt.last! - closedExt.first! < 20 else { continue }
                        let medExt = closedExt[closedExt.count / 2]
                        guard abs(l - medExt) >= 24 else { continue }
                        if edit[i] > 0 { hadContactAmbiguity = true }
                        let rad2 = Double(r - 1) + 0.55
                        let lim2 = rad2 * rad2
                        for v in (1-r)..<r {
                            for u in (1-r)..<r where Double(u*u + v*v) <= lim2 {
                                let xx = x + u, yy = y + v
                                guard xx>=0, yy>=0, xx<w, yy<h else { continue }
                                let j = yy*w+xx
                                if candidates[j] != 0 && backbone[j] == 0 && abs(light(rgb(j)) - l) < 15 {
                                    candidates[j] &= ~UInt8(4)
                                    candidates[j] |= 8
                                }
                            }
                        }
                    }
                }
            }

            if !hadContactAmbiguity {
                outerContact: for y in 1..<h-1 {
                    for x in 1..<w-1 {
                        let i = y*w+x
                        guard edit[i] > 0 else { continue }
                        if candidates[i] & 4 != 0 {
                            let l = light(rgb(i))
                            for (dx, dy) in [(1,0),(-1,0),(0,1),(0,-1)] {
                                let j = (y+dy)*w + (x+dx)
                                if candidates[j] & 8 != 0 && abs(light(rgb(j)) - l) < 15 {
                                    hadContactAmbiguity = true; break outerContact
                                }
                            }
                        }
                    }
                }
            }
            if hadContactAmbiguity { advisory = true }

            // Pass 3: Donor interpolation (excluding candidates[] and legal[]==0; clean pixels in selection stay usable).
            try output.withUnsafeMutableBytes { dst in
                let dest = dst.bindMemory(to:UInt8.self)
                let gain = 1.0 - pow(1.0 - level, 3.0)
                let scratchOnly = f.keepRules.contains("scratchOnly")
                let dustOnly = f.keepRules.contains("dustOnly")
                for y in 0..<h {
                    if y%4 == 0 { try check() }
                    for x in 0..<w {
                        let i = y*w+x
                        guard edit[i] > 0 else { continue }
                        let shape = candidates[i] & 12
                        guard shape != 0 else { continue }
                        if scratchOnly && shape != 4 { continue }
                        if dustOnly && shape != 8 { continue }
                        let a = rgb(i), l = light(a)
                        var sum = C.zero, wSum = 0.0, votes = 0
                        var fallbackSum = C.zero, fallbackVotes = 0
                        let maxR = manual ? 32 : 16
                        for (dx,dy) in [(1,0),(0,1),(1,1),(1,-1)] {
                            let d = dy*w+dx
                            var c1 = C.zero, c2 = C.zero
                            var r1 = 0, r2 = 0
                            for sign in [-1,1] {
                                for r in 1...maxR {
                                    let xx = x + r*sign*dx, yy = y + r*sign*dy
                                    guard xx>=0, xx<w, yy>=0, yy<h else { break }
                                    let j = i + sign*r*d
                                    guard legal[j] > 0 else { break }
                                    if candidates[j] != 0 { continue }
                                    if sign < 0 { c1 = rgb(j); r1 = r } else { c2 = rgb(j); r2 = r }
                                    break
                                }
                            }
                            if r1 > 0 && r2 > 0 {
                                let l1 = light(c1), l2 = light(c2)
                                let bgL = (l1 + l2) * 0.5
                                let thr = max(6.5, min(20.0, 0.19 * bgL + 0.5))
                                if abs(l1 - l2) <= 26 && abs(l - bgL) >= thr {
                                    let t = Double(r1) / Double(r1 + r2)
                                    let interp = c1 * (1.0 - t) + c2 * t
                                    let invD = 1.0 / Double(r1 + r2)
                                    sum += interp * invD; wSum += invD; votes += 1
                                } else if (l - l1) * (l - l2) > 0 && min(abs(l - l1), abs(l - l2)) >= thr {
                                    let closer = r1 <= r2 ? c1 : c2
                                    fallbackSum += closer; fallbackVotes += 1
                                }
                            }
                        }
                        let targetColor: C
                        if votes >= 1 {
                            targetColor = sum / wSum
                        } else if fallbackVotes >= 1 {
                            targetColor = fallbackSum / Double(fallbackVotes)
                        } else {
                            continue
                        }
                        let delta = (targetColor - a) * gain * blend.inside(i)
                        let value = a + delta
                        for k in 0..<3 { dest[4*i+k] = byte(value[k]) }
                    }
                }
            }
        }
        return output
    }
}

extension LocalRaster {
    private static func adjust(_ p:LocalPixels,_ step:Object,_ edit:Data,_ legal:Data,
                               _ check:LocalCheck) throws -> Data {
        guard let controls = step["controls"] as? [Object], let baseline = step["baseline"] as? [Object],
              controls.count == baseline.count, !controls.isEmpty else { throw AIError.invalid }
        // Face-only actions cannot bypass F, including manual face rectangles.
        guard let kind = step["kind"] as? String, ["global-color","adjust-face"].contains(kind)
        else { throw unsupported }
        let keys = ["brightness":0,"temperature":1,"saturation":2,"contrast":5,"highlights":6,"shadows":7,"exposure":9]
        var from = [Int](repeating:0,count:10), to = from, pro = Object()
        for (c,b) in zip(controls,baseline) {
            guard let key = c["key"] as? String, key == b["key"] as? String,
                  let a = LocalResult.integer(b["value"],-100...100),
                  let v = LocalResult.integer(c["value"],-100...100) else { throw AIError.invalid }
            if let i = keys[key] { from[i] = a; to[i] = v }
            else if key == "clarity" || key == "vibrance" {
                guard a == 0 || a == v else { throw unsupported }
                if a != v { pro[key] = v }
            } else { throw AIError.invalid }
        }
        let color = try Color(localFrom:from,to:to)
        var result = p.rgba
        try result.withUnsafeMutableBytes { raw in
            let b = raw.bindMemory(to:UInt8.self)
            for y in 0..<p.height {
                if y%16 == 0 { try check() }
                color.apply(b.baseAddress!+4*y*p.width,count:p.width,jpeg:false)
                for i in y*p.width..<(y+1)*p.width where edit[i] == 0 || (!pro.isEmpty && legal[i] == 0) {
                    for k in 0..<4 { b[4*i+k] = pro.isEmpty ? p.rgba[4*i+k]:0 }
                }
            }
        }
        if !pro.isEmpty {
            let im = try AIGenImage.bitmap(result,p.width,p.height)
            let rendered = try Pro.render(im,v:[Int](repeating:0,count:10),pro:pro,jpeg:false)
            result = try AIGenImage.raster(rendered,p.width,p.height)
            for i in 0..<edit.count where legal[i] == 0 {
                for k in 0..<4 { result[4*i+k] = p.rgba[4*i+k] }
            }
        }
        return result
    }
}

extension LocalRaster {
    static func fill(_ plane:inout Data,_ w:Int,_ r:[Int],_ check:LocalCheck) throws {
        try plane.withUnsafeMutableBytes { raw in
            for y in r[1]..<r[1]+r[3] {
                if y%32 == 0 { try check() }
                memset(raw.baseAddress!+y*w+r[0],255,r[2])
            }
        }
    }

    static func frame(_ base:LocalBase,_ scene:LocalScene,_ plan:Object,_ check:LocalCheck) throws -> LocalFrame {
        guard let steps = plan["steps"] as? [Object], (1...12).contains(steps.count),
              let rules = plan["keepRules"] as? [String] else { throw AIError.invalid }
        let p = base.pixels, w = p.width, h = p.height, n = try count(w,h)
        try budget(35*n+128*1024*1024)
        var locked = scene.persistent, manual:Data?, selection:Data?
        let all = Data(repeating:255,count:n)
        var cache = [String:Data](), targets = [String:Data]()
        func person(_ key:String) throws -> UInt8 {
            guard scene.persons.contains(key), let id = scene.labels.firstIndex(of:key),
                  !scene.matte.isEmpty, let box = scene.faceTargets[key] else { throw unsupported }
            if key.hasPrefix("m") {
                let i = (box[1]+box[3]/2)*w+box[0]+box[2]/2
                if scene.owners[i] != 0 { return scene.owners[i] }
            }
            return UInt8(id+1)
        }
        let labels = Set(steps.compactMap { ($0["params"] as? Object)?["targetLabel"] as? String ?? $0["targetLabel"] as? String }.filter{$0 != "global"})
        guard labels.count<=1 else { throw unsupported }
        if rules.contains("background") || rules.contains("otherPeople") || rules.contains("clothes") || rules.contains("skinTone") {
            guard !scene.matte.isEmpty else { throw unsupported }
            let id:UInt8
            if rules.contains("otherPeople") {
                guard let label = labels.first else { throw unsupported }
                id = try person(label)
            } else { id = 0 }
            for i in 0..<n {
                if i%65536 == 0 { try check() }
                if (rules.contains("background") && scene.matte[i]<192) ||
                   (id>0 && scene.matte[i]>0 && scene.owners[i] != id) ||
                   ((rules.contains("clothes") || rules.contains("skinTone")) && scene.matte[i]>0) { locked[i] = 255 }
            }
        }
        for (offset,step) in steps.enumerated() {
            try check()
            let key = String(offset+1)
            let params = step["params"] as? Object ?? [:]
            let task = step["task"] as? String
            let label = params["targetLabel"] as? String ?? step["targetLabel"] as? String ?? "global"
            var scope = params["scope"] as? String ?? (label == "global" ? "full":"person")
            if task != "adjust" {
                guard let s = params["selection"] as? Object,let m = params["protection"] as? Object,
                      s.isEmpty || Set(s.keys)==["ops"],m.isEmpty || Set(m.keys)==["ops"],
                      let feather = LocalResult.integer(params["featherPx"],0...64),
                      let draft = try? AIGenCodec.validateMask(["task":"generativeRemove","selection":s,
                          "protection":m,"outsideProtection":false,"featherPx":feather]) else { throw AIError.invalid }
                var brush = try AIGenImage.Mask(w,h)
                try brush.paint(draft.protection)
                guard manual == nil || manual == brush.bytes else { throw AIError.invalid }
                manual = brush.bytes
                if task == "remove" { scope = "selection" }
                if scope == "selection" {
                    var target = try AIGenImage.Mask(w,h)
                    try target.paint(draft.selection)
                    guard selection == nil || selection == target.bytes else { throw AIError.invalid }
                    if selection == nil { selection = target.bytes }
                    targets[key] = selection
                    continue
                }
                guard s.isEmpty,feather==0 else { throw AIError.invalid }
            } else if ["portrait-skin","portrait-reshape"].contains(step["kind"] as? String ?? "") {
                guard let box = scene.faceTargets[label] else { throw unsupported }
                var mask = Data(count:n)
                try fill(&mask,w,box,check)
                targets[key] = mask
                continue
            }
            if scope == "full" || (scope == "shadows" && params["shadowPolicy"] as? String == "prefer") {
                targets[key] = all
                continue
            }
            let name = scope+"/"+label
            if let cached = cache[name] { targets[key] = cached; continue }
            var mask = Data(count:n)
            let id:UInt8 = scope == "person" ? try person(label):0
            if scope == "background" && scene.matte.isEmpty { throw unsupported }
            for i in 0..<n {
                if i%65536 == 0 { try check() }
                switch scope {
                case "shadows":
                    if Int(p.rgba[4*i])+2*Int(p.rgba[4*i+1])+Int(p.rgba[4*i+2])<640 { mask[i] = 255 }
                case "person": if scene.owners[i] == id { mask[i] = 255 }
                case "background": if scene.matte[i] == 0 { mask[i] = 255 }
                default: throw AIError.invalid
                }
            }
            cache[name] = mask; targets[key] = mask
        }
        targets["manual"] = manual ?? Data(count:n)
        let combined = try union(locked,scene.automatic,check)
        let frozen = LocalBase(pixels:p,originDigest:base.originDigest,protection:combined)
        var result = LocalFrame(base:frozen,automatic:scene.automatic,locked:locked,persistent:scene.persistent,
                                boxes:scene.boxes,targets:targets)
        result.keepRules = rules
        return result
    }
}
