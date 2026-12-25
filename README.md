<img src="docs/images/icon.png" width="128" alt="Midframe icon: a glowing frame between two pale ones">

# Midframe

Low-latency frame generation for console gameplay on a Mac. Midframe shows your capture card full screen and turns
30 fps games into smooth **60 fps** with Apple's own real-time frame interpolation (VideoToolbox). Real frames are
shown at the card's full resolution, so a 1440p card gives **native 1440p**. Generated frames are made at 1080p and
upscaled with MetalFX.

> Status: early. Tested on an M4 Mac with the built-in test pattern, and with a PS5 through a Kreo Lynx (MS2130)
> card at 1080p60.

![A real frame, the frame Midframe generated, and the next real frame](docs/images/frame-generation.png)

*Real output from Midframe's pipeline on the built-in test pattern. In the generated frame the ball and the bar sit
halfway, and the frame counter is a blend of 87 and 88: the in-between picture is interpolated, not copied.*

## Download and install

You need an Apple silicon Mac with macOS 26 or later, and a USB capture card (see [Capture cards](#capture-cards)).

1. Download `Midframe-<version>.dmg` from the
   [latest release](https://github.com/iamdipanshusingh/Midframe/releases/latest) and open it. There's also a `.zip`
   with the same app if you prefer.
2. Drag **Midframe** onto the **Applications** shortcut.
3. Open it from Applications. Midframe isn't notarized by Apple yet, so the first time macOS says it couldn't verify
   the app. Click **Done**, open **System Settings → Privacy & Security**, scroll down, click **Open Anyway** next to
   Midframe and confirm. You only do this once.
4. Allow camera and microphone access when asked. That is how macOS treats capture cards.
5. Pick your card in the top bar and press **Start** (⌘↩). Double-click for full screen.

Prefer Terminal? After step 2, run `xattr -dr com.apple.quarantine /Applications/Midframe.app` and open it normally.
To check the download, compare `shasum -a 256 Midframe-<version>.dmg` (or `.zip`) with its `.sha256` file in the
release.

## What it does

- **Frame generation, only when it helps.** Midframe watches the 60 Hz signal from the card and learns the game's
  rhythm: a 30 fps game shows each frame twice. For those games it creates the missing in-between frame with
  `VTLowLatencyFrameInterpolation`. When the game already runs near 60 fps it stands by and adds no delay. The rate
  must hold for a second before generation starts (half a second before it stops), so menus don't toggle it. Once
  running, it keeps the 30 fps rhythm through calm and still scenes, so it doesn't stop and start again.
- **As little delay as possible.** Each real frame is held back only as long as needed to place the generated frame
  evenly before it. That is half a game frame, plus how long generation is currently taking, plus the display's own
  lead time. The delay rises at once when generation gets slower and falls back very slowly, because every change
  shows as a tiny hitch.
- **Even pacing.** Frames are drawn from a display link on a dedicated high-priority thread. Each one is handed to
  Metal with the exact refresh it belongs on, about 10 ms ahead of time.
- **Sharp picture.** Real frames keep the capture resolution. Generated frames (at most 1920×1080, Apple's limit) and
  smaller sources are upscaled to your screen with MetalFX's spatial upscaler.
- **Clean subtitles and HUD.** Interpolation drags still text along with the moving scene behind it, which looks like
  double subtitles. Midframe finds still text and restores it in every generated frame.
- **Two quality levels.** *Sharp* generates at 1080p. *Fast* generates at 720p for about 10 ms less delay.
- **Sound** from the card plays straight away.
- **Live stats** (⌘I): input/game/output fps, generation time, added delay, arrival-to-screen latency, pacing jitter,
  and the upscaler in use.
- **Game Mode.** The app is marked as a game, so macOS gives it top priority when it is full screen.

## Measured

On a Mac mini M4 running macOS 27.2.1, with a BenQ EX271Q at 180 Hz. The source is the built-in test pattern: 1080p, a
30 fps game in a 60 Hz signal. The app is in a window, and latency runs from the frame reaching the Mac to it being
on screen. The capture card's own delay comes on top.

| Mode                              | Generation (p50 / p95) | Arrival → on screen | Evenly paced |
|-----------------------------------|------------------------|---------------------|--------------|
| Frame generation off (passthrough)| –                      | 15 ms               | 100%         |
| Fast (generated at 720p)          | 4.5 / 5 ms             | 42 ms               | 99%          |
| Sharp (generated at 1080p)        | 13 / 15 ms             | 53 ms               | 84–99%       |

"Evenly paced" means shown exactly 16.7 ms after the previous frame. The 99% figures are from a small 640×360
window. In a full-size window, 84–95% of Sharp frames were evenly paced (see Known limitations).

With a real game (PS5 at 30 fps through a Kreo Lynx, raw 1080p60, Sharp, full screen), six minutes of play ran at a
steady 60 fps with no missed frames: 98.9% evenly paced, generation 12 / 13 ms, 48 ms from arrival to screen.

For comparison, Smooth60's README says its frame generation adds "typically ~80–120 ms".

Apple's limits as measured on this M4:
- Low-latency interpolation accepts at most 1920×1080 (2,073,600 pixels) and refuses 2560×1440.
- MetalFX upscales 1080p to 1440p in under 1 ms.

That is why generated frames are made at 1080p and upscaled, while real frames stay native.

## Capture cards

- **To start: a USB 3.0 card with the MS2130 chip**, about ₹1,000 (e.g. Kreo Lynx). These capture 1080p60. On a 1440p
  monitor, 1080p upscaled with MetalFX looks like a sharp 1080p picture, which is fine for most games.
- **For native 1440p: a card that captures 1440p60 over USB without a driver** (UVC), e.g. Elgato 4K S. Real frames
  are then shown at full 1440p.
- **Avoid USB 2.0 sticks (MS2109 chip).** They send compressed MJPEG video, which is blurrier and slower.
- Many USB 3.0 cards offer both raw and MJPEG 1080p60, and macOS lists the MJPEG one as ordinary `420v` video. Midframe
  checks what the card really sends and prefers raw. The stats show `yuvs` or `2vuy` for raw, `dmb1` for MJPEG.

PS5 settings:
- Video output: 1080p, or 1440p with a 1440p card.
- HDR: off.
- If the picture is black: Settings → System → HDMI → Enable HDCP, off.

## Controls

| Shortcut | Action                      |
|----------|-----------------------------|
| ⌘↩       | Start / stop                |
| ⌘G       | Frame generation on / off   |
| ⌘1 / ⌘2  | Sharp / Fast                |
| ⌘U       | MetalFX upscaling on / off  |
| ⌘I       | Stats                       |
| ⌃⌘F      | Full screen (or double-click) |

There is also a built-in **Test pattern** source for trying it without a card.

## Build from source

Needs macOS 26 or later, an Apple silicon Mac and Xcode 26 (Swift 6).

```bash
scripts/build-app.sh --install
```

This builds `build/Midframe.app` and copies it to `/Applications` (or `~/Applications`).

### Making a release

```bash
scripts/release.sh
```

This builds `build/release/Midframe-<version>.dmg` (with an Applications shortcut) and `.zip`, each with a `.sha256`
(the version comes from `Resources/Info.plist`).
It is ad-hoc signed, so people allow it once in Privacy & Security. With an Apple Developer account, set
`MIDFRAME_SIGN_IDENTITY` to your Developer ID Application certificate and `MIDFRAME_NOTARY_PROFILE` to a
`notarytool` keychain profile. The script then signs with the hardened runtime and the camera and microphone
entitlements, notarizes and staples before packaging (and signs the DMG), so the app opens without warnings.

### Self-test

This runs the test pattern through the real pipeline with a simulated display, then prints a JSON report. The exit
code is 0 when cadence, frame rate, pacing and latency all pass.

```bash
swift run -c release Midframe --self-test --quality sharp --noise 2 --out selftest-output
```

`--out` also saves a real, generated and real frame as 1440p PNGs. `--record N` also saves N seconds of what reached
the screen as `preview.html` with its frames, a player with frame generation switchable on and off and a slow-motion
mode. Serve the folder (for example with `python3 -m http.server`) to view it. Other options: `--quality fast`, `--game-fps 60`
(frame generation must stand by), `--noise N` (simulated card noise) and `--seconds N`.

### Launch options

`--autostart`, `--source test-pattern|<device name>`, `--quality sharp|fast`, `--fullscreen`,
`--stats-log <file.jsonl>`, `--quit-after <seconds>`, `--game-fps`, `--noise`, `--float`, `--window-size WxH`,
`--frame-trace <file.csv>`.

`--float` opens a small window that stays above everything, which is handy for measuring. `--frame-trace` logs, for
every frame, when it was drawn, when the GPU finished it and when it reached the screen, plus when each generation ran.

### Tests

```bash
swift test
```

These cover cadence detection (clean, noisy and very noisy cards, 30/40/60 fps games, static screens), the delay
budget, the frame-generation policy, sizing and capture-format choice.

## How it is built

| Part | Role |
|------|------|
| `Sources/MidframeCore` | Pure logic with unit tests: cadence detection, rate estimation, policy, delay budget, sizing, format ranking |
| `CaptureSource` | AVFoundation capture. Picks the best format (≥59 fps, uncompressed, up to screen height); audio preview output |
| `Pipeline` | Classifies each frame as new or repeated, plans when real and generated frames are shown, drives generation |
| `FrameGenerator` | `VTFrameProcessor` session and buffer pools; scales to the processing size |
| `FrameQueue` / `VideoView` | Hand-off to the display thread; display link and timed Metal presents |
| `Resources/AppIcon.icon` | The app icon as an Icon Composer file; `scripts/build-app.sh` compiles it |
| `Renderer` | YCbCr→RGB (BT.709/601, video/full range), MetalFX upscale, aspect fit |
| `SelfTest` / `TestPatternSource` | Synthetic 30-in-60 source and the automated end-to-end check |

## Known limitations

- Generated frames are at most 1080p, so every other frame is upscaled.
- Sound is not delayed to match. In Sharp mode it plays about 35–40 ms ahead of the picture.
- In a window, the macOS compositor sometimes shows a frame one refresh (5.6 ms at 180 Hz) after the one requested.
  Midframe's own work is not the cause: the frame trace shows every frame finished about 10 ms before its refresh. The
  late frames come in short bursts and are more frequent while generation is running and in bigger windows (5–16% of
  frames). If all frames are late together, pacing stays even and only latency grows; if just some are, it shows as
  11/22 ms steps. Full screen can be affected too, though in the PS5 session above it was about 1% of frames.
- No HDR (8-bit video only).
- As with any interpolation, generated frames can show artefacts around fast edges. The scene right behind subtitles
  and HUD is slightly blended in them, which is what keeps the text clean.

## Credits

Inspired by [Smooth60](https://github.com/tanmayghorai/Smooth60) by Tanmay Subrata Ghorai, itself inspired by
[Veyra](https://github.com/Likely7/Veyra-NRVideo). Midframe is written from scratch with its own design and shares no
code with either.

## License

[MIT](LICENSE)
