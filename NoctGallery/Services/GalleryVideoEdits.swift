@preconcurrency import AVFoundation
@preconcurrency import Vision
import Foundation

struct GalleryCoverKeyframe: Equatable, Sendable {
    var time: Double
    var rect: CGRect
    var ovalAxes: GalleryOvalAxes? = nil
    var allowsOffscreen = false
}

struct GalleryAudioRange: Equatable, Identifiable, Sendable {
    var id = UUID()
    var start: Double
    var end: Double
    var isValid: Bool { start.isFinite && end.isFinite && start >= 0 && end > start && end <= 600 }
}

enum GalleryVideoTracking {
    private static let maximumFaceGap = 0.85
    private static let maximumOffscreenGap = 3.0

    enum TrackingError: LocalizedError {
        case lost
        var errorDescription: String? { "Tracking lost the selected area. Add or adjust covers manually, or choose a shorter clip." }
    }

    static func track(asset: AVAsset, cover: GalleryRedaction, start: Double, end: Double) async throws -> [GalleryCoverKeyframe] {
        guard cover.isValid, start.isFinite, end.isFinite, start >= 0, end > start, end <= 600 else { throw TrackingError.lost }
        guard cover.referenceTime >= start, cover.referenceTime <= end else { throw TrackingError.lost }
        let reference = cover.referenceTime
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        try Task.checkCancellation()
        let referenceFrame = try await generator.image(at: CMTime(seconds: min(reference, max(0, end - 0.001)), preferredTimescale: 60_000)).image
        var frames = [GalleryCoverKeyframe(time: reference, rect: cover.rect)]
        for direction in [-1.0, 1.0] {
            let handler = VNSequenceRequestHandler()
            let seed = cover.rect
            var observation = VNDetectedObjectObservation(boundingBox: CGRect(x: seed.minX, y: 1 - seed.maxY, width: seed.width, height: seed.height))
            let initialRequest = VNTrackObjectRequest(detectedObjectObservation: observation)
            initialRequest.trackingLevel = .accurate
            #if targetEnvironment(simulator)
            initialRequest.usesCPUOnly = true
            #endif
            try handler.perform([initialRequest], on: referenceFrame)
            guard let initial = initialRequest.results?.first as? VNDetectedObjectObservation, initial.confidence >= 0.4 else { throw TrackingError.lost }
            observation = initial
            var time = reference
            while direction < 0 ? time > start : time < end {
                try Task.checkCancellation()
                time = direction < 0 ? max(start, time - 0.2) : min(end, time + 0.2)
                let result = try await generator.image(at: CMTime(seconds: min(time, max(0, end - 0.001)), preferredTimescale: 60_000))
                let request = VNTrackObjectRequest(detectedObjectObservation: observation)
                request.trackingLevel = .accurate
                #if targetEnvironment(simulator)
                request.usesCPUOnly = true
                #endif
                try handler.perform([request], on: result.image)
                guard let found = request.results?.first as? VNDetectedObjectObservation, found.confidence >= 0.4 else { throw TrackingError.lost }
                observation = found
                let box = found.boundingBox
                let rect = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
                    .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard GalleryRedaction(rect: rect).isValid else { throw TrackingError.lost }
                frames.append(.init(time: time, rect: rect))
            }
        }
        return frames.sorted { $0.time < $1.time }
    }

    /// Tracks the face represented by each seed. An omitted ID has no reliable
    /// track for the full interval and must be reviewed or edited manually.
    static func trackFaces(asset: AVAsset, covers: [GalleryRedaction], start: Double, end: Double) async throws -> [UUID: [GalleryCoverKeyframe]] {
        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= 600,
              covers.count <= 100, Set(covers.map(\.id)).count == covers.count else { throw TrackingError.lost }
        let seeds = covers.filter {
            $0.isValid && $0.isOval && $0.detectionKind == .face && (start...end).contains($0.referenceTime)
        }
        guard !seeds.isEmpty else { return [:] }

        let sampleCount = max(1, Int(ceil((end - start) * 8)))
        var times = Set(seeds.map(\.referenceTime))
        for index in 0..<sampleCount {
            times.insert(start + (end - start) * Double(index) / Double(sampleCount))
        }
        times.insert(end)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let appearanceContext = FaceAppearance.makeSamplingContext()
        var samples: [FaceSample] = []
        for time in times.sorted() {
            try Task.checkCancellation()
            let sourceTime = time == end ? max(start, end - 0.001) : time
            // Match shareEditorImage's rounding so an anchor on a frame boundary
            // reads the same source frame the user saw when placing the mask.
            let timestamp = CMTime(value: Int64((sourceTime * 600_000).rounded(.up)), timescale: 600_000)
            let (frame, actualTime) = try await generator.image(at: timestamp)
            let faces = try sampledFaces(in: frame, appearanceContext: appearanceContext)
            samples.append(.init(time: time, actualTime: actualTime,
                                 aspect: CGFloat(frame.width) / CGFloat(frame.height), faces: faces))
        }

        let indices = Dictionary(uniqueKeysWithValues: samples.enumerated().map { ($0.element.time, $0.offset) })
        var matches: [UUID: FaceTrack] = [:]
        for seed in seeds {
            try Task.checkCancellation()
            guard let reference = indices[seed.referenceTime],
                  let track = try faceMatches(for: seed, reference: reference, in: samples) else { continue }
            matches[seed.id] = track
        }
        let conflicts = try conflictingTracks(matches, sampleCount: samples.count)
        var completed: [UUID: [GalleryCoverKeyframe]] = [:]
        for seed in seeds where !conflicts.contains(seed.id) {
            try Task.checkCancellation()
            guard let match = matches[seed.id], let reference = indices[seed.referenceTime],
                  let keyframes = try faceKeyframes(for: seed, match: match, reference: reference, samples: samples) else { continue }
            completed[seed.id] = keyframes
        }
        return completed
    }

    private static func sampledFaces(in frame: CGImage, appearanceContext: CGContext?) throws -> [SampledFace] {
        let request = VNDetectFaceRectanglesRequest()
        try GalleryVision.perform([request], in: frame)
        return (request.results ?? []).prefix(100).compactMap { observation in
            guard observation.confidence >= 0.35 else { return nil }
            return SampledFace(box: observation.boundingBox, roll: observation.roll?.doubleValue,
                               in: frame, appearanceContext: appearanceContext)
        }
    }

    /// Returns the corrected pose followed by reliable matches on consecutive exported frames.
    static func followCorrectedFace(asset: AVAsset, cover: GalleryRedaction,
                                    times: [CMTime]) async throws -> [GalleryCoverKeyframe] {
        guard cover.isValid, cover.isOval, cover.detectionKind == .face,
              (1...13).contains(times.count), let start = times.first,
              times.allSatisfy({ $0.isNumeric && (0...600).contains($0.seconds) }),
              zip(times, times.dropFirst()).allSatisfy({ $0 < $1 }) else { throw TrackingError.lost }
        try Task.checkCancellation()
        let rect = cover.rect(at: start.seconds)
        let seed = GalleryCoverKeyframe(time: start.seconds, rect: rect, ovalAxes: cover.ovalAxes(at: start.seconds),
                                        allowsOffscreen: !GalleryRedaction.frameBounds.contains(rect))
        var poses = [seed]
        guard times.count > 1 else { return poses }
        let context = FaceAppearance.makeSamplingContext()
        let firstImage = try await VideoSanitizer.sourceFrame(for: asset, at: start, maximumDimension: 960)
        let aspect = CGFloat(firstImage.width) / CGFloat(firstImage.height)
        let anchorFaces = try sampledFaces(in: firstImage, appearanceContext: context)
        guard let anchorIndex = matchingFace(to: rect, in: anchorFaces, initial: true),
              !isCrowded(anchorIndex, in: anchorFaces),
              let appearance = anchorFaces[anchorIndex].appearance else { return poses }
        let anchor = anchorFaces[anchorIndex]
        let alternatives = anchorFaces.enumerated().compactMap { index, other in
            index != anchorIndex && centerDistance(other.rect, from: anchor.rect) < 2 ? other.appearance : nil
        }
        var previousFaces = anchorFaces
        var previousIndex = anchorIndex
        var roll = anchor.roll
        for time in times.dropFirst() {
            try Task.checkCancellation()
            let image = try await VideoSanitizer.sourceFrame(for: asset, at: time, maximumDimension: 960)
            let faces = try sampledFaces(in: image, appearanceContext: context)
            let previous = previousFaces[previousIndex]
            guard let index = matchingFace(to: previous.rect, in: faces, initial: false),
                  !isCrowded(index, in: faces),
                  matchingFace(to: faces[index].rect, in: previousFaces, initial: false) == previousIndex,
                  isDirectAppearanceMatch(faces[index], previousIndex: previousIndex, in: previousFaces),
                  appearanceMatch(in: faces, near: previous.rect, radius: 0.7, template: appearance,
                                  alternatives: alternatives) == index else { break }
            let face = faces[index]
            roll = face.roll ?? roll
            let rotation = (roll.flatMap { current in anchor.roll.map { current - $0 } } ?? 0)
                .remainder(dividingBy: 2 * .pi)
            let pose = transferredCorrection(seed, from: anchor.rect, to: face.rect, rotation: rotation,
                                             aspect: aspect, at: time.seconds)
            var validation = cover
            validation.keyframes = [pose]
            guard validation.isValid else { break }
            poses.append(pose)
            previousFaces = faces
            previousIndex = index
        }
        try Task.checkCancellation()
        return poses
    }

    /// Move the user's center offset and ellipse radii with the face in display coordinates.
    private static func transferredCorrection(_ seed: GalleryCoverKeyframe, from anchor: CGRect, to face: CGRect,
                                              rotation: CGFloat, aspect: CGFloat, at time: Double) -> GalleryCoverKeyframe {
        let scale = sqrt((face.width * face.height) / (anchor.width * anchor.height))
        let sine = sin(rotation), cosine = cos(rotation)
        func transformed(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: scale * (cosine * x - sine * y / aspect),
                    y: scale * (sine * x * aspect + cosine * y))
        }
        let offset = transformed(seed.rect.midX - anchor.midX, seed.rect.midY - anchor.midY)
        let axes = seed.ovalAxes ?? .upright
        let h = transformed(axes.horizontal.x * seed.rect.width, axes.horizontal.y * seed.rect.height)
        let v = transformed(axes.vertical.x * seed.rect.width, axes.vertical.y * seed.rect.height)
        let width = 2 * hypot(h.x, v.x), height = 2 * hypot(h.y, v.y)
        let rect = CGRect(x: face.midX + offset.x - width / 2, y: face.midY + offset.y - height / 2,
                          width: width, height: height)
        return .init(time: time, rect: rect, ovalAxes: GalleryOvalAxes(horizontal: CGPoint(x: h.x / width, y: h.y / height),
                       vertical: CGPoint(x: v.x / width, y: v.y / height)), allowsOffscreen: !GalleryRedaction.frameBounds.contains(rect))
    }

    private struct SampledFace {
        let rect: CGRect
        let roll: CGFloat?
        let appearance: FaceAppearance?

        init?(box: CGRect, roll: Double?, in frame: CGImage, appearanceContext: CGContext?) {
            guard [box.minX, box.minY, box.width, box.height].allSatisfy(\.isFinite),
                  box.width > 0, box.height > 0, box.width <= 1, box.height <= 1 else { return nil }
            let rect = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
            self.rect = rect
            self.roll = roll.flatMap { $0.isFinite ? CGFloat(-$0) : nil }
            appearance = appearanceContext.flatMap { FaceAppearance(frame: frame, rect: rect, context: $0) }
        }
    }

    /// A small local appearance sample used only within this tracking run.
    private struct FaceAppearance {
        private static let side = 6
        private let colors: [UInt8]

        static func makeSamplingContext() -> CGContext? {
            let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            context?.interpolationQuality = .medium
            context?.setBlendMode(.copy)
            return context
        }

        init?(frame: CGImage, rect: CGRect, context: CGContext) {
            let core = rect.insetBy(dx: rect.width * 0.13, dy: rect.height * 0.10)
            let pixels = CGRect(x: core.minX * CGFloat(frame.width), y: core.minY * CGFloat(frame.height),
                                width: core.width * CGFloat(frame.width), height: core.height * CGFloat(frame.height))
            let side = Self.side
            guard pixels.width >= CGFloat(side), pixels.height >= CGFloat(side),
                  let crop = frame.cropping(to: pixels.integral),
                  let data = context.data else { return nil }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
            let bytes = data.assumingMemoryBound(to: UInt8.self)
            var sample: [UInt8] = []
            sample.reserveCapacity(side * side * 3)
            for index in stride(from: 0, to: side * side * 4, by: 4) {
                sample.append(bytes[index])
                sample.append(bytes[index + 1])
                sample.append(bytes[index + 2])
            }
            colors = sample
        }

        func distance(to other: Self) -> CGFloat {
            let difference = zip(colors, other.colors).reduce(0) { total, pair in
                total + abs(Int(pair.0) - Int(pair.1))
            }
            return CGFloat(difference) / CGFloat(colors.count * 255)
        }
    }

    private struct FaceSample {
        let time: Double
        let actualTime: CMTime
        let aspect: CGFloat
        let faces: [SampledFace]
    }

    private enum FrameEdge: CaseIterable {
        case left, right, top, bottom

        private var horizontal: Bool { self == .left || self == .right }
        private var inward: CGFloat { self == .left || self == .top ? 1 : -1 }

        func depth(of rect: CGRect) -> CGFloat {
            let center = horizontal ? rect.midX : rect.midY
            return inward > 0 ? center : 1 - center
        }

        func length(of rect: CGRect) -> CGFloat { horizontal ? rect.width : rect.height }

        func crossDistance(from a: CGRect, to b: CGRect) -> CGFloat {
            horizontal ? abs(a.midY - b.midY) / a.height : abs(a.midX - b.midX) / a.width
        }

        func justOutside(_ rect: CGRect) -> CGRect {
            let offset = -(depth(of: rect) + length(of: rect) / 2 + 0.005) * inward
            return horizontal ? rect.offsetBy(dx: offset, dy: 0) : rect.offsetBy(dx: 0, dy: offset)
        }

        func restoreClippedLength(of rect: CGRect, using reference: CGRect) -> CGRect {
            let visibleEdgeDepth = depth(of: rect) - length(of: rect) / 2
            guard visibleEdgeDepth <= 0.018 else { return rect }
            let added = max(0, length(of: reference) - length(of: rect))
            if horizontal {
                return CGRect(x: rect.minX - (inward > 0 ? added : 0), y: rect.minY,
                              width: rect.width + added, height: rect.height)
            }
            return CGRect(x: rect.minX, y: rect.minY - (inward > 0 ? added : 0),
                          width: rect.width, height: rect.height + added)
        }
    }

    private struct OffscreenGap {
        let edge: FrameEdge
        let before: Int
        let after: Int
    }

    private struct FaceTrack {
        var observations: [Int?]
        var offscreenGaps: [OffscreenGap] = []
    }

    private static func faceMatches(for seed: GalleryRedaction, reference: Int, in samples: [FaceSample]) throws -> FaceTrack? {
        guard let initial = matchingFace(to: seed.rect(at: seed.referenceTime), in: samples[reference].faces,
                                         initial: true),
              !isCrowded(initial, in: samples[reference].faces) else { return nil }
        var track = FaceTrack(observations: [Int?](repeating: nil, count: samples.count))
        track.observations[reference] = initial
        let anchor = (sample: reference, face: initial)
        for direction in [-1, 1] {
            var last = anchor, previous = anchor, trusted = anchor
            var confirmation: (sample: Int, face: Int)?
            for index in stride(from: reference + direction, to: direction < 0 ? -1 : samples.count, by: direction) {
                if index.isMultiple(of: 16) { try Task.checkCancellation() }
                let sample = samples[index]
                let lastSample = samples[last.sample]
                let elapsed = abs(sample.time - lastSample.time)
                let lastFaces = samples[last.sample].faces
                let lastRect = lastFaces[last.face].rect
                let previousSample = samples[previous.sample]
                let priorRect = previousSample.faces[previous.face].rect
                let joinsAdjacent = index == last.sample + direction
                let found: Int
                if let pending = confirmation {
                    guard index == pending.sample else { continue }
                    found = pending.face
                    confirmation = nil
                } else if joinsAdjacent, let direct = matchingFace(to: lastRect, in: sample.faces, initial: false),
                   matchingFace(to: sample.faces[direct].rect, in: lastFaces, initial: false) == last.face,
                   !isCrowded(direct, in: sample.faces), !isCrowded(last.face, in: lastFaces),
                   isDirectAppearanceMatch(sample.faces[direct], previousIndex: last.face, in: lastFaces) {
                    found = direct
                    let rect = sample.faces[direct].rect
                    if FrameEdge.allCases.allSatisfy({ $0.depth(of: rect) > $0.length(of: rect) * 0.9 }) {
                        trusted = (index, direct)
                    }
                } else {
                    let exit = previousSample.actualTime != lastSample.actualTime
                        ? departureEdge(from: priorRect, to: lastRect) : nil
                    guard elapsed <= (exit == nil ? maximumFaceGap : maximumOffscreenGap) else { return nil }
                    let templates = samples[trusted.sample].faces
                    let template = templates[trusted.face]
                    guard let appearance = template.appearance else { continue }
                    let alternatives = templates.enumerated().compactMap { offset, face in
                        offset != trusted.face && centerDistance(face.rect, from: template.rect) < 2
                            ? face.appearance : nil
                    }
                    if let edge = exit, elapsed >= 0.35 {
                        guard let returned = appearanceMatch(in: sample.faces, near: template.rect, radius: 2,
                                                              template: appearance, alternatives: alternatives, maximumDistance: 0.13,
                                                              eligible: { face in
                            edge.depth(of: face.rect) <= edge.length(of: template.rect) * 1.45
                                && edge.crossDistance(from: lastRect, to: face.rect) <= 0.8
                        }),
                        let next = nextDistinctSample(after: index, direction: direction, in: samples),
                        let confirmed = appearanceMatch(in: samples[next].faces, near: sample.faces[returned].rect, radius: 0.95,
                                                        template: appearance, alternatives: alternatives, maximumDistance: 0.13,
                                                        eligible: { face in
                            edge.depth(of: face.rect) - edge.depth(of: sample.faces[returned].rect)
                                >= edge.length(of: template.rect) * 0.06
                        }),
                        isSimilar(samples[next].faces[confirmed], to: sample.faces[returned]) else { continue }
                        found = returned
                        confirmation = (next, confirmed)
                        track.offscreenGaps.append(.init(edge: edge, before: min(last.sample, index), after: max(last.sample, index)))
                    } else {
                        let lastStep = lastSample.time - previousSample.time
                        let multiplier = lastStep == 0 ? 0 : min(6, (sample.time - lastSample.time) / lastStep)
                        let target = lastRect.offsetBy(dx: (lastRect.midX - priorRect.midX) * multiplier,
                                                       dy: (lastRect.midY - priorRect.midY) * multiplier)
                        guard let recovered = appearanceMatch(in: sample.faces, near: target, radius: 0.55 + elapsed * 1.8,
                                                              template: appearance, alternatives: alternatives) else { continue }
                        if !joinsAdjacent {
                            guard let next = nextDistinctSample(after: index, direction: direction, in: samples),
                                  let confirmed = appearanceMatch(in: samples[next].faces, near: sample.faces[recovered].rect,
                                                                  radius: 0.85, template: appearance, alternatives: alternatives),
                                  isSimilar(samples[next].faces[confirmed], to: sample.faces[recovered]) else { continue }
                            confirmation = (next, confirmed)
                        }
                        found = recovered
                    }
                }
                track.observations[index] = found
                if sample.actualTime != lastSample.actualTime { previous = last }
                last = (index, found)
            }
            guard last.sample == (direction < 0 ? 0 : samples.count - 1) else { return nil }
        }
        return track
    }

    private static func departureEdge(from previous: CGRect, to last: CGRect) -> FrameEdge? {
        let candidates = FrameEdge.allCases.filter { edge in
            let size = edge.length(of: last)
            return edge.depth(of: last) <= size
                && edge.depth(of: previous) - edge.depth(of: last) >= size * 0.10
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func nextDistinctSample(after index: Int, direction: Int, in samples: [FaceSample]) -> Int? {
        stride(from: index + direction, to: direction < 0 ? -1 : samples.count, by: direction)
            .prefix { abs(samples[$0].time - samples[index].time) <= 0.25 }
            .first { samples[$0].actualTime != samples[index].actualTime }
    }

    private static func isSimilar(_ a: SampledFace, to b: SampledFace) -> Bool {
        guard let first = a.appearance, let second = b.appearance else { return true }
        return first.distance(to: second) <= 0.21
    }

    private static func isDirectAppearanceMatch(_ candidate: SampledFace, previousIndex: Int, in faces: [SampledFace]) -> Bool {
        let previous = faces[previousIndex]
        guard let appearance = candidate.appearance, let baseline = previous.appearance else { return true }
        let distance = appearance.distance(to: baseline)
        return distance <= 0.21 && faces.enumerated().allSatisfy { index, face in
            guard index != previousIndex, centerDistance(face.rect, from: previous.rect) < 2,
                  let alternative = face.appearance else { return true }
            return appearance.distance(to: alternative) - distance >= 0.015
        }
    }

    private static func appearanceMatch(in faces: [SampledFace], near target: CGRect, radius: CGFloat,
                                        template: FaceAppearance, alternatives: [FaceAppearance], maximumDistance: CGFloat = 0.145,
                                        eligible: (SampledFace) -> Bool = { _ in true }) -> Int? {
        var best: (index: Int, distance: CGFloat)?
        var second = CGFloat.infinity
        for (index, face) in faces.enumerated() {
            guard centerDistance(face.rect, from: target) <= radius,
                  (0.55...1.8).contains(face.rect.width / target.width),
                  (0.55...1.8).contains(face.rect.height / target.height),
                  let appearance = face.appearance else { continue }
            let distance = appearance.distance(to: template)
            if distance < (best?.distance ?? .infinity) {
                second = best?.distance ?? .infinity
                best = (index, distance)
            } else {
                second = min(second, distance)
            }
        }
        // A stronger appearance outside the allowed path makes this return ambiguous.
        guard let best, best.distance <= maximumDistance, second - best.distance >= 0.027, eligible(faces[best.index]),
              let candidate = faces[best.index].appearance,
              alternatives.allSatisfy({ candidate.distance(to: $0) - best.distance >= 0.021 }) else { return nil }
        return best.index
    }

    private static func centerDistance(_ rect: CGRect, from target: CGRect) -> CGFloat {
        hypot((rect.midX - target.midX) / target.width, (rect.midY - target.midY) / target.height)
    }

    private static func matchingFace(to target: CGRect, in faces: [SampledFace], initial: Bool) -> Int? {
        let scaleRange = initial ? 0.42...1.9 : 0.65...1.55
        let movementLimit: CGFloat = initial ? 0.46 : 0.58
        var best: (index: Int, score: CGFloat)?
        var second = CGFloat.infinity
        for (index, face) in faces.enumerated() {
            let rect = face.rect
            let widthRatio = rect.width / target.width, heightRatio = rect.height / target.height
            let distance = centerDistance(rect, from: target)
            guard scaleRange.contains(widthRatio), scaleRange.contains(heightRatio), distance <= movementLimit else { continue }
            let sharedArea = intersectionArea(rect, target)
            let overlap = sharedArea / (rect.width * rect.height + target.width * target.height - sharedArea)
            guard initial || overlap >= 0.20 else { continue }
            let score = distance + 0.22 * hypot(log(widthRatio), log(heightRatio)) + 0.18 * (1 - overlap)
            if let current = best, current.score <= score {
                second = min(second, score)
            } else {
                second = best?.score ?? .infinity
                best = (index, score)
            }
        }
        guard let best, second - best.score >= 0.16 else { return nil }
        return best.index
    }

    private static func isCrowded(_ winnerIndex: Int, in faces: [SampledFace]) -> Bool {
        let winner = faces[winnerIndex].rect
        return faces.enumerated().contains { index, face in
            let rect = face.rect
            return index != winnerIndex &&
                intersectionArea(winner, rect) > 0.28 * min(winner.width * winner.height, rect.width * rect.height)
        }
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        return intersection.isEmpty ? 0 : intersection.width * intersection.height
    }

    private static func conflictingTracks(_ matches: [UUID: FaceTrack], sampleCount: Int) throws -> Set<UUID> {
        var conflicts = Set<UUID>()
        guard matches.count > 1 else { return conflicts }
        for index in 0..<sampleCount {
            if index.isMultiple(of: 16) { try Task.checkCancellation() }
            var assignments: [Int: UUID] = [:]
            for (id, track) in matches {
                if let observation = track.observations[index], let other = assignments.updateValue(id, forKey: observation) {
                    conflicts.insert(id)
                    conflicts.insert(other)
                }
            }
        }
        return conflicts
    }

    private static func faceKeyframes(for seed: GalleryRedaction, match: FaceTrack, reference: Int,
                                      samples: [FaceSample]) throws -> [GalleryCoverKeyframe]? {
        let anchor = samples[reference]
        guard let referenceMatch = match.observations[reference] else { return nil }
        let referenceFace = anchor.faces[referenceMatch]
        guard let referenceOval = GalleryRedactionSuggestions.fittedVideoFaceOval(referenceFace.rect,
            rotation: referenceFace.roll ?? 0, imageAspect: anchor.aspect) else { return nil }
        let original = seed.rect(at: seed.referenceTime)
        let scale = max(1, original.width / referenceOval.bounds.width, original.height / referenceOval.bounds.height)
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        var keyframes: [GalleryCoverKeyframe] = []
        var decodedTimes: [CMTime] = []
        var poseIndices: [Int: Int] = [:]
        var lastInteriorRect = referenceFace.rect
        var roll = referenceFace.roll ?? 0
        for (index, sample) in samples.enumerated() {
            if index.isMultiple(of: 16) { try Task.checkCancellation() }
            guard let observation = match.observations[index] else { continue }
            let face = sample.faces[observation]
            roll = face.roll ?? roll
            var detectorRect = face.rect
            for edge in FrameEdge.allCases {
                detectorRect = edge.restoreClippedLength(of: detectorRect, using: lastInteriorRect)
            }
            if FrameEdge.allCases.allSatisfy({ $0.depth(of: face.rect) > $0.length(of: face.rect) * 0.65 }) {
                lastInteriorRect = face.rect
            }
            guard let oval = GalleryRedactionSuggestions.fittedVideoFaceOval(detectorRect, rotation: roll,
                                                                             imageAspect: sample.aspect) else { return nil }
            let rect = oval.bounds.insetBy(dx: (1 - scale) * oval.bounds.width / 2,
                                           dy: (1 - scale) * oval.bounds.height / 2)
            poseIndices[index] = keyframes.count
            decodedTimes.append(sample.actualTime)
            keyframes.append(.init(time: sample.time, rect: rect, ovalAxes: oval.axes ?? .upright,
                                   allowsOffscreen: !frame.contains(rect)))
        }
        var bridgePoses: [GalleryCoverKeyframe] = []
        for gap in match.offscreenGaps {
            guard let before = poseIndices[gap.before], let after = poseIndices[gap.after],
                  let departing = decodedTimes[..<before].indices.reversed().first(where: {
                      decodedTimes[$0] != decodedTimes[before]
                  }),
                  let returning = decodedTimes[(after + 1)...].indices.first(where: {
                      decodedTimes[$0] != decodedTimes[after]
                  }) else { return nil }
            bridgePoses += offscreenPoses(edge: gap.edge, before: keyframes[before], after: keyframes[after],
                                          departing: keyframes[departing], returning: keyframes[returning])
        }
        keyframes += bridgePoses
        keyframes.sort { $0.time < $1.time }
        var proposed = seed
        proposed.keyframes = keyframes
        guard proposed.isValid else { return nil }
        return keyframes
    }

    private static func offscreenPoses(edge: FrameEdge, before: GalleryCoverKeyframe, after: GalleryCoverKeyframe,
                                       departing: GalleryCoverKeyframe, returning: GalleryCoverKeyframe) -> [GalleryCoverKeyframe] {
        let maximumTravelTime = min(0.55, (after.time - before.time) * 0.43)
        let departureSpeed = (edge.depth(of: departing.rect) - edge.depth(of: before.rect)) / (before.time - departing.time)
        let returnSpeed = (edge.depth(of: returning.rect) - edge.depth(of: after.rect)) / (returning.time - after.time)
        func outsidePose(from pose: GalleryCoverKeyframe, speed: CGFloat, direction: Double) -> GalleryCoverKeyframe {
            let outside = edge.justOutside(pose.rect)
            let distance = abs(edge.depth(of: pose.rect) - edge.depth(of: outside))
            let travelTime = min(maximumTravelTime, max(0.04, distance / max(0.025, speed)))
            return .init(time: pose.time + direction * travelTime, rect: outside, ovalAxes: pose.ovalAxes,
                         allowsOffscreen: true)
        }
        return [outsidePose(from: before, speed: departureSpeed, direction: 1),
                outsidePose(from: after, speed: returnSpeed, direction: -1)]
    }
}

enum GalleryAudioRedaction {
    /// Copies decoded PCM before muting. Intervals use original source timestamps.
    static func mute(_ sample: CMSampleBuffer, ranges: [GalleryAudioRange]) throws -> CMSampleBuffer {
        guard !ranges.isEmpty else { return sample }
        guard ranges.allSatisfy(\.isValid), let original = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              description.mFormatID == kAudioFormatLinearPCM, description.mSampleRate.isFinite, description.mSampleRate > 0,
              description.mBytesPerFrame > 0, description.mBytesPerFrame <= 32 else { throw VideoSanitizer.VideoError.conversionFailed }
        let count = CMSampleBufferGetNumSamples(sample), bytesPerFrame = Int(description.mBytesPerFrame)
        let length = CMBlockBufferGetDataLength(original)
        guard count > 0, length == count * bytesPerFrame, length <= 4_194_304 else { throw VideoSanitizer.VideoError.conversionFailed }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample).seconds
        guard timestamp.isFinite else { throw VideoSanitizer.VideoError.conversionFailed }
        var data = Data(count: length)
        defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
        let copied = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(original, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard copied == kCMBlockBufferNoErr else { throw VideoSanitizer.VideoError.conversionFailed }
        for range in ranges {
            let first = max(0, min(count, Int(floor((range.start - timestamp) * description.mSampleRate))))
            let last = max(0, min(count, Int(ceil((range.end - timestamp) * description.mSampleRate))))
            if last > first { data.resetBytes(in: (first * bytesPerFrame)..<(last * bytesPerFrame)) }
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: length,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: length, flags: 0, blockBufferOut: &block) == noErr,
              let block else { throw VideoSanitizer.VideoError.conversionFailed }
        let replaced = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: length) }
        guard replaced == noErr else { throw VideoSanitizer.VideoError.conversionFailed }
        var timing = CMSampleTimingInfo()
        guard CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing) == noErr else { throw VideoSanitizer.VideoError.conversionFailed }
        var size = bytesPerFrame
        var output: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: count,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &output) == noErr,
              let output else { throw VideoSanitizer.VideoError.conversionFailed }
        return output
    }
}
