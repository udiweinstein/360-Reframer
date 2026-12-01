import AVFoundation
import CoreGraphics
import Foundation

/// One clip of the edit: a range of the original (source) video, in seconds.
struct EditSegment: Identifiable, Codable, Equatable {
    var id = UUID()
    var start: Double
    var end: Double
    /// nil = the project's own file; otherwise a clip pasted from another file.
    var url: URL? = nil
    var duration: Double { max(0, end - start) }
}

/// Keyframes + Deep Track of another file, used for clips pasted from it.
struct SourcePaths {
    var keyframes: [Keyframe]
    var track: [TrackPoint]
}

/// Mapping between the edited timeline and the source video.
enum EditList {
    static func total(_ segs: [EditSegment]) -> Double {
        segs.reduce(0) { $0 + $1.duration }
    }

    /// Edit-timeline start of each segment.
    static func starts(_ segs: [EditSegment]) -> [Double] {
        var out: [Double] = []
        var acc = 0.0
        for s in segs {
            out.append(acc)
            acc += s.duration
        }
        return out
    }

    /// Index of the segment playing at edit time `t`, and the offset inside it.
    static func locate(_ segs: [EditSegment], editTime t: Double) -> (index: Int, offset: Double)? {
        guard !segs.isEmpty else { return nil }
        var acc = 0.0
        for (i, s) in segs.enumerated() {
            if t < acc + s.duration || i == segs.count - 1 {
                return (i, min(max(0, t - acc), s.duration))
            }
            acc += s.duration
        }
        return nil
    }

    /// Which file (nil = own) and which moment of it plays at edit time `t`.
    static func locateSource(_ segs: [EditSegment], editTime t: Double) -> (url: URL?, time: Double) {
        guard let loc = locate(segs, editTime: t) else { return (nil, t) }
        let s = segs[loc.index]
        return (s.url, s.start + loc.offset)
    }

    static func sourceTime(_ segs: [EditSegment], editTime t: Double) -> Double {
        guard let loc = locate(segs, editTime: t) else { return t }
        return segs[loc.index].start + loc.offset
    }

    /// Every place a source moment appears in the edit (a pasted copy can show it twice).
    static func editTimes(_ segs: [EditSegment], sourceTime s: Double) -> [Double] {
        var out: [Double] = []
        var acc = 0.0
        for seg in segs {
            if seg.url == nil && s >= seg.start && s <= seg.end { out.append(acc + s - seg.start) }
            acc += seg.duration
        }
        return out
    }

    /// Source ranges (e.g. Deep Track segments) mapped onto the edit timeline.
    static func editRanges(_ segs: [EditSegment], sourceRanges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var out: [ClosedRange<Double>] = []
        var acc = 0.0
        for seg in segs {
            for r in sourceRanges where seg.url == nil {
                let lo = max(r.lowerBound, seg.start), hi = min(r.upperBound, seg.end)
                if hi > lo { out.append((acc + lo - seg.start)...(acc + hi - seg.start)) }
            }
            acc += seg.duration
        }
        return out
    }

    static func isUnedited(_ segs: [EditSegment], sourceDuration: Double) -> Bool {
        segs.count == 1 && segs[0].url == nil && segs[0].start <= 0.001 && abs(segs[0].end - sourceDuration) < 0.001
    }
}

enum EditStore {
    private static func key(_ url: URL) -> String { "edit:" + url.path }

    static func load(_ url: URL) -> [EditSegment]? {
        guard let d = UserDefaults.standard.data(forKey: key(url)),
              let s = try? JSONDecoder().decode([EditSegment].self, from: d), !s.isEmpty else { return nil }
        return s
    }

    static func save(_ s: [EditSegment], for url: URL, sourceDuration: Double) {
        if EditList.isUnedited(s, sourceDuration: sourceDuration) {
            UserDefaults.standard.removeObject(forKey: key(url))
        } else if let d = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(d, forKey: key(url))
        }
    }
}

extension MediaLoader {
    /// Builds a composition that plays the source segments back to back.
    static func buildEdit(from m: LoadedMedia, segments: [EditSegment], sources: [URL: LoadedMedia] = [:]) throws -> LoadedMedia {
        let comp = AVMutableComposition()
        var vTracks: [AVMutableCompositionTrack] = []
        for _ in m.readerVideoTracks {
            guard let t = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw LoaderError.compositionFailed
            }
            vTracks.append(t)
        }
        var aTrack = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        let ts: CMTimeScale = 60000
        var cursor = CMTime.zero
        for s in segments where s.duration > 0 {
            var src = m
            if let u = s.url {
                guard let other = sources[u] else { throw LoaderError.missingSource(u.lastPathComponent) }
                guard other.kind == m.kind, other.readerVideoTracks.count == m.readerVideoTracks.count,
                      other.trackSize == m.trackSize else { throw LoaderError.incompatible(u.lastPathComponent) }
                src = other
            }
            let r = CMTimeRange(start: CMTime(seconds: s.start, preferredTimescale: ts),
                                end: CMTime(seconds: s.end, preferredTimescale: ts))
            for (i, t) in src.readerVideoTracks.enumerated() {
                try vTracks[i].insertTimeRange(r, of: t, at: cursor)
            }
            if let a = src.audioTrack, let aTrack {
                let ar = r.intersection(a.timeRange)
                if ar.duration > .zero {
                    try? aTrack.insertTimeRange(ar, of: a, at: cursor + (ar.start - r.start))
                }
            }
            cursor = cursor + r.duration
        }
        if let a = aTrack, a.segments.isEmpty {
            comp.removeTrack(a)
            aTrack = nil
        }

        var vc: AVMutableVideoComposition?
        if let src = m.videoComposition, vTracks.count >= 2 {
            vc = stackComposition(tracks: vTracks, trackSize: m.trackSize, offset: m.secondTrackOffset,
                                  duration: cursor, frameDuration: src.frameDuration)
        }

        var out = LoadedMedia(url: m.url, playAsset: comp, videoComposition: vc,
                              readerVideoTracks: vTracks, audioTrack: aTrack,
                              audioChannels: m.audioChannels, audioSampleRate: m.audioSampleRate,
                              kind: m.kind, duration: cursor, trackSize: m.trackSize, fps: m.fps,
                              codec: m.codec, fileSize: m.fileSize)
        out.secondTrackOffset = m.secondTrackOffset
        out.fisheye = m.fisheye
        out.quarterTurns = m.quarterTurns
        return out
    }
}
