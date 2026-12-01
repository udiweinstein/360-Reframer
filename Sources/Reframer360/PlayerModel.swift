import AppKit
import AVFoundation
import Combine
import ImageIO
import UniformTypeIdentifiers

final class PlayerModel: ObservableObject {
    static let shared = PlayerModel()

    // Library
    @Published var library: [URL] = []
    @Published var selectedURL: URL?
    @Published var thumbnails: [URL: NSImage] = [:]
    @Published var details: [URL: String] = [:]

    // Current media / playback
    @Published private(set) var media: LoadedMedia?        // original source clip
    @Published private(set) var playback: LoadedMedia?     // what is played/exported (the edit)

    // Editing (all times of segments are in source seconds)
    @Published private(set) var segments: [EditSegment] = []
    @Published var selectedSegmentID: UUID?
    @Published private(set) var clipboard: EditSegment?
    @Published private(set) var canUndo = false
    @Published private(set) var canRedo = false
    /// Horizontal zoom of the clip strip (1 = whole edit fits the width).
    @Published var timelineZoom: Double = 1
    @Published var dragSegmentID: UUID?
    @Published var dragOffset: CGFloat = 0
    private var foreignPaths: [URL: SourcePaths] = [:]
    private var undoStack: [[EditSegment]] = []
    private var redoStack: [[EditSegment]] = []
    @Published private(set) var sourceKind: SourceKind = .flat
    @Published var isPlaying = false
    @Published var currentTime: Double = 0
    @Published var duration: Double = 0
    @Published var rate: Float = 1
    @Published var volume: Float = 1 { didSet { player.volume = volume } }
    @Published var muted = false { didSet { player.isMuted = muted } }
    @Published var loop = false

    // 360 view
    @Published var view = ViewParams()
    @Published var keyframes: [Keyframe] = []

    // Deep Track
    @Published var trackPath: [TrackPoint] = []
    @Published var isSelectingSubject = false
    @Published var selectionRect: CGRect?
    @Published var trackingTime: Double?

    // UI
    @Published var showInspector = true
    @Published var showExportSheet = false
    @Published var exportPreset: ExportPreset = .reframe1080
    @Published var exportIncludeAudio = true
    /// Lens model of the current dual-fisheye file (Insta360 / Osmo 360; user-adjustable, saved per file).
    @Published var fisheye: FisheyeCalibration? {
        didSet { if let m = media, m.kind == .dualFisheye, fisheye != oldValue { FisheyeStore.save(fisheye, for: m.url) } }
    }
    @Published var exportClipID: UUID?          // non-nil: export only this clip
    @Published var showResetConfirm = false
    @Published var frameFormat: FrameFormat = .landscape169 {
        didSet { if let m = media { FrameFormatStore.save(frameFormat, for: m.url) } }
    }

    /// Aspect ratio the viewer is constrained to (nil = fill the window).
    var frameAspect: CGFloat? {
        guard media != nil else { return nil }
        if isFlat { return view.projection == .raw ? nil : frameFormat.ratio }
        guard view.projection == .reframe || view.projection == .tinyPlanet else { return nil }
        return frameFormat.ratio
    }

    /// Regular (non-360) video: reframing means cropping (see FlatCrop).
    var isFlat: Bool { media != nil && sourceKind == .flat }

    /// Size of one source frame (regular video: the video's own size).
    var sourceSize: CGSize { media?.trackSize ?? .zero }

    /// Range of the Field of View / Zoom value for the current source and projection.
    var fovRange: ClosedRange<Float> { isFlat ? FlatCrop.zoomRange : view.projection.fovRange }

    /// Keeps a regular video's crop inside the frame.
    private func clampFlatView() {
        guard isFlat, view.projection != .raw else { return }
        let c = FlatCrop.clamped(view, aspect: frameFormat.ratio, source: sourceSize)
        if c != view { view = c }
    }
    @Published var exportProgress: Double?
    @Published var statusMessage: String?
    @Published var isLoading = false

    let player = AVPlayer()
    private(set) var videoOutput: AVPlayerItemVideoOutput?
    weak var renderer: Renderer?
    var frameGeneration = 0
    var viewAspect: Float = 16.0 / 9.0
    var isInteracting = false
    private(set) var isScrubbing = false

    private var currentURL: URL?
    private var cache: [URL: LoadedMedia] = [:]
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var seekInFlight = false
    private var pendingSeek: Double?
    private var exporter: Exporter?
    private var tracker: SubjectTracker?

    /// Bundle id the app had while it was called "MAX Player".
    private static let legacyDefaultsDomain = "com.udiweinstein.maxplayer"

    /// One-time copy of the old app's saved state (library, edits, keyframes, Deep Track, lenses, formats).
    private static func migrateLegacyDefaults() {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "migratedFromMaxPlayer") else { return }
        if let old = d.persistentDomain(forName: legacyDefaultsDomain) {
            for (k, v) in old where d.object(forKey: k) == nil { d.set(v, forKey: k) }
        }
        d.set(true, forKey: "migratedFromMaxPlayer")
    }

    private init() {
        Self.migrateLegacyDefaults()
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] t in
            guard let self, !self.isScrubbing, !self.seekInFlight else { return }
            let s = t.seconds
            if s.isFinite { self.currentTime = s }
        }
        statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            DispatchQueue.main.async { self?.isPlaying = playing }
        }
        let saved = UserDefaults.standard.stringArray(forKey: "library") ?? []
        let urls = saved.map { URL(fileURLWithPath: $0) }.filter { FileManager.default.fileExists(atPath: $0.path) }
        library = urls
        urls.forEach(loadDetails)
    }

    // MARK: - Library

    static let supportedExtensions: Set<String> = ["360", "insv", "osv", "lrf", "mp4", "mov", "m4v", "lrv"]

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        var types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie]
        if let t = UTType(filenameExtension: "360") { types.append(t) }
        if let t = UTType(filenameExtension: "lrv") { types.append(t) }
        for ext in ["insv", "osv", "lrf"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        panel.allowedContentTypes = types
        panel.message = "Choose 360 videos (GoPro MAX .360, Insta360 .insv, DJI Osmo 360 .osv) or regular videos"
        if panel.runModal() == .OK { open(urls: panel.urls) }
    }

    func open(urls: [URL]) {
        var files: [URL] = []
        for u in urls {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue {
                // Opening a folder (e.g. the SD card DCIM folder) imports all clips in it.
                let items = (try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: nil)) ?? []
                files += items.filter { Self.supportedExtensions.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else if Self.supportedExtensions.contains(u.pathExtension.lowercased()) {
                files.append(u)
            }
        }
        // Insta360 X3-style pairs: keep only the _00_ file, the _10_ lens is loaded with it.
        files = files.filter { f in
            !(f.pathExtension.lowercased() == "insv" && f.lastPathComponent.contains("_10_")
              && Insta360.pairedFile(for: f) != nil)
        }
        guard !files.isEmpty else { return }
        for f in files where !library.contains(f) {
            library.append(f)
            loadDetails(f)
        }
        saveLibrary()
        if let f = files.first {
            selectedURL = f
            select(f)
        }
    }

    func removeFromLibrary(_ url: URL) {
        library.removeAll { $0 == url }
        thumbnails[url] = nil
        details[url] = nil
        cache[url] = nil
        saveLibrary()
        if currentURL == url {
            player.replaceCurrentItem(with: nil)
            videoOutput = nil
            media = nil
            playback = nil
            segments = []
            currentURL = nil
            frameGeneration += 1
        }
    }

    private func saveLibrary() {
        UserDefaults.standard.set(library.map(\.path), forKey: "library")
    }

    private func loadDetails(_ url: URL) {
        Task { @MainActor in
            guard let m = try? await self.loadedMedia(for: url) else {
                self.details[url] = "Unsupported"
                return
            }
            let kind = m.kind == .flat ? "Video" : "360°"
            self.details[url] = "\(kind) · \(formatTime(m.duration.seconds))"
            if let img = await MediaLoader.thumbnail(for: m) {
                self.thumbnails[url] = NSImage(cgImage: img, size: NSSize(width: img.width, height: img.height))
            }
        }
    }

    @MainActor
    private func loadedMedia(for url: URL) async throws -> LoadedMedia {
        if let m = cache[url] { return m }
        let m = try await MediaLoader.load(url)
        cache[url] = m
        return m
    }

    func select(_ url: URL?) {
        guard let url, url != currentURL else { return }
        currentURL = url
        isLoading = true
        Task { @MainActor in
            do {
                let m = try await self.loadedMedia(for: url)
                if let segs = EditStore.load(url) {
                    for u in Set(segs.compactMap(\.url)) { _ = try? await self.loadedMedia(for: u) }
                }
                guard self.currentURL == url else { return }
                self.apply(m)
            } catch {
                self.show("Could not open \(url.lastPathComponent): \(error.localizedDescription)")
            }
            self.isLoading = false
        }
    }

    private func apply(_ m: LoadedMedia) {
        media = m
        sourceKind = m.kind
        fisheye = m.kind == .dualFisheye ? (FisheyeStore.load(m.url) ?? m.fisheye) : nil
        keyframes = KeyframeStore.load(m.url)
        trackPath = TrackStore.load(m.url)
        // Regular videos start in the format closest to their own shape (a 9:16 phone clip stays 9:16).
        frameFormat = m.kind == .flat ? (FrameFormatStore.saved(m.url) ?? FlatCrop.nearestFormat(to: m.trackSize))
                                      : FrameFormatStore.load(m.url)
        isSelectingSubject = false
        selectionRect = nil
        var segs = EditStore.load(m.url) ?? [EditSegment(start: 0, end: m.duration.seconds)]
        let missing = segs.filter { $0.url != nil && cache[$0.url!] == nil }
        if !missing.isEmpty {
            segs.removeAll { $0.url != nil && cache[$0.url!] == nil }
            if segs.isEmpty { segs = [EditSegment(start: 0, end: m.duration.seconds)] }
            show("\(missing.count) pasted clip(s) removed – their source file is missing.")
        }
        segments = segs
        selectedSegmentID = nil
        undoStack.removeAll()
        redoStack.removeAll()
        updateUndoState()
        view = CameraPath.view(at: EditList.sourceTime(segments, editTime: 0), keyframes: keyframes,
                               track: trackPath, base: ViewParams()) ?? ViewParams()
        rebuildPlayback(at: 0)
    }

    /// (Re)creates the player item for the current edit and parks the playhead at `editTime`.
    private func rebuildPlayback(at editTime: Double) {
        guard let m = media else { return }
        let pm: LoadedMedia
        if EditList.isUnedited(segments, sourceDuration: m.duration.seconds) {
            pm = m
        } else {
            do { pm = try MediaLoader.buildEdit(from: m, segments: segments, sources: foreignSources(for: segments)) } catch {
                show("Edit failed: \(error.localizedDescription)")
                return
            }
        }
        refreshForeignPaths()
        if let o = endObserver { NotificationCenter.default.removeObserver(o) }
        player.pause()

        let item = AVPlayerItem(asset: pm.playAsset)
        if let vc = pm.videoComposition { item.videoComposition = vc }
        let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ])
        item.add(out)
        videoOutput = out
        player.replaceCurrentItem(with: item)
        player.volume = volume
        player.isMuted = muted

        playback = pm
        duration = pm.duration.seconds
        let t = max(0, min(editTime, duration))
        currentTime = t
        frameGeneration += 1

        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            guard let self, self.loop else { return }
            self.player.seek(to: .zero)
            self.player.rate = self.rate
        }
        player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        applyKeyframes(at: t)
    }

    // MARK: - Edit timeline

    struct KeyframeMark: Identifiable {
        let id: String
        let keyframe: Keyframe
        let editTime: Double
    }

    /// Keyframes placed on the edit timeline (a copied clip shows its keyframes twice).
    var keyframeMarks: [KeyframeMark] {
        keyframes.flatMap { kf in
            editTimes(ofSource: kf.time).enumerated().map { KeyframeMark(id: "\(kf.id)-\($0.offset)", keyframe: kf, editTime: $0.element) }
        }
    }

    var trackedEditRanges: [ClosedRange<Double>] {
        EditList.editRanges(segments, sourceRanges: TrackPoint.segments(trackPath))
    }

    var isEdited: Bool {
        guard let m = media else { return false }
        return !EditList.isUnedited(segments, sourceDuration: m.duration.seconds)
    }

    func sourceTime(_ editTime: Double) -> Double { EditList.sourceTime(segments, editTime: editTime) }

    private func foreignSources(for segs: [EditSegment]) -> [URL: LoadedMedia] {
        var out: [URL: LoadedMedia] = [:]
        for u in Set(segs.compactMap(\.url)) { if let m = cache[u] { out[u] = m } }
        return out
    }

    private func refreshForeignPaths() {
        var out: [URL: SourcePaths] = [:]
        for u in Set(segments.compactMap(\.url)) {
            out[u] = SourcePaths(keyframes: KeyframeStore.load(u), track: TrackStore.load(u))
        }
        foreignPaths = out
    }

    /// Camera for an edit time, using the keyframes / Deep Track of whichever file that clip comes from.
    static func camera(segments: [EditSegment], own: SourcePaths, foreign: [URL: SourcePaths],
                       editTime t: Double, base: ViewParams) -> ViewParams? {
        let loc = EditList.locateSource(segments, editTime: t)
        let p = loc.url.map { foreign[$0] ?? SourcePaths(keyframes: [], track: []) } ?? own
        return CameraPath.view(at: loc.time, keyframes: p.keyframes, track: p.track, base: base)
    }

    private func cameraView(atEdit t: Double, base: ViewParams) -> ViewParams? {
        Self.camera(segments: segments, own: SourcePaths(keyframes: keyframes, track: trackPath),
                    foreign: foreignPaths, editTime: t, base: base)
    }

    /// File name of the clip under the playhead if it was pasted from another file.
    var foreignFileAtPlayhead: String? {
        EditList.locateSource(segments, editTime: currentTime).url?.lastPathComponent
    }

    func editTimes(ofSource s: Double) -> [Double] { EditList.editTimes(segments, sourceTime: s) }

    private var playheadEditTime: Double {
        let t = player.currentTime().seconds
        return t.isFinite ? t : currentTime
    }

    private func commit(_ new: [EditSegment], playhead: Double) {
        undoStack.append(segments)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        setSegments(new, playhead: playhead)
    }

    private func setSegments(_ new: [EditSegment], playhead: Double) {
        segments = new
        if let id = selectedSegmentID, !new.contains(where: { $0.id == id }) { selectedSegmentID = nil }
        if let m = media { EditStore.save(segments, for: m.url, sourceDuration: m.duration.seconds) }
        updateUndoState()
        rebuildPlayback(at: playhead)
    }

    private func updateUndoState() {
        canUndo = !undoStack.isEmpty
        canRedo = !redoStack.isEmpty
    }

    func undoEdit() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(segments)
        setSegments(prev, playhead: min(playheadEditTime, EditList.total(prev)))
    }

    func redoEdit() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(segments)
        setSegments(next, playhead: min(playheadEditTime, EditList.total(next)))
    }

    private func snapToFrame(_ s: Double) -> Double {
        guard let fps = media?.fps, fps > 0 else { return s }
        return (s * Double(fps)).rounded() / Double(fps)
    }

    /// Segments with the clip under the playhead cut in two. Returns the boundary index.
    private func splitting(_ segs: [EditSegment], at editTime: Double) -> ([EditSegment], Int)? {
        guard let loc = EditList.locate(segs, editTime: editTime) else { return nil }
        let seg = segs[loc.index]
        let cut = snapToFrame(seg.start + loc.offset)
        let minLen = 1.0 / Double(max(media?.fps ?? 30, 1))
        if cut - seg.start < minLen { return (segs, loc.index) }
        if seg.end - cut < minLen { return (segs, loc.index + 1) }
        var out = segs
        out[loc.index] = EditSegment(start: seg.start, end: cut, url: seg.url)
        out.insert(EditSegment(start: cut, end: seg.end, url: seg.url), at: loc.index + 1)
        return (out, loc.index + 1)
    }

    /// Scissors: cut the clip at the playhead.
    func splitAtPlayhead() {
        guard media != nil else { return }
        let t = playheadEditTime
        guard let result = splitting(segments, at: t), result.0.count != segments.count else { return }
        let new = result.0
        player.pause()
        commit(new, playhead: t)
    }

    func selectSegment(_ id: UUID?) {
        selectedSegmentID = id
        if let id, let i = segments.firstIndex(where: { $0.id == id }) {
            seek(to: EditList.starts(segments)[i], precise: true)
        }
    }

    func deleteSelectedSegment() {
        guard let id = selectedSegmentID, let i = segments.firstIndex(where: { $0.id == id }) else {
            show("Select a clip first (click it in the clip strip).")
            return
        }
        guard segments.count > 1 else {
            show("Can't delete the only clip.")
            return
        }
        player.pause()
        var new = segments
        new.remove(at: i)
        let starts = EditList.starts(new)
        selectedSegmentID = nil
        commit(new, playhead: i < starts.count ? starts[i] : EditList.total(new))
    }

    func copySelectedSegment() {
        guard let id = selectedSegmentID, let seg = segments.first(where: { $0.id == id }) else {
            show("Select a clip to copy.")
            return
        }
        var c = seg
        c.url = seg.url ?? media?.url
        clipboard = c
        show("Clip copied (\(formatTime(seg.duration))) – paste here or in another file with ⌘V.")
    }

    func cutSelectedSegment() {
        guard selectedSegmentID != nil else { return show("Select a clip to cut.") }
        copySelectedSegment()
        deleteSelectedSegment()
    }

    /// Pastes the copied clip at the playhead (splitting the clip there if needed).
    func pasteSegment() {
        guard let c = clipboard, let m = media else { return show("Nothing to paste – copy a clip first.") }
        let srcURL = c.url ?? m.url
        let foreign = srcURL != m.url
        if foreign {
            guard let src = cache[srcURL] else { return show("\(srcURL.lastPathComponent) is no longer available.") }
            guard src.kind == m.kind, src.trackSize == m.trackSize,
                  src.readerVideoTracks.count == m.readerVideoTracks.count else {
                return show("Can't paste: \(srcURL.lastPathComponent) (\(src.resolutionText)) doesn't match this file (\(m.resolutionText)).")
            }
        }
        player.pause()
        let t = playheadEditTime
        guard let result = splitting(segments, at: t) else { return }
        var new = result.0
        let index = result.1
        let pasted = EditSegment(start: c.start, end: c.end, url: foreign ? srcURL : nil)
        new.insert(pasted, at: index)
        selectedSegmentID = pasted.id
        commit(new, playhead: EditList.starts(new)[index])
    }

    func moveSelectedSegment(by delta: Int) {
        guard let id = selectedSegmentID, let i = segments.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard j >= 0, j < segments.count else { return }
        var new = segments
        new.swapAt(i, j)
        commit(new, playhead: EditList.starts(new)[j])
    }

    /// Drag & drop in the clip strip: `centre` is the dropped clip's centre in edit seconds.
    func moveSegment(_ id: UUID, toCentre centre: Double) {
        guard let i = segments.firstIndex(where: { $0.id == id }) else { return }
        let starts = EditList.starts(segments)
        var target = 0
        for (k, seg) in segments.enumerated() where k != i {
            if starts[k] + seg.duration / 2 < centre { target += 1 }
        }
        guard target != i else { return }
        var new = segments
        let seg = new.remove(at: i)
        new.insert(seg, at: target)
        selectedSegmentID = seg.id
        commit(new, playhead: EditList.starts(new)[target])
    }

    func goToStart() {
        seek(to: 0, precise: true)
    }

    func goToEnd() {
        let frame = 1.0 / Double(max(playback?.fps ?? 30, 1))
        player.pause()
        seek(to: max(0, duration - frame), precise: true)
    }

    /// Asks for confirmation (see ContentView) before discarding work.
    func requestReset() {
        guard media != nil else { return }
        showResetConfirm = true
    }

    /// Back to the untouched original: no cuts/edits, keyframes, Deep Track or lens tweaks;
    /// 16:9 frame; default view. Nothing is left saved for the file. The file on disk is never touched.
    func resetEverything() {
        guard let m = media else { return }
        guard trackingTime == nil else { return show("Stop Deep Track before resetting.") }
        player.pause()
        isSelectingSubject = false
        selectionRect = nil
        keyframes.removeAll()
        KeyframeStore.save(keyframes, for: m.url)
        trackPath.removeAll()
        TrackStore.save(trackPath, for: m.url)
        frameFormat = .landscape169
        UserDefaults.standard.removeObject(forKey: "format:" + m.url.path)   // after: didSet saves it
        UserDefaults.standard.removeObject(forKey: "autozoom:" + m.url.path)   // left over from the old Auto Zoom
        if m.kind == .dualFisheye {
            fisheye = m.fisheye
            FisheyeStore.save(nil, for: m.url)   // after the assignment: didSet would re-save it
        }
        selectedSegmentID = nil
        clipboard = nil
        exportClipID = nil
        undoStack.removeAll()
        redoStack.removeAll()
        view = ViewParams()
        setSegments([EditSegment(start: 0, end: m.duration.seconds)], playhead: 0)
        show("Reset to the original file.")
    }

    func revertEdits() {
        guard let m = media, isEdited else { return }
        selectedSegmentID = nil
        commit([EditSegment(start: 0, end: m.duration.seconds)], playhead: sourceTime(playheadEditTime))
    }

    // MARK: - Transport

    func togglePlay() {
        guard player.currentItem != nil else { return }
        if player.timeControlStatus == .paused {
            if duration > 0, currentTime >= duration - 0.05 {
                player.seek(to: .zero)
            }
            player.rate = rate
        } else {
            player.pause()
        }
    }

    func setRate(_ r: Float) {
        rate = r
        player.defaultRate = r
        if player.timeControlStatus != .paused { player.rate = r }
    }

    func stepFrame(_ n: Int) {
        guard let item = player.currentItem else { return }
        player.pause()
        item.step(byCount: n)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            let t = self.player.currentTime().seconds
            if t.isFinite {
                self.currentTime = t
                self.applyKeyframes(at: t)
            }
        }
    }

    func skip(_ seconds: Double) {
        seek(to: currentTime + seconds, precise: true)
    }

    func seek(to t: Double, precise: Bool = true) {
        guard player.currentItem != nil else { return }
        let c = max(0, min(t, duration))
        currentTime = c
        let tol = precise ? CMTime.zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: c, preferredTimescale: 600), toleranceBefore: tol, toleranceAfter: tol)
        applyKeyframes(at: c)
    }

    /// Frame-accurate scrubbing that never queues more than one seek.
    func scrub(to t: Double) {
        guard player.currentItem != nil else { return }
        isScrubbing = true
        let c = max(0, min(t, duration))
        currentTime = c
        applyKeyframes(at: c)
        if seekInFlight { pendingSeek = c; return }
        seekInFlight = true
        player.seek(to: CMTime(seconds: c, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.seekInFlight = false
                if let p = self.pendingSeek {
                    self.pendingSeek = nil
                    self.scrub(to: p)
                }
            }
        }
    }

    func endScrub() {
        isScrubbing = false
    }

    // MARK: - 360 view

    /// Called by the renderer every frame: keyframes drive the camera during playback.
    func tick() {
        guard !keyframes.isEmpty || !trackPath.isEmpty || !foreignPaths.isEmpty, !isInteracting, isPlaying else { return }
        let t = player.currentTime().seconds
        guard t.isFinite, let v = cameraView(atEdit: t, base: view), v != view else { return }
        view = v
    }

    private func applyKeyframes(at t: Double) {
        if !isInteracting, let v = cameraView(atEdit: t, base: view) { view = v }
    }

    func drag(dx: Float, dy: Float, viewHeight: Float) {
        guard media != nil, view.projection != .raw else { return }
        if isFlat {
            // Move the crop with the mouse: one viewer point = one point of the crop.
            let crop = FlatCrop.rect(view, aspect: frameFormat.ratio, source: sourceSize)
            let pxPerPoint = Float(crop.height) / max(viewHeight, 1)
            view.yaw -= dx * pxPerPoint / Float(max(sourceSize.width, 1)) * 100
            view.pitch += dy * pxPerPoint / Float(max(sourceSize.height, 1)) * 100
            clampFlatView()
            return
        }
        let k: Float
        switch view.projection {
        case .reframe: k = view.fov / max(viewHeight, 1)
        case .tinyPlanet: k = 0.3
        default: k = 180 / max(viewHeight, 1)
        }
        view.yaw = wrapDegrees(view.yaw - dx * k)
        view.pitch = min(90, max(-90, view.pitch + dy * k))
    }

    func zoom(by delta: Float) {
        guard media != nil, view.projection != .raw else { return }
        if isFlat {
            view.fov -= delta * 0.6
            clampFlatView()
            return
        }
        let r = view.projection.fovRange
        view.fov = min(r.upperBound, max(r.lowerBound, view.fov - delta))
    }

    func setProjection(_ p: Projection) {
        guard p != view.projection else { return }
        if isFlat {
            // A regular video can be cropped (Reframe) or shown whole (Raw); the 360 views don't apply.
            guard p == .reframe || p == .raw else { return show("\(p.title) is only for 360° video.") }
            view.projection = p
            return
        }
        view.projection = p
        view.fov = p.defaultFOV
        if p == .tinyPlanet { view.pitch = 0 }
    }

    func resetView() {
        if isFlat {
            let p = view.projection
            view = ViewParams()
            view.projection = p
            clampFlatView()
            return
        }
        let p = view.projection
        view = ViewParams()
        view.projection = p
        view.fov = p.defaultFOV
    }

    // MARK: - Keyframes

    func addKeyframe() {
        guard media != nil else { return }
        if let f = EditList.locateSource(segments, editTime: playheadEditTime).url {
            return show("This clip comes from \(f.lastPathComponent) – open that file to add keyframes to it.")
        }
        let t = sourceTime(playheadEditTime)
        keyframes.removeAll { abs($0.time - t) < 0.02 }
        keyframes.append(Keyframe(time: t, view: view))
        keyframes.sort { $0.time < $1.time }
        saveKeyframes()
    }

    func removeKeyframe(_ id: UUID) {
        keyframes.removeAll { $0.id == id }
        saveKeyframes()
    }

    func updateKeyframe(_ id: UUID) {
        guard let i = keyframes.firstIndex(where: { $0.id == id }) else { return }
        keyframes[i].view = view
        saveKeyframes()
    }

    func clearKeyframes() {
        keyframes.removeAll()
        saveKeyframes()
    }

    func goToKeyframe(_ kf: Keyframe) {
        player.pause()
        if let t = editTimes(ofSource: kf.time).first { seek(to: t, precise: true) }
        view = kf.view
    }

    func goToKeyframe(_ kf: Keyframe, editTime: Double) {
        player.pause()
        seek(to: editTime, precise: true)
        view = kf.view
    }

    private func saveKeyframes() {
        if let m = media { KeyframeStore.save(keyframes, for: m.url) }
    }

    // MARK: - Deep Track

    func startSubjectSelection() {
        guard media != nil, trackingTime == nil else { return }
        if let f = EditList.locateSource(segments, editTime: playheadEditTime).url {
            return show("This clip comes from \(f.lastPathComponent) – open that file to track in it.")
        }
        player.pause()
        if view.projection != .reframe { setProjection(.reframe) }
        selectionRect = nil
        isSelectingSubject = true
    }

    func cancelSubjectSelection() {
        isSelectingSubject = false
        selectionRect = nil
    }

    /// `rect` is in viewer points (top-left origin) inside a viewer of `size`.
    func beginTracking(rect: CGRect, in size: CGSize) {
        isSelectingSubject = false
        selectionRect = nil
        guard var m = media, size.width > 0, size.height > 0, rect.width > 6, rect.height > 6 else { return }
        m.fisheye = fisheye

        if m.kind == .flat {
            // Regular video: the box is inside the crop shown in the viewer; convert it to the whole frame.
            let src = m.trackSize
            let crop = FlatCrop.rect(view, aspect: size.width / size.height, source: src)
            let sx = crop.minX + rect.midX / size.width * crop.width
            let sy = crop.minY + rect.midY / size.height * crop.height
            let subject = SubjectSelection(yaw: Float((sx / src.width - 0.5) * 100),
                                           pitch: Float((0.5 - sy / src.height) * 100),
                                           halfWidth: Float(rect.width / size.width * crop.width / src.width / 2),
                                           halfHeight: Float(rect.height / size.height * crop.height / src.height / 2),
                                           frac: 0)
            startTracker(media: m, subject: subject)
            return
        }

        let aspect = Float(size.width / size.height)
        func ndc(_ p: CGPoint) -> (Float, Float) {
            (Float(p.x / size.width) * 2 - 1, 1 - Float(p.y / size.height) * 2)
        }
        func dir(_ p: CGPoint) -> SIMD3<Float> {
            let n = ndc(p)
            return view.direction(ndcX: n.0, ndcY: n.1, aspect: aspect)
        }
        let centre = dir(CGPoint(x: rect.midX, y: rect.midY))
        let halfW = angleBetween(dir(CGPoint(x: rect.minX, y: rect.midY)), dir(CGPoint(x: rect.maxX, y: rect.midY))) / 2
        let halfH = angleBetween(dir(CGPoint(x: rect.midX, y: rect.minY)), dir(CGPoint(x: rect.midX, y: rect.maxY))) / 2
        let (yaw, pitch) = yawPitch(of: centre)
        let tanFov = tan(view.fov * .pi / 360)
        let frac = sqrt(tan(halfW) * tan(halfH)) / max(tanFov, 0.0001)
        let subject = SubjectSelection(yaw: yaw, pitch: pitch, halfWidth: halfW, halfHeight: halfH, frac: frac)
        startTracker(media: m, subject: subject)
    }

    private func startTracker(media m: LoadedMedia, subject: SubjectSelection) {
        let yaw = subject.yaw, pitch = subject.pitch
        let start = sourceTime(playheadEditTime)
        let job = SubjectTracker()
        tracker = job
        trackingTime = start
        view.yaw = yaw
        view.pitch = pitch
        clampFlatView()

        Task {
            do {
                let result = try await job.run(media: m, from: start, subject: subject) { t in
                    DispatchQueue.main.async { self.trackingTime = t }
                }
                await MainActor.run { self.finishTracking(result, start: start) }
            } catch {
                await MainActor.run {
                    self.tracker = nil
                    self.trackingTime = nil
                    self.show("Deep Track failed: \(error.localizedDescription)")
                }
            }
        }
    }

    private func finishTracking(_ result: SubjectTracker.Result, start: Double) {
        tracker = nil
        trackingTime = nil
        let pts = result.points
        guard let last = pts.last else {
            show("Could not lock on to the subject. Try a tighter box.", seconds: 8)
            return
        }
        // Replace any older track in the same time range.
        var merged = trackPath.filter { $0.time < start || $0.time > last.time }
        merged.append(contentsOf: pts)
        merged.sort { $0.time < $1.time }
        trackPath = merged
        if let m = media { TrackStore.save(trackPath, for: m.url) }
        let followed = String(format: "%.1f", last.time - start)
        let refound = result.recoveries > 0 ? " (found it again \(result.recoveries)×)" : ""
        if let lost = result.lostAt {
            // Park the playhead where the subject was lost so the user can restart from there.
            show("Deep Track lost the subject at \(formatTime(lost)) after \(followed) s\(refound). "
                 + "Move to a frame where it is visible and press Track Subject (⌘T) again.", seconds: 12)
            if let t = editTimes(ofSource: lost).first { seek(to: t, precise: true) }
        } else {
            show("Deep Track: subject followed for \(followed) s\(refound)")
            if let t = editTimes(ofSource: start).first { seek(to: t, precise: true) }
        }
    }

    func stopTracking() {
        tracker?.stop()
    }

    func clearTrack() {
        trackPath.removeAll()
        if let m = media { TrackStore.save(trackPath, for: m.url) }
    }

    // MARK: - Insta360

    func resetFisheye() {
        guard let m = media, m.kind == .dualFisheye else { return }
        FisheyeStore.save(nil, for: m.url)
        fisheye = m.fisheye
    }

    func openInInsta360Studio() {
        guard let m = media else { return }
        if !Insta360.openInStudio(m.url) {
            show("Insta360 Studio was not found in Applications.")
        }
    }

    // MARK: - Snapshot

    func saveSnapshot() {
        guard let m = media, let r = renderer else { return }
        var w = 3840, h = 2160
        if view.projection == .raw {
            if m.kind == .flat { w = Int(m.trackSize.width); h = Int(m.trackSize.height) }   // upright size
            else if let s = r.currentFrameSize { w = Int(s.width); h = Int(s.height) }
        } else if m.kind == .flat {
            // Full resolution of the crop.
            let c = FlatCrop.rect(view, aspect: frameFormat.ratio, source: m.trackSize)
            w = max(2, Int(c.width.rounded() / 2) * 2); h = max(2, Int(c.height.rounded() / 2) * 2)
        } else if view.projection == .equirect {
            w = 5376; h = 2688
        } else {
            h = Int((Float(w) / max(viewAspect, 0.1)).rounded())
        }
        guard let img = r.snapshot(view: view, kind: sourceKind, width: w, height: h) else {
            show("No frame to save yet.")
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        let stamp = formatTime(currentTime).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(m.url.deletingPathExtension().lastPathComponent)-\(stamp).png"
        guard panel.runModal() == .OK, let url = panel.url,
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, img, nil)
        if CGImageDestinationFinalize(dest) {
            show("Frame saved (\(w)×\(h)).")
        }
    }

    // MARK: - Export

    /// The clip the export sheet is about (nil = whole edit).
    var exportClip: EditSegment? {
        guard let id = exportClipID else { return nil }
        return segments.first { $0.id == id }
    }

    func showExport(clip id: UUID? = nil) {
        guard media != nil, exportProgress == nil else { return }
        exportClipID = id
        showExportSheet = true
    }

    func exportSelectedClip() {
        guard let id = selectedSegmentID else { return show("Select a clip to export.") }
        showExport(clip: id)
    }

    func export(preset: ExportPreset) {
        guard var m = playback, exporter == nil else { return }
        var segs = segments
        var clipSuffix = ""
        if let clip = exportClip, let src = media {
            do { m = try MediaLoader.buildEdit(from: src, segments: [clip], sources: foreignSources(for: [clip])) } catch {
                return show("Export failed: \(error.localizedDescription)")
            }
            segs = [clip]
            clipSuffix = "-clip-" + formatTime(clip.start).replacingOccurrences(of: ":", with: "-")
        }
        m.fisheye = fisheye
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        let fmt = preset.isEquirect || view.projection == .raw ? "" : "-" + frameFormat.title.replacingOccurrences(of: ":", with: "x")
        panel.nameFieldStringValue = "\(m.url.deletingPathExtension().lastPathComponent)\(clipSuffix)-\(preset.fileSuffix)\(fmt).mp4"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        player.pause()
        let job = Exporter()
        exporter = job
        exportProgress = 0
        let own = SourcePaths(keyframes: keyframes, track: trackPath)
        let foreignP = foreignPaths
        let finalSegs = segs
        let base = view
        let camera: (Double) -> ViewParams? = { t in
            PlayerModel.camera(segments: finalSegs, own: own, foreign: foreignP, editTime: t, base: base)
        }
        let format = frameFormat
        let audio = exportIncludeAudio
        Task {
            do {
                try await job.run(media: m, preset: preset, format: format, includeAudio: audio,
                                  camera: camera, baseView: base, to: url) { p in
                    DispatchQueue.main.async { self.exportProgress = p }
                }
                await MainActor.run {
                    self.exporter = nil
                    self.exportProgress = nil
                    self.show("Exported \(url.lastPathComponent)")
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            } catch {
                await MainActor.run {
                    self.exporter = nil
                    self.exportProgress = nil
                    self.show(error is CancellationError ? "Export cancelled." : "Export failed: \(error.localizedDescription)")
                }
            }
        }
    }

    func cancelExport() {
        exporter?.cancel()
    }

    // MARK: - Status

    func show(_ message: String, seconds: Double = 4) {
        statusMessage = message
        let current = message
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.statusMessage == current { self?.statusMessage = nil }
        }
    }
}
