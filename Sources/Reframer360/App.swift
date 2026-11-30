import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)

        // Backspace (⌫) or forward Delete (⌦) removes the selected clip, wherever the focus is.
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let model = PlayerModel.shared
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            guard mods.isEmpty, event.keyCode == 51 || event.keyCode == 117,
                  model.selectedSegmentID != nil,
                  !(NSApp.keyWindow?.firstResponder is NSText) else { return event }
            model.deleteSelectedSegment()
            return nil
        }

        // Quietly look for a newer release (at most once a day, can be turned off in the app menu).
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { UpdateChecker.shared.checkOnLaunch() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        PlayerModel.shared.open(urls: urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@main
struct Reframer360App: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = PlayerModel.shared
    @StateObject private var updates = UpdateChecker.shared

    var body: some Scene {
        WindowGroup("360 Reframer") {
            ContentView(model: model)
                .frame(minWidth: 1100, minHeight: 680)
        }
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updates.checkNow() }
                    .disabled(updates.isChecking)
                Toggle("Check for Updates Automatically", isOn: $updates.automatic)
            }
            CommandGroup(replacing: .help) {
                Button("Send Feedback…") { AppInfo.sendFeedback() }
                Button("360 Reframer on GitHub") { NSWorkspace.shared.open(AppInfo.releasesPage) }
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { model.showOpenPanel() }
                    .keyboardShortcut("o")
            }
            CommandGroup(after: .saveItem) {
                Button("Save Frame…") { model.saveSnapshot() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.media == nil)
                Button("Export Video…") { model.showExport() }
                    .keyboardShortcut("e")
                    .disabled(model.media == nil)
            }
            CommandGroup(replacing: .undoRedo) {
                Button("Undo Edit") { model.undoEdit() }
                    .keyboardShortcut("z")
                    .disabled(!model.canUndo)
                Button("Redo Edit") { model.redoEdit() }
                    .keyboardShortcut("z", modifiers: [.command, .shift])
                    .disabled(!model.canRedo)
            }
            CommandGroup(replacing: .pasteboard) {
                Button("Cut Clip") { model.cutSelectedSegment() }
                    .keyboardShortcut("x")
                Button("Copy Clip") { model.copySelectedSegment() }
                    .keyboardShortcut("c")
                Button("Paste Clip") { model.pasteSegment() }
                    .keyboardShortcut("v")
                Button("Delete Clip") { model.deleteSelectedSegment() }
                    .keyboardShortcut(.delete, modifiers: [])
                Divider()
                Button("Split at Playhead") { model.splitAtPlayhead() }
                    .keyboardShortcut("b")
                Button("Move Clip Left") { model.moveSelectedSegment(by: -1) }
                    .keyboardShortcut(.leftArrow, modifiers: [.command, .option])
                Button("Move Clip Right") { model.moveSelectedSegment(by: 1) }
                    .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
                Divider()
                Button("Export Selected Clip…") { model.exportSelectedClip() }
                    .keyboardShortcut("e", modifiers: [.command, .option])
                    .disabled(model.selectedSegmentID == nil)
                Divider()
                Button("Reset / Revert to Original…") { model.requestReset() }
                    .disabled(model.media == nil)
            }
            CommandMenu("Playback") {
                Button(model.isPlaying ? "Pause" : "Play") { model.togglePlay() }
                    .keyboardShortcut(.space, modifiers: [])
                Button("Next Frame") { model.stepFrame(1) }
                    .keyboardShortcut(.rightArrow, modifiers: [])
                Button("Previous Frame") { model.stepFrame(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: [])
                Button("Go to Start") { model.goToStart() }
                    .keyboardShortcut(.home, modifiers: [])
                Button("Go to End") { model.goToEnd() }
                    .keyboardShortcut(.end, modifiers: [])
                Button("Forward 5 s") { model.skip(5) }
                    .keyboardShortcut(.rightArrow, modifiers: [.shift])
                Button("Back 5 s") { model.skip(-5) }
                    .keyboardShortcut(.leftArrow, modifiers: [.shift])
                Divider()
                Button("Add Keyframe") { model.addKeyframe() }
                    .keyboardShortcut("k", modifiers: [])
                Button("Deep Track – Select Subject") { model.startSubjectSelection() }
                    .keyboardShortcut("t", modifiers: [.command])
                Toggle("Loop", isOn: $model.loop)
                    .keyboardShortcut("l", modifiers: [.command])
            }
            CommandMenu("Lens") {
                ForEach(Projection.allCases) { p in
                    Button(p.title) { model.setProjection(p) }
                        .keyboardShortcut(KeyEquivalent(Character("\(p.rawValue + 1)")), modifiers: [.command])
                }
                Divider()
                Button("Reset View") { model.resetView() }
                    .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}
