import AVFoundation
import CoreVideo
import Foundation

enum ExportPreset: String, CaseIterable, Identifiable {
    case reframe1080, reframe4K, equirect4K, equirect56K

    var id: String { rawValue }

    var title: String {
        switch self {
        case .reframe1080: return "Reframe · HD"
        case .reframe4K: return "Reframe · 4K"
        case .equirect4K: return "360° Video · 4K"
        case .equirect56K: return "360° Video · 5.6K"
        }
    }

    var subtitle: String {
        switch self {
        case .reframe1080: return "H.264 · follows keyframes & Deep Track"
        case .reframe4K: return "HEVC · follows keyframes & Deep Track"
        case .equirect4K: return "3840×1920 equirectangular · HEVC"
        case .equirect56K: return "5376×2688 equirectangular · HEVC"
        }
    }

    var isEquirect: Bool { self == .equirect4K || self == .equirect56K }

    var codec: AVVideoCodecType { self == .reframe1080 ? .h264 : .hevc }

    var bitrate: Int {
        switch self {
        case .reframe1080: return 20_000_000
        case .reframe4K: return 60_000_000
        case .equirect4K: return 60_000_000
        case .equirect56K: return 100_000_000
        }
    }

    var fileSuffix: String {
        switch self {
        case .reframe1080: return "reframe-HD"
        case .reframe4K: return "reframe-4K"
        case .equirect4K: return "360-4K"
        case .equirect56K: return "360-5.6K"
        }
    }

    /// `cropped`: a regular video exported with its crop (frame format) rather than whole (Raw view).
    func outputSize(for m: LoadedMedia, format: FrameFormat, cropped: Bool = true) -> (Int, Int) {
        switch self {
        case .equirect4K: return (3840, 1920)
        case .equirect56K: return (5376, 2688)
        case .reframe1080, .reframe4K:
            let h = self == .reframe1080 ? 1080 : 2160
            if m.kind == .flat, !cropped, m.trackSize.height > 0 {
                let w = Int((Double(h) * Double(m.trackSize.width / m.trackSize.height) / 2).rounded()) * 2
                return (w, h)
            }
            return format.size(uhd: self == .reframe4K)
        }
    }

    static func available(for kind: SourceKind) -> [ExportPreset] {
        kind.is360 ? allCases : [.reframe1080, .reframe4K]
    }
}

enum ExportError: LocalizedError {
    case metal, reader, writer
    var errorDescription: String? {
        switch self {
        case .metal: return "Metal is not available."
        case .reader: return "Could not read the source video."
        case .writer: return "Could not write the output file."
        }
    }
}

/// Offline render: decode -> Metal reprojection -> encode, audio re-encoded to AAC.
final class Exporter {
    private let lock = NSLock()
    private var _cancelled = false
    private var cancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock(); _cancelled = true; lock.unlock()
    }

    func run(media m: LoadedMedia, preset: ExportPreset, format: FrameFormat, includeAudio: Bool,
             camera: @escaping (Double) -> ViewParams?, baseView: ViewParams,
             to url: URL, progress: @escaping (Double) -> Void) async throws {
        guard let renderer = Renderer(model: nil) else { throw ExportError.metal }
        renderer.fisheye = m.fisheye
        renderer.quarterTurns = m.quarterTurns
        try? FileManager.default.removeItem(at: url)

        let reader = try AVAssetReader(asset: m.playAsset)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        // Video source
        let videoOut: AVAssetReaderOutput
        if let vc = m.videoComposition {
            let o = AVAssetReaderVideoCompositionOutput(videoTracks: m.readerVideoTracks, videoSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ])
            o.videoComposition = vc
            videoOut = o
        } else {
            videoOut = AVAssetReaderTrackOutput(track: m.readerVideoTracks[0], outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
            ])
        }
        videoOut.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOut) else { throw ExportError.reader }
        reader.add(videoOut)

        // Video destination
        let (w, h) = preset.outputSize(for: m, format: format, cropped: baseView.projection != .raw)
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: preset.codec,
            AVVideoWidthKey: w,
            AVVideoHeightKey: h,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: preset.bitrate],
        ])
        vIn.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vIn, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: w,
            kCVPixelBufferHeightKey as String: h,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
        ])
        guard writer.canAdd(vIn) else { throw ExportError.writer }
        writer.add(vIn)

        // Audio (optional)
        var audioOut: AVAssetReaderTrackOutput?
        var audioIn: AVAssetWriterInput?
        if includeAudio, let at = m.audioTrack {
            let ao = AVAssetReaderTrackOutput(track: at, outputSettings: [AVFormatIDKey: kAudioFormatLinearPCM])
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: m.audioChannels,
                AVSampleRateKey: m.audioSampleRate,
                AVEncoderBitRateKey: m.audioChannels > 1 ? 192_000 : 128_000,
            ])
            ai.expectsMediaDataInRealTime = false
            if reader.canAdd(ao), writer.canAdd(ai) {
                reader.add(ao)
                writer.add(ai)
                audioOut = ao
                audioIn = ai
            }
        }

        guard writer.startWriting() else { throw writer.error ?? ExportError.writer }
        guard reader.startReading() else { throw reader.error ?? ExportError.reader }
        writer.startSession(atSourceTime: .zero)

        let total = max(m.duration.seconds, 0.001)
        let group = DispatchGroup()
        let kind = m.kind

        func viewAt(_ t: Double) -> ViewParams {
            if preset.isEquirect {
                var v = ViewParams()
                v.projection = .equirect
                return v
            }
            var v = camera(t) ?? baseView
            if v.projection == .raw || v.projection == .equirect { v.projection = .reframe; v.fov = Projection.reframe.defaultFOV }
            return v
        }

        group.enter()
        var videoDone = false
        vIn.requestMediaDataWhenReady(on: DispatchQueue(label: "reframer360.export.video")) {
            while !videoDone && vIn.isReadyForMoreMediaData {
                if self.cancelled {
                    videoDone = true; vIn.markAsFinished(); group.leave(); return
                }
                guard let sb = videoOut.copyNextSampleBuffer() else {
                    videoDone = true; vIn.markAsFinished(); group.leave(); return
                }
                guard let src = CMSampleBufferGetImageBuffer(sb), let pool = adaptor.pixelBufferPool else { continue }
                let pts = CMSampleBufferGetPresentationTimeStamp(sb)
                var outPB: CVPixelBuffer?
                CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPB)
                guard let outPB else { continue }
                renderer.render(view: viewAt(pts.seconds), kind: kind, sourcePixelBuffer: src, into: outPB)
                if !adaptor.append(outPB, withPresentationTime: pts) {
                    videoDone = true; vIn.markAsFinished(); group.leave(); return
                }
                progress(min(1, max(0, pts.seconds / total)))
            }
        }

        if let audioOut, let audioIn {
            group.enter()
            var audioDone = false
            audioIn.requestMediaDataWhenReady(on: DispatchQueue(label: "reframer360.export.audio")) {
                while !audioDone && audioIn.isReadyForMoreMediaData {
                    if self.cancelled {
                        audioDone = true; audioIn.markAsFinished(); group.leave(); return
                    }
                    guard let sb = audioOut.copyNextSampleBuffer(), audioIn.append(sb) else {
                        audioDone = true; audioIn.markAsFinished(); group.leave(); return
                    }
                }
            }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            group.notify(queue: .global(qos: .userInitiated)) {
                if self.cancelled {
                    reader.cancelReading()
                    writer.cancelWriting()
                    try? FileManager.default.removeItem(at: url)
                    cont.resume(throwing: CancellationError())
                    return
                }
                if reader.status == .failed {
                    writer.cancelWriting()
                    cont.resume(throwing: reader.error ?? ExportError.reader)
                    return
                }
                writer.finishWriting {
                    if writer.status == .completed {
                        cont.resume()
                    } else {
                        cont.resume(throwing: writer.error ?? ExportError.writer)
                    }
                }
            }
        }
        progress(1)
    }
}
