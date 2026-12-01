@preconcurrency import CoreImage
import CoreImage.CIFilterBuiltins
import CoreGraphics
import Foundation

/// A face detector supplies the location. A closed edge contour can refine
/// its shape, while ambiguous edges leave the detected rectangle intact.
enum GalleryRedactionEdges {
    private static let maximumEdge = 640
    private static let maximumSuggestions = 100
    private static let context: CIContext = {
        #if targetEnvironment(simulator)
        CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
        #else
        CIContext(options: [.cacheIntermediates: false])
        #endif
    }()

    struct EdgeRaster {
        let width: Int
        let height: Int
        private let pixels: [UInt8]

        init?(width: Int, height: Int, pixels: [UInt8]) {
            guard (8...GalleryRedactionEdges.maximumEdge).contains(width),
                  (8...GalleryRedactionEdges.maximumEdge).contains(height),
                  pixels.count == width * height else { return nil }
            self.width = width
            self.height = height
            self.pixels = pixels
        }

        private func containsEdge(x: Int, y: Int) -> Bool {
            (0..<width).contains(x) && (0..<height).contains(y) && pixels[y * width + x] >= 192
        }

        fileprivate func containsContour(x: Int, y: Int) -> Bool {
            containsEdge(x: x, y: y) ||
            // Bridge isolated one-pixel gaps without thickening the edge map.
            (containsEdge(x: x - 1, y: y) && containsEdge(x: x + 1, y: y)) ||
            (containsEdge(x: x, y: y - 1) && containsEdge(x: x, y: y + 1)) ||
            (containsEdge(x: x - 1, y: y - 1) && containsEdge(x: x + 1, y: y + 1)) ||
            (containsEdge(x: x - 1, y: y + 1) && containsEdge(x: x + 1, y: y - 1))
        }
    }

    static func refined(_ seeds: [GalleryRedaction], in image: CGImage, context: CIContext? = nil) throws -> [GalleryRedaction] {
        try Task.checkCancellation()
        guard seeds.count <= maximumSuggestions, seeds.contains(where: canRefine),
              let edges = try edgeRaster(in: image, context: context) else { return seeds }
        return try refined(seeds, using: edges)
    }

    static func edgeRaster(in image: CGImage, context: CIContext? = nil) throws -> EdgeRaster? {
        try Task.checkCancellation()
        guard max(image.width, image.height) <= 8_192 else { return nil }
        let raster = renderEdges(in: image, context: context ?? Self.context)
        try Task.checkCancellation()
        return raster
    }

    /// An open hairline can extend an estimated upper mask. Weak or distant edges leave it unchanged.
    static func foreheadArc(estimated: [CGPoint], in raster: EdgeRaster) throws -> [CGPoint] {
        try Task.checkCancellation()
        guard (7...40).contains(estimated.count), let first = estimated.first, let last = estimated.last,
              estimated.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }),
              zip(estimated, estimated.dropFirst()).allSatisfy({ $0.x < $1.x }) else { return estimated }
        let width = CGFloat(raster.width), height = CGFloat(raster.height)
        let span = (last.x - first.x) * width
        guard span >= 32 else { return estimated }
        // The central arc has a predictable slope. Leave the temples to the landmarks.
        let start = Int(ceil(first.x * width + span * 0.20 - 0.5))
        let end = Int(floor(last.x * width - span * 0.20 - 0.5))
        let reach = min(10, span * 0.08)
        let run = try foreheadEdgeRun(estimated: estimated, columns: start...end, reach: reach, raster: raster)
        guard run.count >= Int(ceil(CGFloat(end - start + 1) * 0.72)),
              let head = run.first, let tail = run.last else { return estimated }
        let fade = span * 0.10
        return estimated.map { point in
            let center = point.x * width
            let outside = max(head.x - center, center - tail.x, 0)
            guard outside < fade else { return point }
            let index = min(run.count - 1, max(0, Int((center - head.x).rounded())))
            let padded = run[index].offset + 1
            return CGPoint(x: point.x, y: max(0, point.y - padded * (1 - outside / fade) / height))
        }
    }

    private struct ForeheadEdge {
        let x: CGFloat
        let row: Int
        let offset: CGFloat
    }

    private static func foreheadEdgeRun(estimated: [CGPoint], columns: ClosedRange<Int>, reach: CGFloat,
                                        raster: EdgeRaster) throws -> [ForeheadEdge] {
        let width = CGFloat(raster.width), height = CGFloat(raster.height)
        var longest: [ForeheadEdge] = []
        var current: [ForeheadEdge] = []
        var segment = 0
        for column in columns {
            if column.isMultiple(of: 32) { try Task.checkCancellation() }
            let x = CGFloat(column) + 0.5
            while segment < estimated.count - 2, estimated[segment + 1].x * width < x { segment += 1 }
            let a = estimated[segment], b = estimated[segment + 1]
            let fraction = (x / width - a.x) / (b.x - a.x)
            let y = (a.y + fraction * (b.y - a.y)) * height
            let upper = max(0, Int(ceil(y - reach - 0.5)))
            let lower = min(raster.height - 1, Int(floor(y - 1 - 0.5)))
            let rows = upper <= lower ? (upper...lower).filter { raster.containsContour(x: column, y: $0) } : []
            let previous = current.last
            let connected = previous.flatMap { previous in
                rows.filter { abs($0 - previous.row) <= 2 && abs(y - (CGFloat($0) + 0.5) - previous.offset) <= 2 }
                    .min { abs($0 - previous.row) < abs($1 - previous.row) }
            }
            if connected == nil {
                if current.count > longest.count { longest = current }
                current.removeAll(keepingCapacity: true)
            }
            if let row = connected ?? rows.last {
                current.append(.init(x: x, row: row, offset: y - (CGFloat(row) + 0.5)))
            }
        }
        return current.count > longest.count ? current : longest
    }

    static func refined(_ seeds: [GalleryRedaction], using edges: EdgeRaster) throws -> [GalleryRedaction] {
        try Task.checkCancellation()
        guard seeds.count <= maximumSuggestions else { return seeds }
        return try seeds.map { seed in
            try Task.checkCancellation()
            guard canRefine(seed), let contour = try contour(around: seed.rect, in: edges) else { return seed }
            var result = seed
            result.rect = contour.rect
            result.outline = contour.points
            return result.isValid ? result : seed
        }
    }

    private static func canRefine(_ seed: GalleryRedaction) -> Bool {
        seed.detectionKind == .face && seed.outline == nil && seed.keyframes.isEmpty && seed.isValid &&
            seed.rect.maxX <= 1 && seed.rect.maxY <= 1
    }

    private enum Pixel {
        case open, edge, exterior, selected
    }

    private struct Contour {
        let rect: CGRect
        let points: [GalleryNormalizedPoint]
    }

    private static func contour(around seed: CGRect, in raster: EdgeRaster) throws -> Contour? {
        let box = CGRect(x: seed.minX * Double(raster.width), y: seed.minY * Double(raster.height),
                         width: seed.width * Double(raster.width), height: seed.height * Double(raster.height))
        guard min(box.width, box.height) >= 20 else { return nil }
        let crop = box.insetBy(dx: -min(40, max(4, box.width * 0.18)), dy: -min(40, max(4, box.height * 0.18)))
            .integral.intersection(CGRect(x: 0, y: 0, width: raster.width, height: raster.height))
        let originX = Int(crop.minX), originY = Int(crop.minY)
        let width = Int(crop.width), height = Int(crop.height)
        var pixels = [Pixel](repeating: .open, count: width * height)
        for y in 0..<height {
            if y.isMultiple(of: 16) { try Task.checkCancellation() }
            for x in 0..<width where raster.containsContour(x: x + originX, y: y + originY) {
                pixels[y * width + x] = .edge
            }
        }

        var queue: [Int] = []
        func addExterior(_ index: Int) {
            guard pixels[index] == .open else { return }
            pixels[index] = .exterior
            queue.append(index)
        }
        for x in 0..<width {
            addExterior(x)
            addExterior((height - 1) * width + x)
        }
        for y in 0..<height {
            addExterior(y * width)
            addExterior(y * width + width - 1)
        }
        var read = 0
        while read < queue.count {
            if read.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let index = queue[read]
            read += 1
            let x = index % width, y = index / width
            if x > 0 { addExterior(index - 1) }
            if x < width - 1 { addExterior(index + 1) }
            if y > 0 { addExterior(index - width) }
            if y < height - 1 { addExterior(index + width) }
        }

        let center = (Int(box.midY) - originY) * width + Int(box.midX) - originX
        guard pixels[center] != .exterior else { return nil }

        queue.removeAll(keepingCapacity: true)
        read = 0
        var interiorCount = 0
        func addInterior(_ index: Int) {
            let pixel = pixels[index]
            guard pixel == .open || pixel == .edge else { return }
            if pixel == .open { interiorCount += 1 }
            pixels[index] = .selected
            queue.append(index)
        }
        addInterior(center)
        var rows = [ClosedRange<Int>?](repeating: nil, count: height)
        var minX = width, maxX = 0, minY = height, maxY = 0
        while read < queue.count {
            if read.isMultiple(of: 1_024) { try Task.checkCancellation() }
            let index = queue[read]
            read += 1
            let x = index % width, y = index / width
            // A crop-clipped edge cannot establish a complete silhouette.
            guard x > 0, x < width - 1, y > 0, y < height - 1 else { return nil }
            minX = min(minX, x); maxX = max(maxX, x)
            minY = min(minY, y); maxY = max(maxY, y)
            if let span = rows[y] {
                rows[y] = min(x, span.lowerBound)...max(x, span.upperBound)
            } else {
                rows[y] = x...x
            }
            for nearbyY in (y - 1)...(y + 1) {
                for nearbyX in (x - 1)...(x + 1) { addInterior(nearbyY * width + nearbyX) }
            }
        }
        let detected = CGRect(x: originX + minX, y: originY + minY, width: maxX - minX + 1, height: maxY - minY + 1)
        guard matchesFace(detected, box: box, interiorCount: interiorCount, contourCount: queue.count) else { return nil }
        // A contour around a feature beside the face must not replace its detector box.
        for y in [0.30, 0.50, 0.70] {
            for x in [0.30, 0.50, 0.70] {
                let column = Int(box.minX + box.width * x) - originX
                let row = Int(box.minY + box.height * y) - originY
                guard pixels[row * width + column] == .selected else { return nil }
            }
        }
        let padding = max(2, min(12, Int(ceil(min(box.width, box.height) * 0.035))))
        let bands = outlineBands(rows: rows, detected: detected, originX: originX,
                                 originY: originY, padding: padding, raster: raster)
        return outline(for: bands, in: raster)
    }

    private static func matchesFace(_ detected: CGRect, box: CGRect, interiorCount: Int, contourCount: Int) -> Bool {
        let boxArea = box.width * box.height
        let contourDensity = CGFloat(contourCount) / (detected.width * detected.height)
        return CGFloat(interiorCount) >= boxArea * 0.28 && CGFloat(contourCount) >= boxArea * 0.43 &&
            (0.48...0.94).contains(contourDensity) &&
            abs(detected.minX - box.minX) <= box.width * 0.17 &&
            abs(detected.maxX - box.maxX) <= box.width * 0.17 &&
            abs(detected.minY - box.minY) <= box.height * 0.17 &&
            abs(detected.maxY - box.maxY) <= box.height * 0.17
    }

    private struct OutlineBand {
        let minX: Int
        let maxX: Int
        let minY: Int
        let maxY: Int
    }

    private static func outlineBands(rows: [ClosedRange<Int>?], detected: CGRect, originX: Int,
                                     originY: Int, padding: Int, raster: EdgeRaster) -> [OutlineBand] {
        let first = max(0, Int(detected.minY) - padding), last = min(raster.height, Int(detected.maxY) + padding)
        let bandHeight = max(1, (last - first + 23) / 24)
        return stride(from: first, to: last, by: bandHeight).compactMap { start in
            let end = min(last, start + bandHeight)
            let from = max(0, start - padding - originY)
            let to = min(rows.count, end + padding - originY)
            let spans = rows[from..<to].compactMap { $0 }
            guard let left = spans.map(\.lowerBound).min(), let right = spans.map(\.upperBound).max() else { return nil }
            return .init(minX: max(0, originX + left - padding), maxX: min(raster.width, originX + right + 1 + padding),
                         minY: start, maxY: end)
        }
    }

    private static func outline(for bands: [OutlineBand], in raster: EdgeRaster) -> Contour? {
        guard let first = bands.first, let last = bands.last,
              let minX = bands.map(\.minX).min(), let maxX = bands.map(\.maxX).max() else { return nil }
        let width = Double(maxX - minX), height = Double(last.maxY - first.minY)
        let rect = CGRect(x: Double(minX) / Double(raster.width), y: Double(first.minY) / Double(raster.height),
                          width: width / Double(raster.width), height: height / Double(raster.height))
        var left: [GalleryNormalizedPoint] = []
        var right: [GalleryNormalizedPoint] = []
        for index in 0...bands.count {
            let preceding = bands[max(0, index - 1)], following = bands[min(index, bands.count - 1)]
            let boundary = index == bands.count ? last.maxY : following.minY
            let y = Double(boundary - first.minY) / height
            // Expanding each shared vertex to cover both bands keeps every contour
            // pixel and its padding inside even when the outline slopes.
            left.append(.init(x: Double(min(preceding.minX, following.minX) - minX) / width, y: y))
            right.append(.init(x: Double(max(preceding.maxX, following.maxX) - minX) / width, y: y))
        }
        return Contour(rect: rect, points: left + right.reversed())
    }

    private static func renderEdges(in image: CGImage, context: CIContext) -> EdgeRaster? {
        let scale = min(1, CGFloat(maximumEdge) / CGFloat(max(image.width, image.height)))
        let width = Int((CGFloat(image.width) * scale).rounded())
        let height = Int((CGFloat(image.height) * scale).rounded())
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        guard width >= 8, height >= 8, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let input = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: colorSpace,
                                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        input.interpolationQuality = .medium
        input.draw(image, in: bounds)
        guard let scaled = input.makeImage(), !Task.isCancelled else { return nil }

        let filter = CIFilter.cannyEdgeDetector()
        filter.inputImage = CIImage(cgImage: scaled)
        filter.gaussianSigma = 1.1
        filter.thresholdLow = 0.03
        filter.thresholdHigh = 0.075
        filter.hysteresisPasses = 2
        guard let output = filter.outputImage,
              let edgeImage = context.createCGImage(output, from: bounds, format: .RGBA8, colorSpace: colorSpace),
              let grayscale = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                         bitmapInfo: CGImageAlphaInfo.none.rawValue),
              let samples = grayscale.data else { return nil }
        grayscale.draw(edgeImage, in: bounds)
        var pixels = [UInt8](repeating: 0, count: width * height)
        pixels.withUnsafeMutableBytes { buffer in
            guard let target = buffer.baseAddress else { return }
            for row in 0..<height {
                target.advanced(by: row * width)
                    .copyMemory(from: samples.advanced(by: row * grayscale.bytesPerRow), byteCount: width)
            }
        }
        return EdgeRaster(width: width, height: height, pixels: pixels)
    }
}
