import AppKit
import Foundation
import simd

/// Dual-fisheye lens model (Insta360 .insv). Pixel units refer to the decoded
/// canvas (both lenses side by side, or stacked vertically).
struct FisheyeCalibration: Codable, Equatable {
    var c0x: Float, c0y: Float, r0: Float        // lens A circle centre + radius
    var c1x: Float, c1y: Float, r1: Float        // lens B
    var yaw0: Float = 0, pitch0: Float = 0, roll0: Float = 0
    var yaw1: Float = 0, pitch1: Float = 0, roll1: Float = 0
    var fov: Float = 200                          // degrees covered by the image circle
    var swapped = false                           // lens B is the front lens
    var fromFile = false                          // centres came from the file's calibration

    /// Ideal layout when the file carries no usable calibration.
    static func defaultFor(width w: Float, height h: Float) -> FisheyeCalibration {
        if w >= h * 1.5 {                         // side by side
            return FisheyeCalibration(c0x: h / 2, c0y: h / 2, r0: h / 2,
                                      c1x: w - h / 2, c1y: h / 2, r1: h / 2)
        }
        return FisheyeCalibration(c0x: w / 2, c0y: w / 2, r0: w / 2,    // stacked
                                  c1x: w / 2, c1y: h - w / 2, r1: w / 2)
    }

    /// World direction -> lens coordinates (lens looks along -Z).
    func lensMatrices() -> (simd_float4x4, simd_float4x4) {
        let d = Float.pi / 180
        func q(_ yaw: Float, _ pitch: Float, _ roll: Float, base: Float) -> simd_quatf {
            simd_quatf(angle: base, axis: SIMD3<Float>(0, 1, 0))
                * simd_quatf(angle: -yaw * d, axis: SIMD3<Float>(0, 1, 0))
                * simd_quatf(angle: pitch * d, axis: SIMD3<Float>(1, 0, 0))
                * simd_quatf(angle: roll * d, axis: SIMD3<Float>(0, 0, 1))
        }
        let q0 = q(yaw0, pitch0, roll0, base: swapped ? .pi : 0)
        let q1 = q(yaw1, pitch1, roll1, base: swapped ? 0 : .pi)
        return (simd_float4x4(q0.inverse), simd_float4x4(q1.inverse))
    }

    /// Looks for Insta360's lens "offset" string in the file trailer:
    /// "2_cx_cy_r_a_b_c_cx_cy_r_a_b_c[_calibW_calibH...]". Only centres and radii are used.
    static func parse(fileURL: URL, canvas: CGSize) -> FisheyeCalibration? {
        guard let fh = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? fh.close() }
        guard let size = try? fh.seekToEnd(), size > 0 else { return nil }
        let window: UInt64 = min(size, 12 * 1024 * 1024)
        try? fh.seek(toOffset: size - window)
        guard let data = try? fh.read(upToCount: Int(window)) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        guard let re = try? NSRegularExpression(pattern: "2_(-?[0-9]+(\\.[0-9]+)?_){12,}-?[0-9]+(\\.[0-9]+)?") else { return nil }
        let ns = text as NSString
        let w = Float(canvas.width), h = Float(canvas.height)

        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            let v = ns.substring(with: m.range).split(separator: "_").compactMap { Float($0) }
            guard v.count >= 13, v[0] == 2 else { continue }
            var scale: Float = 1
            if v.count >= 15, v[13] > 500, v[14] > 500 { scale = w / v[13] }
            var c = FisheyeCalibration(c0x: v[1] * scale, c0y: v[2] * scale, r0: v[3] * scale,
                                       c1x: v[7] * scale, c1y: v[8] * scale, r1: v[9] * scale)
            c.fromFile = true
            // Sanity: both circles inside the canvas, plausible radius, two different centres.
            let minSide = min(w, h)
            func ok(_ x: Float, _ y: Float, _ r: Float) -> Bool {
                x > 0 && x < w && y > 0 && y < h && r > minSide * 0.3 && r < minSide * 0.75
            }
            if ok(c.c0x, c.c0y, c.r0), ok(c.c1x, c.c1y, c.r1),
               abs(c.c0x - c.c1x) + abs(c.c0y - c.c1y) > minSide * 0.5 {
                return c
            }
        }
        return nil
    }
}

enum FisheyeStore {
    private static func key(_ url: URL) -> String { "fisheye:" + url.path }
    static func load(_ url: URL) -> FisheyeCalibration? {
        guard let d = UserDefaults.standard.data(forKey: key(url)) else { return nil }
        return try? JSONDecoder().decode(FisheyeCalibration.self, from: d)
    }
    static func save(_ c: FisheyeCalibration?, for url: URL) {
        if let c, let d = try? JSONEncoder().encode(c) {
            UserDefaults.standard.set(d, forKey: key(url))
        } else {
            UserDefaults.standard.removeObject(forKey: key(url))
        }
    }
}

/// Helpers for Insta360 files and the Insta360 Studio desktop app.
enum Insta360 {
    /// X3-style recordings split the two lenses into _00_ and _10_ files.
    static func pairedFile(for url: URL) -> URL? {
        let name = url.lastPathComponent
        let other: String
        if name.contains("_00_") { other = name.replacingOccurrences(of: "_00_", with: "_10_") }
        else if name.contains("_10_") { other = name.replacingOccurrences(of: "_10_", with: "_00_") }
        else { return nil }
        let u = url.deletingLastPathComponent().appendingPathComponent(other)
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    static var studioURL: URL? {
        for id in ["com.insta360.studio", "com.insta360.Insta360Studio", "com.arashivision.insta360studio", "com.Insta360.Studio"] {
            if let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return u }
        }
        let dirs = ["/Applications", NSHomeDirectory() + "/Applications"]
        for d in dirs {
            let apps = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: d), includingPropertiesForKeys: nil)) ?? []
            if let a = apps.first(where: { $0.pathExtension == "app" && $0.lastPathComponent.lowercased().contains("insta360") }) {
                return a
            }
        }
        return nil
    }

    /// Opens the clip in Insta360 Studio (for its optical-flow stitching / FlowState export).
    @discardableResult
    static func openInStudio(_ url: URL) -> Bool {
        guard let app = studioURL else { return false }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        return true
    }
}
