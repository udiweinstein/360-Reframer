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

    private let width = 960
    private let height = 540

    func run(media m: LoadedMedia, from start: Double, subject: SubjectSelection,
             progress: @escaping (Double) -> Void) async throws -> [TrackPoint] {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[TrackPoint], Error>) in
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
                       progress: (Double) -> Void) throws -> [TrackPoint] {
        guard let renderer = Renderer(model: nil) else { throw ExportError.metal }
        renderer.fisheye = m.fisheye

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
        cam.projection = .reframe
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

        var handler = VNSequenceRequestHandler()
        var request = makeRequest(centred(boxSize(subject.halfWidth, subject.halfHeight)))
        var points: [TrackPoint] = []
        var lowConfidence = 0
        var frameIndex = 0
        let step = m.fps > 40 ? 2 : 1          // analyse ~30 fps

        while !stopped, let sb = output.copyNextSampleBuffer() {
            frameIndex += 1
            if (frameIndex - 1) % step != 0 { continue }
            guard let src = CMSampleBufferGetImageBuffer(sb) else { continue }
            let t = CMSampleBufferGetPresentationTimeStamp(sb).seconds

            renderer.render(view: cam, kind: m.kind, sourcePixelBuffer: src, into: work)
            try handler.perform([request], on: work, orientation: .up)
            guard let res = request.results?.first as? VNDetectedObjectObservation else { break }

            if res.confidence < 0.3 {
                lowConfidence += 1
                if lowConfidence > 20 { break }     // subject lost
                request.inputObservation = res
                continue
            }
            lowConfidence = 0

            let bb = res.boundingBox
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
                request = makeRequest(centred(CGSize(width: min(bb.width, 0.8), height: min(bb.height, 0.8))))
            } else {
                request.inputObservation = res
            }
        }
        return TrackPoint.smoothed(points)
    }
}
