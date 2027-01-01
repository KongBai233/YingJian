import Foundation
import CoreGraphics

struct StickerAssetRef: Equatable {
    let id: String       // "st-<uuid-v4-lower>" (39 chars)
    let name: String     // "素材贴纸.png"
    let sha256: String   // 64-char lowercase hex
    let width: Int       // 1...8192
    let height: Int      // 1...8192
}

struct StickerItem: Equatable {
    let id: String       // "stk-<uuid-v4-lower>" (40 chars)
    let assetId: String  // "st-<uuid-v4-lower>" (39 chars)
    let sha256: String   // 64-char lowercase hex
    let name: String     // 1...64 scalars, <=256 UTF-8, privacy-checked
    let width: Int
    let height: Int
    let x: Double        // -0.5...1.5
    let y: Double        // -0.5...1.5
    let scale: Double    // 0.02...2.0
    let rotation: Double // -180.0...180.0
    let opacity: Int     // 0...100
    let visible: Bool

    var assetRef: StickerAssetRef {
        StickerAssetRef(id: assetId, name: StickerRender.materialStickerName,
                        sha256: sha256, width: width, height: height)
    }
}

enum StickerRender {
    static let maxCount = 32
    static let materialStickerName = "素材贴纸.png"

    private static let allowedKeys: Set<String> = [
        "id", "assetId", "sha256", "name", "width", "height",
        "x", "y", "scale", "rotation", "opacity", "visible"
    ]

    private static let forbiddenNameChars = CharacterSet.controlCharacters
        .union(.newlines)
        .union(CharacterSet(charactersIn: "/\\:"))

    private static let embeddedPathRegex = try! NSRegularExpression(
        pattern: #"(?:\s|["'=:：‘’“” \[\(（「【])(?:file:|(?:[A-Za-z]:|~)?[/\\]+)[^\s/\\]"#,
        options: [.caseInsensitive]
    )

    private static func isLowerHex(_ byte: UInt8) -> Bool {
        (48...57).contains(byte) || (97...102).contains(byte)
    }

    private static func isLowerUUID(_ raw: String) -> Bool {
        let bytes = Array(raw.utf8)
        guard bytes.count == 36 else { return false }
        for (i, b) in bytes.enumerated() {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                if b != 45 { return false } // '-'
            } else if !isLowerHex(b) {
                return false
            }
        }
        return UUID(uuidString: raw) != nil
    }

    private static func looksLikePrivatePath(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("\\\\") ||
            lower.hasPrefix("file:") || lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return true
        }
        if trimmed.count >= 3 {
            let chars = Array(trimmed)
            if chars[0].isASCII && chars[0].isLetter && chars[1] == ":" && (chars[2] == "\\" || chars[2] == "/") {
                return true
            }
        }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        return embeddedPathRegex.firstMatch(in: trimmed, range: range) != nil
    }

    private static func nonBoolDouble(_ raw: Any?, _ range: ClosedRange<Double>, _ label: String) throws -> Double {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, range.contains(n.doubleValue) else {
            throw Failure("贴纸图层参数 \(label) 类型无效或超出允许范围。")
        }
        return n.doubleValue
    }

    private static func nonBoolInt(_ raw: Any?, _ range: ClosedRange<Int>, _ label: String) throws -> Int {
        guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
              n.doubleValue >= Double(range.lowerBound), n.doubleValue <= Double(range.upperBound) else {
            throw Failure("贴纸图层参数 \(label) 须为 \(range.lowerBound) 至 \(range.upperBound) 的整数。")
        }
        return n.intValue
    }

    private static func strictBool(_ raw: Any?, _ label: String) throws -> Bool {
        guard let n = raw as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
            throw Failure("贴纸图层参数 \(label) 须为布尔值。")
        }
        return n.boolValue
    }

    static func parseList(_ raw: Any?) throws -> [StickerItem] {
        guard let raw, !(raw is NSNull) else { return [] }
        guard let list = raw as? [Any] else {
            throw Failure("贴纸图层列表格式无效，须为数组。")
        }
        guard list.count <= maxCount else {
            throw Failure("单张照片最多支持 \(maxCount) 个贴纸图层。")
        }
        var items = [StickerItem]()
        items.reserveCapacity(list.count)
        var seenIDs = Set<String>()
        var assetMeta = [String: (sha256: String, width: Int, height: Int)]()
        for entry in list {
            guard let obj = entry as? Object, Set(obj.keys) == allowedKeys else {
                throw Failure("贴纸图层包含缺失或未定义字段。")
            }
            guard let id = obj["id"] as? String, id.hasPrefix("stk-"),
                  isLowerUUID(String(id.dropFirst(4))), seenIDs.insert(id).inserted else {
                throw Failure("贴纸图层编号无效或重复。")
            }
            guard let assetId = obj["assetId"] as? String, assetId.hasPrefix("st-"),
                  isLowerUUID(String(assetId.dropFirst(3))) else {
                throw Failure("贴纸资产编号无效。")
            }
            guard let sha256 = obj["sha256"] as? String, ProjectDisk.isDigest(sha256) else {
                throw Failure("贴纸资产指纹须为 64 位小写十六进制。")
            }
            guard let rawName = obj["name"] as? String else {
                throw Failure("贴纸图层名称须为字符串。")
            }
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.unicodeScalars.count <= 64,
                  trimmed.utf8.count <= 256,
                  trimmed != ".", trimmed != "..",
                  trimmed.rangeOfCharacter(from: forbiddenNameChars) == nil,
                  !trimmed.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }),
                  !looksLikePrivatePath(trimmed) else {
                throw Failure("贴纸图层名称不合法或包含路径信息。")
            }
            let width = try nonBoolInt(obj["width"], 1...8192, "width")
            let height = try nonBoolInt(obj["height"], 1...8192, "height")
            guard width * height <= 16_000_000 else {
                throw Failure("贴纸像素尺寸超出 1600 万像素上限。")
            }
            if let prior = assetMeta[assetId] {
                guard prior.sha256 == sha256, prior.width == width, prior.height == height else {
                    throw Failure("同一贴纸资产的指纹或尺寸记录不一致。")
                }
            } else {
                assetMeta[assetId] = (sha256, width, height)
            }
            let x = try nonBoolDouble(obj["x"], -0.5...1.5, "x")
            let y = try nonBoolDouble(obj["y"], -0.5...1.5, "y")
            let scale = try nonBoolDouble(obj["scale"], 0.02...2.0, "scale")
            let rotation = try nonBoolDouble(obj["rotation"], -180.0...180.0, "rotation")
            let opacity = try nonBoolInt(obj["opacity"], 0...100, "opacity")
            let visible = try strictBool(obj["visible"], "visible")
            items.append(StickerItem(
                id: id, assetId: assetId, sha256: sha256, name: trimmed,
                width: width, height: height, x: x, y: y,
                scale: scale, rotation: rotation, opacity: opacity, visible: visible
            ))
        }
        return items
    }

    static func validate(_ raw: Any?) throws {
        _ = try parseList(raw)
    }

    static func hasStickers(_ pro: Any?) -> Bool {
        guard let raw = (pro as? Object)?["stickers"], !(raw is NSNull) else { return false }
        if let list = raw as? [Any] { return !list.isEmpty }
        return true
    }

    // Canonical post-geometry placement geometry shared by raster apply() and PSD export.
    struct Placement {
        let centerX: Double
        let centerY: Double
        let renderW: Double
        let renderH: Double
        let angleRad: Double
        let left: Int
        let top: Int
        let right: Int
        let bottom: Int
        var boxWidth: Int { max(0, right - left) }
        var boxHeight: Int { max(0, bottom - top) }
        var isEmpty: Bool { boxWidth == 0 || boxHeight == 0 }
    }

    static func placement(for item: StickerItem, canvasWidth w: Int, canvasHeight h: Int) -> Placement {
        let shortSide = Double(min(w, h))
        let assetLong = Double(max(item.width, item.height))
        let renderW = item.scale * shortSide * (Double(item.width) / assetLong)
        let renderH = item.scale * shortSide * (Double(item.height) / assetLong)
        let centerX = item.x * Double(w)
        let centerY = item.y * Double(h)
        let angleRad = item.rotation * Double.pi / 180.0
        let c = abs(cos(angleRad)), s = abs(sin(angleRad))
        let halfW = (renderW * c + renderH * s) * 0.5
        let halfH = (renderW * s + renderH * c) * 0.5
        // Include a 1 px pad for high-quality interpolation filter footprint, clipped to canvas.
        let left = max(0, Int(floor(centerX - halfW)) - 1)
        let top = max(0, Int(floor(centerY - halfH)) - 1)
        let right = min(w, Int(ceil(centerX + halfW)) + 1)
        let bottom = min(h, Int(ceil(centerY + halfH)) + 1)
        return Placement(
            centerX: centerX, centerY: centerY, renderW: renderW, renderH: renderH,
            angleRad: angleRad, left: left, top: top, right: right, bottom: bottom
        )
    }

    private static func checkStickerImage(_ asset: CGImage, item: StickerItem, target: CGColorSpace) throws {
        guard !asset.isMask, asset.width == item.width, asset.height == item.height,
              let source = asset.colorSpace, source.model == .rgb || source.model == .monochrome else {
            throw AIError("ASSET_INVALID", "贴纸「\(item.name)」像素尺寸或色彩空间异常。")
        }
        guard HighPrecision.canRender(source, to: target) else {
            throw Failure("无法将贴纸「\(item.name)」转换到目标色彩空间。")
        }
    }

    // Integer premultiplied source-over matching WatermarkRender's 8/16-bit lossless arithmetic.
    private static func over<T: FixedWidthInteger & UnsignedInteger>(
        _ row: UnsafeMutablePointer<T>,
        _ ink: UnsafePointer<UInt16>,
        _ count: Int,
        _ opacity: Int,
        _ opaque: Bool
    ) {
        let peak = Int(T.max), denominator = 65535 * 100
        for i in stride(from: 0, to: 4 * count, by: 4) where ink[i + 3] != 0 {
            let remainder = denominator - Int(ink[i + 3]) * opacity
            for c in 0..<(opaque ? 3 : 4) {
                let v = Int(ink[i + c]) * opacity * peak + Int(row[i + c]) * remainder
                row[i + c] = T(clamping: (v + denominator / 2) / denominator)
            }
        }
    }

    /// Lossless 8-bit or 16-bit integer compositing of stickers onto `image` in `image.colorSpace`.
    static func apply(_ image: CGImage, stickers: [StickerItem], images: [String: CGImage]) throws -> CGImage {
        guard !stickers.isEmpty else { return image }
        let w = image.width, h = image.height
        guard (1...65500).contains(w), (1...65500).contains(h), w * h <= 80_000_000,
              let space = image.colorSpace, space.model == .rgb else {
            throw Failure("贴纸合成需要不超过 8000 万像素、单边 65500 的 RGB 画布。")
        }
        let depth = image.bitsPerComponent
        guard (depth == 8 || depth == 16), !image.bitmapInfo.contains(.floatComponents) else {
            throw Failure("仅支持在 8 位或 16 位整数 RGB 图像上叠加贴纸。")
        }

        // Validate every referenced sticker asset even if hidden or zero opacity (fail-closed).
        var resolved = [(item: StickerItem, image: CGImage, place: Placement)]()
        resolved.reserveCapacity(stickers.count)
        for item in stickers {
            guard let asset = images[item.assetId] else {
                throw AIError("ASSET_INVALID", "贴纸「\(item.name)」缺失或未通过校验，无法渲染。")
            }
            try checkStickerImage(asset, item: item, target: space)
            if item.visible && item.opacity > 0 {
                let place = placement(for: item, canvasWidth: w, canvasHeight: h)
                if !place.isEmpty {
                    resolved.append((item, asset, place))
                }
            }
        }
        guard !resolved.isEmpty else { return image }

        let opaque = [.none, .noneSkipLast, .noneSkipFirst].contains(image.alphaInfo)
        let order = depth == 16 ? CGBitmapInfo.byteOrder16Little : .byteOrder32Big
        let flags = order.rawValue | (opaque ? CGImageAlphaInfo.noneSkipLast : .premultipliedLast).rawValue
        let allocError = Failure("无法分配贴纸合成缓冲区，请减小画布。")
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: depth,
                                  bytesPerRow: w * depth / 2, space: space, bitmapInfo: flags),
              let destination = ctx.data else { throw allocError }
        ctx.setBlendMode(.copy)
        ctx.interpolationQuality = .none
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.flush()

        let rows = min(h, max(1, 1_048_576 / w))
        let inkFlags = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ink = CGContext(data: nil, width: w, height: rows, bitsPerComponent: 16,
                                  bytesPerRow: w * 8, space: space, bitmapInfo: inkFlags),
              let source = ink.data else { throw allocError }
        ink.setRenderingIntent(.relativeColorimetric)
        ink.interpolationQuality = .high

        for entry in resolved {
            let p = entry.place
            let yStart = p.top, yEnd = p.bottom
            for y in stride(from: yStart, to: yEnd, by: rows) {
                let n = min(rows, yEnd - y)
                ink.clear(CGRect(x: 0, y: 0, width: w, height: rows))
                ink.saveGState()
                ink.translateBy(x: CGFloat(p.centerX), y: CGFloat(rows + y) - CGFloat(p.centerY))
                ink.rotate(by: -CGFloat(p.angleRad))
                ink.draw(entry.image, in: CGRect(
                    x: -CGFloat(p.renderW) * 0.5,
                    y: -CGFloat(p.renderH) * 0.5,
                    width: CGFloat(p.renderW),
                    height: CGFloat(p.renderH)
                ))
                ink.restoreGState()
                ink.flush()
                let dstRow = destination.advanced(by: y * ctx.bytesPerRow)
                let srcRow = source.assumingMemoryBound(to: UInt16.self)
                if depth == 16 {
                    over(dstRow.assumingMemoryBound(to: UInt16.self), srcRow, w * n, entry.item.opacity, opaque)
                } else {
                    over(dstRow.assumingMemoryBound(to: UInt8.self), srcRow, w * n, entry.item.opacity, opaque)
                }
            }
        }
        guard let result = ctx.makeImage() else { throw allocError }
        return result
    }

    /// Renders every sticker (visible or hidden) as an independent straight-RGBA8 PSDLayer in `space`.
    static func psdLayers(
        stickers: [StickerItem],
        canvasWidth w: Int,
        canvasHeight h: Int,
        space: CGColorSpace,
        images: [String: CGImage],
        idOffset: Int
    ) throws -> [PSDLayer] {
        guard !stickers.isEmpty else { return [] }
        guard space.model == .rgb else { throw Failure("PSD 贴纸层需要 RGB 色彩空间。") }
        var out = [PSDLayer]()
        out.reserveCapacity(stickers.count)
        // Render into 16-bit premultiplied pixels (matching apply()) before converting to straight
        // 8-bit RGBA so anti-aliased rotated edges match raster compositing within <= 1/255.
        let flags16 = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        for (idx, item) in stickers.enumerated() {
            guard let asset = images[item.assetId] else {
                throw AIError("ASSET_INVALID", "贴纸「\(item.name)」缺失或未通过校验，无法写入 PSD 图层。")
            }
            try checkStickerImage(asset, item: item, target: space)
            let p = placement(for: item, canvasWidth: w, canvasHeight: h)
            let psdOpacity = Int((Double(item.opacity) * 255.0 / 100.0).rounded())
            let layerID = "psd-\(idOffset + idx)"
            if p.isEmpty {
                out.append(PSDLayer(
                    id: layerID, name: item.name, x: 0, y: 0, width: 0, height: 0,
                    visible: item.visible, opacity: psdOpacity, blend: "normal", rgba: Data()
                ))
                continue
            }
            let bw = p.boxWidth, bh = p.boxHeight
            guard let ctx = CGContext(data: nil, width: bw, height: bh,
                                      bitsPerComponent: 16, bytesPerRow: 8 * bw,
                                      space: space, bitmapInfo: flags16),
                  let raw16 = ctx.data else {
                throw Failure("无法分配 PSD 贴纸层缓冲区。")
            }
            ctx.clear(CGRect(x: 0, y: 0, width: bw, height: bh))
            ctx.setRenderingIntent(.relativeColorimetric)
            ctx.interpolationQuality = .high
            ctx.saveGState()
            let localX = p.centerX - Double(p.left)
            let localY = p.centerY - Double(p.top)
            ctx.translateBy(x: CGFloat(localX), y: CGFloat(Double(bh) - localY))
            ctx.rotate(by: -CGFloat(p.angleRad))
            ctx.draw(asset, in: CGRect(
                x: -CGFloat(p.renderW) * 0.5,
                y: -CGFloat(p.renderH) * 0.5,
                width: CGFloat(p.renderW),
                height: CGFloat(p.renderH)
            ))
            ctx.restoreGState()
            ctx.flush()
            var pixels = Data(count: 4 * bw * bh)
            let src16 = raw16.assumingMemoryBound(to: UInt16.self)
            pixels.withUnsafeMutableBytes { (buf: UnsafeMutableRawBufferPointer) in
                let dst8 = buf.bindMemory(to: UInt8.self)
                let count = bw * bh
                for px in 0..<count {
                    let i = 4 * px
                    let a16 = Int(src16[i + 3])
                    let a8 = (a16 * 255 + 32767) / 65535
                    if a8 == 0 || a16 == 0 {
                        dst8[i] = 0; dst8[i + 1] = 0; dst8[i + 2] = 0; dst8[i + 3] = 0
                    } else {
                        for c in 0..<3 {
                            dst8[i + c] = UInt8(clamping: (Int(src16[i + c]) * 255 + a16 / 2) / a16)
                        }
                        dst8[i + 3] = UInt8(a8)
                    }
                }
            }
            out.append(PSDLayer(
                id: layerID, name: item.name, x: p.left, y: p.top, width: bw, height: bh,
                visible: item.visible, opacity: psdOpacity, blend: "normal", rgba: pixels
            ))
        }
        return out
    }
}
