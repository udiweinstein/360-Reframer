# 360 Reframer

Reframe 360° video on your Mac. Open GoPro MAX, Insta360 and DJI Osmo 360 files directly, then select a subject and let the camera follow it. Cut, edit and export for YouTube, Reels or TikTok. No conversion and no subscription.

It works with regular videos too: turn a landscape clip into a vertical one and the crop follows your subject, so it never gets cut off.

![360 Reframer following a wakeboarder in an Insta360 clip](docs/screenshot.png)

**[Download the latest version](https://github.com/udiweinstein/360-Reframer/releases/latest)**: open the DMG and drag **360 Reframer** to Applications. The app is signed and notarized by Apple.

Requires a Mac with Apple Silicon (M1 or later) and macOS 14 Sonoma or later.

GoPro, Insta360 and DJI are trademarks of their respective owners. 360 Reframer is an independent app and is not affiliated with them.

## Supported files

| Camera / source | Files | Notes |
|---|---|---|
| GoPro MAX | `.360` | Both HEVC streams (EAC cubemap) are stitched live on the GPU, blending the overlap at the seam |
| Insta360 X5, X4, X3 | `.insv` (X3: `_00_` / `_10_` pairs) | Dual fisheye stitched live; lens calibration is read from the file when present |
| DJI Osmo 360 | `.osv`, `.lrf` proxies | Dual fisheye stitched live, 195° per lens. *New and not yet tested on many real clips.* |
| Stitched 360° video | 2:1 equirectangular `.mp4` / `.mov` | |
| Regular video | `.mp4`, `.mov`, `.m4v` | Reframed as a moving crop. Phone videos recorded upright are shown upright. |

## Features

- **Reframe**: a virtual camera you aim by dragging the picture; scroll or pinch to zoom. The Lens menu (⌘1–⌘4) also offers Tiny Planet, 360° Flat (equirectangular) and Raw (the frame as stored in the file).
- **Track Subject (Deep Track)**: pause where the subject is visible, click **Track Subject** (⌘T) and draw a box around it. Apple's Vision framework follows it through the video and the camera follows along, both in playback and in export. Tracked sections are marked green on the timeline.
  - If the subject is briefly hidden, or the tracker starts sticking to the background, Deep Track notices from the subject's appearance and searches for it again for up to 3 seconds.
  - If the subject can't be found, tracking stops with a message giving the time it was lost, and the playhead moves there so you can select it again.
- **Keyframes**: set a view and press **K**; the camera glides between keyframes with ease-in and ease-out. Yellow diamonds on the timeline can be clicked.
- **Frame formats**: 16:9 landscape, 9:16 vertical (Reels / TikTok / Shorts), 1:1 square, 4:5 and 4:3. The viewer shows exactly the frame that will be exported.
- **Editing**: the edit bar above the timeline has Split (⌘B), Cut (⌘X), Copy (⌘C), Paste (⌘V), Delete (⌫), move clip left or right (⌥⌘← / ⌥⌘→), and Undo / Redo (⌘Z / ⇧⌘Z). You can also drag clips to reorder them, and zoom the clip strip with the slider.
  - Right-click a clip to export just that clip.
  - Clips can be copied between files of the same format; pasted clips are shown in orange and keep their keyframes and tracking.
  - Editing is non-destructive and saved per file. Keyframes and tracking stay attached to the content.
- **Regular videos**: reframing is a crop window that moves over the frame. Pick a format, drag to move the crop and scroll to zoom. Keyframes and Track Subject work the same as in 360, and the crop always stays inside the frame. Lens ▸ Raw shows and exports the whole frame.
- **Reset**: the **Reset** tile (or Edit ▸ Reset / Revert to Original…) offers two choices:
  - **Reset Everything** returns the file to its original state, removing cuts, keyframes, tracking, lens adjustments and the frame format. This cannot be undone.
  - **Revert Edits Only** restores the full clip but keeps keyframes and tracking. It can be undone with ⌘Z.

  Your original files on disk are never changed.
- **Export** (⌘E):
  - Reframed video in HD (H.264) or 4K (HEVC), in the chosen frame format, following keyframes and tracking.
  - 360° equirectangular video in 4K or 5.6K (HEVC).
  - With or without the audio track.
- **Frame Grab** (⇧⌘S): full-resolution PNG of the current frame.
- **Playback**: Space to play or pause, Home / End, ← / → for one frame, ⇧← / ⇧→ for 5 seconds, speeds from 0.25× to 4×, loop and volume.
- **Lenses** (Insta360 / Osmo 360): adjust the lens field of view, rotation and front/back swap if you see a seam.
- **Feedback and updates**: Help ▸ Send Feedback… opens an e-mail with the app and macOS versions filled in. 360 Reframer ▸ Check for Updates… compares your version with the latest release on GitHub. It can also check automatically at launch, at most once a day, sending one request to `api.github.com` with no user data.

## Known limitations

- 360° exports don't include spherical metadata. To have YouTube treat them as 360°, run them through Google's Spatial Media Metadata Injector.
- There is no stabilization or automatic horizon leveling yet. Use Roll and keyframes for now.
- DJI Osmo 360: the factory lens calibration isn't read from the file yet. D-Log M footage looks flat because no LUT is applied.

## Building from source

Requirements: macOS 14 or later, and Xcode or the Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/udiweinstein/360-Reframer.git
cd 360-Reframer
./build.sh
open "build/360 Reframer.app"
```

To install, copy `build/360 Reframer.app` to `/Applications`. To work in Xcode, run `open Package.swift` and press Run.

`./build.sh` makes a local build with ad-hoc signing, which runs on your own Mac.

### Release build (signed and notarized)

```bash
./build.sh --release
```

This command:

1. Signs the app with the Developer ID certificate in your keychain, using the hardened runtime.
2. Notarizes the app with Apple and staples the ticket.
3. Packages `build/360-Reframer-<version>.dmg`, then notarizes and staples the DMG too.
4. Checks both with Gatekeeper.

The resulting DMG opens on any Mac without security warnings.

Requirements:

- A "Developer ID Application" certificate in the keychain.
- A notarytool keychain profile named `notary`. Create it once with `xcrun notarytool store-credentials "notary" --team-id <TEAM_ID>`.

You can override both with the `SIGN_IDENTITY` and `NOTARY_PROFILE` environment variables. The first submission to Apple can take up to an hour; later ones usually take a few minutes.

The address used by Send Feedback comes from the `FeedbackEmail` key in `Resources/Info.plist`. Without it, the command opens GitHub Issues.

## Code layout

| File | Purpose |
|---|---|
| `MediaLoader.swift` | Loading files, detecting the camera format, building compositions for multi-stream sources |
| `Insta360.swift` | Dual-fisheye lens model and Insta360 calibration parsing |
| `Shaders.swift` | Metal: EAC and dual-fisheye mapping, seam blending, Reframe / Tiny Planet / Equirect, regular-video crop and rotation |
| `Renderer.swift` | MTKView, drag and zoom, offscreen rendering for export, Frame Grab and tracking |
| `Tracking.swift` | Deep Track: Vision tracking, identity checks, re-acquiring lost subjects |
| `Editing.swift` | Non-destructive edit list and the composition that plays it |
| `PlayerModel.swift` | Player state, library, keyframes, edits, tracking, export |
| `Exporter.swift` | AVAssetReader → Metal → AVAssetWriter, with AAC audio |
| `Updates.swift` | Send Feedback and the GitHub release check |
| `Views.swift` / `App.swift` | SwiftUI interface and menus |
