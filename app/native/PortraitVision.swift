import Foundation
import Vision
import CoreGraphics
import ImageIO
import Darwin

// 0.3.0 contract §3.1 — all coordinates in original-upright-normalized space:
// [0,1]×[0,1], top-left origin (y grows downward), measured on the EXIF-upright original.
struct FaceData {
    let index: Int
    let label: String
    let confidence: Float
    let box: CGRect
    let contour: [CGPoint]
    let leftEye: [CGPoint]
    let rightEye: [CGPoint]
    let leftBrow: [CGPoint]
    let rightBrow: [CGPoint]
    let nose: [CGPoint]
    let outerLips: [CGPoint]
    let innerLips: [CGPoint]
    let leftPupil: CGPoint?
    let rightPupil: CGPoint?
    let yaw: Float
    let roll: Float

    var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }
}

struct MaskPlane {
    let width: Int
    let height: Int
    let bytes: [UInt8]
}

struct PortraitAnalysis {
    let faces: [FaceData]
    let personMask: MaskPlane?
    let personBox: CGRect?
    let hasAlpha: Bool
}

enum PortraitVision {
    /// Analyze one upright 8-bit sRGB image with fully offline Vision requests.
    /// Degrades safely: no faces or empty segmentation → empty faces / nil mask.
    @discardableResult
    static func analyze(_ image: CGImage) -> PortraitAnalysis {
        (try? checked(image)) ?? PortraitAnalysis(faces:[],personMask:nil,personBox:nil,hasAlpha:detectAlpha(image))
    }

    // The local protection path must distinguish a failed request from zero hits.
    static func checked(_ image:CGImage) throws -> PortraitAnalysis {
        let w = image.width, h = image.height
        let faceRequest = VNDetectFaceLandmarksRequest()
        let segRequest = VNGeneratePersonSegmentationRequest()
        segRequest.qualityLevel = .balanced
        segRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

        let faces: [FaceData]
        var mask: MaskPlane?
        var box: CGRect?
        do {
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            try handler.perform([faceRequest, segRequest])
            guard let observations = faceRequest.results, observations.allSatisfy({
                let b = $0.boundingBox
                return b.width>0 && b.height>0 && [b.minX,b.minY,b.maxX,b.maxY].allSatisfy { $0.isFinite && abs($0)<=2 }
            }) else { throw LocalRaster.analysisFailed }
            faces = Self.buildFaces(observations, width: w, height: h)
            if let obs = segRequest.results?.first {
                (mask, box) = Self.readMask(obs, width: w, height: h)
            }
        } catch {
            throw LocalRaster.analysisFailed
        }
        return PortraitAnalysis(faces: faces, personMask: mask,
                                personBox: box, hasAlpha: detectAlpha(image))
    }

    // MARK: Faces

    private static func buildFaces(_ observations: [VNFaceObservation],
                                    width: Int, height: Int) -> [FaceData] {
        // Vision boxes use bottom-left origin; flip to top-left normalized [0,1].
        let flipped = observations.map { obs in
            let b = obs.boundingBox
            return (obs: obs, box: CGRect(x: b.minX, y: 1.0 - b.maxY,
                                           width: b.width, height: b.height))
        }
        // Stable order: center x left to right, ties broken by top y (top first).
        let ordered = flipped.sorted { a, b in
            if abs(a.box.midX - b.box.midX) > 0.02 { return a.box.midX < b.box.midX }
            return a.box.minY < b.box.minY
        }
        return ordered.enumerated().compactMap { pair -> FaceData? in
            let i = pair.offset
            let obs = pair.element.obs
            let box = pair.element.box
            let faceContours = obs.landmarks?.faceContour ?? nil
            let leftEyeRegions = obs.landmarks?.leftEye ?? nil
            let rightEyeRegions = obs.landmarks?.rightEye ?? nil
            let leftBrowRegions = obs.landmarks?.leftEyebrow ?? nil
            let rightBrowRegions = obs.landmarks?.rightEyebrow ?? nil
            let noseRegions = obs.landmarks?.noseCrest ?? nil
            let outerLipsRegions = obs.landmarks?.outerLips ?? nil
            let innerLipsRegions = obs.landmarks?.innerLips ?? nil
            let leftPupilRegions = obs.landmarks?.leftPupil ?? nil
            let rightPupilRegions = obs.landmarks?.rightPupil ?? nil
            let contours = Self.mapRegion(faceContours, width: width, height: height)
            let leftEyePoints = Self.mapRegion(leftEyeRegions, width: width, height: height)
            let rightEyePoints = Self.mapRegion(rightEyeRegions, width: width, height: height)
            let leftBrowPoints = Self.mapRegion(leftBrowRegions, width: width, height: height)
            let rightBrowPoints = Self.mapRegion(rightBrowRegions, width: width, height: height)
            let nosePoints = Self.mapRegion(noseRegions, width: width, height: height)
            let outerLipsPoints = Self.mapRegion(outerLipsRegions, width: width, height: height)
            let innerLipsPoints = Self.mapRegion(innerLipsRegions, width: width, height: height)
            let leftPupilPoint = Self.mapPupil(leftPupilRegions, width: width, height: height)
            let rightPupilPoint = Self.mapPupil(rightPupilRegions, width: width, height: height)
            return FaceData(
                index: i + 1,
                label: String(format: "%02d", i + 1),
                confidence: obs.confidence,
                box: box,
                contour: contours,
                leftEye: leftEyePoints, rightEye: rightEyePoints,
                leftBrow: leftBrowPoints, rightBrow: rightBrowPoints,
                nose: nosePoints,
                outerLips: outerLipsPoints, innerLips: innerLipsPoints,
                leftPupil: leftPupilPoint, rightPupil: rightPupilPoint,
                yaw: 0, roll: 0
            )
        }
    }

    private static func mapRegion(_ region: VNFaceLandmarkRegion2D?, width: Int, height: Int) -> [CGPoint] {
        guard let region else { return [] }
        let count = Int(region.pointCount)
        if count == 0 { return [] }
        // pointsInImage(imageSize:) returns pixel coords in bottom-left origin;
        // divide by image dims and flip y for top-left normalized [0,1].
        let pixels = region.pointsInImage(imageSize: CGSize(width: width, height: height))
        let w = CGFloat(width), h = CGFloat(height)
        var out = [CGPoint]()
        for i in 0..<count {
            let p = pixels[i]
            out.append(CGPoint(x: p.x / w, y: 1.0 - p.y / h))
        }
        return out
    }

    private static func mapPupil(_ region: VNFaceLandmarkRegion2D?, width: Int, height: Int) -> CGPoint? {
        guard let region else { return nil }
        let count = Int(region.pointCount)
        if count == 0 { return nil }
        let pixels = region.pointsInImage(imageSize: CGSize(width: width, height: height))
        let w = CGFloat(width), h = CGFloat(height)
        let p = pixels[0]
        return CGPoint(x: p.x / w, y: 1.0 - p.y / h)
    }

    // MARK: Segmentation mask (OneComponent8, top-left row-major)

    private static func readMask(_ observation: VNPixelBufferObservation,
                                  width: Int, height: Int) -> (MaskPlane?, CGRect?) {
        let buffer = observation.pixelBuffer
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_OneComponent8,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return (nil, nil) }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let rawBase = CVPixelBufferGetBaseAddress(buffer) else { return (nil, nil) }
        let base = rawBase.assumingMemoryBound(to: UInt8.self)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let h = Int(CVPixelBufferGetHeight(buffer))
        let w = Int(CVPixelBufferGetWidth(buffer))
        guard w > 0, h > 0, h <= 4096, w <= 4096 else { return (nil, nil) }
        var bytes = [UInt8](repeating: 0, count: w * h)
        var minX = w, minY = h, maxX = -1, maxY = -1
        // Ignore low-level noise on empty frames, but include soft edges in a valid mask's bounds.
        var hasForeground = false
        for row in 0..<h {
            let rowPtr = base + row * bytesPerRow
            for col in 0..<w {
                let v = rowPtr[col]
                bytes[row * w + col] = v
                if v > 127 { hasForeground = true }
                if v > 0 {
                    if col < minX { minX = col }
                    if col > maxX { maxX = col }
                    if row < minY { minY = row }
                    if row > maxY { maxY = row }
                }
            }
        }
        guard hasForeground else { return (nil, nil) }
        let box = CGRect(x: Double(minX) / Double(w), y: Double(minY) / Double(h),
                         width: Double(maxX - minX + 1) / Double(w),
                         height: Double(maxY - minY + 1) / Double(h))
        return (MaskPlane(width: w, height: h, bytes: bytes), box)
    }

    // MARK: Alpha detection (any pixel with alpha < 255)

    private static func detectAlpha(_ image: CGImage) -> Bool {
        guard image.alphaInfo != .none else { return false }
        let w = image.width, h = image.height
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer, width: w, height: h,
                                  bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return false }
        ctx.setBlendMode(.copy)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        for i in stride(from: 0, to: buffer.count, by: 4) where buffer[i + 3] < 255 {
            return true
        }
        return false
    }

    // MARK: ≈96 px face thumbnail (data URL)

    static func faceThumb(_ face: FaceData, in image: CGImage, size: Int = 96) -> String? {
        let w = image.width, h = image.height
        let padX = face.box.width * CGFloat(w) * 0.15
        let padY = face.box.height * CGFloat(h) * 0.15
        let left = CGFloat(face.box.minX) * CGFloat(w) - padX
        let top = CGFloat(face.box.minY) * CGFloat(h) - padY
        let rw = CGFloat(face.box.width) * CGFloat(w) + padX * 2
        let rh = CGFloat(face.box.height) * CGFloat(h) + padY * 2
        let rawBox = CGRect(x: left, y: top, width: rw, height: rh)
        let box = rawBox.intersection(CGRect(x: 0, y: 0, width: w, height: h))
        guard box.width > 4, box.height > 4,
              let crop = image.cropping(to: box)
        else { return nil }
        let scale = CGFloat(size) / CGFloat(max(crop.width, crop.height))
        let nw = max(1, Int(CGFloat(crop.width) * scale))
        let nh = max(1, Int(CGFloat(crop.height) * scale))
        var buffer = [UInt8](repeating: 0, count: nw * nh * 4)
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(data: &buffer, width: nw, height: nh,
                                  bitsPerComponent: 8, bytesPerRow: nw * 4,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        ctx.setBlendMode(.copy)
        ctx.draw(crop, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        guard let png = ctx.makeImage() else { return nil }
        let data = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)
        else { return nil }
        CGImageDestinationAddImage(dst, png, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return "data:image/png;base64," + (data as Data).base64EncodedString()
    }
}
