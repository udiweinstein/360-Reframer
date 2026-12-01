import MetalKit
import SwiftUI

let goproBlue = Color(red: 0.0, green: 0.62, blue: 0.95)

// MARK: - Root

struct ContentView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        NavigationSplitView {
            LibrarySidebar(model: model)
                .navigationSplitViewColumnWidth(min: 210, ideal: 250, max: 360)
        } detail: {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ZStack {
                        Color.black
                        GeometryReader { geo in
                            let fill = geo.size.height > 0 ? geo.size.width / geo.size.height : 16.0 / 9.0
                            ZStack {
                                MetalPlayerView(model: model)
                                if model.isSelectingSubject {
                                    SubjectSelectionOverlay(model: model)
                                }
                            }
                            .aspectRatio(model.frameAspect ?? fill, contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)
                        }
                        ViewerOverlay(model: model)
                    }
                    TransportBar(model: model)
                }
                if model.showInspector {
                    Divider()
                    InspectorView(model: model)
                }
            }
        }
        .navigationTitle(model.media?.url.lastPathComponent ?? "360 Reframer")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.showOpenPanel() } label: { Label("Open", systemImage: "plus") }
                    .help("Open files (⌘O)")
                Button { model.saveSnapshot() } label: { Label("Frame Grab", systemImage: "camera") }
                    .help("Save current frame as PNG (⇧⌘S)")
                    .disabled(model.media == nil)
                Button { model.showExport() } label: { Label("Export", systemImage: "square.and.arrow.up") }
                    .help("Export video (⌘E)")
                    .disabled(model.media == nil || model.exportProgress != nil)
                Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                    .help("Show / hide the side panel")
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            model.open(urls: urls)
            return !urls.isEmpty
        }
        .sheet(isPresented: $model.showExportSheet) {
            ExportSheet(model: model)
        }
        .confirmationDialog("Reset to the original file?", isPresented: $model.showResetConfirm, titleVisibility: .visible) {
            Button("Reset Everything", role: .destructive) { model.resetEverything() }
            Button("Revert Edits Only", role: .destructive) { model.revertEdits() }
                .disabled(!model.isEdited)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“Reset Everything” returns the file to how it was when first opened: all cuts, deletions, moves and pasted clips, keyframes, Deep Track, lens adjustments and the frame format are removed. This cannot be undone.\n“Revert Edits Only” brings back the full clip but keeps keyframes and Deep Track (can be undone with ⌘Z).\nThe original file on disk is never changed.")
        }
        .tint(goproBlue)
        .preferredColorScheme(.dark)
    }
}

// MARK: - Metal view

struct MetalPlayerView: NSViewRepresentable {
    let model: PlayerModel

    final class Coordinator {
        let renderer: Renderer?
        init(model: PlayerModel) { renderer = Renderer(model: model) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> InteractiveMTKView {
        let v = InteractiveMTKView(frame: .zero, device: context.coordinator.renderer?.device)
        v.colorPixelFormat = .bgra8Unorm
        v.framebufferOnly = true
        v.preferredFramesPerSecond = 60
        v.clearColor = MTLClearColor(red: 0.035, green: 0.035, blue: 0.04, alpha: 1)
        v.delegate = context.coordinator.renderer
        v.model = model
        return v
    }

    func updateNSView(_ nsView: InteractiveMTKView, context: Context) {}
}

// MARK: - Overlays on the viewer

struct ViewerOverlay: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ZStack {
            if model.media == nil && !model.isLoading {
                VStack(spacing: 14) {
                    Image(systemName: "rotate.3d")
                        .font(.system(size: 54, weight: .light))
                        .foregroundStyle(goproBlue)
                    Text("Drop GoPro MAX .360 files here")
                        .font(.title3.weight(.semibold))
                    Text("or press ⌘O · folders (DCIM) work too")
                        .foregroundStyle(.secondary)
                    Button("Open Files…") { model.showOpenPanel() }
                        .controlSize(.large)
                        .buttonStyle(.borderedProminent)
                }
                .allowsHitTesting(true)
            }

            if model.isLoading {
                ProgressView().controlSize(.large)
            }

            if model.media != nil {
                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: model.view.projection.symbol)
                            Text(model.view.projection.title)
                            if model.isFlat && model.view.projection == .reframe {
                                Text("· \(String(format: "%.1f", 100 / max(model.view.fov, 1)))×").foregroundStyle(.secondary)
                                Text("· \(model.frameFormat.title)").foregroundStyle(.secondary)
                            } else if model.view.projection == .reframe || model.view.projection == .tinyPlanet {
                                Text("· \(Int(model.view.fov))°").foregroundStyle(.secondary)
                                Text("· \(model.frameFormat.title)").foregroundStyle(.secondary)
                            }
                            if !model.keyframes.isEmpty {
                                Text("· \(model.keyframes.count) keyframes").foregroundStyle(.yellow)
                            }
                            if TrackPoint.sample(model.trackPath, at: model.sourceTime(model.currentTime)) != nil {
                                Text("· Tracking").foregroundStyle(.green)
                            }
                            if let f = model.foreignFileAtPlayhead {
                                Text("· from \(f)").foregroundStyle(.orange)
                            }
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(.black.opacity(0.55), in: Capsule())
                        Spacer()
                    }
                    Spacer()
                }
                .padding(12)
                .allowsHitTesting(false)
            }

            if let t = model.trackingTime {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "scope").foregroundStyle(.green)
                        Text("Deep Track…").font(.headline)
                    }
                    ProgressView(value: min(1, t / max(model.media?.duration.seconds ?? model.duration, 0.001))).frame(width: 300).tint(.green)
                    Text("Following subject · \(formatTime(t))").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button("Stop") { model.stopTracking() }
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if let p = model.exportProgress {
                VStack(spacing: 12) {
                    Text("Exporting…").font(.headline)
                    ProgressView(value: p).frame(width: 300)
                    Text("\(Int(p * 100))%").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button("Cancel") { model.cancelExport() }
                }
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }

            if let msg = model.statusMessage {
                VStack {
                    Spacer()
                    Text(msg)
                        .font(.callout)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.bottom, 16)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: model.statusMessage)
    }
}

// MARK: - Library

struct LibrarySidebar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        List(selection: $model.selectedURL) {
            Section("Media") {
                ForEach(model.library, id: \.self) { url in
                    HStack(spacing: 10) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06))
                            if let img = model.thumbnails[url] {
                                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
                            } else {
                                Image(systemName: "film").foregroundStyle(.secondary)
                            }
                        }
                        .frame(width: 64, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            Text(model.details[url] ?? "Loading…")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 3)
                    .contextMenu {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("Remove from Library") { model.removeFromLibrary(url) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: model.selectedURL) { _, new in model.select(new) }
        .overlay {
            if model.library.isEmpty {
                Text("No media yet").foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Transport

struct TransportBar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            EditBar(model: model)
            Divider()
            VStack(spacing: 8) {
                ScrubBar(model: model)
                ZoomableClipStrip(model: model)
                HStack(spacing: 16) {
                    Group {
                        Button { model.addKeyframe() } label: { Image(systemName: "diamond") }
                            .help("Add keyframe (K)")
                            .disabled(model.media == nil)
                        Button { model.stepFrame(-1) } label: { Image(systemName: "backward.frame.fill") }
                            .help("Previous frame (←)")
                        Button { model.goToStart() } label: { Image(systemName: "backward.end.fill") }
                            .help("Go to start (Home)")
                        Button { model.skip(-5) } label: { Image(systemName: "gobackward.5") }
                            .help("Back 5 s (⇧←)")
                        Button { model.skip(5) } label: { Image(systemName: "goforward.5") }
                            .help("Forward 5 s (⇧→)")
                        Button { model.goToEnd() } label: { Image(systemName: "forward.end.fill") }
                            .help("Go to end (End)")
                        Button { model.stepFrame(1) } label: { Image(systemName: "forward.frame.fill") }
                            .help("Next frame (→)")
                        Button { model.loop.toggle() } label: {
                            Image(systemName: "repeat").foregroundStyle(model.loop ? goproBlue : .primary)
                        }
                        .help("Loop (⌘L)")
                    }
                    .font(.system(size: 15))
                    .disabled(model.media == nil)
                    Spacer()
                    Menu {
                        ForEach([0.25, 0.5, 1.0, 1.5, 2.0, 4.0], id: \.self) { r in
                            Button("\(r, specifier: "%g")×") { model.setRate(Float(r)) }
                        }
                    } label: {
                        Text("\(Double(model.rate), specifier: "%g")×").font(.callout.monospacedDigit())
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Playback speed")
                    Button { model.muted.toggle() } label: {
                        Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    }
                    .help("Mute")
                    Slider(value: $model.volume, in: 0...1).frame(width: 80)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 10)
        }
        .background(Color(white: 0.105))
    }
}

/// "0:08.90": minutes, seconds and hundredths (hours added when needed).
func formatTimecode(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00.00" }
    let cs = Int((s * 100).rounded(.down))
    let h = cs / 360_000, m = (cs / 6000) % 60, sec = (cs / 100) % 60, c = cs % 100
    return h > 0 ? String(format: "%d:%02d:%02d.%02d", h, m, sec, c) : String(format: "%d:%02d.%02d", m, sec, c)
}

struct ScrubBar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let mid = geo.size.height / 2
            let dur = max(model.duration, 0.001)
            let frac = min(1, max(0, model.currentTime / dur))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.16)).frame(height: 5)
                Capsule().fill(goproBlue).frame(width: w * frac, height: 5)
                ForEach(Array(model.trackedEditRanges.enumerated()), id: \.offset) { _, seg in
                    Capsule()
                        .fill(Color.green.opacity(0.85))
                        .frame(width: max(3, w * (seg.upperBound - seg.lowerBound) / dur), height: 3)
                        .position(x: w * (seg.lowerBound + seg.upperBound) / 2 / dur, y: mid + 7)
                        .allowsHitTesting(false)
                }
                ForEach(model.keyframeMarks) { mark in
                    Image(systemName: "diamond.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.yellow)
                        .position(x: w * mark.editTime / dur, y: mid)
                        .onTapGesture { model.goToKeyframe(mark.keyframe, editTime: mark.editTime) }
                }
                Circle()
                    .fill(Color.white)
                    .frame(width: 13, height: 13)
                    .shadow(radius: 2)
                    .position(x: w * frac, y: mid)
                    .allowsHitTesting(false)
            }
            .frame(width: w, height: geo.size.height)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in model.scrub(to: Double(min(max(g.location.x / w, 0), 1)) * model.duration) }
                    .onEnded { _ in model.endScrub() }
            )
        }
        .frame(height: 20)
        .disabled(model.media == nil)
    }
}

// MARK: - Inspector

struct InspectorView: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                InspectorSection(title: "MAIN") {
                    LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                        MainTile(symbol: "scope", title: "Track Subject",
                                 on: model.isSelectingSubject || model.trackingTime != nil) {
                            model.startSubjectSelection()
                        }
                        .help("Select Subject to Track – Deep Track (⌘T)")
                        .disabled(model.trackingTime != nil || model.media == nil)
                        MainTile(symbol: "diamond", title: "Add Keyframe", on: false) {
                            model.addKeyframe()
                        }
                        .help("Add keyframe at the playhead (K)")
                        .disabled(model.media == nil)
                        MainTile(symbol: "arrow.counterclockwise", title: "Reset", on: false) {
                            model.requestReset()
                        }
                        .help("Back to the original file: removes cuts, keyframes, Deep Track and all other changes")
                        .disabled(model.media == nil || model.trackingTime != nil)
                        MainTile(symbol: "camera", title: "Frame Grab", on: false) {
                            model.saveSnapshot()
                        }
                        .help("Save the current frame as PNG (⇧⌘S)")
                        .disabled(model.media == nil)
                    }
                    MainTile(symbol: "square.and.arrow.up", title: "Export Video", on: model.exportProgress != nil) {
                        model.showExport()
                    }
                    .help("Export video (⌘E)")
                    .disabled(model.media == nil || model.exportProgress != nil)
                    if model.isFlat {
                        Text("Regular video: pick a frame, drag to move the crop, scroll to zoom. Lens ▸ Raw shows the whole frame.").font(.caption).foregroundStyle(.secondary)
                    }
                }

                InspectorSection(title: "FRAME") {
                    FormatPicker(model: model)
                    Text(model.frameFormat.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                .disabled(model.media == nil)

                InspectorSection(title: "REFRAME", collapsible: true) {
                    Group {
                    if model.isFlat {
                        ValueSlider(model: model, title: "Pan", value: $model.view.yaw, range: -50...50, unit: "%")
                        ValueSlider(model: model, title: "Tilt", value: $model.view.pitch, range: -50...50, unit: "%")
                        ValueSlider(model: model, title: "Crop height", value: $model.view.fov, range: model.fovRange, unit: "%")
                    } else {
                        ValueSlider(model: model, title: "Pan (Yaw)", value: $model.view.yaw, range: -180...180)
                        ValueSlider(model: model, title: "Tilt (Pitch)", value: $model.view.pitch, range: -90...90)
                        ValueSlider(model: model, title: "Roll", value: $model.view.roll, range: -180...180)
                        ValueSlider(model: model, title: "Field of View", value: $model.view.fov, range: model.view.projection.fovRange)
                    }
                    HStack {
                        Button("Reset View") { model.resetView() }
                        Spacer()
                        Text("Drag · scroll to zoom").font(.caption2).foregroundStyle(.secondary)
                    }
                    }
                    .disabled(model.media == nil || model.view.projection == .raw)
                }

                if !model.keyframes.isEmpty {
                InspectorSection(title: "KEYFRAMES · \(model.keyframes.count)", collapsible: true) {
                    ForEach(model.keyframes) { kf in
                        HStack(spacing: 8) {
                            Image(systemName: "diamond.fill").foregroundStyle(.yellow).font(.caption)
                            if let et = model.editTimes(ofSource: kf.time).first {
                                Button(formatTime(et) + String(format: ".%02d", Int((et.truncatingRemainder(dividingBy: 1)) * 100))) {
                                    model.goToKeyframe(kf, editTime: et)
                                }
                                .buttonStyle(.plain)
                                .font(.callout.monospacedDigit())
                            } else {
                                Text("cut").font(.callout).foregroundStyle(.secondary)
                            }
                            Text("\(Int(kf.view.yaw))° / \(Int(kf.view.pitch))° · \(Int(kf.view.fov))°")
                                .font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button { model.updateKeyframe(kf.id) } label: { Image(systemName: "arrow.triangle.2.circlepath") }
                                .buttonStyle(.plain).help("Update with current view")
                            Button { model.removeKeyframe(kf.id) } label: { Image(systemName: "trash") }
                                .buttonStyle(.plain).help("Delete keyframe")
                        }
                    }
                    Button("Clear All") { model.clearKeyframes() }.font(.caption)
                }
                }

                if !model.trackedEditRanges.isEmpty {
                InspectorSection(title: "DEEP TRACK · \(model.trackedEditRanges.count)", collapsible: true) {
                    let segs = model.trackedEditRanges
                        ForEach(Array(segs.enumerated()), id: \.offset) { _, seg in
                            HStack {
                                Image(systemName: "scope").foregroundStyle(.green).font(.caption)
                                Button("\(formatTime(seg.lowerBound)) → \(formatTime(seg.upperBound))") {
                                    model.seek(to: seg.lowerBound, precise: true)
                                }
                                .buttonStyle(.plain)
                                .font(.callout.monospacedDigit())
                                Spacer()
                            }
                        }
                        Button("Clear Track") { model.clearTrack() }.font(.caption)
                }
                }

                if model.sourceKind == .dualFisheye {
                    LensSection(model: model)
                }

                if let m = model.media {
                    InspectorSection(title: "INFO", collapsible: true) {
                        InfoRow(label: "Type", value: m.typeLabel)
                        InfoRow(label: "Resolution", value: m.resolutionText)
                        InfoRow(label: "Frame rate", value: String(format: "%.2f fps", m.fps))
                        InfoRow(label: "Codec", value: m.codec.uppercased())
                        InfoRow(label: "Duration", value: formatTime(m.duration.seconds))
                        if model.isEdited {
                            InfoRow(label: "Edited", value: "\(formatTime(model.duration)) · \(model.segments.count) clips")
                        }
                        InfoRow(label: "Size", value: ByteCountFormatter.string(fromByteCount: m.fileSize, countStyle: .file))
                        InfoRow(label: "Audio", value: m.audioTrack == nil ? "—" : "\(m.audioChannels) ch · \(Int(m.audioSampleRate)) Hz")
                    }
                }
            }
            .padding(16)
        }
        .frame(width: 290)
        .background(Color(white: 0.085))
    }
}

/// Open/closed state of a collapsible inspector section (@State's macro plugin isn't available with the CLT toolchain).
final class SectionState: ObservableObject {
    @Published var expanded = false
}

struct InspectorSection<Content: View>: View {
    let title: String
    /// Collapsible sections show a chevron header and start collapsed.
    let collapsible: Bool
    let content: Content
    @StateObject private var state = SectionState()
    private var expanded: Bool { state.expanded }

    init(title: String, collapsible: Bool = false, @ViewBuilder content: () -> Content) {
        self.title = title
        self.collapsible = collapsible
        self.content = content()
    }

    private var header: some View {
        Text(title).font(.caption.weight(.bold)).foregroundStyle(.secondary).tracking(1.2)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if collapsible {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { state.expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                        header
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(expanded ? "Collapse" : "Expand")
                if expanded { content }
            } else {
                header
                content
            }
        }
    }
}

struct ValueSlider: View {
    let model: PlayerModel
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    var unit: String = "°"

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(value.rounded()))\(unit)").font(.caption.monospacedDigit())
            }
            Slider(value: $value, in: range, onEditingChanged: { editing in
                model.isInteracting = editing
            })
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.caption)
    }
}

// MARK: - Export sheet

struct ExportSheet: View {
    @ObservedObject var model: PlayerModel
    @Environment(\.dismiss) private var dismiss
    private var preset: ExportPreset { model.exportPreset }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let clip = model.exportClip {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Export Clip").font(.title2.bold())
                    Text("Only this clip: \(formatTime(clip.start)) – \(formatTime(clip.end)) of the original (\(formatTime(clip.duration)))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("Export").font(.title2.bold())
            }
            ForEach(ExportPreset.available(for: model.sourceKind)) { p in
                Button { model.exportPreset = p } label: {
                    HStack(spacing: 12) {
                        Image(systemName: preset == p ? "largecircle.fill.circle" : "circle")
                            .foregroundStyle(preset == p ? goproBlue : .secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.title).font(.body.weight(.medium))
                            Text(p.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !preset.isEquirect && model.view.projection != .raw {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Frame").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                    FormatPicker(model: model)
                    if let m = model.media {
                        let size = preset.outputSize(for: m, format: model.frameFormat)
                        Text("\(model.frameFormat.subtitle) · \(size.0)×\(size.1)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Toggle(isOn: $model.exportIncludeAudio) {
                Label("Include audio track", systemImage: model.exportIncludeAudio ? "speaker.wave.2" : "speaker.slash")
            }
            .disabled(model.media?.audioTrack == nil)
            Group {
                if preset.isEquirect {
                    Text("Exports the stitched spherical video. To have YouTube/Facebook treat it as 360°, add spherical metadata (e.g. Google Spatial Media Metadata Injector).")
                } else if model.keyframes.isEmpty {
                    Text("No keyframes: the current view is used for the whole clip.")
                } else {
                    Text("The camera will follow your \(model.keyframes.count) keyframes.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") {
                    let chosen = preset
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { model.export(preset: chosen) }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 460)
    }
}


// MARK: - Deep Track subject selection

struct SubjectSelectionOverlay: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.opacity(0.3)
                if let r = model.selectionRect {
                    ZStack {
                        Rectangle().fill(Color.green.opacity(0.18))
                        Rectangle().stroke(Color.green, lineWidth: 2)
                    }
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                }
                VStack {
                    HStack(spacing: 12) {
                        Image(systemName: "scope").foregroundStyle(.green)
                        Text("Drag a box around the subject to track")
                        Button("Cancel") { model.cancelSubjectSelection() }
                            .keyboardShortcut(.cancelAction)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.black.opacity(0.75), in: Capsule())
                    .padding(.top, 14)
                    Spacer()
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 2)
                    .onChanged { g in
                        model.selectionRect = CGRect(x: min(g.startLocation.x, g.location.x),
                                                     y: min(g.startLocation.y, g.location.y),
                                                     width: abs(g.location.x - g.startLocation.x),
                                                     height: abs(g.location.y - g.startLocation.y))
                    }
                    .onEnded { _ in
                        if let r = model.selectionRect {
                            model.beginTracking(rect: r, in: geo.size)
                        }
                    }
            )
        }
    }
}


// MARK: - Frame format picker

struct FormatPicker: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        HStack(spacing: 6) {
            ForEach(FrameFormat.allCases) { f in
                let on = model.frameFormat == f
                Button { model.frameFormat = f } label: {
                    VStack(spacing: 4) {
                        RoundedRectangle(cornerRadius: 2)
                            .stroke(on ? goproBlue : Color.secondary, lineWidth: 1.5)
                            .aspectRatio(f.ratio, contentMode: .fit)
                            .frame(width: 22, height: 22)
                        Text(f.title).font(.caption2.monospacedDigit())
                    }
                    .frame(maxWidth: .infinity, minHeight: 46)
                    .background(RoundedRectangle(cornerRadius: 7).fill(on ? goproBlue.opacity(0.25) : Color.white.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(on ? goproBlue : Color.clear, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help(f.subtitle)
            }
        }
    }
}


// MARK: - Editing (clip strip + tools)

/// Edit tools in one row: standard bordered buttons with title + icon (same look as Cutter).
struct EditBar: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        // Titles + icons when the window is wide enough, icons only when it is not.
        ViewThatFits(in: .horizontal) {
            row(titles: true)
            row(titles: false)
        }
        .disabled(model.media == nil)
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    @ViewBuilder
    private func row(titles: Bool) -> some View {
        let bar = HStack(spacing: 10) {
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill").frame(width: 18)
            }
            .help("Play / Pause (Space)")
            Text("\(formatTimecode(model.currentTime)) / \(formatTimecode(model.duration))")
                .monospacedDigit().foregroundStyle(.secondary)
                .lineLimit(1).fixedSize()
            Divider().frame(height: 18)
            Button { model.splitAtPlayhead() } label: { Label("Split", systemImage: "scissors") }
                .help("Split at playhead (⌘B)")
            Button { model.cutSelectedSegment() } label: { Label("Cut", systemImage: "scissors.badge.ellipsis") }
                .help("Cut clip (⌘X)")
                .disabled(model.selectedSegmentID == nil)
            Button { model.copySelectedSegment() } label: { Label("Copy", systemImage: "doc.on.doc") }
                .help("Copy clip (⌘C)")
                .disabled(model.selectedSegmentID == nil)
            Button { model.pasteSegment() } label: { Label("Paste", systemImage: "doc.on.clipboard") }
                .help(model.clipboard.map { "Paste \(formatTime($0.duration))\($0.url.map { " from " + $0.lastPathComponent } ?? "") at playhead (⌘V)" }
                      ?? "Paste at playhead (⌘V)")
                .disabled(model.clipboard == nil)
            Button { model.deleteSelectedSegment() } label: { Label("Delete", systemImage: "trash") }
                .help("Delete clip (⌫)")
                .disabled(model.selectedSegmentID == nil)
            Button { model.moveSelectedSegment(by: -1) } label: { Image(systemName: "arrow.left.to.line") }
                .help("Move clip left (⌘⌥←)")
                .disabled(model.selectedSegmentID == nil)
            Button { model.moveSelectedSegment(by: 1) } label: { Image(systemName: "arrow.right.to.line") }
                .help("Move clip right (⌘⌥→)")
                .disabled(model.selectedSegmentID == nil)
            Divider().frame(height: 18)
            Button { model.undoEdit() } label: { Image(systemName: "arrow.uturn.backward") }
                .help("Undo (⌘Z)")
                .disabled(!model.canUndo)
            Button { model.redoEdit() } label: { Image(systemName: "arrow.uturn.forward") }
                .help("Redo (⇧⌘Z)")
                .disabled(!model.canRedo)
            Spacer()
            Image(systemName: "minus.magnifyingglass").foregroundStyle(.secondary)
            Slider(value: $model.timelineZoom, in: 1...12).frame(width: titles ? 120 : 80)
                .help("Zoom the clip strip")
            Image(systemName: "plus.magnifyingglass").foregroundStyle(.secondary)
        }
        if titles { bar.labelStyle(.titleAndIcon) } else { bar.labelStyle(.iconOnly) }
    }
}

/// The clip strip, widened by the zoom slider and scrollable; follows the playhead.
struct ZoomableClipStrip: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width * CGFloat(model.timelineZoom)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: model.timelineZoom > 1.01) {
                    ZStack(alignment: .topLeading) {
                        ClipStrip(model: model).frame(width: width, height: 24)
                        // Invisible anchor at the playhead, used to keep it in view.
                        let x = width * CGFloat(min(1, model.currentTime / max(model.duration, 0.001)))
                        Color.clear.frame(width: 1, height: 1).offset(x: x).id("playhead")
                    }
                }
                .onChange(of: model.currentTime) { _, _ in
                    guard model.timelineZoom > 1.01, model.dragSegmentID == nil else { return }
                    proxy.scrollTo("playhead", anchor: .center)
                }
                .onChange(of: model.timelineZoom) { _, _ in proxy.scrollTo("playhead", anchor: .center) }
            }
        }
        .frame(height: 24 + (model.timelineZoom > 1.01 ? 10 : 0))
        .disabled(model.media == nil)
    }
}

struct ClipStrip: View {
    @ObservedObject var model: PlayerModel

    private func colour(_ seg: EditSegment) -> Color {
        if let u = seg.url {
            // clips from other files: warm colours, one per file
            let h = Double(abs(u.lastPathComponent.hashValue % 1000)) / 1000.0
            return Color(hue: 0.04 + 0.08 * h, saturation: 0.7, brightness: 0.62)
        }
        let total = max(model.media?.duration.seconds ?? 1, 0.001)
        let f = seg.start / total
        return Color(hue: 0.52 + 0.14 * f, saturation: 0.55, brightness: 0.55)
    }

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let total = max(model.duration, 0.001)
            let starts = EditList.starts(model.segments)
            let playX = w * min(1, model.currentTime / total)
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 4).fill(Color.white.opacity(0.05))
                ForEach(Array(model.segments.enumerated()), id: \.element.id) { i, seg in
                    let x = w * starts[i] / total
                    let sw = max(3, w * seg.duration / total - 2)
                    let selected = model.selectedSegmentID == seg.id
                    let dragging = model.dragSegmentID == seg.id
                    RoundedRectangle(cornerRadius: 4)
                        .fill(colour(seg).opacity(dragging ? 0.75 : 1))
                        .overlay(
                            Text(formatTime(seg.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.9))
                                .lineLimit(1)
                                .opacity(sw > 44 ? 1 : 0)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 4)
                                .stroke(selected ? Color.white : Color.black.opacity(0.4), lineWidth: selected ? 2 : 1)
                        )
                        .frame(width: sw, height: geo.size.height)
                        .offset(x: x + (dragging ? model.dragOffset : 0), y: 0)
                        .zIndex(dragging ? 1 : 0)
                        .shadow(radius: dragging ? 6 : 0)
                        .onTapGesture { model.selectSegment(seg.id) }
                        .gesture(
                            DragGesture(minimumDistance: 5)
                                .onChanged { g in
                                    model.dragSegmentID = seg.id
                                    model.dragOffset = g.translation.width
                                }
                                .onEnded { g in
                                    let centre = (x + sw / 2 + g.translation.width) / w * total
                                    model.dragSegmentID = nil
                                    model.dragOffset = 0
                                    model.moveSegment(seg.id, toCentre: centre)
                                }
                        )
                        .help("Click to select · drag to move · right-click for options")
                        .contextMenu {
                            Text("From \(seg.url?.lastPathComponent ?? model.media?.url.lastPathComponent ?? "") · \(formatTime(seg.start))–\(formatTime(seg.end))")
                            Divider()
                            Button { model.selectedSegmentID = seg.id; model.showExport(clip: seg.id) } label: {
                                Label("Export This Clip…", systemImage: "square.and.arrow.up")
                            }
                            Divider()
                            Button { model.selectedSegmentID = seg.id; model.copySelectedSegment() } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                            Button { model.selectedSegmentID = seg.id; model.cutSelectedSegment() } label: {
                                Label("Cut", systemImage: "scissors")
                            }
                            .disabled(model.segments.count < 2)
                            Button { model.pasteSegment() } label: {
                                Label("Paste at Playhead", systemImage: "doc.on.clipboard")
                            }
                            .disabled(model.clipboard == nil)
                            Divider()
                            Button(role: .destructive) { model.selectedSegmentID = seg.id; model.deleteSelectedSegment() } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .disabled(model.segments.count < 2)
                        }
                }
                Rectangle()
                    .fill(Color.white)
                    .frame(width: 2, height: geo.size.height + 6)
                    .offset(x: playX - 1, y: -3)
                    .allowsHitTesting(false)
            }
        }
        .frame(height: 24)
    }
}


// MARK: - Insta360 lens / stitching controls

struct LensSection: View {
    @ObservedObject var model: PlayerModel

    private func bind(_ kp: WritableKeyPath<FisheyeCalibration, Float>) -> Binding<Float> {
        Binding(get: { model.fisheye?[keyPath: kp] ?? 0 },
                set: { model.fisheye?[keyPath: kp] = $0 })
    }

    var body: some View {
        InspectorSection(title: model.media?.isDJI == true ? "LENSES (OSMO 360)" : "LENSES (INSTA360)", collapsible: true) {
            ValueSlider(model: model, title: "Lens field of view", value: bind(\.fov), range: 180...240)
            Toggle("Swap front / back lens", isOn: Binding(
                get: { model.fisheye?.swapped ?? false },
                set: { model.fisheye?.swapped = $0 }))
            DisclosureGroup("Fine-tune stitching") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Lens A").font(.caption.weight(.semibold))
                    ValueSlider(model: model, title: "Rotate", value: bind(\.roll0), range: -180...180)
                    ValueSlider(model: model, title: "Yaw", value: bind(\.yaw0), range: -10...10)
                    ValueSlider(model: model, title: "Pitch", value: bind(\.pitch0), range: -10...10)
                    Text("Lens B").font(.caption.weight(.semibold)).padding(.top, 4)
                    ValueSlider(model: model, title: "Rotate", value: bind(\.roll1), range: -180...180)
                    ValueSlider(model: model, title: "Yaw", value: bind(\.yaw1), range: -10...10)
                    ValueSlider(model: model, title: "Pitch", value: bind(\.pitch1), range: -10...10)
                }
                .padding(.top, 4)
            }
            .font(.caption)
            HStack {
                Button("Reset Lenses") { model.resetFisheye() }
                Spacer()
                Text(model.fisheye?.fromFile == true ? "Calibration: from file" : "Calibration: default")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}


/// Tile button used in the MAIN section (projections and actions share one style).
struct MainTile: View {
    let symbol: String
    let title: String
    let on: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 18))
                Text(title).font(.caption).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .background(RoundedRectangle(cornerRadius: 8).fill(on ? goproBlue.opacity(0.3) : Color.white.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(on ? goproBlue : Color.clear, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
