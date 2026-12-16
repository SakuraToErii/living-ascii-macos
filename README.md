[简体中文](./README.zh-CN.md)

# Living ASCII for macOS

Turn a photo or illustration into an animated ASCII desktop. The native menu bar app uses Swift and Metal, supports a different image on each display, and plays a 12-second loop. The included web renderer can also export MP4 video.

![Animated ASCII grass from the web renderer](./assets/readme/hero.webp)

## Build the Mac app

Use an Apple silicon Mac running macOS 13 or later, with Xcode and its Metal toolchain installed. The build script produces a locally signed app.

```sh
git clone https://github.com/SakuraToErii/living-ascii-macos.git
cd living-ascii-macos
bash macos/build.sh
open macos/build/LivingAsciiWallpaper.app
```

Open the **ABC** menu in the menu bar. The app uses Chinese menu labels.

| Goal | Menu choice |
| --- | --- |
| Pick a wallpaper for each monitor | **分屏壁纸** → **选择图片…** under the display name |
| Share a wallpaper across connected displays | **为所有已连接屏幕选择图片…** |
| Keep fine lines in a detailed illustration | **静图特效** → **微风轻拂**, then **经典多字符 ASCII** at **2×** |
| Animate grass, fur or brush strokes | **静图特效** → **草浪摇曳** |
| Reduce power use | **24 fps** with **桌面被遮挡时自动暂停** and **低电量模式自动暂停** enabled |

Keep the source images in place. The app remembers their paths by display UUID and falls back to the shared image or bundled grass when a file is unavailable. All displays use one frame clock and one Metal command queue. Matching configurations share cached frames. The renderer can skip covered displays and clip drawing to exposed regions.

## Run the Mac tests

From the repository root on a Metal-capable Mac, run the following checks.

```sh
bash macos/tests/test-breeze.sh
bash macos/tests/test-display-wallpapers.sh
bash macos/tests/test-visible-area.sh
```

## Web preview and video export

From the repository root, use Node.js 18 or later.

```sh
npm ci
npm start
```

Open [the local preview](http://localhost:5177/). Place a photo in `input/` and visit [an example image URL](http://localhost:5177/?img=input/your-image.jpg) with the file name you chose. Press **V** to cycle through glyph styles, **M** to switch rendering modes, **+** or **−** to resize cells, and **Space** to pause.

For a video, add `&export=ascii,flow` to the image URL and keep the tab in front until its title reads `done`. The local server writes the two MP4 files to `out/`. Check the loop with `npm run check -- out/your-image-ascii.mp4`.

![Photo, animated strands and ASCII output](./assets/readme/en/pipeline.webp)

<details>
<summary><strong>All options</strong></summary>
<br>

All set in the URL, e.g. `?img=input/x.jpg&wind=20&amp=1.3`.

| Parameter | Default | What it does |
|---|---|---|
| `style` | `pixel` | `pixel`, `vector` or `chars` |
| `scale` | `1` | Cell size multiplier from 1 to 4 |
| `img` | the sample | Image to bring to life (path inside the repo) |
| `mode` | `ascii` | `ascii` or `flow` (strands only). Press **M** to switch |
| `width` | `1080` | Output width in px |
| `height` | follows the image | Output height in px. With `width` also set, the image is cropped to that shape |
| `focus` | `0.5,0.5` | Which part of the image to keep when cropping (0–1 across, 0–1 down) |
| `wind` | `auto` | Wind direction in degrees (0 = right, 90 = up). `auto` follows the texture's own direction |
| `light` | `130` | Where the light in your image comes from, in degrees (130 = upper left) |
| `amp` | `1` | Sway amount |
| `density` | `1` | Strand count multiplier |
| `loop` | `12` | Loop length in seconds |
| `fps` | `30` | Export frame rate |
| `t` | — | Freeze at a point in the loop (0–1), for stills |
| `export` | — | `ascii`, `flow` or both: render one loop and encode MP4s |

Space pauses.

</details>

## Credits

Based on [living-ascii by Yusen](https://github.com/yusen-dev/living-ascii). This repository adds the native macOS app and extends the web renderer. See the [MIT license](./LICENSE).
