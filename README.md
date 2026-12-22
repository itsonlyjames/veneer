<p align="center"><img src="docs/icon.png" width="128" alt="Veneer icon"></p>

<h1 align="center">Veneer</h1>

<p align="center">A small macOS menu bar app that puts a coat over your wallpaper.<br>
CRT, halftone, risograph, rain on glass, Game Boy and 33 more, on stills or video.</p>

<p align="center"><a href="../../releases/latest"><b>Download for macOS</b></a> · macOS 14 Sonoma or later · Apple Silicon and Intel</p>

![Eight coats over the same wallpaper](docs/coats.jpg)

<p align="center"><a href="docs/coats-all.jpg">See all 38 coats</a></p>

Pick an image or video, pick a coat, and Veneer renders it on the GPU. The app is about 2 MB, asks for no permissions and makes no network connections. There's no updater, account or licence check.

This is 0.1, an early release. Expect rough edges; issues and pull requests are welcome.

## Features

- 38 coats in four groups: Film & Photo, Print & Art, Retro and Fun. Halftone, Duotone, ASCII and 1-Bit Mac have extra styles, and any coat can be recoloured or tinted.
- Eight live coats (Rain on Glass, Snowfall, Light Leak, Breathing Glow, Old Film, VHS, Glitch and TV Static) animate, so a still photo becomes a moving wallpaper.
- Video wallpapers with hardware decoding, with or without a coat.
- One wallpaper on every Space, or a different source, coat and intensity on each.
- Global hotkeys that don't need Accessibility access: `⌃⌥⌘O` turns Veneer on and off, `⌃⌥⌘←` and `⌃⌥⌘→` step through coats.
- In Finder, use Open With → Veneer on any image or video to make it the source.

## Install

1. Download `Veneer-0.1.dmg` from [Releases](../../releases/latest).
2. Open it and drag Veneer to Applications.
3. Open Veneer from Applications. It has no Dock icon; look for it in the menu bar.

Veneer is signed with a Developer ID and notarized by Apple, so it opens like any other app, with no Gatekeeper workaround.

## Using it

Click the menu bar icon to open the panel. From there you can:

- turn Veneer on or off;
- pick the source: your current macOS wallpaper, or any image or video;
- browse coats by clicking them or with ← and →;
- set the intensity and, where a coat has them, its style;
- recolour or tint the coat under **Colour**;
- choose **All Spaces** or **This Space only**.

Changes show up straight away and are kept; there's no Save button. Press Esc or click elsewhere to close the panel.

Right-click (or Control-click) the icon, or click **⋯** in the panel, for the full menu. It has the same controls plus:

- **Live Frame Rate**: 10, 15, 24, 30 or 60 fps for live coats and video (30 by default);
- **Battery Saver**, on by default: live wallpapers drop to 15 fps on battery and pause in Low Power Mode;
- **Launch at Login**;
- **Clear Wallpaper Cache…**, which opens the folder where macOS keeps its wallpaper copies (see [Disk space](#disk-space));
- **Reset *coat* Colour** and **Reset Veneer…**, which clears every coat's colour and style, resets intensity and per-Space settings, and goes back to Original (no coat). Your chosen source is kept.

**Quit Veneer** leaves the current coat in place as a still wallpaper. **Turn Off** (or `⌃⌥⌘O`) puts back your original wallpaper with its original scaling. macOS only lets an app change the wallpaper on the Spaces currently on screen, so other Spaces get theirs back the next time you visit them.

## Running cost

Veneer only keeps a window running when something on screen moves:

| What's on screen | What Veneer does | Approx. cost |
|---|---|---|
| A still with a static coat (or no coat) | Renders once on the GPU, saves a PNG and sets it as the macOS wallpaper. No window stays open. | 0% CPU, ~18 MB memory |
| A still with a live coat | Draws into a click-through window above the system wallpaper and below your desktop icons | ~2.5% CPU at 30 fps |
| Video, no coat | Plays through `AVPlayerLayer` with hardware decoding; no shader runs | ~7.5% CPU (4K HEVC) |
| Video with a coat | Runs the shader only when a new video frame arrives | ~13.5% CPU (4K HEVC) |

These figures come from one run of `measure.sh` on an Apple Silicon Mac. Yours will vary with screen resolution, coat and source.

Live wallpapers pause when the desktop is fully covered, while the displays sleep, and while the session is inactive (screen locked or another user logged in). Each one also has a matching still set as the real wallpaper, so Mission Control, the login screen and quitting Veneer all show the coat.

## Disk space

Veneer deletes its own old stills. macOS also keeps an uncompressed copy of every wallpaper it's given, about 25 MB each on a 3600 × 2338 display, and can hold on to them long after they're used. Trying lots of coats can add up to several gigabytes.

To free the space, choose **Clear Wallpaper Cache…** from the menu, click **Show in Finder**, and move the images in that folder to the Trash. Leave `cacheVersion.db` where it is. Veneer can't empty the folder itself because macOS protects it from other apps.

## Uninstall

1. Press `⌃⌥⌘O` to turn Veneer off and get your original wallpaper back. If **Launch at Login** is on, turn it off. Then choose **Quit Veneer** from the menu.
2. Delete `/Applications/Veneer.app`.
3. Optionally, remove its rendered stills and settings:

```bash
rm -rf ~/Library/Application\ Support/Veneer
```

```bash
defaults delete io.github.itsonlyjames.veneer
```

## Building from source

You need the Xcode command line tools with Swift 6 or later. There's no Xcode project and there are no dependencies.

```bash
./build.sh
```

```bash
open build/Veneer.app
```

| Command | What it does |
|---|---|
| `./build.sh` | Dev build for Apple Silicon at `build/Veneer.app`, ad-hoc signed |
| `./build.sh release` | Universal build plus `dist/Veneer-<version>.dmg` and a `.sha256` file |
| `./build.sh install` | Release build, then quits any running Veneer, copies it to `/Applications` and launches it |

The Metal shaders in `Resources/Shaders.metal` are compiled when the app launches, so the build doesn't need the Metal toolchain. To sign and notarize a release, see [docs/RELEASING.md](docs/RELEASING.md).

### Layout

| Path | What's there |
|---|---|
| `Sources/main.swift` | Menu bar item, menu, settings, deciding whether to render a still or run live, power and sleep handling, hotkeys |
| `Sources/Engine.swift` | Metal setup, the aspect-fill pass, `Baker` (stills) and `LiveWallpaper` (live windows) |
| `Sources/Panel.swift` | The SwiftUI panel and colour editor |
| `Sources/Color.swift` | Recolour and tint settings |
| `Sources/Spaces.swift` | Which Space each display is showing |
| `Sources/Looks.swift` | The list of coats (`allLooks`; each coat is a `Look` in code) |
| `Resources/Shaders.metal` | Every coat's fragment shader, named `fx_<id>` |
| `tools/render_test.swift` | Renders every coat offline, times each on the GPU, flags blank output and writes the README highlights to `docs/coats.jpg` and every coat to `docs/coats-all.jpg` |
| `tools/icon/` | Draws the app icon |
| `measure.sh` | Samples CPU, idle wakeups, energy impact and memory of a running process |

### Adding a coat

1. Write a fragment function `fx_<id>` in `Resources/Shaders.metal` using the `FX(<id>)` macro. Copy a nearby coat to see the uniforms.
2. Add a `Look(id: "<id>", …)` entry to `allLooks` in `Sources/Looks.swift`. Set `animated: true` only if the output changes over time; static coats are rendered once and cost nothing afterwards.
3. Build and run the render test to check the coat isn't blank and to see its GPU cost:

```bash
swiftc -O tools/render_test.swift Sources/Looks.swift -o /tmp/render_test
```

```bash
/tmp/render_test .
```

## A note on Spaces

macOS has no public API for finding out which Space a display is showing. Veneer looks up the private `CGSCopyManagedDisplaySpaces` function at runtime, as other Spaces-aware utilities do. If a future macOS removes it, Veneer falls back to one wallpaper on all Spaces instead of crashing.

## Licence

[MIT](LICENSE)
