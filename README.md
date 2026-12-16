[简体中文](./README.zh-CN.md)

# Living ASCII for macOS

Turn a photo or illustration into a 12-second ASCII loop that plays behind your desktop icons. Choose a different image for each display from the menu bar. The [native Mac app](./macos/LivingAsciiWallpaper/) uses Swift and Metal and runs without a browser or Node.js.

![The same grass image shown as a still, moving vector strokes and animated ASCII characters](./assets/readme/macos-preview.webp)

*From left to right, the [grass sample](./examples/grass.png), **Grass** with vector strokes, and **Breeze** with ASCII characters. The Mac app’s Metal renderer produced both animations at 24 fps.*

## Build the Mac app

Use an Apple silicon Mac running macOS 13 or later, with Xcode and its Metal toolchain installed. The build script produces a locally signed app.

```sh
git clone https://github.com/SakuraToErii/living-ascii-macos.git
cd living-ascii-macos
bash macos/build.sh
open macos/build/LivingAsciiWallpaper.app
```

Click the **ABC** icon in the menu bar. The controls are in Chinese. Each display can have its own image. The effect, character style, size and frame rate apply to all displays.

| Goal | Menu choice |
| --- | --- |
| Pick a wallpaper for each monitor | **分屏壁纸** → **选择图片…** under the display name |
| Share a wallpaper across connected displays | **为所有已连接屏幕选择图片…** |
| Try the Grass effect shown in the center | **静图特效** → **草浪摇曳**, then **连续矢量短线** at **2×** |
| Try Breeze for fine lines, as shown on the right | **静图特效** → **微风轻拂**, then **经典多字符 ASCII** at **2×** |
| Set the playback rate | Under **目标帧率**, choose **24**, **30** or **60 fps** |
| Pause automatically | Enable **桌面被遮挡时自动暂停** for covered desktops and **低电量模式自动暂停** for Low Power Mode |

Keep the source images in place. The app remembers each file path by display UUID. If a file becomes unavailable, that display temporarily uses the shared image or the bundled grass sample.

The app keeps loops in memory by default. Displays share a playback clock and a Metal command queue, and matching configurations reuse the same loop. With occlusion detection enabled, the app skips fully covered displays and can limit drawing to exposed regions on the others.

## Run the Mac tests

From the repository root on a Metal-capable Mac, run the following checks.

```sh
bash macos/tests/test-breeze.sh
bash macos/tests/test-display-wallpapers.sh
bash macos/tests/test-visible-area.sh
```

## Web preview and video export

The optional web tool previews the animation in a browser and exports MP4 files. To run it, use Node.js 18 or later from the repository root.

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

Set options in the URL, for example `?img=input/x.jpg&wind=20&amp=1.3`.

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
| `export` | — | Render one loop as `ascii`, `flow` or both and encode the result as MP4 |

</details>

## Credits and license

[Yusen’s living-ascii](https://github.com/yusen-dev/living-ascii) inspired the grass animation and provided the [sample image](https://github.com/yusen-dev/living-ascii/blob/main/examples/grass.png) shown above. This project implements the native macOS app in Swift and Metal, including its own renderer, menu bar controls and multi-display playback.

The optional [web renderer](./src/) adapts code from Yusen’s project. The [local server](./server.mjs), [loop checker](./scripts/check-loop.mjs) and web preview illustrations also come from that repository. See the [MIT license](./LICENSE).
