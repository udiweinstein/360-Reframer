import AVFoundation
import CoreGraphics
import Foundation

struct LoadedMedia {
    let url: URL
    let playAsset: AVAsset                  // composition for .360, original asset otherwise
    let videoComposition: AVVideoComposition?
    let readerVideoTracks: [AVAssetTrack]   // tracks of playAsset used for export
    let audioTrack: AVAssetTrack?
    let audioChannels: Int
    let audioSampleRate: Double
    let kind: SourceKind
    let duration: CMTime
    let trackSize: CGSize                   // size of one decoded stream
    let fps: Float
    let codec: String
    let fileSize: Int64
    /// Where the second stream sits in the stacked canvas (GoPro: below, Insta360: to the right).
    var secondTrackOffset: CGSize = .zero
    /// Lens model for dual-fisheye sources.
    var fisheye: FisheyeCalibration? = nil
    /// Regular video recorded with a rotation flag (phones held upright): quarter turns clockwise
    /// needed to show it the right way up (0–3). Decoded frames are not rotated; the shader does it,
    /// and `trackSize` is already the upright size.
    var quarterTurns: Int = 0

    /// DJI Osmo 360 recording (.OSV) or its proxy (.LRF).
    var isDJI: Bool { MediaLoader.djiExtensions.contains(url.pathExtension.lowercased()) }

    /// What the INFO panel calls this file.
    var typeLabel: String {
        guard kind == .dualFisheye else { return kind.label }
        return isDJI ? "DJI Osmo 360 dual fisheye (\(url.pathExtension.uppercased()))"
                     : "Insta360 dual fisheye (INSV)"
    }

    var resolutionText: String {
        let w = Int(trackSize.width), h = Int(trackSize.height)
        return secondTrackOffset != .zero ? "\(w)×\(h) ×2 streams" : "\(w)×\(h)"
    }
}

enum LoaderError: LocalizedError {
    case noVideo, compositionFailed
    case missingSource(String), incompatible(String)
    var errorDescription: String? {
        switch self {
        case .noVideo: return "No video track found."
        case .compositionFailed: return "Could not build the 360 composition."
        case .missingSource(let n): return "The source file \(n) is missing."
        case .incompatible(let n): return "\(n) has a different video format."
        }
    }
}

enum MediaLoader {
    /// Camera formats that are MP4 inside but use their own file extension.
    static let containerExtensions: Set<String> = ["360", "insv", "osv", "lrf"]
    /// DJI Osmo 360: .OSV (two square HEVC lens tracks) and .LRF (low-res proxy, lenses side by side).
    static let djiExtensions: Set<String> = ["osv", "lrf"]
    /// Usable field of view of each Osmo 360 lens (the value DJI's own stitcher uses).
    static let djiLensFOV: Float = 195

    static func load(_ url: URL) async throws -> LoadedMedia {
        var asset = makeAsset(url)
        var vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        let ext = url.pathExtension.lowercased()
        if vTracks.isEmpty, containerExtensions.contains(ext) {
            // Fallback: expose the .360 file to AVFoundation through an .mp4 symlink.
            asset = AVURLAsset(url: try symlinkAsMP4(url))
            vTracks = try await asset.loadTracks(withMediaType: .video)
        }
        if djiExtensions.contains(ext) {
            // DJI files also carry a small MJPEG preview as a video track: leave it out.
            var real: [AVAssetTrack] = []
            for t in vTracks where (try? await t.load(.naturalSize))?.width ?? 0 >= 1000 { real.append(t) }
            if !real.isEmpty { vTracks = real }
        }
        guard let first = vTracks.first else { throw LoaderError.noVideo }

        let size = try await first.load(.naturalSize)
        let fps = try await first.load(.nominalFrameRate)
        let minFrame = try await first.load(.minFrameDuration)
        let duration = try await asset.load(.duration)
        let formats = try await first.load(.formatDescriptions)
        let codec = formats.first.map { fourCC(CMFormatDescriptionGetMediaSubType($0)) } ?? "?"
        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0

        // Pick a mono/stereo audio track (the MAX also stores a 4-channel ambisonic track).
        var audio: AVAssetTrack?
        var channels = 2
        var sampleRate = 48000.0
        for t in try await asset.loadTracks(withMediaType: .audio) {
            let fds = try await t.load(.formatDescriptions)
            if let fd = fds.first, let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fd)?.pointee {
                if asbd.mChannelsPerFrame <= 2 {
                    audio = t
                    channels = Int(max(1, asbd.mChannelsPerFrame))
                    sampleRate = asbd.mSampleRate > 0 ? asbd.mSampleRate : 48000
                    break
                }
            }
        }

        let ratio = size.height > 0 ? size.width / size.height : 0
        let isGoPro360 = vTracks.count >= 2 && ratio > 2.8 && ratio < 3.3

        // ---- Insta360 .insv / DJI Osmo 360 .osv / .lrf: raw dual fisheye ----
        let isDJI = djiExtensions.contains(ext)
        if ext == "insv" || isDJI {
            var first = first
            var size = size
            var square = abs(ratio - 1) < 0.05
            var second: AVAssetTrack?
            if isDJI {
                // Only the two square lens tracks (the file also holds a small JPEG preview track).
                // Track 1 is DJI's "slave" (rear) lens, track 2 the "master" (front) lens.
                var lenses: [AVAssetTrack] = []
                for t in vTracks {
                    let s = try await t.load(.naturalSize)
                    if s.width > 0, abs(s.width / s.height - 1) < 0.05 { lenses.append(t) }
                }
                if lenses.count >= 2 {
                    first = lenses[1]
                    second = lenses[0]
                    size = try await first.load(.naturalSize)
                    square = true
                }
            } else if vTracks.count >= 2, square {
                second = vTracks[1]                                   // X4 / X5: one file, two streams
            } else if square, let other = Insta360.pairedFile(for: url) {
                let oAsset = makeAsset(other)                         // X3 style: _00_ + _10_ files
                second = try await oAsset.loadTracks(withMediaType: .video).first
            }
            if let second {
                // Put both lenses side by side: lens A | lens B.
                let ordered = url.lastPathComponent.contains("_10_") ? [second, first] : [first, second]
                let comp = AVMutableComposition()
                let tr0 = try await ordered[0].load(.timeRange)
                let tr1 = try await ordered[1].load(.timeRange)
                let dur = CMTimeMinimum(tr0.duration, tr1.duration)
                guard let c0 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                      let c1 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
                else { throw LoaderError.compositionFailed }
                try c0.insertTimeRange(CMTimeRange(start: tr0.start, duration: dur), of: ordered[0], at: .zero)
                try c1.insertTimeRange(CMTimeRange(start: tr1.start, duration: dur), of: ordered[1], at: .zero)
                var compAudio: AVAssetTrack?
                if let a = audio, let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    let atr = try await a.load(.timeRange)
                    try ca.insertTimeRange(CMTimeRange(start: atr.start, duration: CMTimeMinimum(atr.duration, dur)), of: a, at: .zero)
                    compAudio = ca
                }
                let offset = CGSize(width: size.width, height: 0)
                let vc = stackComposition(tracks: [c0, c1], trackSize: size, offset: offset, duration: dur,
                                          frameDuration: minFrame.isValid && minFrame.seconds > 0 ? minFrame : CMTime(value: 1, timescale: 30))
                let canvas = CGSize(width: size.width * 2, height: size.height)
                var m = LoadedMedia(url: url, playAsset: comp, videoComposition: vc,
                                    readerVideoTracks: [c0, c1], audioTrack: compAudio,
                                    audioChannels: channels, audioSampleRate: sampleRate,
                                    kind: .dualFisheye, duration: dur, trackSize: size, fps: fps,
                                    codec: codec, fileSize: fileSize)
                m.secondTrackOffset = offset
                if isDJI {
                    // Image circle fills each square; DJI's lens model is close to equidistant over 195°.
                    var c = FisheyeCalibration.defaultFor(width: Float(canvas.width), height: Float(canvas.height))
                    c.fov = djiLensFOV
                    m.fisheye = c
                } else {
                    m.fisheye = FisheyeCalibration.parse(fileURL: url, canvas: canvas)
                        ?? FisheyeCalibration.defaultFor(width: Float(canvas.width), height: Float(canvas.height))
                }
                return m
            }
            if abs(ratio - 2) < 0.05 || abs(ratio - 0.5) < 0.05 {
                // Single stream with both circles side by side (or stacked).
                var m = LoadedMedia(url: url, playAsset: asset, videoComposition: nil,
                                    readerVideoTracks: [first], audioTrack: audio,
                                    audioChannels: channels, audioSampleRate: sampleRate,
                                    kind: .dualFisheye, duration: duration, trackSize: size, fps: fps,
                                    codec: codec, fileSize: fileSize)
                if isDJI {
                    // .LRF proxy: rear lens on the left, front lens on the right.
                    var c = FisheyeCalibration.defaultFor(width: Float(size.width), height: Float(size.height))
                    c.fov = djiLensFOV
                    c.swapped = true
                    m.fisheye = c
                } else {
                    m.fisheye = FisheyeCalibration.parse(fileURL: url, canvas: size)
                        ?? FisheyeCalibration.defaultFor(width: Float(size.width), height: Float(size.height))
                }
                return m
            }
            // Anything else (e.g. single-lens .insv) plays as a normal video.
        }

        if isGoPro360 {
            // Stack the two EAC streams (front: L|F|R, back: D|B|U) into one frame:
            // stream 0 on top, stream 1 underneath -> 4096 x 2688.
            let comp = AVMutableComposition()
            let tr0 = try await vTracks[0].load(.timeRange)
            let tr1 = try await vTracks[1].load(.timeRange)
            let dur = CMTimeMinimum(tr0.duration, tr1.duration)
            let range = CMTimeRange(start: .zero, duration: dur)
            guard let c0 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
                  let c1 = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
            else { throw LoaderError.compositionFailed }
            try c0.insertTimeRange(CMTimeRange(start: tr0.start, duration: dur), of: vTracks[0], at: .zero)
            try c1.insertTimeRange(CMTimeRange(start: tr1.start, duration: dur), of: vTracks[1], at: .zero)

            var compAudio: AVAssetTrack?
            if let a = audio, let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                let atr = try await a.load(.timeRange)
                try ca.insertTimeRange(CMTimeRange(start: atr.start, duration: CMTimeMinimum(atr.duration, dur)), of: a, at: .zero)
                compAudio = ca
            }

            let offset = CGSize(width: 0, height: size.height)
            let vc = stackComposition(tracks: [c0, c1], trackSize: size, offset: offset, duration: range.duration,
                                      frameDuration: minFrame.isValid && minFrame.seconds > 0 ? minFrame : CMTime(value: 1, timescale: 30))
            var m = LoadedMedia(url: url, playAsset: comp, videoComposition: vc,
                                readerVideoTracks: [c0, c1], audioTrack: compAudio,
                                audioChannels: channels, audioSampleRate: sampleRate,
                                kind: .goproEAC, duration: dur, trackSize: size, fps: fps,
                                codec: codec, fileSize: fileSize)
            m.secondTrackOffset = offset
            return m
        }

        let kind: SourceKind = abs(ratio - 2.0) < 0.02 ? .equirect : .flat
        // Phones store upright clips as landscape frames plus a rotation flag.
        var turns = 0
        if kind == .flat, let t = try? await first.load(.preferredTransform) {
            turns = quarterTurns(of: t)
        }
        let upright = turns % 2 == 1 ? CGSize(width: size.height, height: size.width) : size
        var m = LoadedMedia(url: url, playAsset: asset, videoComposition: nil,
                            readerVideoTracks: [first], audioTrack: audio,
                            audioChannels: channels, audioSampleRate: sampleRate,
                            kind: kind, duration: duration, trackSize: upright, fps: fps,
                            codec: codec, fileSize: fileSize)
        m.quarterTurns = turns
        return m
    }

    /// Clockwise quarter turns encoded in a track's preferredTransform (rotation only).
    static func quarterTurns(of t: CGAffineTransform) -> Int {
        let deg = atan2(t.b, t.a) * 180 / .pi
        return ((Int((deg / 90).rounded()) % 4) + 4) % 4
    }

    /// Two streams composited into one canvas; the second one moved by `offset`.
    static func stackComposition(tracks: [AVAssetTrack], trackSize: CGSize, offset: CGSize,
                                 duration: CMTime, frameDuration: CMTime) -> AVMutableVideoComposition {
        let vc = AVMutableVideoComposition()
        vc.renderSize = CGSize(width: trackSize.width + offset.width, height: trackSize.height + offset.height)
        vc.frameDuration = frameDuration
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
        let l0 = AVMutableVideoCompositionLayerInstruction(assetTrack: tracks[0])
        let l1 = AVMutableVideoCompositionLayerInstruction(assetTrack: tracks[1])
        l1.setTransform(CGAffineTransform(translationX: offset.width, y: offset.height), at: .zero)
        instruction.layerInstructions = [l0, l1]
        vc.instructions = [instruction]
        return vc
    }

    /// Thumbnail for the library: the front lens view for .360 files.
    static func thumbnail(for m: LoadedMedia) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: m.playAsset)
        gen.appliesPreferredTrackTransform = true
        if let vc = m.videoComposition { gen.videoComposition = vc }
        if m.kind != .goproEAC { gen.maximumSize = CGSize(width: 480, height: 480) }
        let t = CMTime(seconds: min(1.0, m.duration.seconds / 2), preferredTimescale: 600)
        guard let result = try? await gen.image(at: t) else { return nil }
        let img = result.image
        if m.kind == .dualFisheye {
            let side = CGFloat(min(img.width, img.height))
            // Show the front lens (on the right when the lenses are swapped, e.g. DJI .LRF).
            let x = m.fisheye?.swapped == true && img.width > img.height ? CGFloat(img.width) - side : 0
            return img.cropping(to: CGRect(x: x, y: 0, width: side, height: side)) ?? img
        }
        if m.kind == .goproEAC {
            let face = CGFloat(img.height) / 2
            let region = (CGFloat(img.width) - face) / 2
            return img.cropping(to: CGRect(x: region, y: 0, width: face, height: face)) ?? img
        }
        return img
    }

    private static func makeAsset(_ url: URL) -> AVURLAsset {
        if containerExtensions.contains(url.pathExtension.lowercased()) {
            return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: "video/mp4"])
        }
        return AVURLAsset(url: url)
    }

    private static func symlinkAsMP4(_ url: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Reframer360", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let hash = url.path.utf8.reduce(UInt64(5381)) { ($0 &* 33) &+ UInt64($1) }
        let link = dir.appendingPathComponent("\(url.deletingPathExtension().lastPathComponent)-\(hash).mp4")
        try? FileManager.default.removeItem(at: link)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        return link
    }

    static func fourCC(_ v: FourCharCode) -> String {
        let bytes: [UInt8] = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xff) }
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? "?"
    }
}
