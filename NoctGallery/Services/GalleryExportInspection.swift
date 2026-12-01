@preconcurrency import AVFoundation
import Foundation
import ImageIO
import Vision
import CoreML
import UIKit

struct GalleryMetadataField: Identifiable, Equatable, Sendable {
    let name: String
    let value: String
    var id: String { name }
}

struct GalleryExportInspection: Sendable {
    let byteCount: Int
    let width: Int
    let height: Int
    let duration: Double
    let hasAudio: Bool
    let fields: [GalleryMetadataField]
    var frameRate: Double? = nil

    static func inspect(url: URL, kind: GalleryMediaKind) async throws -> Self {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= PrivateMediaStore.maximumBytes else { throw PrivateMediaStore.StoreError.mediaTooLarge }
        if kind == .photo {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
                throw ImageSanitizer.SanitizationError.unsupportedOrMalformedImage
            }
            return .init(byteCount: size, width: (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue ?? 0,
                height: (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue ?? 0,
                duration: 0, hasAudio: false, fields: fields(properties))
        }
        let asset = try GalleryLocalMovie.asset(at: url)
        let duration = try await asset.load(.duration).seconds
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw VideoSanitizer.VideoError.unsupported }
        let dimensions = try await track.load(.naturalSize)
        return try await .init(byteCount: size, width: Int(dimensions.width), height: Int(dimensions.height), duration: duration,
            hasAudio: !asset.loadTracks(withMediaType: .audio).isEmpty, fields: videoFields(asset), frameRate: Double(track.load(.nominalFrameRate)))
    }

    static func photoFields(_ data: Data) throws -> [GalleryMetadataField] {
        guard data.count <= ImageSanitizer.Configuration().maximumEncodedBytes,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            throw ImageSanitizer.SanitizationError.unsupportedOrMalformedImage
        }
        return fields(properties)
    }

    static func videoFields(_ asset: AVAsset) async throws -> [GalleryMetadataField] {
        var values: [String: String] = [:]
        for format in try await asset.load(.availableMetadataFormats) {
            for item in try await asset.loadMetadata(for: format) {
                guard values.count < 300 else { break }
                let name = item.identifier?.rawValue ?? "\(format.rawValue).\(String(describing: item.key))"
                values[String(name.prefix(160))] = String((try await item.load(.stringValue) ?? "Binary metadata").prefix(300))
            }
        }
        return values.keys.sorted().map { .init(name: $0, value: values[$0]!) }
    }

    private static func fields(_ properties: [String: Any]) -> [GalleryMetadataField] {
        var result: [String: String] = [:]
        func visit(_ value: Any, name: String, depth: Int) {
            guard result.count < 300, depth < 5 else { return }
            if let dictionary = value as? [String: Any] {
                for key in dictionary.keys.sorted().prefix(300) { visit(dictionary[key]!, name: name.isEmpty ? key : name + "." + key, depth: depth + 1) }
            } else if let text = value as? String {
                result[String(name.prefix(160))] = String(text.prefix(300))
            } else if let number = value as? NSNumber {
                result[String(name.prefix(160))] = number.stringValue
            } else if let array = value as? [Any] {
                for (index, entry) in array.prefix(32).enumerated() { visit(entry, name: name + "[\(index)]", depth: depth + 1) }
            } else if let data = value as? Data {
                result[String(name.prefix(160))] = "Binary data (\(data.count) bytes)"
            }
        }
        visit(properties, name: "", depth: 0)
        return result.keys.sorted().map { .init(name: $0, value: result[$0]!) }
    }
}

struct GalleryReviewedExport: Identifiable, Sendable {
    let id = UUID()
    let sourceID: String
    let url: URL
    let kind: GalleryMediaKind
    let inspection: GalleryExportInspection
    let originalMetadata: [GalleryMetadataField]
    var frameTimeline: GalleryVideoFrameTimeline?

    func frameToEdit(at exportTime: CMTime) -> GalleryVideoFrameEdit? {
        guard kind == .video else { return nil }
        return frameTimeline?.frameToEdit(at: exportTime)
    }
}

struct GalleryShareRequest: Identifiable {
    let id = UUID()
    let assets: [PhotoAssetRecord]
    let profile: SyntheticMetadataProfile?
}

struct GalleryDetectionOptions: Equatable, Sendable {
    enum TextMode: String, CaseIterable, Identifiable, Sendable {
        case all, sensitive, off
        var id: Self { self }
        var title: String { switch self { case .all: "All text"; case .sensitive: "Sensitive text"; case .off: "Off" } }
    }
    enum Sensitivity: String, CaseIterable, Identifiable, Sendable {
        case balanced, thorough
        var id: Self { self }
        var title: String { self == .balanced ? "Balanced" : "Thorough" }
    }
    var faces = true
    var text: TextMode = .all
    var codes = true
    var documents = false
    var sensitivity: Sensitivity = .balanced
    var hasDetectors: Bool { faces || text != .off || codes || documents }
}

/// Detection produces suggestions only. Text and barcode payloads are discarded.
enum GalleryRedactionSuggestions {
    private static let sensitiveTextPatterns = [
        #"[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}"#,
        #"\b(passport|password|booking|reservation|address|license|licence|date of birth|social security|tax id|iban|cpf|rg|cnh|nif|passaporte|senha|endereço|endereco|reserva|data de nascimento)\b"#,
        #"\b[A-Z]{2,4}[ -]?[0-9][A-Z0-9]{2,4}\b"#,
        #"\b(?:[A-Z]{2}[ -]?[0-9]{2}[ -]?[A-Z]{2,3}|[A-Z]{2,3}[ -][0-9]{3}|[0-9]{1,3}[ -][A-Z]{2,3}[ -][0-9]{1,3})\b"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: .caseInsensitive) }
    private static let sensitiveTextDetector: NSDataDetector? = {
        let types: NSTextCheckingResult.CheckingType = [.phoneNumber, .link, .address]
        return try? NSDataDetector(types: types.rawValue)
    }()

    static func detect(in image: CGImage, options: GalleryDetectionOptions = .init(),
                       refineEdges: Bool = false) throws -> [GalleryRedaction] {
        try Task.checkCancellation()
        guard options.hasDetectors else { return [] }
        let faces = VNDetectFaceRectanglesRequest()
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = false
        text.automaticallyDetectsLanguage = true
        text.minimumTextHeight = options.sensitivity == .thorough ? 0.004 : 0.008
        let codes = VNDetectBarcodesRequest()
        #if targetEnvironment(simulator)
        // The newer barcode backends do not decode on this CPU-only runtime.
        codes.revision = 2
        #endif
        var requests: [VNRequest] = []
        if options.faces { requests.append(faces) }
        if options.text != .off { requests.append(text) }
        if options.codes { requests.append(codes) }
        if !requests.isEmpty { try GalleryVision.perform(requests, in: image) }
        try Task.checkCancellation()

        let threshold: Float = options.sensitivity == .thorough ? 0.2 : 0.45
        let candidateLimit = 300
        var suggestions: [GalleryRedaction] = []
        var faceObservations: [UUID: VNFaceObservation] = [:]
        if options.faces {
            for face in (faces.results ?? []).prefix(candidateLimit) where face.confidence >= threshold {
                guard let seed = suggestion(for: face.boundingBox, kind: .face) else { continue }
                suggestions.append(seed)
                if refineEdges { faceObservations[seed.id] = face }
            }
        }
        // Barcode observations carry decoded geometry; their inherited confidence
        // is not calibrated like face and OCR recognition confidence.
        if options.codes {
            suggestions += (codes.results ?? []).prefix(candidateLimit).compactMap { suggestion(for: $0, kind: .code) }
        }
        if options.text != .off {
            suggestions += (text.results ?? []).prefix(candidateLimit).compactMap { observation in
                guard !Task.isCancelled, let candidate = observation.topCandidates(1).first, candidate.confidence >= threshold,
                      options.text == .all || isSensitiveText(candidate.string) else { return nil }
                return suggestion(for: observation, kind: .text)
            }
        }
        if options.documents {
            let documents = VNDetectDocumentSegmentationRequest()
            do {
                // Keep document model availability independent of the original detectors.
                try GalleryVision.perform([documents], in: image)
                suggestions += (documents.results ?? []).prefix(8).compactMap { suggestion(for: $0, kind: .document) }
            } catch {
                try Task.checkCancellation()
                if requests.isEmpty { throw error }
            }
        }

        let seeds = deduplicated(suggestions, beforeRefinement: refineEdges)
        try Task.checkCancellation()
        guard refineEdges else { return seeds }
        let hasFaces = seeds.contains { $0.detectionKind == .face }
        let edges = hasFaces ? try GalleryRedactionEdges.edgeRaster(in: image) : nil
        let edged = try edges.map { try GalleryRedactionEdges.refined(seeds, using: $0) } ?? seeds
        let refined = try faceLandmarkOutlines(edged, observations: faceObservations, in: image, edges: edges)
        let result = deduplicated(refined.map { area in
            guard let face = faceObservations[area.id] else { return area }
            // Vision's roll is counterclockwise. Gallery uses a top-left image origin.
            return fittedFaceOval(area, faceBox: face.boundingBox,
                                  rotation: -(face.roll?.doubleValue ?? 0),
                                  imageAspect: CGFloat(image.width) / CGFloat(image.height))
        })
        try Task.checkCancellation()
        return result
    }

    private static func suggestion(for observation: VNRectangleObservation, kind: GalleryDetectionKind) -> GalleryRedaction? {
        suggestion(for: observation.boundingBox, kind: kind,
                   corners: [observation.topLeft, observation.topRight, observation.bottomRight, observation.bottomLeft])
    }

    static func suggestion(for visionBox: CGRect, kind: GalleryDetectionKind, corners: [CGPoint] = []) -> GalleryRedaction? {
        guard [visionBox.minX, visionBox.minY, visionBox.width, visionBox.height].allSatisfy(\.isFinite),
              visionBox.width > 0, visionBox.height > 0 else { return nil }
        let padding: CGFloat = switch kind {
        case .face: 0.12
        case .text, .code: 0.06
        case .document: 0.025
        }
        let padX = max(0.006, visionBox.width * padding), padY = max(0.006, visionBox.height * padding)
        let upright = CGRect(x: visionBox.minX, y: 1 - visionBox.maxY, width: visionBox.width, height: visionBox.height)
        let fallback = GalleryRedaction(
            rect: upright.insetBy(dx: -padX, dy: -padY).intersection(CGRect(x: 0, y: 0, width: 1, height: 1)),
            detectionKind: kind)
        if let points = rectangleOutline(corners, in: upright, padX: padX, padY: padY),
           let shape = outlined(fallback, points: points) {
            return shape
        }
        return fallback.isValid ? fallback : nil
    }

    private static func faceLandmarkOutlines(_ seeds: [GalleryRedaction], observations: [UUID: VNFaceObservation],
                                             in image: CGImage, edges: GalleryRedactionEdges.EdgeRaster?) throws -> [GalleryRedaction] {
        let missing = seeds.lazy.filter { $0.outline == nil }.compactMap { observations[$0.id] }.prefix(24)
        guard !missing.isEmpty else { return seeds }
        let request = VNDetectFaceLandmarksRequest()
        request.inputFaceObservations = Array(missing)
        do {
            try GalleryVision.perform([request], in: image)
        } catch {
            try Task.checkCancellation()
            return seeds
        }
        try Task.checkCancellation()
        let results = request.results ?? []
        return try seeds.map { seed in
            guard seed.outline == nil, let original = observations[seed.id], missing.contains(original) else { return seed }
            let matches = results.filter { faceOverlap($0.boundingBox, original.boundingBox) >= 0.90 }
            guard matches.count == 1, let face = matches.first, let marks = face.landmarks,
                  let jaw = marks.faceContour?.normalizedPoints, let features = marks.allPoints?.normalizedPoints,
                  let shape = try faceOutline(seed, box: face.boundingBox, jaw: jaw, features: features, edges: edges) else { return seed }
            return shape
        }
    }

    private static func faceOverlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = a.intersection(b)
        guard !overlap.isEmpty else { return 0 }
        let area = overlap.width * overlap.height
        return area / (a.width * a.height + b.width * b.height - area)
    }

    static func fittedFaceOval(_ area: GalleryRedaction, faceBox: CGRect, rotation: CGFloat = 0,
                               imageAspect: CGFloat = 1) -> GalleryRedaction {
        guard area.isValid, !area.isOval, imageAspect.isFinite, imageAspect > 0 else { return area }
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        let face = CGRect(x: faceBox.minX, y: 1 - faceBox.maxY, width: faceBox.width, height: faceBox.height)
        guard frame.contains(face), !face.isEmpty else { return area }
        let points = area.polygon(in: area.rect) ?? faceOvalPoints(face, padded: area.rect)
        let angle = rotation.isFinite ? rotation.remainder(dividingBy: .pi) : 0
        let fitted = fitOval(around: points, rotation: angle, imageAspect: imageAspect)
            ?? (angle == 0 ? nil : fitOval(around: points, rotation: 0, imageAspect: imageAspect))
        // Keep the existing mask if an ellipse would lose coverage at the frame edge.
        guard let fitted else { return area }
        var oval = area
        oval.rect = fitted.bounds
        oval.outline = nil
        oval.isOval = true
        oval.ovalAxes = fitted.axes
        return oval
    }

    static func fittedVideoFaceOval(_ face: CGRect, rotation: CGFloat,
                                    imageAspect: CGFloat) -> (bounds: CGRect, axes: GalleryOvalAxes?)? {
        guard [face.minX, face.minY, face.width, face.height].allSatisfy(\.isFinite),
              face.width > 0, face.height > 0, imageAspect.isFinite, imageAspect > 0 else { return nil }
        let padded = face.insetBy(dx: -max(0.006, face.width * 0.12), dy: -max(0.006, face.height * 0.12))
        let angle = rotation.isFinite ? rotation.remainder(dividingBy: .pi) : 0
        return fitOval(around: faceOvalPoints(face, padded: padded), rotation: angle,
                       imageAspect: imageAspect, keepInsideFrame: false)
    }

    private static func faceOvalPoints(_ face: CGRect, padded: CGRect) -> [CGPoint] {
        [
            CGPoint(x: face.minX, y: face.minY), CGPoint(x: face.maxX, y: face.minY),
            CGPoint(x: face.minX, y: face.maxY), CGPoint(x: face.maxX, y: face.maxY),
            CGPoint(x: face.midX, y: min(padded.minY, face.minY - 0.22 * face.height)),
            CGPoint(x: face.midX, y: padded.maxY),
            CGPoint(x: padded.minX, y: face.midY), CGPoint(x: padded.maxX, y: face.midY)
        ]
    }

    private static func fitOval(around points: [CGPoint], rotation: CGFloat,
                                imageAspect: CGFloat, keepInsideFrame: Bool = true) -> (bounds: CGRect, axes: GalleryOvalAxes?)? {
        let cosine = cos(rotation), sine = sin(rotation)
        // Fit in coordinates with the image's pixel aspect and the face rotated upright.
        let toFace = CGAffineTransform(a: imageAspect * cosine, b: -imageAspect * sine,
                                       c: sine, d: cosine, tx: 0, ty: 0)
        let toImage = toFace.inverted()
        let localPoints = points.map { $0.applying(toFace) }
        let bounds = boundingRect(of: localPoints)
        let localCenter = CGPoint(x: bounds.midX, y: bounds.midY)
        let center = localCenter.applying(toImage)
        let radiusY = bounds.height / 2
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        var best: (bounds: CGRect, axes: GalleryOvalAxes?, area: CGFloat)?
        // Compare a small range of aspect ratios. An ellipse that contains every
        // vertex also contains every segment of the padded source contour.
        for step in -8...8 {
            let proposedX = bounds.width / 2 * (1 + CGFloat(step) * 0.04)
            // Give a tilted oval a distinct long axis even if only square detector bounds are available.
            let radiusX = rotation == 0 ? proposedX : min(proposedX, radiusY * 0.90)
            let scale = localPoints.reduce(CGFloat(1)) { current, point in
                max(current, hypot((point.x - localCenter.x) / radiusX, (point.y - localCenter.y) / radiusY))
            } * 1.005
            let horizontal = CGPoint(x: toImage.a * radiusX * scale, y: toImage.b * radiusX * scale)
            let vertical = CGPoint(x: toImage.c * radiusY * scale, y: toImage.d * radiusY * scale)
            let halfWidth = hypot(horizontal.x, vertical.x), halfHeight = hypot(horizontal.y, vertical.y)
            let candidate = CGRect(x: center.x - halfWidth, y: center.y - halfHeight,
                                   width: 2 * halfWidth, height: 2 * halfHeight)
            guard !keepInsideFrame || frame.contains(candidate) else { continue }
            // The product of the radii gives the ellipse's area up to a constant.
            let area = radiusX * radiusY * scale * scale
            if let best, best.area <= area { continue }
            let axes = rotation == 0 ? nil : GalleryOvalAxes(
                horizontal: CGPoint(x: horizontal.x / candidate.width, y: horizontal.y / candidate.height),
                vertical: CGPoint(x: vertical.x / candidate.width, y: vertical.y / candidate.height))
            best = (candidate, axes, area)
        }
        return best.map { ($0.bounds, $0.axes) }
    }

    static func faceOutline(_ seed: GalleryRedaction, box: CGRect, jaw: [CGPoint], features: [CGPoint],
                            edges: GalleryRedactionEdges.EdgeRaster? = nil) throws -> GalleryRedaction? {
        // Vision's contour stops at the cheeks. Estimate the forehead above the detected
        // face and keep a padded hull around all landmarks, including the eyebrows.
        let jawBounds = boundingRect(of: jaw)
        guard (9...64).contains(jaw.count), (20...128).contains(features.count),
              (jaw + features).allSatisfy({ (-0.25...1.25).contains($0.x) && (-0.25...1.25).contains($0.y) }),
              jawBounds.minX < 0.25, jawBounds.maxX > 0.75, jawBounds.height >= 0.40,
              jaw.contains(where: { (0.20...0.80).contains($0.x) && $0.y <= 0.20 }) else { return nil }
        let padX = max(0.006, 0.12 * box.width), padY = max(0.006, 0.12 * box.height)
        let padded = (features + jaw).flatMap { point in
            let x = box.minX + point.x * box.width, y = 1 - box.minY - point.y * box.height
            return [CGPoint(x: x - padX, y: y - padY), CGPoint(x: x + padX, y: y - padY),
                    CGPoint(x: x - padX, y: y + padY), CGPoint(x: x + padX, y: y + padY)]
        }
        let estimated = foreheadArc(in: seed.rect, faceBox: box, jaw: jaw, padding: padY)
        let upper = try edges.map { try GalleryRedactionEdges.foreheadArc(estimated: estimated, in: $0) } ?? estimated
        return outlined(seed, points: clippedToImage(convexHull(upper + padded)))
    }

    private static func foreheadArc(in rect: CGRect, faceBox: CGRect, jaw: [CGPoint], padding: CGFloat) -> [CGPoint] {
        let top = 1 - faceBox.maxY
        let shoulderY = top + 0.50 * faceBox.height
        let crestY = top - padding - 0.10 * faceBox.height
        let left = CGPoint(x: rect.minX, y: shoulderY)
        let right = CGPoint(x: rect.maxX, y: shoulderY)
        guard crestY > 0, let start = jaw.first, let end = jaw.last else {
            // The forehead can continue outside the frame. Keep coverage all along that edge.
            return [left, CGPoint(x: rect.minX, y: 0), CGPoint(x: rect.maxX, y: 0), right]
        }
        let templeSlope = start.x < end.x ? start.y - end.y : end.y - start.y
        let tilt = max(-0.16, min(0.16, templeSlope)) * faceBox.height
        return (0...24).map { step in
            let fraction = CGFloat(step) / 24
            let across = 2 * fraction - 1
            let arch = pow(max(0, 1 - across * across), 0.67)
            return CGPoint(x: rect.minX + rect.width * fraction,
                           y: shoulderY - arch * (shoulderY - crestY - tilt * (fraction - 0.5)))
        }
    }

    private static func convexHull(_ points: [CGPoint]) -> [CGPoint] {
        let sorted = points.sorted { $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x }
        func edge(_ points: some Sequence<CGPoint>) -> [CGPoint] {
            var vertices: [CGPoint] = []
            for point in points {
                while vertices.count > 1 {
                    let a = vertices[vertices.count - 2], b = vertices[vertices.count - 1]
                    let turn = (b.x - a.x) * (point.y - a.y) - (b.y - a.y) * (point.x - a.x)
                    if turn > 0 { break }
                    vertices.removeLast()
                }
                if vertices.last != point { vertices.append(point) }
            }
            return Array(vertices.dropLast())
        }
        return edge(sorted) + edge(sorted.reversed())
    }

    private static func outlined(_ seed: GalleryRedaction, points: [CGPoint]) -> GalleryRedaction? {
        let bounds = boundingRect(of: points)
        guard points.count >= 3, bounds.width > 0, bounds.height > 0 else { return nil }
        var shape = seed
        shape.rect = bounds
        shape.outline = points.map {
            GalleryNormalizedPoint(x: ($0.x - bounds.minX) / bounds.width, y: ($0.y - bounds.minY) / bounds.height)
        }
        return shape.isValid ? shape : nil
    }

    /// Expand each detected edge before clipping against the image. Clamping individual corners instead
    /// could cut away a slanted edge at the image boundary.
    private static func rectangleOutline(_ corners: [CGPoint], in box: CGRect, padX: CGFloat, padY: CGFloat) -> [CGPoint]? {
        guard corners.count == 4, corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { return nil }
        let upright = corners.map { CGPoint(x: $0.x, y: 1 - $0.y) }
        let bounds = boundingRect(of: upright)
        guard abs(box.minX - bounds.minX) <= padX, abs(box.maxX - bounds.maxX) <= padX,
              abs(box.minY - bounds.minY) <= padY, abs(box.maxY - bounds.maxY) <= padY else { return nil }

        let scaled = upright.map { CGPoint(x: $0.x / padX, y: $0.y / padY) }
        var normals: [CGVector] = []
        var doubledArea: CGFloat = 0
        for index in scaled.indices {
            let start = scaled[index], end = scaled[(index + 1) % 4], next = scaled[(index + 2) % 4]
            let dx = end.x - start.x, dy = end.y - start.y
            let length = hypot(dx, dy)
            guard length > 0, dx * (next.y - end.y) - dy * (next.x - end.x) > 0 else { return nil }
            normals.append(CGVector(dx: dy / length, dy: -dx / length))
            doubledArea += start.x * end.y - start.y * end.x
        }
        let boundingArea = bounds.width * bounds.height / (padX * padY)
        // A straight, axis-aligned detection already has exact rectangle coverage.
        guard doubledArea > boundingArea * 0.6, doubledArea < boundingArea * 1.999 else { return nil }
        var expanded: [CGPoint] = []
        for index in upright.indices {
            let a = normals[(index + 3) % 4], b = normals[index]
            let bisectorScale = 1 + a.dx * b.dx + a.dy * b.dy
            guard bisectorScale > 0.12 else { return nil }
            expanded.append(CGPoint(x: upright[index].x + (a.dx + b.dx) * padX / bisectorScale,
                                    y: upright[index].y + (a.dy + b.dy) * padY / bisectorScale))
        }
        return clippedToImage(expanded)
    }

    private static func boundingRect(of points: [CGPoint]) -> CGRect {
        points.reduce(.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    private static func clippedToImage(_ points: [CGPoint]) -> [CGPoint] {
        var clipped = points
        for axis in [\CGPoint.x, \CGPoint.y] {
            clipped = clip(clipped, axis: axis, boundary: 0, keepAbove: true)
            clipped = clip(clipped, axis: axis, boundary: 1, keepAbove: false)
        }
        return clipped
    }

    private static func clip(_ points: [CGPoint], axis: WritableKeyPath<CGPoint, CGFloat>,
                             boundary: CGFloat, keepAbove: Bool) -> [CGPoint] {
        guard var previous = points.last else { return [] }
        var result: [CGPoint] = []
        for point in points {
            let value = point[keyPath: axis], prior = previous[keyPath: axis]
            let inside = keepAbove ? value >= boundary : value <= boundary
            let priorInside = keepAbove ? prior >= boundary : prior <= boundary
            if inside != priorInside {
                let t = (boundary - prior) / (value - prior)
                var crossing = CGPoint(x: previous.x + t * (point.x - previous.x),
                                       y: previous.y + t * (point.y - previous.y))
                crossing[keyPath: axis] = boundary
                if result.last != crossing { result.append(crossing) }
            }
            if inside, result.last != point { result.append(point) }
            previous = point
        }
        if !result.isEmpty, result.first == result.last { result.removeLast() }
        return result
    }

    static func isSensitiveText(_ value: String) -> Bool {
        let bounded = String(value.prefix(16_000))
        if bounded.lazy.filter(\.isNumber).prefix(4).count == 4 { return true }
        let range = NSRange(bounded.startIndex..., in: bounded)
        return sensitiveTextPatterns.contains { $0.firstMatch(in: bounded, range: range) != nil } ||
            sensitiveTextDetector?.firstMatch(in: bounded, range: range) != nil
    }

    static func deduplicated(_ values: [GalleryRedaction], beforeRefinement: Bool = false) -> [GalleryRedaction] {
        var result: [GalleryRedaction] = []
        // Drop nested suggestions only when the larger area covers every pixel.
        for value in values.filter(\.isValid).sorted(by: { $0.rect.width * $0.rect.height > $1.rect.width * $1.rect.height }) {
            if Task.isCancelled { break }
            guard !result.contains(where: { cover in
                if beforeRefinement, cover.detectionKind == .face, cover.outline == nil {
                    return value.detectionKind == .face && cover.rect == value.rect && value.outline == nil
                }
                return cover.covers(value)
            }) else { continue }
            result.append(value)
            if result.count == 100 { break }
        }
        return result
    }
}
