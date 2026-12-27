import Foundation

// baseline/colors.js processColor uses straight 8-bit sRGB and Uint8ClampedArray.
struct Color {
    private let bias, contrast, saturation, gain, warm, tint, highlights, shadows: Double

    init(_ raw: Any?) throws {
        guard let numbers = raw as? [NSNumber], numbers.count == 10,
              numbers.allSatisfy(validNumber) else { throw Failure("需要十个 −100 至 100 的整数。") }
        let v = numbers.map(\.doubleValue)
        bias = v[0] * 0.89
        contrast = 1 + v[5] / 100
        saturation = 1 + v[2] / 100
        gain = exp2(v[9] / 50)
        warm = v[1] * 0.55
        tint = v[8] * 0.36
        highlights = v[6]
        shadows = v[7]
    }

    private func byte(_ x: Double) -> UInt8 {
        UInt8(min(255, max(0, x)).rounded(.toNearestOrEven))
    }

    func apply(_ p: UnsafeMutablePointer<UInt8>, count: Int, jpeg: Bool) {
        let a = gain * contrast * saturation
        let red = (warm + tint * 0.4) * saturation
        let green = tint * saturation
        let blue = (-warm + tint * 0.4) * saturation
        for j in stride(from: 0, to: count * 4, by: 4) {
            let alpha = Int(p[j+3])
            if alpha == 0 {
                if jpeg { p[j] = 255; p[j+1] = 255; p[j+2] = 255; p[j+3] = 255 }
                continue
            }
            // The bitmap context uses premultiplied RGBA.
            let scale = 255.0 / Double(alpha)
            let r = (Double(p[j]) * scale).rounded()
            let g = (Double(p[j+1]) * scale).rounded()
            let b = (Double(p[j+2]) * scale).rounded()
            let y = 0.2126*r + 0.7152*g + 0.0722*b
            let t = y / 255
            let l = ((y*gain - 128)*contrast + 128) + bias*4*t*(1-t)
                + 0.84*(highlights*t*t + shadows*(1-t)*(1-t))
            p[j] = byte(l + (r-y)*a + red)
            p[j+1] = byte(l + (g-y)*a - green)
            p[j+2] = byte(l + (b-y)*a + blue)
            if alpha < 255 {
                let white = jpeg ? 255 - alpha : 0
                for k in j...j+2 { p[k] = UInt8((Int(p[k])*alpha + 127)/255 + white) }
                if jpeg { p[j+3] = 255 }
            }
        }
    }
}

extension Color {
    // Apply only the requested displacement to the already developed frame.
    // Contrast and saturation are gains, not additive offsets.
    init(localFrom from:[Int], to:[Int]) throws {
        _ = try Color(from)
        _ = try Color(to)
        func change(_ i:Int)->Double { Double(to[i]-from[i]) }
        func ratio(_ i:Int) throws -> Double {
            if from[i] == to[i] { return 1 }
            guard from[i] != -100 else { throw LocalRaster.unsupported }
            return Double(100+to[i])/Double(100+from[i])
        }
        bias = change(0)*0.89
        contrast = try ratio(5)
        saturation = try ratio(2)
        gain = exp2(change(9)/50)
        warm = change(1)*0.55
        tint = 0
        highlights = change(6)
        shadows = change(7)
    }
}
