// Image analysis maps for strand motion and lighting:
//   R  ridge height   — heavily blurred luminance (big hills)
//   G  clump height   — lightly blurred luminance (tufts)
//   BA strand direction as a doubled-angle vector (structure tensor)
// Runs on GPU when a WebGL2 renderer is supplied, with an identical CPU path.
import * as THREE from 'three';

const MAP_WIDTH = 640;
const MAX_BLUR_RADIUS = 42;
const HIST_BINS = 4096;

const FULLSCREEN_VS = /* glsl */`
  out vec2 vUv;
  void main() {
    vUv = uv;
    gl_Position = vec4(position.xy, 0.0, 1.0);
  }`;

const LUMA_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tSrc;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec3 srgb = texture(tSrc, vUv).rgb;
    float luma = dot(srgb, vec3(0.2126, 0.7152, 0.0722));
    vec3 lin = pow(max(srgb, 0.0), vec3(2.2));
    fragColor = vec4(luma, lin);
  }`;

const BLUR_1D_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tSrc;
  uniform vec2 uSize;
  uniform vec2 uAxis;
  uniform int uRadius;
  uniform float uWeights[${MAX_BLUR_RADIUS + 1}];
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec2 center = gl_FragCoord.xy;
    vec2 hi = uSize - 0.5;
    vec4 acc = texture(tSrc, center / uSize) * uWeights[0];
    for (int i = 1; i <= ${MAX_BLUR_RADIUS}; i++) {
      if (i > uRadius) break;
      vec2 off = uAxis * float(i);
      vec2 pPos = clamp(center + off, vec2(0.5), hi) / uSize;
      vec2 pNeg = clamp(center - off, vec2(0.5), hi) / uSize;
      acc += (texture(tSrc, pPos) + texture(tSrc, pNeg)) * uWeights[i];
    }
    fragColor = acc;
  }`;

const GRAD_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tFine;
  uniform vec2 uSize;
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec2 p = floor(gl_FragCoord.xy);
    if (p.x < 1.0 || p.x >= uSize.x - 1.0 || p.y < 1.0 || p.y >= uSize.y - 1.0) {
      fragColor = vec4(0.0);
      return;
    }
    vec2 c = gl_FragCoord.xy;
    float gx = (texture(tFine, (c + vec2(1.0, 0.0)) / uSize).r - texture(tFine, (c - vec2(1.0, 0.0)) / uSize).r) * 0.5;
    float gy = (texture(tFine, (c + vec2(0.0, 1.0)) / uSize).r - texture(tFine, (c - vec2(0.0, 1.0)) / uSize).r) * 0.5;
    fragColor = vec4(gx * gx, gy * gy, gx * gy, 0.0);
  }`;

const PACK_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tRidge;
  uniform sampler2D tClump;
  uniform sampler2D tTensor;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  void main() {
    float ridge = texture(tRidge, vUv).r;
    float clump = texture(tClump, vUv).r;
    vec3 j = texture(tTensor, vUv).rgb;
    float tr = j.x + j.y + 1e-9;
    float vx = -(j.x - j.y) / tr;
    float vy = -(2.0 * j.z) / tr;
    fragColor = vec4(ridge, clump, vx, vy);
  }`;

const TINT_DOWN_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tLuma;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec3 acc = vec3(0.0);
    vec2 cell = vec2(1.0 / 32.0);
    vec2 base = floor(gl_FragCoord.xy) * cell;
    for (int y = 0; y < 4; y++) for (int x = 0; x < 4; x++) {
      vec2 uv = base + (vec2(float(x), float(y)) + 0.5) * (cell * 0.25);
      acc += texture(tLuma, uv).gba;
    }
    fragColor = vec4(acc * (1.0 / 16.0), 1.0);
  }`;

export function loadImage(url) {
  return new Promise((resolve, reject) => {
    const img = new Image();
    img.onload = () => resolve(img);
    img.onerror = () => reject(new Error(`could not load image: ${url}`));
    img.src = url;
  });
}

function gaussianHalfKernel(sigma) {
  const radius = Math.min(MAX_BLUR_RADIUS, Math.ceil(sigma * 3));
  const weights = new Float32Array(MAX_BLUR_RADIUS + 1);
  let sum = 1.0;
  weights[0] = 1.0;
  for (let i = 1; i <= radius; i++) {
    const w = Math.exp(-(i * i) / (2 * sigma * sigma));
    weights[i] = w;
    sum += 2 * w;
  }
  for (let i = 0; i <= radius; i++) weights[i] /= sum;
  return { radius, weights };
}

function quantileBounds(values, stride, offset, count) {
  let loMin = Infinity, hiMax = -Infinity;
  for (let i = 0; i < count; i++) {
    const v = values[i * stride + offset];
    if (v < loMin) loMin = v;
    if (v > hiMax) hiMax = v;
  }
  const span = Math.max(hiMax - loMin, 1e-6);
  const hist = new Uint32Array(HIST_BINS);
  const scale = (HIST_BINS - 1) / span;
  for (let i = 0; i < count; i++) {
    const bin = Math.min(HIST_BINS - 1, Math.max(0, ((values[i * stride + offset] - loMin) * scale) | 0));
    hist[bin]++;
  }
  const loTarget = Math.floor(count * 0.01);
  const hiTarget = Math.floor(count * 0.99);
  let acc = 0, lo = loMin, hi = hiMax, foundLo = false;
  for (let b = 0; b < HIST_BINS; b++) {
    acc += hist[b];
    if (!foundLo && acc > loTarget) {
      lo = loMin + ((b + 0.5) / HIST_BINS) * span;
      foundLo = true;
    }
    if (acc > hiTarget) {
      hi = loMin + ((b + 0.5) / HIST_BINS) * span;
      break;
    }
  }
  return [lo, Math.max(hi - lo, 1e-6)];
}

function blurCpu(src, w, h, sigma) {
  const r = Math.ceil(sigma * 3);
  const k = new Float32Array(2 * r + 1);
  let sum = 0;
  for (let i = -r; i <= r; i++) sum += k[i + r] = Math.exp(-(i * i) / (2 * sigma * sigma));
  for (let i = 0; i < k.length; i++) k[i] /= sum;
  const tmp = new Float32Array(w * h), out = new Float32Array(w * h);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    let s = 0;
    for (let i = -r; i <= r; i++) s += src[y * w + Math.min(w - 1, Math.max(0, x + i))] * k[i + r];
    tmp[y * w + x] = s;
  }
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    let s = 0;
    for (let i = -r; i <= r; i++) s += tmp[Math.min(h - 1, Math.max(0, y + i)) * w + x] * k[i + r];
    out[y * w + x] = s;
  }
  return out;
}

function deriveMapsCpu(cv, w, h) {
  const px = cv.getContext('2d').getImageData(0, 0, w, h).data;
  const count = w * h;
  const L = new Float32Array(count);
  const tint = [0, 0, 0];
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = (y * w + x) * 4;
    L[(h - 1 - y) * w + x] = (0.2126 * px[i] + 0.7152 * px[i + 1] + 0.0722 * px[i + 2]) / 255;
    for (let k = 0; k < 3; k++) tint[k] += (px[i + k] / 255) ** 2.2;
  }
  const tmax = Math.max(...tint, 1e-6);
  const ridgeRaw = blurCpu(L, w, h, 14);
  const clumpRaw = blurCpu(L, w, h, 3.5);
  const [ridgeLo, ridgeSpan] = quantileBounds(ridgeRaw, 1, 0, count);
  const [clumpLo, clumpSpan] = quantileBounds(clumpRaw, 1, 0, count);
  const fine = blurCpu(L, w, h, 1.0);
  const gxx = new Float32Array(count), gyy = new Float32Array(count), gxy = new Float32Array(count);
  for (let y = 1; y < h - 1; y++) for (let x = 1; x < w - 1; x++) {
    const i = y * w + x;
    const gx = (fine[i + 1] - fine[i - 1]) * 0.5, gy = (fine[i + w] - fine[i - w]) * 0.5;
    gxx[i] = gx * gx; gyy[i] = gy * gy; gxy[i] = gx * gy;
  }
  const Jxx = blurCpu(gxx, w, h, 4), Jyy = blurCpu(gyy, w, h, 4), Jxy = blurCpu(gxy, w, h, 4);
  const data = new Uint8Array(count * 4);
  let sx = 0, sy = 0;
  for (let i = 0; i < count; i++) {
    const tr = Jxx[i] + Jyy[i] + 1e-9;
    const vx = -(Jxx[i] - Jyy[i]) / tr, vy = -(2 * Jxy[i]) / tr;
    sx += vx; sy += vy;
    const r = Math.min(1, Math.max(0, (ridgeRaw[i] - ridgeLo) / ridgeSpan));
    const c = Math.min(1, Math.max(0, (clumpRaw[i] - clumpLo) / clumpSpan));
    data[i * 4] = r * 255;
    data[i * 4 + 1] = c * 255;
    data[i * 4 + 2] = (0.5 + 0.5 * vx) * 255;
    data[i * 4 + 3] = (0.5 + 0.5 * vy) * 255;
  }
  return finalizeMaps(data, w, h, sx, sy, tint.map((v) => v / tmax));
}

function finalizeMaps(data, w, h, sx, sy, tint) {
  const tex = new THREE.DataTexture(data, w, h, THREE.RGBAFormat);
  tex.minFilter = tex.magFilter = THREE.LinearFilter;
  tex.needsUpdate = true;
  let dominant = 0.5 * Math.atan2(sy, sx);
  if (Math.abs(Math.cos(dominant)) < 0.2) dominant = Math.PI / 2;
  return { tex, dominant, coherence: Math.hypot(sx, sy) / (w * h), tint, width: w, height: h, data };
}

function deriveMapsGpu(cv, w, h, renderer) {
  const gl = renderer.getContext();
  if (!(gl instanceof WebGL2RenderingContext) || !gl.getExtension('EXT_color_buffer_float')) {
    return deriveMapsCpu(cv, w, h);
  }
  const prevTarget = renderer.getRenderTarget();
  const srcTex = new THREE.CanvasTexture(cv);
  srcTex.minFilter = srcTex.magFilter = THREE.LinearFilter;
  srcTex.generateMipmaps = false;

  const rtOpts = {
    type: THREE.FloatType,
    minFilter: THREE.NearestFilter,
    magFilter: THREE.NearestFilter,
    depthBuffer: false,
    stencilBuffer: false,
  };
  const lumaRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const tmpRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const ridgeRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const clumpRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const fineRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const gradRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const tensorRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const packRT = new THREE.WebGLRenderTarget(w, h, rtOpts);
  const tintRT = new THREE.WebGLRenderTarget(32, 32, rtOpts);

  const quadGeo = new THREE.PlaneGeometry(2, 2);
  const quad = new THREE.Mesh(quadGeo);
  quad.frustumCulled = false;
  const quadScene = new THREE.Scene();
  quadScene.add(quad);
  const cam = new THREE.OrthographicCamera(-1, 1, 1, -1, 0, 1);

  const sizeVec = new THREE.Vector2(w, h);
  const lumaMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tSrc: { value: srcTex } },
    vertexShader: FULLSCREEN_VS, fragmentShader: LUMA_FS, depthTest: false, depthWrite: false,
  });
  const blurMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: {
      tSrc: { value: null }, uSize: { value: sizeVec }, uAxis: { value: new THREE.Vector2(1, 0) },
      uRadius: { value: 1 }, uWeights: { value: new Float32Array(MAX_BLUR_RADIUS + 1) },
    },
    vertexShader: FULLSCREEN_VS, fragmentShader: BLUR_1D_FS, depthTest: false, depthWrite: false,
  });
  const gradMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tFine: { value: fineRT.texture }, uSize: { value: sizeVec } },
    vertexShader: FULLSCREEN_VS, fragmentShader: GRAD_FS, depthTest: false, depthWrite: false,
  });
  const packMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tRidge: { value: ridgeRT.texture }, tClump: { value: clumpRT.texture }, tTensor: { value: tensorRT.texture } },
    vertexShader: FULLSCREEN_VS, fragmentShader: PACK_FS, depthTest: false, depthWrite: false,
  });
  const tintMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tLuma: { value: lumaRT.texture } },
    vertexShader: FULLSCREEN_VS, fragmentShader: TINT_DOWN_FS, depthTest: false, depthWrite: false,
  });

  const runPass = (mat, target) => {
    quad.material = mat;
    renderer.setRenderTarget(target);
    renderer.render(quadScene, cam);
  };
  const runBlur = (srcTexture, dstRT, sigma) => {
    const { radius, weights } = gaussianHalfKernel(sigma);
    blurMat.uniforms.uRadius.value = radius;
    blurMat.uniforms.uWeights.value.set(weights);
    blurMat.uniforms.tSrc.value = srcTexture;
    blurMat.uniforms.uAxis.value.set(1, 0);
    runPass(blurMat, tmpRT);
    blurMat.uniforms.tSrc.value = tmpRT.texture;
    blurMat.uniforms.uAxis.value.set(0, 1);
    runPass(blurMat, dstRT);
  };

  runPass(lumaMat, lumaRT);
  runPass(tintMat, tintRT);
  runBlur(lumaRT.texture, ridgeRT, 14);
  runBlur(lumaRT.texture, clumpRT, 3.5);
  runBlur(lumaRT.texture, fineRT, 1.0);
  runPass(gradMat, gradRT);
  runBlur(gradRT.texture, tensorRT, 4.0);
  runPass(packMat, packRT);

  const count = w * h;
  const packed = new Float32Array(count * 4);
  renderer.readRenderTargetPixels(packRT, 0, 0, w, h, packed);
  const tintPixels = new Float32Array(32 * 32 * 4);
  renderer.readRenderTargetPixels(tintRT, 0, 0, 32, 32, tintPixels);
  renderer.setRenderTarget(prevTarget);

  for (const r of [lumaRT, tmpRT, ridgeRT, clumpRT, fineRT, gradRT, tensorRT, packRT, tintRT]) r.dispose();
  for (const m of [lumaMat, blurMat, gradMat, packMat, tintMat]) m.dispose();
  srcTex.dispose();
  quadGeo.dispose();

  const tint = [0, 0, 0];
  for (let i = 0; i < tintPixels.length; i += 4) {
    tint[0] += tintPixels[i];
    tint[1] += tintPixels[i + 1];
    tint[2] += tintPixels[i + 2];
  }
  const tmax = Math.max(tint[0], tint[1], tint[2], 1e-6);

  const [ridgeLo, ridgeSpan] = quantileBounds(packed, 4, 0, count);
  const [clumpLo, clumpSpan] = quantileBounds(packed, 4, 1, count);
  const data = new Uint8Array(count * 4);
  let sx = 0, sy = 0;
  for (let i = 0; i < count; i++) {
    const o = i * 4;
    const vx = packed[o + 2], vy = packed[o + 3];
    sx += vx; sy += vy;
    const r = Math.min(1, Math.max(0, (packed[o] - ridgeLo) / ridgeSpan));
    const c = Math.min(1, Math.max(0, (packed[o + 1] - clumpLo) / clumpSpan));
    data[o] = r * 255;
    data[o + 1] = c * 255;
    data[o + 2] = (0.5 + 0.5 * vx) * 255;
    data[o + 3] = (0.5 + 0.5 * vy) * 255;
  }
  return finalizeMaps(data, w, h, sx, sy, [tint[0] / tmax, tint[1] / tmax, tint[2] / tmax]);
}

export function deriveMaps(img, renderer = null) {
  const w = MAP_WIDTH, h = Math.max(2, Math.round((MAP_WIDTH * img.height) / img.width));
  const cv = document.createElement('canvas');
  cv.width = w; cv.height = h;
  cv.getContext('2d').drawImage(img, 0, 0, w, h);
  return renderer ? deriveMapsGpu(cv, w, h, renderer) : deriveMapsCpu(cv, w, h);
}
