@preconcurrency import CoreImage
import CoreGraphics
import CoreVideo
import Foundation

/// The editor and both export paths use the same blur and solid-cover exclusion.
enum GalleryBlur {
    private static let context: CIContext = {
        #if targetEnvironment(simulator)
        CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
        #else
        CIContext(options: [.cacheIntermediates: false])
        #endif
    }()

    static func region(in image: CGImage, pixels: CGRect, excluding solidRedactions: [GalleryRedaction],
                       at time: Double) throws -> CGImage {
        guard solidRedactions.allSatisfy(\.isValid) else {
            throw ImageSanitizer.SanitizationError.invalidConfiguration
        }
        let solidAreas = solidRedactions.compactMap { GalleryPixelRedaction($0, width: image.width, height: image.height, time: time) }
        return try region(in: image, pixels: pixels, solidAreas: solidAreas)
    }

    fileprivate static func region(in image: CGImage, pixels: CGRect, solidAreas: [GalleryPixelRedaction]) throws -> CGImage {
        try Task.checkCancellation()
        guard image.width <= 8_192, image.height <= 8_192,
              !pixels.isEmpty, let cropped = image.cropping(to: pixels) else {
            throw ImageSanitizer.SanitizationError.invalidConfiguration
        }
        var source = CIImage(cgImage: cropped)
        // Replace overlapping solid pixels before filtering so their old values
        // cannot influence any visible part of the blur.
        let overlaps = solidAreas.filter { !pixels.intersection($0.rect).isEmpty }
        if overlaps.contains(where: { $0.uprightPath != nil }) {
            let bounds = overlaps.reduce(CGRect.null) { $0.union(pixels.intersection($1.rect)) }
            let layer = try GalleryPixelRedaction.context(width: Int(bounds.width), height: Int(bounds.height))
            layer.clear(CGRect(origin: .zero, size: bounds.size))
            GalleryPixelRedaction.fill(overlaps, in: layer, bounds: bounds)
            guard let cover = layer.makeImage() else {
                throw ImageSanitizer.SanitizationError.colorNormalizationFailed
            }
            let local = bounds.drawingRect(in: pixels)
            source = CIImage(cgImage: cover).transformed(by: .init(translationX: local.minX, y: local.minY))
                .composited(over: source)
        } else {
            let black = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            for area in overlaps {
                let local = area.rect.intersection(pixels).drawingRect(in: pixels)
                source = black.cropped(to: local).composited(over: source)
            }
        }
        let radius = max(12, Double(max(cropped.width, cropped.height)) * 0.18)
        let blurred = source.clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: radius])
            .cropped(to: source.extent)
        guard let output = context.createCGImage(blurred, from: source.extent, format: .RGBA8,
                                                 colorSpace: CGColorSpace(name: CGColorSpace.sRGB)) else {
            throw ImageSanitizer.SanitizationError.colorNormalizationFailed
        }
        try Task.checkCancellation()
        return output
    }
}

extension GalleryShareEdits {
    func redact(_ image: CGImage, at time: Double = 0) throws -> CGImage {
        guard !redactions.isEmpty else { return image }
        _ = try validated()
        guard time.isFinite else { throw ImageSanitizer.SanitizationError.invalidConfiguration }
        try Task.checkCancellation()
        let context = try GalleryPixelRedaction.context(width: image.width, height: image.height)
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: bounds)
        let areas = redactions.compactMap { GalleryPixelRedaction($0, width: image.width, height: image.height, time: time) }
        try apply(areas, to: context, bounds: bounds, source: image)
        guard let result = context.makeImage() else {
            throw ImageSanitizer.SanitizationError.colorNormalizationFailed
        }
        return result
    }

    func redact(_ buffer: CVPixelBuffer, at time: Double = 0) throws {
        guard !redactions.isEmpty else { return }
        _ = try validated()
        try redactValidatedFrame(buffer, at: time)
    }

    func redactValidatedFrame(_ buffer: CVPixelBuffer, at time: Double) throws {
        guard !redactions.isEmpty else { return }
        guard time.isFinite else { throw ImageSanitizer.SanitizationError.invalidConfiguration }
        try Task.checkCancellation()
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw VideoSanitizer.VideoError.conversionFailed
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard width > 0, width <= 8_192, height > 0, height <= 8_192, stride >= width * 4,
              let base = CVPixelBufferGetBaseAddress(buffer) else { throw VideoSanitizer.VideoError.conversionFailed }
        let areas = redactions.compactMap { GalleryPixelRedaction($0, width: width, height: height, time: time) }
        if areas.allSatisfy({ $0.style == .solid && $0.uprightPath == nil }) {
            // BGRA bytes for opaque black. Fill only the selected spans in each row.
            var blackPixel = UInt32(0xFF00_0000).littleEndian
            for area in areas {
                let rect = area.rect
                for y in Int(rect.minY)..<Int(rect.maxY) {
                    memset_pattern4(base.advanced(by: y * stride + Int(rect.minX) * 4), &blackPixel, Int(rect.width) * 4)
                }
            }
            return
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: stride, space: colorSpace, bitmapInfo: bitmapInfo) else {
            throw VideoSanitizer.VideoError.conversionFailed
        }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard areas.contains(where: { $0.style == .blur }) else {
            GalleryPixelRedaction.fill(areas, in: context, bounds: bounds)
            return
        }
        let snapshot = Data(bytes: base, count: stride * height)
        guard let provider = CGDataProvider(data: snapshot as CFData),
              let source = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stride, space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else {
            throw VideoSanitizer.VideoError.conversionFailed
        }
        // Draw only within selected paths. The rest of the frame and its row padding stay untouched.
        try apply(areas, to: context, bounds: bounds, source: source)
    }

    private func apply(_ areas: [GalleryPixelRedaction], to context: CGContext, bounds: CGRect, source: CGImage) throws {
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        let solidAreas = areas.filter { $0.style == .solid }
        for area in areas where area.style == .blur {
            let blurred = try GalleryBlur.region(in: source, pixels: area.rect, solidAreas: solidAreas)
            context.saveGState()
            if let path = area.path(in: bounds) {
                context.addPath(path)
                context.clip()
            }
            context.draw(blurred, in: area.rect.drawingRect(in: bounds))
            context.restoreGState()
        }
        GalleryPixelRedaction.fill(solidAreas, in: context, bounds: bounds)
    }
}

private struct GalleryPixelRedaction {
    let rect: CGRect
    let uprightPath: CGPath?
    let style: GalleryRedactionStyle

    init?(_ redaction: GalleryRedaction, width: Int, height: Int, time: Double) {
        let pixels = redaction.pixelRect(width: width, height: height, time: time)
        guard !pixels.isEmpty else { return nil }
        rect = pixels
        style = redaction.style
        // The raster crop is clipped to the frame. Build the path at its full
        // size so the part that stays visible has the same outline as it moves.
        let normalized = redaction.rect(at: time)
        let exactBounds = CGRect(x: normalized.minX * Double(width), y: normalized.minY * Double(height),
                                 width: normalized.width * Double(width), height: normalized.height * Double(height))
        uprightPath = redaction.shapePath(in: exactBounds, at: time)
    }

    func path(in bounds: CGRect) -> CGPath? {
        var transform = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -bounds.minX, ty: bounds.maxY)
        return uprightPath?.copy(using: &transform)
    }

    static func fill(_ areas: [Self], in context: CGContext, bounds: CGRect) {
        context.setShouldAntialias(false)
        context.setBlendMode(.copy)
        context.setFillColor(CGColor(gray: 0, alpha: 1))
        for area in areas {
            if let path = area.path(in: bounds) {
                context.addPath(path)
                context.fillPath()
            } else {
                context.fill(area.rect.drawingRect(in: bounds))
            }
        }
    }

    static func context(width: Int, height: Int) throws -> CGContext {
        guard width > 0, width <= 8_192, height > 0, height <= 8_192,
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else {
            throw ImageSanitizer.SanitizationError.colorNormalizationFailed
        }
        return context
    }
}

private extension CGRect {
    func drawingRect(in bounds: CGRect) -> CGRect {
        CGRect(x: minX - bounds.minX, y: bounds.maxY - maxY, width: width, height: height)
    }
}
