import CoreGraphics
import CoreVideo
import Foundation

enum GalleryDetectionKind: String, Sendable { case face, text, code, document }

enum GalleryRedactionStyle: String, CaseIterable, Identifiable, Sendable {
    case blur
    case solid

    var id: Self { self }
    var title: String { self == .blur ? "Blur" : "Solid Cover" }
}

struct GalleryNormalizedPoint: Equatable, Sendable {
    let x: Double
    let y: Double
}

/// The ellipse's two radius vectors relative to its enclosing rectangle's full width and height.
struct GalleryOvalAxes: Equatable, Sendable {
    let horizontal: CGPoint
    let vertical: CGPoint

    static let upright = Self(horizontal: CGPoint(x: 0.5, y: 0), vertical: CGPoint(x: 0, y: 0.5))

    var isValid: Bool {
        let width = hypot(horizontal.x, vertical.x), height = hypot(horizontal.y, vertical.y)
        let determinant = horizontal.x * vertical.y - horizontal.y * vertical.x
        return width <= 0.500001 && height <= 0.500001 && abs(determinant) > 0.000001
    }

    func interpolated(to other: Self, fraction: CGFloat) -> Self {
        // The same ellipse can have different axis-vector representations. Blend its
        // quadratic form so the mask stays filled even across a rotation boundary.
        let inverse = 1 - fraction
        let xx = inverse * (horizontal.x * horizontal.x + vertical.x * vertical.x)
            + fraction * (other.horizontal.x * other.horizontal.x + other.vertical.x * other.vertical.x)
        let xy = inverse * (horizontal.x * horizontal.y + vertical.x * vertical.y)
            + fraction * (other.horizontal.x * other.horizontal.y + other.vertical.x * other.vertical.y)
        let yy = inverse * (horizontal.y * horizontal.y + vertical.y * vertical.y)
            + fraction * (other.horizontal.y * other.horizontal.y + other.vertical.y * other.vertical.y)
        let x = sqrt(xx)
        let y = xy / x
        return Self(horizontal: CGPoint(x: x, y: y), vertical: CGPoint(x: 0, y: sqrt(max(0, yy - y * y))))
    }
}

/// Coordinates are normalized to the upright displayed image, with a top-left origin.
struct GalleryRedaction: Equatable, Identifiable, Sendable {
    static let frameBounds = CGRect(x: 0, y: 0, width: 1, height: 1)

    let id: UUID
    var rect: CGRect
    var referenceTime: Double
    var keyframes: [GalleryCoverKeyframe]
    var detectionKind: GalleryDetectionKind?
    var style: GalleryRedactionStyle
    /// Points are relative to the current rect, so the outline moves and scales with video keyframes.
    var outline: [GalleryNormalizedPoint]?
    var isOval: Bool
    var ovalAxes: GalleryOvalAxes?

    init(id: UUID = UUID(), rect: CGRect, referenceTime: Double = 0, keyframes: [GalleryCoverKeyframe] = [],
         detectionKind: GalleryDetectionKind? = nil, style: GalleryRedactionStyle = .blur,
         outline: [GalleryNormalizedPoint]? = nil, isOval: Bool = false, ovalAxes: GalleryOvalAxes? = nil) {
        self.id = id; self.rect = rect; self.referenceTime = referenceTime; self.keyframes = keyframes
        self.detectionKind = detectionKind
        self.style = style
        self.outline = outline
        self.isOval = isOval
        self.ovalAxes = ovalAxes
    }

    var hasShape: Bool { isOval || outline != nil }

    var isValid: Bool {
        Self.valid(rect) && referenceTime.isFinite && (0...600).contains(referenceTime)
            && keyframes.count <= 6_001 && keyframes.allSatisfy(valid)
            && zip(keyframes, keyframes.dropFirst()).allSatisfy { $0.0.time < $0.1.time }
            && (outline.map { !isOval && Self.valid($0) } ?? true)
            && (ovalAxes.map { isOval && $0.isValid } ?? true)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        [rect.minX, rect.minY, rect.width, rect.height].allSatisfy(\.isFinite)
            && rect.minX >= 0 && rect.minY >= 0 && rect.width > 0 && rect.height > 0
            && rect.maxX <= 1.000001 && rect.maxY <= 1.000001
    }

    private func valid(_ keyframe: GalleryCoverKeyframe) -> Bool {
        guard (0...600).contains(keyframe.time),
              keyframe.ovalAxes.map({ isOval && $0.isValid }) ?? true else { return false }
        guard keyframe.allowsOffscreen else { return Self.valid(keyframe.rect) }
        let bounds = keyframe.rect
        return detectionKind == .face && isOval && keyframe.ovalAxes != nil
            && bounds.size.width > 0 && bounds.size.width <= 2 && bounds.size.height > 0 && bounds.size.height <= 2
            && bounds.minX >= -2 && bounds.minY >= -2 && bounds.maxX <= 3 && bounds.maxY <= 3
    }

    private static func valid(_ outline: [GalleryNormalizedPoint]) -> Bool {
        guard (3...128).contains(outline.count), outline.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) }) else {
            return false
        }
        var doubledArea = 0.0
        for index in outline.indices {
            let start = outline[index], end = outline[(index + 1) % outline.count]
            guard start != end else { return false }
            doubledArea += start.x * end.y - start.y * end.x
        }
        return abs(doubledArea) > 0.00001
    }

    func polygon(in targetBounds: CGRect) -> [CGPoint]? {
        outline?.map {
            CGPoint(x: targetBounds.minX + $0.x * targetBounds.width,
                    y: targetBounds.minY + $0.y * targetBounds.height)
        }
    }

    func shapePath(in targetBounds: CGRect, at time: Double? = nil) -> CGPath? {
        let axes = time.flatMap { ovalAxes(at: $0) } ?? ovalAxes
        if let ovalAxes = axes {
            var transform = CGAffineTransform(a: ovalAxes.horizontal.x * targetBounds.width,
                                              b: ovalAxes.horizontal.y * targetBounds.height,
                                              c: ovalAxes.vertical.x * targetBounds.width,
                                              d: ovalAxes.vertical.y * targetBounds.height,
                                              tx: targetBounds.midX, ty: targetBounds.midY)
            return CGPath(ellipseIn: CGRect(x: -1, y: -1, width: 2, height: 2), transform: &transform)
        }
        if isOval { return CGPath(ellipseIn: targetBounds, transform: nil) }
        guard let points = polygon(in: targetBounds), !points.isEmpty else { return nil }
        let path = CGMutablePath()
        path.addLines(between: points)
        path.closeSubpath()
        return path
    }

    /// Compares two static poses without treating a shaped cover's bounding box as filled.
    func covers(_ other: Self) -> Bool {
        if hasShape {
            return rect == other.rect && isOval == other.isOval && outline == other.outline && ovalAxes == other.ovalAxes
        }
        return rect.contains(other.rect)
    }

    func rect(at time: Double) -> CGRect { pose(at: time).rect }

    func visibleRect(at time: Double) -> CGRect { rect(at: time).intersection(Self.frameBounds) }

    func ovalAxes(at time: Double) -> GalleryOvalAxes? { pose(at: time).ovalAxes }

    private func pose(at time: Double) -> GalleryCoverKeyframe {
        guard let first = keyframes.first, let last = keyframes.last else {
            return GalleryCoverKeyframe(time: time, rect: rect, ovalAxes: ovalAxes)
        }
        if time <= first.time {
            return GalleryCoverKeyframe(time: time, rect: first.rect, ovalAxes: first.ovalAxes ?? ovalAxes,
                                        allowsOffscreen: first.allowsOffscreen)
        }
        if time >= last.time {
            return GalleryCoverKeyframe(time: time, rect: last.rect, ovalAxes: last.ovalAxes ?? ovalAxes,
                                        allowsOffscreen: last.allowsOffscreen)
        }
        var low = 0, high = keyframes.count - 1
        while high - low > 1 { let mid = (low + high) / 2; if keyframes[mid].time <= time { low = mid } else { high = mid } }
        let a = keyframes[low], b = keyframes[high], fraction = (time - a.time) / (b.time - a.time)
        let bounds = CGRect(x: a.rect.minX + (b.rect.minX - a.rect.minX) * fraction,
            y: a.rect.minY + (b.rect.minY - a.rect.minY) * fraction,
            width: a.rect.width + (b.rect.width - a.rect.width) * fraction,
            height: a.rect.height + (b.rect.height - a.rect.height) * fraction)
        let start = a.ovalAxes ?? ovalAxes, end = b.ovalAxes ?? ovalAxes
        let axes = start == end || fraction == 0
            ? start
            : (start ?? .upright).interpolated(to: end ?? .upright, fraction: fraction)
        return GalleryCoverKeyframe(time: time, rect: bounds, ovalAxes: axes,
                                    allowsOffscreen: a.allowsOffscreen || b.allowsOffscreen)
    }

    mutating func setRect(_ value: CGRect, at time: Double) {
        guard (0...600).contains(time) else { return }
        let inFrame = Self.valid(value)
        if keyframes.isEmpty {
            guard inFrame else { return }
            rect = value; referenceTime = time
            return
        }
        let current = pose(at: time)
        // A manual keyframe can hold an existing tracked pose at the edge. Moving or
        // resizing a cover with the editor still requires in-frame bounds.
        guard inFrame || (current.allowsOffscreen && value == current.rect) else { return }
        keyframes.removeAll { abs($0.time - time) < 0.02 }
        keyframes.append(.init(time: time, rect: value, ovalAxes: current.ovalAxes, allowsOffscreen: !inFrame))
        keyframes.sort { $0.time < $1.time }
    }

    /// Hold the existing poses on either side of the inspected output frame.
    @discardableResult
    mutating func setRect(_ value: CGRect, for frame: GalleryVideoFrameEdit) -> Bool {
        let time = frame.sourceTime.seconds
        guard (0...600).contains(time), Self.valid(value) else { return false }
        let current = pose(at: time)
        if current.rect == value { return true }
        var updates: [GalleryCoverKeyframe] = []
        for neighbor in [frame.previousSourceTime, frame.nextSourceTime].compactMap({ $0 }) {
            let seconds = neighbor.seconds
            guard (0...600).contains(seconds), seconds != time else { return false }
            if !keyframes.contains(where: { $0.time == seconds }) {
                let hold = pose(at: seconds)
                guard valid(hold) else { return false }
                updates.append(hold)
            }
        }
        updates.append(.init(time: time, rect: value, ovalAxes: current.ovalAxes))
        var revised = keyframes.filter { $0.time != time }
        guard revised.count + updates.count <= 6_001 else { return false }
        revised.append(contentsOf: updates)
        keyframes = revised.sorted { $0.time < $1.time }
        return true
    }

    /// Replace the selected oval's track only through the last consecutive match.
    /// The seed is the pose the user placed on the inspected frame.
    @discardableResult
    mutating func applyFollowedFace(_ poses: [GalleryCoverKeyframe], for frame: GalleryVideoFrameEdit) -> Bool {
        guard detectionKind == .face, isOval, let seed = poses.first, seed.time == frame.sourceTime.seconds else { return false }
        let current = pose(at: seed.time)
        guard seed.rect == current.rect, seed.ovalAxes == current.ovalAxes, valid(current) else { return false }

        let matches = poses.dropFirst()
        let expected = frame.followingSourceTimes
        guard matches.count <= expected.count,
              zip(matches, expected).allSatisfy({ $0.time == $1.seconds && valid($0) }),
              zip(poses, matches).allSatisfy({ $0.time < $1.time }) else { return false }
        guard let last = matches.last else { return true }

        var revised = keyframes.filter { $0.time < seed.time || $0.time > last.time }
        if let time = frame.restorationTime(afterFollowing: matches.count)?.seconds {
            guard time > last.time else { return false }
            if !revised.contains(where: { $0.time == time }) {
                let hold = pose(at: time)
                guard valid(hold) else { return false }
                revised.append(hold)
            }
        }
        guard revised.count + poses.count <= 6_001 else { return false }
        revised.append(current)
        revised.append(contentsOf: matches)
        keyframes = revised.sorted { $0.time < $1.time }
        return true
    }

    func pixelRect(width: Int, height: Int, time: Double = 0) -> CGRect {
        let rect = visibleRect(at: time)
        guard width > 0, height > 0, !rect.isEmpty else { return .null }
        // Expand to whole pixels, so a fractional edge never exposes source pixels.
        let x = max(0, floor(rect.minX * Double(width)))
        let y = max(0, floor(rect.minY * Double(height)))
        return CGRect(x: x, y: y, width: min(Double(width), ceil(rect.maxX * Double(width))) - x,
                      height: min(Double(height), ceil(rect.maxY * Double(height))) - y)
    }
}

struct GalleryShareEdits: Equatable, Sendable {
    var redactions: [GalleryRedaction] = []
    var trimStart: Double = 0
    var trimEnd: Double?
    var removeAudio = false
    var photoEdits: GalleryPhotoEdits?
    var videoMaximumEdge = 1_920
    var videoMaximumFrameRate = 30
    var silencedRanges: [GalleryAudioRange] = []
    var hasSpatialOrTimedEdits: Bool {
        !redactions.isEmpty || trimStart != 0 || trimEnd != nil || photoEdits != nil || !silencedRanges.isEmpty
    }

    func validated(duration: Double? = nil) throws -> Self {
        guard redactions.count <= 100, redactions.allSatisfy(\.isValid), trimStart.isFinite, trimStart >= 0,
              [960, 1_280, 1_920, 3_840].contains(videoMaximumEdge), [30, 60].contains(videoMaximumFrameRate), silencedRanges.count <= 100,
              silencedRanges.allSatisfy(\.isValid),
              trimEnd.map({ $0.isFinite && $0 > trimStart }) != false else { throw ImageSanitizer.SanitizationError.invalidConfiguration }
        if let photoEdits { _ = try photoEdits.validated() }
        if let duration {
            guard silencedRanges.allSatisfy({ $0.end <= duration }) else { throw ImageSanitizer.SanitizationError.invalidConfiguration }
            guard duration.isFinite, duration > 0, trimStart < duration,
                  (trimEnd ?? duration) <= duration + 0.001,
                  (trimEnd ?? duration) - trimStart >= 0.1 else { throw ImageSanitizer.SanitizationError.invalidConfiguration }
        }
        return self
    }
}
