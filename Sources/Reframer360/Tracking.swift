import AVFoundation
import CoreVideo
import Foundation
import simd
import Vision

// MARK: - Track data

/// Direction of the tracked subject at a moment in time.
struct TrackPoint: Codable, Equatable {
    var time: Double
    var yaw: Float
    var pitch: Float
    /// Subject size (geometric mean of tan(half width) and tan(half height)).
    var size: Float? = nil
    /// Subject size relative to the frame when it was selected .
    var frac: Float? = nil

    /// Max gap between samples that still counts as one continuous track.
    static let maxGap = 0.6

    /// Linear interpolation; nil outside a tracked segment.
    static func sample(_ pts: [TrackPoint], at t: Double) -> (yaw: Float, pitch: Float, size: Float?, frac: Float?)? {
        guard let first = pts.first, let last = pts.last, t >= first.time, t <= last.time else { return nil }
        guard let i = pts.lastIndex(where: { $0.time <= t }) else { return nil }
        if i + 1 >= pts.count { return (pts[i].yaw, pts[i].pitch, pts[i].size, pts[i].frac) }
        let a = pts[i], b = pts[i + 1]
        let span = b.time - a.time
        if span > maxGap { return nil }
        let s = Float(span > 0 ? (t - a.time) / span : 0)
        var size = a.size
        if let sa = a.size, let sb = b.size { size = sa + (sb - sa) * s }
        return (wrapDegrees(a.yaw + wrapDegrees(b.yaw - a.yaw) * s), a.pitch + (b.pitch - a.pitch) * s, size, a.frac)
    }

    /// Continuous segments, for drawing on the timeline.
    static func segments(_ pts: [TrackPoint]) -> [ClosedRange<Double>] {
        guard var start = pts.first?.time, var prev = pts.first?.time else { return [] }
        var out: [ClosedRange<Double>] = []
        for p in pts.dropFirst() {
            if p.time - prev > maxGap {
                out.append(start...prev)
                start = p.time
            }
            prev = p.time
        }
        out.append(start...prev)
        return out
    }

    /// Moving-average smoothing (yaw unwrapped first) to remove tracker jitter.
    static func smoothed(_ pts: [TrackPoint], radius: Int = 4) -> [TrackPoint] {
        guard pts.count > 2 else { return pts }
        var unwrapped: [Float] = [pts[0].yaw]
        for p in pts.dropFirst() {
            let prev = unwrapped[unwrapped.count - 1]
            unwrapped.append(prev + wrapDegrees(p.yaw - prev))
        }
        var out = pts
        let sizeRadius = radius * 3          // the box size jitters more than its position
        for i in pts.indices {
            let lo = max(0, i - radius), hi = min(pts.count - 1, i + radius)
            var sy: Float = 0, sp: Float = 0
            for j in lo...hi { sy += unwrapped[j]; sp += pts[j].pitch }
            let n = Float(hi - lo + 1)
            out[i].yaw = wrapDegrees(sy / n)
            out[i].pitch = sp / n
            if pts[i].size != nil {
                let slo = max(0, i - sizeRadius), shi = min(pts.count - 1, i + sizeRadius)
                var ss: Float = 0, sn: Float = 0
                for j in slo...shi { if let v = pts[j].size { ss += v; sn += 1 } }
                if sn > 0 { out[i].size = ss / sn }
            }
        }
        return out
    }
}

enum TrackStore {
    private static func key(_ url: URL) -> String { "track:" + url.path }

    static func load(_ url: URL) -> [TrackPoint] {
        guard let d = UserDefaults.standard.data(forKey: key(url)),
              let p = try? JSONDecoder().decode([TrackPoint].self, from: d) else { return [] }
        return p
    }

    static func save(_ p: [TrackPoint], for url: URL) {
        if p.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(url))
        } else if let d = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(d, forKey: key(url))
        }
    }
}

/// Combines keyframes (FOV, roll, projection) with the Deep Track path (yaw, pitch).
enum CameraPath {
    static func view(at t: Double, keyframes: [Keyframe], track: [TrackPoint], base: ViewParams) -> ViewParams? {
        let k = Keyframe.interpolate(keyframes, at: t)
        guard let tp = TrackPoint.sample(track, at: t) else { return k }
        var v = k ?? base
        v.yaw = tp.yaw
        v.pitch = tp.pitch
        return v
    }
}

// MARK: - Geometry helpers

extension ViewParams {
    /// World direction through a point of the reframe view (ndc: -1...1, y up).
    func direction(ndcX: Float, ndcY: Float, aspect: Float) -> SIMD3<Float> {
        let t = tan(fov * .pi / 360)
        let d = simd_normalize(SIMD3<Float>(ndcX * t * aspect, ndcY * t, -1))
        let r = rotation * SIMD4<Float>(d.x, d.y, d.z, 0)
        return simd_normalize(SIMD3<Float>(r.x, r.y, r.z))
    }
}

func yawPitch(of d: SIMD3<Float>) -> (yaw: Float, pitch: Float) {
    (atan2(d.x, -d.z) * 180 / .pi, asin(max(-1, min(1, d.y))) * 180 / .pi)
}

func angleBetween(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
    acos(max(-1, min(1, simd_dot(a, b))))
}

/// What the user marked: subject direction and angular half-size (radians).
/// For a regular video: centre in crop units (yaw = % of width, pitch = % of height, + up)
/// and half-size as a fraction of the frame width / height.
struct SubjectSelection {
    var yaw: Float
    var pitch: Float
    var halfWidth: Float
    var halfHeight: Float
    /// Subject size / tan(half vertical FOV) at the moment of selection.
    var frac: Float
}

// MARK: - Tracker

/// Follows a subject through the 360 video. A virtual "tracking camera" is rendered
/// around the subject, Vision tracks it in that view, and the camera re-centres when
/// the subject drifts, so the subject never hits a cube seam or the image edge.
final class SubjectTracker {
    private let lock = NSLock()
    private var _stopped = false
    private var stopped: Bool {
        lock.lock(); defer { lock.unlock() }
        return _stopped
    }

    func stop() {
        lock.lock(); _stopped = true; lock.unlock()
    }


    /// Outcome of a tracking run.
    struct Result {
        var points: [TrackPoint]
        /// Source time where the subject was lost for good (nil: tracked to the end or stopped by the user).
        var lostAt: Double?
        /// How many times the subject was lost and found again.
        var recoveries: Int
    }

    func run(media m: LoadedMedia, from start: Double, subject: SubjectSelection,
             progress: @escaping (Double) -> Void) async throws -> Result {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Result, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    cont.resume(returning: try self.track(media: m, from: start, subject: subject, progress: progress))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    private func track(media m: LoadedMedia, from start: Double, subject: SubjectSelection,
                       progress: (Double) -> Void) throws -> Result {
        guard let renderer = Renderer(model: nil) else { throw ExportError.metal }
        renderer.fisheye = m.fisheye
        renderer.quarterTurns = m.quarterTurns
        // Regular video: Vision looks at the whole frame (scaled down, same shape); 360: a virtual tracking camera.
        let flat = m.kind == .flat
        var width = 960, height = 540
        if flat, m.trackSize.width > 0, m.trackSize.height > 0 {
            let r = m.trackSize.width / m.trackSize.height
            if r >= 1 { height = max(2, Int((960 / r / 2).rounded()) * 2) }
            else { width = max(2, Int((960 * r / 2).rounded()) * 2); height = 960 }
        }

        let reader = try AVAssetReader(asset: m.playAsset)
        reader.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), end: m.duration)
        let output: AVAssetReaderOutput
        if let vc = m.videoComposition {
            let o = AVAssetReaderVideoCompositionOutput(videoTracks: m.readerVideoTracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ])
            o.videoComposition = vc
            output = o
        } else {
            output = AVAssetReaderTrackOutput(track: m.readerVideoTracks[0], outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ])
        }
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw ExportError.reader }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ExportError.reader }
        defer { if reader.status == .reading { reader.cancelReading() } }

        // Work buffer the tracking camera renders into.
        var work: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
        ]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &work)
        guard let work else { throw ExportError.metal }

        // Tracking camera: wide enough to see the subject plus room to move.
        let aspect = Float(width) / Float(height)
        let subjectSpan = max(subject.halfWidth, subject.halfHeight) * 2 * 180 / .pi
        var cam = ViewParams()
        cam.projection = flat ? .raw : .reframe
        cam.fov = min(110, max(50, subjectSpan * 3.5))
        cam.yaw = subject.yaw
        cam.pitch = subject.pitch
        let tCam = tan(cam.fov * .pi / 360)

        func boxSize(_ halfW: Float, _ halfH: Float) -> CGSize {
            let w = min(0.8, max(0.03, tan(halfW) / (tCam * aspect)))
            let h = min(0.8, max(0.03, tan(halfH) / tCam))
            return CGSize(width: CGFloat(w), height: CGFloat(h))
        }
        func centred(_ s: CGSize) -> CGRect {
            CGRect(x: 0.5 - s.width / 2, y: 0.5 - s.height / 2, width: s.width, height: s.height)
        }
        func makeRequest(_ box: CGRect) -> VNTrackObjectRequest {
            let r = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: box))
            r.trackingLevel = .accurate
            return r
        }

        // Appearance of the subject (Vision feature print), used to verify the tracker
        // and to find the subject again after it was hidden or lost.
        func featurePrint(_ box: CGRect) -> VNFeaturePrintObservation? {
            let r = VNGenerateImageFeaturePrintRequest()
            r.regionOfInterest = box.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            guard !r.regionOfInterest.isEmpty else { return nil }
            try? VNImageRequestHandler(cvPixelBuffer: work, orientation: .up).perform([r])
            return r.results?.first as? VNFeaturePrintObservation
        }
        func distance(_ a: VNFeaturePrintObservation?, _ b: VNFeaturePrintObservation?) -> Float? {
            guard let a, let b else { return nil }
            var d: Float = 0
            do { try a.computeDistance(&d, to: b) } catch { return nil }
            return d
        }
        func moved(_ box: CGRect, dx: CGFloat, dy: CGFloat) -> CGRect {
            box.offsetBy(dx: dx, dy: dy)
        }

        var handler = VNSequenceRequestHandler()
        let startBox: CGRect
        if flat {
            // Whole frame in Vision coordinates (origin bottom-left).
            let cx = 0.5 + CGFloat(subject.yaw) / 100, cy = 0.5 + CGFloat(subject.pitch) / 100
            let hw = CGFloat(subject.halfWidth), hh = CGFloat(subject.halfHeight)
            startBox = CGRect(x: cx - hw, y: cy - hh, width: hw * 2, height: hh * 2)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        } else {
            startBox = centred(boxSize(subject.halfWidth, subject.halfHeight))
        }
        var request = makeRequest(startBox)
        var points: [TrackPoint] = []
        var lowConfidence = 0
        var frameIndex = 0
        var analysed = 0
        let step = m.fps > 40 ? 2 : 1          // analyse ~30 fps
        let analysedFPS = max(1, Double(m.fps) / Double(step))

        // Reference appearance + "how different is the background" scale, measured on the first frame.
        var reference: VNFeaturePrintObservation?
        /// Latest looks of the subject while it was tracked confidently (it changes with pose and light).
        var recent: [VNFeaturePrintObservation] = []
        var matchThreshold: Float = 0
        var lastBox = startBox                 // last good box in the tracking camera
        var lostSince: Double?                 // source time the subject went missing
        var lostFrames = 0
        var driftStrikes = 0
        var verifiedCount = 0                  // points up to the last successful identity check
        var recoveries = 0
        var lostAt: Double?
        let maxLostSeconds = 3.0               // keep searching this long before giving up
        let verifyEvery = max(1, Int(analysedFPS / 4))   // check identity ~4 times a second
        var lastAppearanceUpdate = -Double.infinity        // the subject's look is refreshed at most once a second
        let searchEvery = max(1, Int(analysedFPS / 5))   // search ~5 times a second while lost

        func appearanceDistance(_ fp: VNFeaturePrintObservation?) -> Float? {
            ([reference] + recent).compactMap { distance(fp, $0) }.min()
        }
        func appearanceDistance(_ box: CGRect) -> Float? { appearanceDistance(featurePrint(box)) }

        /// Looks for the subject in the current tracking view. Returns its box if found.
        func search() -> CGRect? {
            guard matchThreshold > 0 else { return nil }
            var candidates: [CGRect] = []
            let w = lastBox.width, h = lastBox.height
            // Salient objects in view, resized to the subject's last size.
            let sal = VNGenerateObjectnessBasedSaliencyImageRequest()
            try? VNImageRequestHandler(cvPixelBuffer: work, orientation: .up).perform([sal])
            if let obs = (sal.results?.first as? VNSaliencyImageObservation)?.salientObjects {
                for o in obs.prefix(6) {
                    let b = o.boundingBox
                    candidates.append(CGRect(x: b.midX - w / 2, y: b.midY - h / 2, width: w, height: h))
                    if b.width < 0.8 && b.height < 0.8 { candidates.append(b) }
                }
            }
            // A grid around where it was last seen.
            for gy in -2...2 {
                for gx in -2...2 {
                    candidates.append(moved(lastBox, dx: CGFloat(gx) * w * 0.75, dy: CGFloat(gy) * h * 0.75))
                }
            }
            var best: (box: CGRect, d: Float)?
            for c in candidates {
                let inView = c.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                guard inView.width * inView.height > c.width * c.height * 0.6,
                      let d = appearanceDistance(inView) else { continue }
                if best == nil || d < best!.d { best = (inView, d) }
            }
            guard let best, best.d < matchThreshold else { return nil }
            return best.box
        }

        while !stopped, let sb = output.copyNextSampleBuffer() {
            frameIndex += 1
            if (frameIndex - 1) % step != 0 { continue }
            guard let src = CMSampleBufferGetImageBuffer(sb) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds
            analysed += 1

            renderer.render(view: cam, kind: m.kind, sourcePixelBuffer: src, into: work)

            if reference == nil {
                reference = featurePrint(startBox)
                // Distance to nearby background patches sets the bar for "same subject".
                let w = startBox.width, h = startBox.height
                let bg = [(-1.6, 0.0), (1.6, 0.0), (0.0, -1.6), (0.0, 1.6)].compactMap { o -> Float? in
                    let b = moved(startBox, dx: CGFloat(o.0) * w, dy: CGFloat(o.1) * h)
                        .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
                    guard b.width > 0.02, b.height > 0.02 else { return nil }
                    return distance(featurePrint(b), reference)
                }
                matchThreshold = (bg.min() ?? 0) * 0.65
            }

            // Subject missing: search for it every few frames, give up after `maxLostSeconds`.
            if let since = lostSince {
                lostFrames += 1
                if t - since > maxLostSeconds {
                    lostAt = since
                    break
                }
                progress(t)
                guard lostFrames % searchEvery == 0, let found = search() else { continue }
                lostSince = nil
                lostFrames = 0
                verifiedCount = points.count
                driftStrikes = 0
                lowConfidence = 0
                recoveries += 1
                handler = VNSequenceRequestHandler()
                request = makeRequest(found)
                lastBox = found
                continue
            }

            try handler.perform([request], on: work, orientation: .up)
            guard let res = request.results?.first as? VNDetectedObjectObservation else {
                lostSince = t
                continue
            }

            if res.confidence < 0.3 {
                lowConfidence += 1
                if lowConfidence > 8 { lostSince = t; lowConfidence = 0 }   // subject lost: start searching
                request.inputObservation = res
                continue
            }
            lowConfidence = 0

            let bb = res.boundingBox
            // A few times a second, make sure we are still on the same subject (the tracker can
            // "stick" to the background when the subject is covered or the camera whips away).
            if matchThreshold > 0, analysed % verifyEvery == 0, let fp = featurePrint(bb), let d = appearanceDistance(fp) {
                if d > matchThreshold * 1.4 {
                    driftStrikes += 1
                    if driftStrikes >= 2 {
                        // The tracker slid onto something else: drop everything since the last good check.
                        if verifiedCount < points.count { points.removeSubrange(verifiedCount...) }
                        lostSince = points.last?.time ?? t
                        driftStrikes = 0
                        continue
                    }
                } else {
                    driftStrikes = 0
                    verifiedCount = points.count
                    if res.confidence > 0.5, t - lastAppearanceUpdate >= 1 {
                        lastAppearanceUpdate = t
                        recent.append(fp)
                        if recent.count > 4 { recent.removeFirst() }
                    }
                }
            }
            lastBox = bb

            if flat {
                // Whole-frame tracking: no camera to re-aim, the box position is the answer.
                points.append(TrackPoint(time: t, yaw: Float(bb.midX - 0.5) * 100, pitch: Float(bb.midY - 0.5) * 100))
                progress(t)
                request.inputObservation = res
                continue
            }
            let nx = Float(bb.midX) * 2 - 1
            let ny = Float(bb.midY) * 2 - 1
            let (yaw, pitch) = yawPitch(of: cam.direction(ndcX: nx, ndcY: ny, aspect: aspect))
            let size = sqrt(max(0, Float(bb.width) * tCam * aspect * Float(bb.height) * tCam))
            points.append(TrackPoint(time: t, yaw: yaw, pitch: pitch, size: size, frac: subject.frac))
            progress(t)

            if abs(nx) > 0.3 || abs(ny) > 0.3 {
                // Re-centre the tracking camera on the subject and restart the tracker there.
                cam.yaw = yaw
                cam.pitch = pitch
                handler = VNSequenceRequestHandler()
                let box = centred(CGSize(width: min(bb.width, 0.8), height: min(bb.height, 0.8)))
                request = makeRequest(box)
                lastBox = box
            } else {
                request.inputObservation = res
            }
        }
        // Lost at the very end of the clip: not worth a warning.
        if lostAt == nil, let since = lostSince, m.duration.seconds - since > 0.5 { lostAt = since }
        return Result(points: TrackPoint.smoothed(points), lostAt: lostAt, recoveries: recoveries)
    }
}
