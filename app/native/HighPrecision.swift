import Foundation
import CoreGraphics
import ImageIO

/// SDR only. The caller validates the container/ICC, applies orientation at source
/// depth, and normalizes neutral professional settings to nil. No 8-bit proxy is
/// accepted in place of the decoded original by the export path.
enum HighPrecision {
    private static let targets: [String: CFString] = [
        "srgb": CGColorSpace.sRGB, "displayP3": CGColorSpace.displayP3,
        "adobeRGB": CGColorSpace.adobeRGB1998
    ]

    // A profile whose description alone has changed can compare unequal yet
    // need no transform. Quartz then returns nil conversion info. Check an
    // actual calibrated color conversion before rejecting the pair. The draw
    // still uses both profiles and never assumes that samples are identical.
    static func canRender(_ source: CGColorSpace, to target: CGColorSpace) -> Bool {
        if CFEqual(source, target) || CGColorConversionInfo(src: source, dst: target) != nil { return true }
        guard source.model == .rgb, target.model == .rgb, source.copyICCData() != nil,
              target.copyICCData() != nil,
              let probe = CGColor(colorSpace: source, components: [0.25, 0.5, 0.75, 1]) else { return false }
        return probe.converted(to: target, intent: .relativeColorimetric, options: nil) != nil
    }

    private static func check(_ image: CGImage) throws -> CGColorSpace {
        let w = image.width, h = image.height
        guard w > 0, h > 0, max(w, h) <= 65500, w*h <= 80_000_000 else {
            throw Failure("高精度原片最多 8000 万像素，长边不超过 65500。")
        }
        guard !image.isMask, let space = image.colorSpace,
              space.model == .rgb || space.model == .monochrome else {
            throw Failure("无法识别高精度原片的颜色空间，请使用带 RGB 描述文件的照片。")
        }
        let rangeError = Failure("本批仅支持 SDR，无法保留 HDR 或浮点原片的亮度范围。请先转为 SDR。")
        guard !CGColorSpaceUsesITUR_2100TF(space),
              !image.bitmapInfo.contains(.floatComponents) else { throw rangeError }
        if #available(macOS 15, *), image.contentHeadroom > 1 { throw rangeError }
        guard [8, 10, 16].contains(image.bitsPerComponent) else {
            throw Failure("高精度处理仅支持每通道 8、10 或 16 位整数原片。")
        }
        return space
    }

    static func render(_ image: CGImage, v: Any?, pro: Any?, output: String, preview: Bool) throws -> CGImage {
        guard let name = targets[output], let target = CGColorSpace(name: name) else {
            throw Failure("请选择 sRGB、Display P3 或 Adobe RGB 目标色彩空间。")
        }
        guard pro == nil || pro is NSNull || (pro as? Object)?.isEmpty == true else {
            throw Failure("高精度处理暂仅支持基础调色，请先关闭专业调整和图层。")
        }
        let edit = try Basic(v)
        let source = try check(image)
        let scale = preview ? min(1.0, 1600.0 / Double(max(image.width, image.height))) : 1
        let w = max(1, Int((Double(image.width)*scale).rounded()))
        let h = max(1, Int((Double(image.height)*scale).rounded()))
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let alpha: CGImageAlphaInfo = opaque ? .noneSkipLast : .premultipliedLast
        let flags = CGBitmapInfo.byteOrder16Little.rawValue | alpha.rawValue
        guard let dst = CGContext(data: nil, width: w, height: h, bitsPerComponent: 16,
                                  bytesPerRow: w*8, space: target, bitmapInfo: flags) else {
            throw Failure("内存不足，无法分配高精度成片。")
        }
        dst.setBlendMode(.copy)
        dst.setRenderingIntent(.relativeColorimetric)
        dst.interpolationQuality = scale == 1 ? .none : .high

        // Fuse the two profile conversions when there is no intervening edit.
        // In particular, keep the identity exactly lossless for 16-bit RGB.
        if edit.neutral {
            guard canRender(source, to: target) else {
                throw Failure("原片的色彩配置无法转换到目标空间。")
            }
            dst.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        } else {
            // Extended P3 uses the same primaries and transfer curve as Display P3.
            // Keep out-of-gamut SDR values until the final target conversion.
            guard let work = CGColorSpace(name: CGColorSpace.extendedDisplayP3),
                  canRender(source, to: work),
                  canRender(work, to: target) else {
                throw Failure("无法建立原片、Display P3 和目标空间之间的颜色转换。")
            }
            // No spatial filter in the adjustment. Use whole scanlines and never
            // split the preview resample across strips (avoid interpolation seams).
            let rows = scale == 1 ? max(1, 1_048_576/w) : h
            let format = CGBitmapInfo.byteOrder32Little.rawValue | CGBitmapInfo.floatComponents.rawValue
                | CGImageAlphaInfo.premultipliedLast.rawValue
            for y in stride(from: 0, to: h, by: rows) {
                try autoreleasepool {
                    let count = min(rows, h-y)
                    let part = count == h ? image : image.cropping(to: CGRect(x: 0, y: y, width: w, height: count))
                    guard let part, let ctx = CGContext(data: nil, width: w, height: count, bitsPerComponent: 32,
                                                        bytesPerRow: w*16, space: work, bitmapInfo: format),
                          let data = ctx.data else { throw Failure("无法创建高精度调色缓冲区。") }
                    ctx.setBlendMode(.copy)
                    ctx.setRenderingIntent(.relativeColorimetric)
                    ctx.interpolationQuality = scale == 1 ? .none : .high
                    ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: count))
                    edit.apply(data.assumingMemoryBound(to: Float.self), count: w*count)
                    guard let result = ctx.makeImage() else { throw Failure("高精度调色失败。") }
                    // CGImage crops from the top, a bitmap context draws from the bottom.
                    dst.draw(result, in: CGRect(x: 0, y: h-y-count, width: w, height: count))
                }
            }
        }
        guard let result = dst.makeImage(), result.bitsPerComponent == 16 else {
            throw Failure("无法生成 16 位成片。")
        }
        return result
    }

    static func encodeTIFF(_ image: CGImage) throws -> Data {
        let space = try check(image)
        guard image.bitsPerComponent == 16, let name = space.name,
              targets.values.contains(name), space.copyICCData() != nil else {
            throw Failure("TIFF 需要带目标 ICC 的 16 位 RGB 成片。")
        }
        // A growing buffer temporarily holds both the old and new TIFF.
        // Reserve the uncompressed payload plus an allowance for ICC and strip
        // tables. This is a capacity hint only. ImageIO can still grow the data.
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        let bytes = image.width * image.height * (opaque ? 6 : 8)
        guard let data = NSMutableData(capacity: bytes + 128 * 1024) else {
            throw Failure("内存不足，无法分配 16 位 TIFF 编码空间。")
        }
        guard let dst = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else {
            throw Failure("无法创建 16 位 TIFF 编码器。")
        }
        // Uncompressed integer samples, tagged by ImageIO from the destination
        // image's calibrated color space. Do not copy the source EXIF or ICC.
        let opts = [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]]
        CGImageDestinationAddImage(dst, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dst), data.length > 0 else {
            throw Failure("16 位 TIFF 编码失败。")
        }
        return data as Data
    }

    // Color.swift coefficients in normalized units. Slots 3/4 are reserved by
    // the existing ten-value recipe. Work on straight RGB, then reassociate alpha.
    private struct Basic {
        let neutral: Bool
        let gain, contrast, chroma, red, green, blue, bias, hi, lo: Float

        init(_ raw: Any?) throws {
            guard let values = raw as? [NSNumber], values.count == 10, values.allSatisfy(validNumber) else {
                throw Failure("基础调色需要十个 −100 至 100 的整数。")
            }
            let v = values.map(\.floatValue)
            neutral = [0,1,2,5,6,7,8,9].allSatisfy { v[$0] == 0 }
            gain = exp2(v[9]/50)
            contrast = 1 + v[5]/100
            let saturation = 1 + v[2]/100
            chroma = gain * contrast * saturation
            let warm = v[1] * (0.55/255), tint = v[8] * (0.36/255)
            red = (warm + tint*0.4) * saturation
            green = -tint * saturation
            blue = (-warm + tint*0.4) * saturation
            bias = v[0] * (4*0.89/255)
            hi = v[6] * (0.84/255)
            lo = v[7] * (0.84/255)
        }

        func apply(_ p: UnsafeMutablePointer<Float>, count: Int) {
            let mid: Float = 128.0/255
            for i in stride(from: 0, to: count*4, by: 4) {
                let alpha = p[i+3]
                if alpha <= 0 { continue }
                let r = p[i]/alpha, g = p[i+1]/alpha, b = p[i+2]/alpha
                let t = 0.2126*r + 0.7152*g + 0.0722*b
                let u = 1-t
                let l = (t*gain-mid)*contrast + mid + bias*t*u + hi*t*t + lo*u*u
                p[i] = (l + (r-t)*chroma + red)*alpha
                p[i+1] = (l + (g-t)*chroma + green)*alpha
                p[i+2] = (l + (b-t)*chroma + blue)*alpha
            }
        }
    }
}
