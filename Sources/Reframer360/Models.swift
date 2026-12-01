import CoreGraphics
import Foundation
import simd

/// How the 360° sphere is projected onto the screen.
enum Projection: Int, CaseIterable, Identifiable, Codable {
    case reframe = 0      // rectilinear "virtual camera" (GoPro Player Reframe)
    case tinyPlanet = 1   // stereographic, nadir in the centre
    case equirect = 2     // full 360x180 flat view
    case raw = 3          // the source frame as stored in the file

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .reframe: return "Reframe"
        case .tinyPlanet: return "Tiny Planet"
        case .equirect: return "360° Flat"
        case .raw: return "Raw"
        }
    }

    var symbol: String {
        switch self {
        case .reframe: return "viewfinder"
        case .tinyPlanet: return "globe.americas.fill"
        case .equirect: return "pano"
        case .raw: return "square.grid.3x2"
        }
    }

    var fovRange: ClosedRange<Float> {
        switch self {
        case .tinyPlanet: return 120...330
        default: return 20...160
        }
    }

    var defaultFOV: Float { self == .tinyPlanet ? 260 : 100 }
}

/// What kind of frame the decoder hands us.
enum SourceKind: Int {
    case goproEAC = 0   // GoPro MAX .360: two HEVC streams, equi-angular cubemap
    case equirect = 1   // already-stitched 2:1 equirectangular 360 video
    case flat = 2       // ordinary video (HERO mode, any mp4/mov)
    case dualFisheye = 3 // Insta360 .insv / DJI Osmo 360 .osv: two raw fisheye images, stitched live

    var is360: Bool { self != .flat }

    var label: String {
        switch self {
        case .goproEAC: return "GoPro MAX 360 (EAC, 2 streams)"
        case .equirect: return "360 Equirectangular"
        case .flat: return "Standard video"
        case .dualFisheye: return "Dual fisheye"
        }
    }
}

struct ViewParams: Codable, Equatable {
    var yaw: Float = 0      // degrees, + = look right
    var pitch: Float = 0    // degrees, + = look up
    var roll: Float = 0     // degrees
    var fov: Float = 100    // degrees (vertical for reframe)
    var projection: Projection = .reframe

    /// Camera-to-world rotation used by the shader.
    var rotation: simd_float4x4 {
        let d = Float.pi / 180
        let qy = simd_quatf(angle: -yaw * d, axis: SIMD3<Float>(0, 1, 0))
        let qx = simd_quatf(angle: pitch * d, axis: SIMD3<Float>(1, 0, 0))
        let qz = simd_quatf(angle: roll * d, axis: SIMD3<Float>(0, 0, 1))
        return simd_float4x4(qy * qx * qz)
    }
}

func wrapDegrees(_ a: Float) -> Float {
    var x = a.truncatingRemainder(dividingBy: 360)
    if x > 180 { x -= 360 }
    if x < -180 { x += 360 }
    return x
}

struct Keyframe: Identifiable, Codable, Equatable {
    var id = UUID()
    var time: Double
    var view: ViewParams

    /// Smooth (ease in/out) interpolation between keyframes, shortest path for yaw/roll.
    static func interpolate(_ kfs: [Keyframe], at t: Double) -> ViewParams? {
        guard let first = kfs.first, let last = kfs.last else { return nil }
        if kfs.count == 1 || t <= first.time { return first.view }
        if t >= last.time { return last.view }
        guard let i = kfs.lastIndex(where: { $0.time <= t }), i + 1 < kfs.count else { return last.view }
        let a = kfs[i].view, b = kfs[i + 1].view
        let span = kfs[i + 1].time - kfs[i].time
        var s = Float(span > 0 ? (t - kfs[i].time) / span : 0)
        s = s * s * (3 - 2 * s)
        var v = a
        v.yaw = wrapDegrees(a.yaw + wrapDegrees(b.yaw - a.yaw) * s)
        v.roll = wrapDegrees(a.roll + wrapDegrees(b.roll - a.roll) * s)
        v.pitch = a.pitch + (b.pitch - a.pitch) * s
        if a.projection == b.projection {
            v.fov = a.fov + (b.fov - a.fov) * s
        }
        return v
    }
}

/// Keyframes are remembered per file (by path) between launches.
enum KeyframeStore {
    private static func key(_ url: URL) -> String { "keyframes:" + url.path }

    static func load(_ url: URL) -> [Keyframe] {
        guard let d = UserDefaults.standard.data(forKey: key(url)),
              let k = try? JSONDecoder().decode([Keyframe].self, from: d) else { return [] }
        return k.sorted { $0.time < $1.time }
    }

    static func save(_ k: [Keyframe], for url: URL) {
        if k.isEmpty {
            UserDefaults.standard.removeObject(forKey: key(url))
        } else if let d = try? JSONEncoder().encode(k) {
            UserDefaults.standard.set(d, forKey: key(url))
        }
    }
}

func formatTime(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "00:00" }
    let total = Int(s)
    let h = total / 3600, m = (total % 3600) / 60, sec = total % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, sec) }
    return String(format: "%02d:%02d", m, sec)
}

/// Output frame of the reframed project.
enum FrameFormat: String, CaseIterable, Identifiable, Codable {
    case landscape169, portrait916, square11, portrait45, landscape43

    var id: String { rawValue }

    var title: String {
        switch self {
        case .landscape169: return "16:9"
        case .portrait916: return "9:16"
        case .square11: return "1:1"
        case .portrait45: return "4:5"
        case .landscape43: return "4:3"
        }
    }

    var subtitle: String {
        switch self {
        case .landscape169: return "Landscape · YouTube"
        case .portrait916: return "Vertical · Reels, TikTok, Shorts"
        case .square11: return "Square · Instagram"
        case .portrait45: return "Portrait · Instagram feed"
        case .landscape43: return "Classic 4:3"
        }
    }

    var symbol: String {
        switch self {
        case .landscape169, .landscape43: return "rectangle"
        case .portrait916, .portrait45: return "rectangle.portrait"
        case .square11: return "square"
        }
    }

    /// width / height
    var ratio: CGFloat {
        switch self {
        case .landscape169: return 16.0 / 9.0
        case .portrait916: return 9.0 / 16.0
        case .square11: return 1
        case .portrait45: return 4.0 / 5.0
        case .landscape43: return 4.0 / 3.0
        }
    }

    /// Standard output sizes: HD (short side 1080) or 4K (short side 2160).
    func size(uhd: Bool) -> (Int, Int) {
        let s = uhd ? 2160 : 1080
        switch self {
        case .landscape169: return (s * 16 / 9, s)
        case .portrait916: return (s, s * 16 / 9)
        case .square11: return (s, s)
        case .portrait45: return (s, s * 5 / 4)
        case .landscape43: return (s * 4 / 3, s)
        }
    }
}

/// Reframing a regular (non-360) video = moving a crop window over the frame.
/// The view's values get a linear meaning for these sources:
///   yaw   – crop centre, % of the source width from the middle (+ = right)
///   pitch – crop centre, % of the source height from the middle (+ = up)
///   fov   – crop height, % of the source height (100 = full height)
/// The crop always stays inside the frame (the shader applies the same rules).
enum FlatCrop {
    static let zoomRange: ClosedRange<Float> = 10...100

    /// Crop rectangle in source pixels (top-left origin) for an output of `aspect` (w/h).
    static func rect(_ v: ViewParams, aspect: CGFloat, source s: CGSize) -> CGRect {
        guard s.width > 0, s.height > 0, aspect > 0 else { return .zero }
        var h = CGFloat(min(max(v.fov, zoomRange.lowerBound), zoomRange.upperBound)) / 100 * s.height
        var w = h * aspect
        if w > s.width { w = s.width; h = w / aspect }
        var cx = s.width * (0.5 + CGFloat(v.yaw) / 100)
        var cy = s.height * (0.5 - CGFloat(v.pitch) / 100)
        cx = min(max(cx, w / 2), s.width - w / 2)
        cy = min(max(cy, h / 2), s.height - h / 2)
        return CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
    }

    /// Keeps the stored values inside what the crop can actually reach (so dragging past an edge doesn't build up).
    static func clamped(_ v: ViewParams, aspect: CGFloat, source s: CGSize) -> ViewParams {
        guard s.width > 0, s.height > 0, aspect > 0 else { return v }
        var out = v
        let maxFov = Float(min(100, s.width / aspect / s.height * 100))
        out.fov = min(max(v.fov, zoomRange.lowerBound), max(zoomRange.lowerBound, maxFov))
        let r = rect(out, aspect: aspect, source: s)
        out.yaw = Float((r.midX / s.width - 0.5) * 100)
        out.pitch = Float((0.5 - r.midY / s.height) * 100)
        out.roll = 0
        return out
    }

    /// The frame format closest to the video's own shape (default for regular videos).
    static func nearestFormat(to size: CGSize) -> FrameFormat {
        guard size.height > 0 else { return .landscape169 }
        let r = size.width / size.height
        return FrameFormat.allCases.min { abs(log($0.ratio / r)) < abs(log($1.ratio / r)) } ?? .landscape169
    }
}

enum FrameFormatStore {
    private static func key(_ url: URL) -> String { "format:" + url.path }
    static func load(_ url: URL) -> FrameFormat {
        FrameFormat(rawValue: UserDefaults.standard.string(forKey: key(url)) ?? "") ?? .landscape169
    }
    static func saved(_ url: URL) -> FrameFormat? {
        FrameFormat(rawValue: UserDefaults.standard.string(forKey: key(url)) ?? "")
    }
    static func save(_ f: FrameFormat, for url: URL) {
        UserDefaults.standard.set(f.rawValue, forKey: key(url))
    }
}
