// ASCII layer. Every 5×7 cell reduces the graded colour and mean direction
// of the strands under it, selects one of 32 precomputed stroke glyphs (or 10
// fallback density glyphs), and solves per-cell ink + glow brightness so the
// output preserves the source image's exposure and hues. Solved (ink, bg) pairs
// are packed per cell into a GPU TEXTURE_2D_ARRAY so steady-state live looping
// draws the entire frame in a single branch-free texelFetch fullscreen pass.
import * as THREE from 'three';
import { G, RAMP, STROKES, CHAR_STROKES, CHAR_G, CELL_W, CELL_H } from './font5x7.js';

const BINS = 8;

const litCount = (rows) => rows.join('').split('#').length - 1;

function buildAtlas() {
  const glyphs = [];
  const flip = (g) => g.slice().reverse();
  for (const ch of RAMP) glyphs.push(flip(G[ch]));
  for (const stroke of STROKES) glyphs.push(stroke);
  const covers = glyphs.map((g) => litCount(g) / (CELL_W * CELL_H));
  const W = CELL_W * glyphs.length;
  const data = new Uint8Array(W * CELL_H * 4);
  glyphs.forEach((g, gi) => {
    for (let y = 0; y < CELL_H; y++) for (let x = 0; x < CELL_W; x++) {
      if (g[y][x] !== '#') continue;
      const o = (y * W + gi * CELL_W + x) * 4;
      data[o] = data[o + 1] = data[o + 2] = data[o + 3] = 255;
    }
  });
  const tex = new THREE.DataTexture(data, W, CELL_H, THREE.RGBAFormat);
  tex.minFilter = tex.magFilter = THREE.NearestFilter;
  tex.needsUpdate = true;
  return { tex, count: glyphs.length, strokes: RAMP.length, glyphs, covers };
}

function buildCharsAtlas(cellW, cellH, cellScale) {
  const chars = [...RAMP, ...CHAR_STROKES];
  const W = cellW * chars.length;
  const data = new Uint8Array(W * cellH * 4);
  if (cellScale === 1) {
    chars.forEach((ch, gi) => {
      const g = (CHAR_G[ch] || G[' ']).slice().reverse();
      for (let y = 0; y < CELL_H; y++) for (let x = 0; x < CELL_W; x++) {
        if (g[y][x] !== '#') continue;
        const o = (y * W + gi * CELL_W + x) * 4;
        data[o] = data[o + 1] = data[o + 2] = data[o + 3] = 255;
      }
    });
  } else {
    const cv = document.createElement('canvas');
    cv.width = W;
    cv.height = cellH;
    const ctx = cv.getContext('2d');
    ctx.clearRect(0, 0, W, cellH);
    ctx.fillStyle = '#fff';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'middle';
    const fontPx = Math.round(cellH * 0.9);
    chars.forEach((ch, gi) => {
      const weight = gi >= RAMP.length + 24 ? 700 : gi >= RAMP.length + 16 ? 600 : 400;
      ctx.font = `${weight} ${fontPx}px Menlo, "SF Mono", Consolas, monospace`;
      ctx.fillText(ch, gi * cellW + cellW * 0.5, cellH * 0.54);
    });
    const src = ctx.getImageData(0, 0, W, cellH).data;
    // Flip rows to bottom-up to match GL texelFetch coordinates.
    for (let y = 0; y < cellH; y++) {
      const srcRow = (cellH - 1 - y) * W * 4;
      const dstRow = y * W * 4;
      for (let x = 0; x < W; x++) {
        const a = src[srcRow + x * 4 + 3];
        const o = dstRow + x * 4;
        data[o] = data[o + 1] = data[o + 2] = a;
        data[o + 3] = 255;
      }
    }
  }
  const tex = new THREE.DataTexture(data, W, cellH, THREE.RGBAFormat);
  tex.minFilter = tex.magFilter = THREE.NearestFilter;
  tex.needsUpdate = true;
  return tex;
}

const QUAD3_VS = /* glsl */`
  void main() {
    gl_Position = vec4(position.xy, 0.0, 1.0);
  }`;

const VECTOR_SDF_BODY = /* glsl */`
  vec2 q = (p - cellF * uCell) * uInvScale - vec2(${(CELL_W * 0.5).toFixed(1)}, ${(CELL_H * 0.5).toFixed(1)});
  float aa = 0.55 * uInvScale;
  float alpha;
  if (idx >= ${RAMP.length}) {
    int w = (idx - ${RAMP.length}) >> 3;
    float theta = bgAng.a * 3.14159265359;
    vec2 dir = vec2(cos(theta), sin(theta));
    vec2 dim = STROKE_DIM[w];
    float along = clamp(dot(q, dir), -dim.x, dim.x);
    float dist = length(q - dir * along) - dim.y;
    alpha = smoothstep(aa, -aa, dist);
  } else {
    float r = DOT_RAD[idx];
    alpha = r > 0.0 ? smoothstep(aa, -aa, length(q) - r) : 0.0;
  }
  fragColor = vec4(mix(bgAng.rgb, inkIdx.rgb, alpha), 1.0);
`;

export class AsciiStrokes {
  constructor(renderer, W, H, { sat = 0.97, glyphBoost = 2.0, highlightBoost = 1.3, lift = 1.0, scale = 1 } = {}) {
    this.renderer = renderer;
    const cellScale = Math.max(1, Math.min(4, Math.round(scale)));
    this.scale = cellScale;
    const cellW = CELL_W * cellScale;
    const cellH = CELL_H * cellScale;
    this.cols = Math.ceil(W / cellW);
    this.rows = Math.ceil(H / cellH);
    this.cellRT = new THREE.WebGLRenderTarget(this.cols, this.rows, {
      count: 2,
      type: THREE.HalfFloatType,
      minFilter: THREE.NearestFilter,
      magFilter: THREE.NearestFilter,
      depthBuffer: false,
      stencilBuffer: false,
    });
    // Packed 2D working buffer: even x stores (ink * vig, idx), odd x stores (bg * vig, theta/pi).
    this.packedRT = new THREE.WebGLRenderTarget(this.cols * 2, this.rows, {
      type: THREE.UnsignedByteType,
      minFilter: THREE.NearestFilter,
      magFilter: THREE.NearestFilter,
      depthBuffer: false,
      stencilBuffer: false,
    });

    const atlas = buildAtlas();
    this.atlas = atlas;
    this.charsAtlas = buildCharsAtlas(cellW, cellH, cellScale);
    const dotRadii = atlas.covers.slice(0, RAMP.length).map((f) => (f > 0 ? Math.sqrt((f * CELL_W * CELL_H) / Math.PI) : 0));
    const cell = new THREE.Vector2(cellW, cellH);
    const invCell = new THREE.Vector2(1 / cellW, 1 / cellH);
    const invRes = new THREE.Vector2(1 / W, 1 / H);
    const invScale = 1 / cellScale;

    this.reduceMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: {
        tColor: { value: null },
        tDir: { value: null },
        uInvRes: { value: invRes },
        uCell: { value: cell },
        uScale: { value: cellScale },
        uStrokes: { value: atlas.strokes },
        uSat: { value: sat },
      },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        uniform sampler2D tColor, tDir;
        uniform vec2 uInvRes, uCell;
        uniform float uScale, uStrokes, uSat;
        layout(location = 0) out vec4 outCell;
        layout(location = 1) out vec4 outAngle;
        float luma(vec3 c) { return dot(c, vec3(0.2126, 0.7152, 0.0722)); }
        void main() {
          vec2 cellOrigin = floor(gl_FragCoord.xy) * uCell;
          vec3 sum = vec3(0.0), mx = vec3(0.0), dir = vec3(0.0);
          for (int y = 0; y < ${CELL_H}; y++) for (int x = 0; x < ${CELL_W}; x++) {
            vec2 uv = (cellOrigin + (vec2(float(x), float(y)) + 0.5) * uScale) * uInvRes;
            vec3 c = clamp(texture(tColor, uv).rgb, 0.0, 16.0);
            sum += c;
            mx = max(mx, c);
            dir += texture(tDir, uv).rgb;
          }
          float coh = dir.z > 1e-4 ? length(dir.xy) / dir.z : 0.0;
          float cover = dir.z * ${(1 / (CELL_W * CELL_H)).toFixed(10)};
          float theta = dir.z > 1e-4 ? mod(0.5 * atan(dir.y, dir.x), 3.14159265) : 0.0;
          float bin = mod(floor(theta * ${(BINS / Math.PI).toFixed(10)} + 0.5), ${BINS}.0);
          float conf = clamp(coh * smoothstep(0.15, 0.6, cover), 0.0, 1.0);

          vec3 lin = mix(sum * ${(1 / (CELL_W * CELL_H)).toFixed(10)}, mx, 0.3);
          vec3 c = pow(max(lin, 0.0), vec3(1.0 / 2.2));
          c = clamp(mix(vec3(luma(c)), c, 1.2) * 1.06, 0.0, 1.0);
          c = mix(vec3(luma(c)), c, uSat);
          float v = smoothstep(0.0, 0.8, luma(c));
          float idx;
          if (conf > 0.3 && v > 0.03) {
            float weight = v < 0.12 ? 0.0 : v < 0.35 ? 1.0 : v < 0.65 ? 2.0 : 3.0;
            idx = uStrokes + weight * ${BINS}.0 + bin;
          } else {
            idx = clamp(floor(pow(v, 1.3) * ${RAMP.length}.0), 0.0, ${RAMP.length - 1}.0);
          }
          outCell = vec4(c, idx / 255.0);
          outAngle = vec4(theta * ${(1 / Math.PI).toFixed(10)}, 0.0, 0.0, 1.0);
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.packMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: {
        tCells: { value: this.cellRT.textures[0] },
        tAngle: { value: this.cellRT.textures[1] },
        uCell: { value: cell },
        uInvRes: { value: invRes },
        uCover: { value: atlas.covers },
        uGlyphBoost: { value: glyphBoost },
        uHighlightBoost: { value: highlightBoost },
        uLift: { value: lift },
      },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        uniform sampler2D tCells, tAngle;
        uniform vec2 uCell, uInvRes;
        uniform float uGlyphBoost, uHighlightBoost, uLift;
        uniform float uCover[${atlas.count}];
        layout(location = 0) out vec4 fragColor;
        void main() {
          ivec2 p = ivec2(gl_FragCoord.xy);
          ivec2 cell = ivec2(p.x >> 1, p.y);
          vec4 texel = texelFetch(tCells, cell, 0);
          vec3 c = texel.rgb;
          int idx = int(texel.a * 255.0 + 0.5);
          float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
          float f = uCover[idx];

          float target = l * uLift * (0.82 + 0.17 * smoothstep(0.15, 0.7, l));
          float mx = max(c.r, max(c.g, c.b));
          vec3 hue = c / max(mx, 1e-4);
          float boost = mix(uGlyphBoost, uHighlightBoost, smoothstep(0.2, 0.7, l));
          float gv = min(min(1.0, mx * boost), target / max(f * max(dot(hue, vec3(0.2126, 0.7152, 0.0722)), 1e-4), 1e-4));
          vec3 ink = hue * gv;
          float shoulder = smoothstep(0.75, 1.0, gv);
          ink = mix(ink, vec3(dot(ink, vec3(0.2126, 0.7152, 0.0722))) * vec3(1.04, 1.0, 0.82), 0.35 * shoulder);
          float lg = dot(ink, vec3(0.2126, 0.7152, 0.0722));
          float b = f < 0.999 ? clamp((target - f * lg) / ((1.0 - f) * max(l, 1e-4)), 0.0, 1.0 / max(mx, 1e-4)) : 0.0;

          vec2 cellCenter = (vec2(cell) * uCell + uCell * 0.5) * uInvRes;
          vec2 vg = (cellCenter - 0.5) * vec2(1.15, 0.85);
          float vig = 1.0 - 0.22 * pow(clamp(dot(vg, vg) * 2.4, 0.0, 1.0), 1.6);
          if ((p.x & 1) == 0) {
            fragColor = vec4(ink * vig, texel.a);
          } else {
            float thetaNorm = texelFetch(tAngle, cell, 0).r;
            fragColor = vec4(c * b * vig, thetaNorm);
          }
        }`,
      depthTest: false,
      depthWrite: false,
    });

    const vectorConsts = /* glsl */`
      const vec2 STROKE_DIM[4] = vec2[4](
        vec2(1.15, 0.52),
        vec2(1.50, 0.75),
        vec2(1.55, 1.05),
        vec2(1.55, 1.32)
      );
      const float DOT_RAD[${RAMP.length}] = float[${RAMP.length}](${dotRadii.map((r) => r.toFixed(4)).join(', ')});
    `;

    this.blit2dMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: { tPacked: { value: this.packedRT.texture }, tAtlas: { value: atlas.tex } },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        uniform sampler2D tPacked, tAtlas;
        layout(location = 0) out vec4 fragColor;
        void main() {
          ivec2 p = ivec2(gl_FragCoord.xy);
          ivec2 cell = p / ivec2(${cellW}, ${cellH});
          ivec2 loc = (p - cell * ivec2(${cellW}, ${cellH})) / ${cellScale};
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tPacked, ivec2(cx, cell.y), 0);
          int idx = int(inkIdx.a * 255.0 + 0.5);
          float m = texelFetch(tAtlas, ivec2(idx * ${CELL_W} + loc.x, loc.y), 0).r;
          vec3 col = m > 0.5 ? inkIdx.rgb : texelFetch(tPacked, ivec2(cx + 1, cell.y), 0).rgb;
          fragColor = vec4(col, 1.0);
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.blitVector2dMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: {
        tPacked: { value: this.packedRT.texture },
        uCell: { value: cell },
        uInvCell: { value: invCell },
        uInvScale: { value: invScale },
      },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        uniform sampler2D tPacked;
        uniform vec2 uCell, uInvCell;
        uniform float uInvScale;
        layout(location = 0) out vec4 fragColor;
        ${vectorConsts}
        void main() {
          vec2 p = gl_FragCoord.xy;
          vec2 cellF = floor(p * uInvCell);
          ivec2 cell = ivec2(cellF);
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tPacked, ivec2(cx, cell.y), 0);
          vec4 bgAng = texelFetch(tPacked, ivec2(cx + 1, cell.y), 0);
          int idx = int(inkIdx.a * 255.0 + 0.5);
          ${VECTOR_SDF_BODY}
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.blitArrayMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: { tCache: { value: null }, tAtlas: { value: atlas.tex }, uLayer: { value: 0 } },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        precision highp sampler2DArray;
        uniform sampler2DArray tCache;
        uniform sampler2D tAtlas;
        uniform int uLayer;
        layout(location = 0) out vec4 fragColor;
        void main() {
          ivec2 p = ivec2(gl_FragCoord.xy);
          ivec2 cell = p / ivec2(${cellW}, ${cellH});
          ivec2 loc = (p - cell * ivec2(${cellW}, ${cellH})) / ${cellScale};
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tCache, ivec3(cx, cell.y, uLayer), 0);
          int idx = int(inkIdx.a * 255.0 + 0.5);
          float m = texelFetch(tAtlas, ivec2(idx * ${CELL_W} + loc.x, loc.y), 0).r;
          vec3 col = m > 0.5 ? inkIdx.rgb : texelFetch(tCache, ivec3(cx + 1, cell.y, uLayer), 0).rgb;
          fragColor = vec4(col, 1.0);
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.blitVectorArrayMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: {
        tCache: { value: null },
        uLayer: { value: 0 },
        uCell: { value: cell },
        uInvCell: { value: invCell },
        uInvScale: { value: invScale },
      },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        precision highp sampler2DArray;
        uniform sampler2DArray tCache;
        uniform int uLayer;
        uniform vec2 uCell, uInvCell;
        uniform float uInvScale;
        layout(location = 0) out vec4 fragColor;
        ${vectorConsts}
        void main() {
          vec2 p = gl_FragCoord.xy;
          vec2 cellF = floor(p * uInvCell);
          ivec2 cell = ivec2(cellF);
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tCache, ivec3(cx, cell.y, uLayer), 0);
          vec4 bgAng = texelFetch(tCache, ivec3(cx + 1, cell.y, uLayer), 0);
          int idx = int(inkIdx.a * 255.0 + 0.5);
          ${VECTOR_SDF_BODY}
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.blitChars2dMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: { tPacked: { value: this.packedRT.texture }, tAtlas: { value: this.charsAtlas } },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        uniform sampler2D tPacked, tAtlas;
        layout(location = 0) out vec4 fragColor;
        void main() {
          ivec2 p = ivec2(gl_FragCoord.xy);
          ivec2 cell = p / ivec2(${cellW}, ${cellH});
          ivec2 loc = p - cell * ivec2(${cellW}, ${cellH});
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tPacked, ivec2(cx, cell.y), 0);
          vec3 bg = texelFetch(tPacked, ivec2(cx + 1, cell.y), 0).rgb;
          int idx = int(inkIdx.a * 255.0 + 0.5);
          float m = texelFetch(tAtlas, ivec2(idx * ${cellW} + loc.x, loc.y), 0).r;
          fragColor = vec4(mix(bg, inkIdx.rgb, m), 1.0);
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.blitCharsArrayMat = new THREE.ShaderMaterial({
      glslVersion: THREE.GLSL3,
      uniforms: { tCache: { value: null }, tAtlas: { value: this.charsAtlas }, uLayer: { value: 0 } },
      vertexShader: QUAD3_VS,
      fragmentShader: /* glsl */`
        precision highp float;
        precision highp sampler2DArray;
        uniform sampler2DArray tCache;
        uniform sampler2D tAtlas;
        uniform int uLayer;
        layout(location = 0) out vec4 fragColor;
        void main() {
          ivec2 p = ivec2(gl_FragCoord.xy);
          ivec2 cell = p / ivec2(${cellW}, ${cellH});
          ivec2 loc = p - cell * ivec2(${cellW}, ${cellH});
          int cx = cell.x << 1;
          vec4 inkIdx = texelFetch(tCache, ivec3(cx, cell.y, uLayer), 0);
          vec3 bg = texelFetch(tCache, ivec3(cx + 1, cell.y, uLayer), 0).rgb;
          int idx = int(inkIdx.a * 255.0 + 0.5);
          float m = texelFetch(tAtlas, ivec2(idx * ${cellW} + loc.x, loc.y), 0).r;
          fragColor = vec4(mix(bg, inkIdx.rgb, m), 1.0);
        }`,
      depthTest: false,
      depthWrite: false,
    });

    this.cam = new THREE.OrthographicCamera(-1, 1, 1, -1, 0, 1);
    const triGeo = new THREE.BufferGeometry();
    triGeo.setAttribute('position', new THREE.Float32BufferAttribute([-1, -1, 0, 3, -1, 0, -1, 3, 0], 3));
    this.quad = new THREE.Mesh(triGeo);
    this.quad.frustumCulled = false;
    this.quadScene = new THREE.Scene();
    this.quadScene.add(this.quad);

    this.cacheRT = null;
    this.cacheLayers = 0;
    this.cachedMask = null;
    this.cachedCount = 0;
  }

  initCache(loopSeconds, maxVramBytes = 720 * 1024 * 1024) {
    const gl = this.renderer.getContext();
    if (!(gl instanceof WebGL2RenderingContext)) return 0;
    const maxLayers = gl.getParameter(gl.MAX_ARRAY_TEXTURE_LAYERS) || 0;
    const bytesPerLayer = this.cols * 2 * this.rows * 4;
    // Prefer 60 fps cached smoothness when under 384 MB, else 30 fps within cap.
    let targetLayers = Math.round(loopSeconds * 60);
    if (targetLayers > maxLayers || targetLayers * bytesPerLayer > 384 * 1024 * 1024) {
      targetLayers = Math.round(loopSeconds * 30);
    }
    if (targetLayers < 2 || targetLayers > maxLayers || targetLayers * bytesPerLayer > maxVramBytes) {
      return 0;
    }
    this.cacheRT = new THREE.WebGLArrayRenderTarget(this.cols * 2, this.rows, targetLayers, {
      type: THREE.UnsignedByteType,
      minFilter: THREE.NearestFilter,
      magFilter: THREE.NearestFilter,
      depthBuffer: false,
      stencilBuffer: false,
    });
    this.blitArrayMat.uniforms.tCache.value = this.cacheRT.texture;
    this.blitVectorArrayMat.uniforms.tCache.value = this.cacheRT.texture;
    this.blitCharsArrayMat.uniforms.tCache.value = this.cacheRT.texture;
    this.cacheLayers = targetLayers;
    this.cachedMask = new Uint8Array(targetLayers);
    this.cachedCount = 0;
    return targetLayers;
  }

  invalidateCache() {
    if (!this.cachedMask) return;
    this.cachedMask.fill(0);
    this.cachedCount = 0;
  }

  hasCachedLayer(layer) {
    return Boolean(this.cachedMask && this.cachedMask[layer]);
  }

  bakeLayer(colorTex, dirTex, layer) {
    this.reduceMat.uniforms.tColor.value = colorTex;
    this.reduceMat.uniforms.tDir.value = dirTex;
    this.pass(this.reduceMat, this.cellRT);
    this.quad.material = this.packMat;
    this.renderer.setRenderTarget(this.cacheRT, layer);
    this.renderer.render(this.quadScene, this.cam);
    if (!this.cachedMask[layer]) {
      this.cachedMask[layer] = 1;
      this.cachedCount++;
    }
  }

  drawLayer(layer, style = 'pixel') {
    const resolved = style === true ? 'vector' : style;
    const mat = resolved === 'vector'
      ? this.blitVectorArrayMat
      : resolved === 'chars'
        ? this.blitCharsArrayMat
        : this.blitArrayMat;
    mat.uniforms.uLayer.value = layer;
    this.pass(mat, null);
  }

  pass(material, target) {
    this.quad.material = material;
    this.renderer.setRenderTarget(target);
    this.renderer.render(this.quadScene, this.cam);
  }

  render(colorTex, dirTex, style = 'pixel') {
    const resolved = style === true ? 'vector' : style;
    this.reduceMat.uniforms.tColor.value = colorTex;
    this.reduceMat.uniforms.tDir.value = dirTex;
    this.pass(this.reduceMat, this.cellRT);
    this.pass(this.packMat, this.packedRT);
    const mat = resolved === 'vector'
      ? this.blitVector2dMat
      : resolved === 'chars'
        ? this.blitChars2dMat
        : this.blit2dMat;
    this.pass(mat, null);
  }

  dispose() {
    this.cellRT.dispose();
    this.packedRT.dispose();
    if (this.cacheRT) this.cacheRT.dispose();
    this.atlas.tex.dispose();
    this.charsAtlas.dispose();
    this.quad.geometry.dispose();
    for (const m of [
      this.reduceMat, this.packMat,
      this.blit2dMat, this.blitVector2dMat, this.blitChars2dMat,
      this.blitArrayMat, this.blitVectorArrayMat, this.blitCharsArrayMat,
    ]) {
      m.dispose();
    }
  }
}
