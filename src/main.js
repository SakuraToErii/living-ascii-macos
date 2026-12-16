// URL parameters (all optional):
//   img=input/my.jpg   the image to bring to life (path under the repo folder;
//                      default: the sample in examples/)
//   mode=ascii|flow    ASCII layer, or the strands alone (default ascii)
//   width=1080         output width in px; height follows the image
//   height=2160        output height in px; with both set, the image is
//                      cropped to that shape (e.g. your screen, for a wallpaper)
//   focus=0.5,0.5      which part of the image to keep when cropping
//                      (0–1 across, 0–1 down)
//   wind=auto|35       wind direction in degrees (0 = right, 90 = up); auto
//                      follows the texture's own dominant direction
//   light=130          where the light in the image comes from, in degrees
//   amp=1              sway amount
//   density=1          strand count multiplier
//   loop=12            loop length in seconds
//   fps=30             export frame rate
//   t=0.25             freeze at a loop phase (for stills)
//   style=pixel|vector|chars   ASCII glyph style (shorthand: vector=1 or chars=1)
//   scale=1            cell size multiplier 1–4 (e.g. 2 = 10×14 px cells at native res)
//   export=ascii,flow  render one loop of each listed mode and encode MP4s
// Keys: M switches mode, V cycles pixel/vector/chars, -/+ (or [ / ]) resize cells, Space pauses.
import * as THREE from 'three';
import { loadImage, deriveMaps } from './maps.js';
import { buildField } from './field.js';
import { makePost } from './post.js';

const q = new URLSearchParams(location.search);
const num = (k, d) => (q.has(k) && q.get(k) !== '' ? Number(q.get(k)) : d);
const hud = document.getElementById('hud');
const imgPath = q.get('img') || 'examples/grass.png';
const isExport = q.has('export');

let image;
try {
  image = await loadImage(`/${imgPath.replace(/^\/+/, '')}`);
} catch (e) {
  hud.innerHTML = `无法加载 <code>${imgPath}</code>。请将图片放入 <code>input/</code> 目录后打开 <code>?img=input/your-image.jpg</code>`;
  throw e;
}
const even = (v) => Math.max(2, Math.round(v / 2) * 2); // H.264 wants even sizes
const W = even(num('width', 1080));
const cropped = q.has('height') && q.get('height') !== '';
const H = cropped ? even(num('height', 0)) : even((W * image.height) / image.width);
if (cropped) image = cropTo(image, W / H, (q.get('focus') || '0.5,0.5').split(',').map(Number));

// Cut the largest W:H window out of the image, placed by focus (0–1 each way).
function cropTo(img, aspect, [fx = 0.5, fy = 0.5]) {
  let w = img.width, h = img.height;
  if (w / h > aspect) w = Math.round(h * aspect); else h = Math.round(w / aspect);
  const clamp = (v) => (Number.isFinite(v) ? Math.min(1, Math.max(0, v)) : 0.5);
  const cv = document.createElement('canvas');
  cv.width = w; cv.height = h;
  cv.getContext('2d').drawImage(img, (img.width - w) * clamp(fx), (img.height - h) * clamp(fy), w, h, 0, 0, w, h);
  return cv;
}

const canvas = document.getElementById('c');
const renderer = new THREE.WebGLRenderer({
  canvas,
  antialias: false,
  preserveDrawingBuffer: isExport,
  powerPreference: 'high-performance',
});
renderer.setPixelRatio(1);
renderer.setSize(W, H, false);

const maps = deriveMaps(image, renderer);
const rad = (deg) => (deg * Math.PI) / 180;
const wind = q.get('wind') && q.get('wind') !== 'auto' ? rad(Number(q.get('wind'))) : maps.dominant;
const LOOP = num('loop', 12), FPS = num('fps', 30);
const NAME = imgPath.split('/').pop().replace(/\.[^.]+$/, '').replace(/[^a-z0-9_-]/gi, '-') + (cropped ? `-${W}x${H}` : '');
const MODES = ['ascii', 'flow'];
const STYLES = ['pixel', 'vector', 'chars'];
const MODE_LABELS = { ascii: 'ASCII', flow: '丝带' };
const STYLE_LABELS = { pixel: '像素', vector: '矢量', chars: '字符' };
let mode = MODES.includes(q.get('mode')) ? q.get('mode') : 'ascii';
let style = STYLES.includes(q.get('style'))
  ? q.get('style')
  : (q.get('chars') === '1' || q.get('chars') === 'true')
    ? 'chars'
    : (q.get('vector') === '1' || q.get('vector') === 'true')
      ? 'vector'
      : 'pixel';
let scale = Math.max(1, Math.min(4, Math.round(num('scale', 1))));

const field = buildField(renderer, {
  image, maps, width: W, height: H, wind,
  light: rad(num('light', 130)), amp: num('amp', 1), density: num('density', 1),
});
const post = makePost(renderer, W, H, field, {
  loopSeconds: isExport ? 0 : LOOP,
  scale,
});
window.livingAscii = { field, post, renderer };

const info = `${W}×${H} · ${field.count.toLocaleString()} 根草叶 · 风向 ${Math.round((wind * 180) / Math.PI)}°`;

function draw(t, frame) {
  field.update(t);
  post.renderScene(frame);
}

// A long export sends hundreds of large uploads; retry the odd dropped one
// instead of losing the whole loop.
async function upload(url, body) {
  for (let attempt = 1; ; attempt++) {
    try {
      const res = await fetch(url, { method: 'POST', body });
      if (res.ok) return res;
      throw new Error(`${url}: HTTP ${res.status}`);
    } catch (e) {
      if (attempt >= 5) throw e;
      console.warn(`retrying ${url} (${e.message})`);
      await new Promise((r) => setTimeout(r, 400 * attempt));
    }
  }
}

async function exportLoop(modes) {
  const N = Math.round(LOOP * FPS);
  for (let i = 0; i < N; i++) {
    draw(i / N, i);
    for (const m of modes) {
      post.output(m, style);
      const blob = await new Promise((r) => canvas.toBlob(r, 'image/png'));
      await upload(`/frame?tag=${NAME}-${m}&i=${i}`, blob);
    }
    hud.textContent = `导出中 ${modes.map((m) => MODE_LABELS[m] || m).join(' + ')} · 第 ${i + 1}/${N} 帧`;
    document.title = `${i + 1}/${N}`;
  }
  const files = [];
  for (const m of modes) {
    hud.textContent = `编码中 ${MODE_LABELS[m] || m}…`;
    const res = await (await fetch(`/encode?tag=${NAME}-${m}&fps=${FPS}`, { method: 'POST' })).json();
    if (res.code !== 0) throw new Error(`ffmpeg failed:\n${res.log}`);
    files.push(res.file);
  }
  hud.textContent = `完成 → ${files.join(', ')}`;
  document.title = 'done';
}

if (isExport) {
  const modes = q.get('export').split(',').filter((m) => MODES.includes(m));
  exportLoop(modes.length ? modes : ['ascii']).catch((e) => { console.error(e); hud.textContent = String(e); document.title = 'failed'; });
} else {
  let paused = q.has('t');
  let frozen = num('t', 0);
  let lastHudAt = 0;
  let lastPresentedLayer = -1;
  let lastCacheVersion = post.cacheVersion;
  let rafId = 0;
  let frame = 0;
  let start = performance.now() - frozen * LOOP * 1000;
  const phase = () => (((performance.now() - start) / 1000) % LOOP) / LOOP;
  const updateHud = (t) => {
    const modeLabel = MODE_LABELS[mode] || mode;
    const styleLabel = STYLE_LABELS[style] || style;
    const glyphHud = mode === 'ascii' ? ` · [V] ${styleLabel} · [-/+] ${scale}×` : '';
    hud.textContent = `${info} · 相位 ${t.toFixed(3)} · [M] ${modeLabel}${glyphHud} · [空格] ${paused ? '继续' : '暂停'}`;
  };
  const renderFrozen = () => {
    draw(frozen, frame++);
    post.output(mode, style);
    lastPresentedLayer = -1;
    updateHud(frozen);
  };
  const tick = (now) => {
    rafId = 0;
    if (paused) return;
    const t = phase();
    if (mode === 'ascii') {
      if (post.cacheVersion !== lastCacheVersion) {
        lastCacheVersion = post.cacheVersion;
        lastPresentedLayer = -1;
      }
      const layers = post.ascii.cacheLayers;
      const layer = layers ? ((Math.floor(t * layers) % layers) + layers) % layers : -1;
      if (layer >= 0 && layer === lastPresentedLayer) {
        post.warmOneAsciiLayer();
      } else {
        const hit = post.renderAsciiLive(t, style);
        lastPresentedLayer = layer;
        if (hit) post.warmOneAsciiLayer();
      }
    } else {
      lastPresentedLayer = -1;
      draw(t, frame++);
      post.output('flow');
    }
    if (now - lastHudAt >= 200) {
      updateHud(t);
      lastHudAt = now;
    }
    rafId = requestAnimationFrame(tick);
  };
  addEventListener('keydown', (e) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const code = e.code;
    if (code === 'KeyM' || e.key === 'm' || e.key === 'M') {
      mode = MODES[(MODES.indexOf(mode) + 1) % MODES.length];
      lastPresentedLayer = -1;
      if (paused) renderFrozen();
      else updateHud(phase());
    }
    if (code === 'KeyV' || e.key === 'v' || e.key === 'V') {
      style = STYLES[(STYLES.indexOf(style) + 1) % STYLES.length];
      lastPresentedLayer = -1;
      if (paused) renderFrozen();
      else updateHud(phase());
    }
    if (code === 'Minus' || code === 'BracketLeft' || e.key === '-' || e.key === '[') {
      const next = post.setScale(scale - 1);
      if (next !== scale) {
        scale = next;
        lastPresentedLayer = -1;
        if (paused) renderFrozen();
        else updateHud(phase());
      }
    }
    if (code === 'Equal' || code === 'BracketRight' || e.key === '=' || e.key === '+' || e.key === ']') {
      const next = post.setScale(scale + 1);
      if (next !== scale) {
        scale = next;
        lastPresentedLayer = -1;
        if (paused) renderFrozen();
        else updateHud(phase());
      }
    }
    if (code === 'Space' || e.key === ' ') {
      e.preventDefault();
      if (paused) {
        start = performance.now() - frozen * LOOP * 1000;
        paused = false;
        lastPresentedLayer = -1;
        updateHud(frozen);
        if (!rafId) rafId = requestAnimationFrame(tick);
      } else {
        frozen = phase();
        paused = true;
        if (rafId) { cancelAnimationFrame(rafId); rafId = 0; }
        updateHud(frozen);
      }
    }
  });
  if (paused) {
    renderFrozen();
  } else {
    updateHud(0);
    rafId = requestAnimationFrame(tick);
  }
}
