[English](./README.md)

# Living ASCII for macOS · 动态壁纸

把照片或插画变成 12 秒循环的 ASCII 动态壁纸，在菜单栏里就能为每块屏幕单独选图。这款[原生 macOS 应用](./macos/LivingAsciiWallpaper/)采用 Swift 和 Metal 开发，无需启动浏览器或安装 Node.js。

![草地样图与两种动态壁纸效果，分别用矢量短线和 ASCII 字符表现](./assets/readme/macos-preview.webp)

*从左到右依次是[草地原图](./examples/grass.png)、「草浪摇曳」搭配矢量短线、「微风轻拂」搭配 ASCII 字符。两段动画均由 macOS 应用的 Metal 渲染器以 24 fps 生成。*

## 构建 macOS 应用

适用于运行 macOS 13 或更高版本的 Apple 芯片 Mac。请安装 Xcode 和 Metal 工具链。构建脚本会在本机生成并签名应用。

```sh
git clone https://github.com/SakuraToErii/living-ascii-macos.git
cd living-ascii-macos
bash macos/build.sh
open macos/build/LivingAsciiWallpaper.app
```

启动后点击菜单栏的 **ABC** 图标。每块屏幕可以单独选图，特效、字符风格、大小和帧率由所有屏幕共用。

| 用途 | 菜单设置 |
| --- | --- |
| 每块屏幕单独选图 | **分屏壁纸** → 找到显示器名称 → **选择图片…** |
| 统一壁纸 | **为所有已连接屏幕选择图片…** |
| 试试中间的草浪效果 | **静图特效** → **草浪摇曳**，字符风格选 **连续矢量短线**，大小选 **2×** |
| 试试右侧的微风效果，保留插画细线 | **静图特效** → **微风轻拂**，字符风格选 **经典多字符 ASCII**，大小选 **2×** |
| 调整播放帧率 | 在 **目标帧率** 下选择 **24**、**30** 或 **60 fps** |
| 自动暂停 | 按需开启 **桌面被遮挡时自动暂停** 和 **低电量模式自动暂停** |

请将图片保留在原路径。应用按显示器 UUID 记住图片位置。找不到文件时，对应屏幕会临时使用共用图片或内置的草地样图。

应用默认将动画缓存在内存中。多块屏幕共用一个播放时钟和一条 Metal 命令队列，配置相同时复用同一段动画。开启遮挡检测后，应用会跳过完全被遮挡的屏幕，也能只重绘其他屏幕上露出的部分。

## 运行 macOS 测试

在支持 Metal 的 Mac 上，从仓库根目录运行以下命令。

```sh
bash macos/tests/test-breeze.sh
bash macos/tests/test-display-wallpapers.sh
bash macos/tests/test-visible-area.sh
```

## 网页预览与视频导出

如果想在浏览器里预览动画或导出 MP4，可以使用仓库附带的网页工具。安装 Node.js 18 或更高版本后，在仓库根目录运行以下命令。

```sh
npm ci
npm start
```

打开[本机预览](http://localhost:5177/)。将图片放进 `input/`，再把[示例网址](http://localhost:5177/?img=input/your-image.jpg)中的文件名改成自己的图片名。按 **V** 切换字符风格，**M** 切换渲染模式，**+** 或 **−** 调整字符大小，空格键暂停。

在图片网址末尾添加 `&export=ascii,flow`，保持标签页在前台，直到标题变成 `done`。两个 MP4 文件会保存在 `out/`。运行 `npm run check -- out/your-image-ascii.mp4` 可以检查循环接缝。

![原图、动态草叶与 ASCII 输出](./assets/readme/zh/pipeline.webp)

<details>
<summary><strong>全部参数</strong></summary>
<br>

都写在网址里，比如 `?img=input/x.jpg&wind=20&amp=1.3`。

| 参数 | 默认值 | 作用 |
|---|---|---|
| `style` | `pixel` | `pixel`、`vector` 或 `chars` |
| `scale` | `1` | 字符大小倍数，范围 1 至 4 |
| `img` | 示例图 | 要处理的图片（仓库里的路径） |
| `mode` | `ascii` | `ascii` 或 `flow`（只有草叶）。按 **M** 键切换 |
| `width` | `1080` | 输出宽度（像素） |
| `height` | 按图片比例 | 输出高度（像素）。和 `width` 一起设置时，图片会裁成这个比例 |
| `focus` | `0.5,0.5` | 裁切时保留图片的哪一块（横向 0–1，纵向 0–1） |
| `wind` | `auto` | 风向，单位是度（0 = 向右，90 = 向上）。`auto` 沿着图片本身的纹理方向 |
| `light` | `130` | 图片里光从哪个方向来，单位是度（130 = 左上方） |
| `amp` | `1` | 摆动幅度 |
| `density` | `1` | 草叶数量倍数 |
| `loop` | `12` | 循环时长（秒） |
| `fps` | `30` | 导出帧率 |
| `t` | — | 定格在循环中的某个时刻（0–1），用来截静帧 |
| `export` | — | 选择 `ascii`、`flow` 或同时选择两者，渲染一个完整循环并导出 MP4 |

</details>

## 来源与许可

草浪动画的灵感和预览中的[草地样图](https://github.com/yusen-dev/living-ascii/blob/main/examples/grass.png)来自 [Yusen 的 living-ascii](https://github.com/yusen-dev/living-ascii)。原生 macOS 应用由本项目独立开发，包括 Metal 渲染器、菜单栏控制和多屏播放功能。

随附的[网页渲染器](./src/)改编自原仓的 Web 代码。[本地服务器](./server.mjs)、[循环检测脚本](./scripts/check-loop.mjs)和网页版示意图也来自原仓。详见 [MIT 许可证](./LICENSE)。
