// Rebuilds the image as a field of swaying 7-segment strands.
// Static per-strand attributes, linearized photo, periodic noise fields, and
// surface normals are baked on GPU at startup; strands are depth-sorted
// front-to-back for hardware Early-Z and support single-pass WebGL2 MRT output
// for color + direction.
import * as THREE from 'three';

const TAU = Math.PI * 2;
const SEG = 7;
const REF_W = 1080, REF_H = 1772;
const REF_STRANDS = 160000;
const NOISE_W = 1024, NOISE_H = 512;

const DPHI = (0.09 * TAU) / SEG;
const COS_DPHI = Math.cos(DPHI);
const SIN_DPHI = Math.sin(DPHI);
const POW_MID = Array.from({ length: SEG }, (_, i) => ((i + 0.5) / SEG) ** 1.1);
const POW_VERT = Array.from({ length: SEG + 1 }, (_, i) => (i / SEG) ** 1.1);

function mulberry32(a) {
  return () => {
    a |= 0; a = (a + 0x6d2b79f5) | 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const smoothstep = (e0, e1, x) => {
  const t = Math.min(1, Math.max(0, (x - e0) / (e1 - e0)));
  return t * t * (3 - 2 * t);
};

function sampleMapBilinear(data, mw, mh, u, v) {
  const fx = Math.min(mw - 1, Math.max(0, u * mw - 0.5));
  const fy = Math.min(mh - 1, Math.max(0, v * mh - 0.5));
  const x0 = Math.floor(fx), y0 = Math.floor(fy);
  const x1 = Math.min(mw - 1, x0 + 1), y1 = Math.min(mh - 1, y0 + 1);
  const tx = fx - x0, ty = fy - y0;
  const i00 = (y0 * mw + x0) * 4, i10 = (y0 * mw + x1) * 4;
  const i01 = (y1 * mw + x0) * 4, i11 = (y1 * mw + x1) * 4;
  const w00 = (1 - tx) * (1 - ty), w10 = tx * (1 - ty), w01 = (1 - tx) * ty, w11 = tx * ty;
  const inv = 1 / 255;
  return [
    (data[i00 + 1] * w00 + data[i10 + 1] * w10 + data[i01 + 1] * w01 + data[i11 + 1] * w11) * inv,
    (data[i00 + 2] * w00 + data[i10 + 2] * w10 + data[i01 + 2] * w01 + data[i11 + 2] * w11) * inv,
    (data[i00 + 3] * w00 + data[i10 + 3] * w10 + data[i01 + 3] * w01 + data[i11 + 3] * w11) * inv,
  ];
}

export const QUAD_VS = 'varying vec2 vUv; void main() { vUv = uv; gl_Position = vec4(position.xy, 0.999, 1.0); }';

const QUAD3_VS = /* glsl */`
  out vec2 vUv;
  void main() {
    vUv = uv;
    gl_Position = vec4(position.xy, 0.999, 1.0);
  }`;

const BAKE_VS = /* glsl */`
  out vec2 vUv;
  void main() {
    vUv = uv;
    gl_Position = vec4(position.xy, 0.0, 1.0);
  }`;

const BAKE_NOISE_FS = /* glsl */`
  precision highp float;
  uniform vec2 uNoiseSize;
  uniform float uRqYMin;
  uniform float uRqYRange;
  layout(location = 0) out vec4 fragColor;
  float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
  float pnoise(vec2 p, vec2 per) {
    vec2 i = floor(p), f = fract(p), u = f * f * (3.0 - 2.0 * f);
    return mix(mix(hash(mod(i, per)), hash(mod(i + vec2(1.0, 0.0), per)), u.x),
               mix(hash(mod(i + vec2(0.0, 1.0), per)), hash(mod(i + vec2(1.0, 1.0), per)), u.x), u.y);
  }
  float pfbm(vec2 p, vec2 per) {
    float s = 0.0, a = 0.5;
    for (int i = 0; i < 4; i++) { s += a * pnoise(p, per); p *= 2.0; per *= 2.0; a *= 0.5; }
    return s / 0.9375;
  }
  void main() {
    vec2 uv = gl_FragCoord.xy / uNoiseSize;
    float rqY = uRqYMin + uv.y * uRqYRange;
    float sunRaw = pfbm(vec2(uv.x * 2.0, rqY * 1.3 + 5.1), vec2(2.0, 1000.0));
    float sub = pfbm(vec2(uv.x * 4.0, rqY * 2.2), vec2(4.0, 1000.0)) * 2.0 - 1.0;
    float gustNoise = 0.5 + 0.9 * pfbm(vec2(uv.x * 8.0, rqY * 4.0), vec2(8.0, 1000.0));
    fragColor = vec4(sunRaw, sub, gustNoise, 1.0);
  }`;

const BAKE_NORMAL_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tMap;
  uniform vec2 uPx;
  uniform vec3 uL0;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec4 l = texture(tMap, vUv - vec2(uPx.x, 0.0)), r = texture(tMap, vUv + vec2(uPx.x, 0.0));
    vec4 d = texture(tMap, vUv - vec2(0.0, uPx.y)), u = texture(tMap, vUv + vec2(0.0, uPx.y));
    vec3 N = normalize(vec3((l.r - r.r) * 7.0 + (l.g - r.g) * 2.5, (d.r - u.r) * 7.0 + (d.g - u.g) * 2.5, 1.0));
    float invDenom = 1.0 / (0.3 + max(dot(N, uL0), 0.0));
    fragColor = vec4(N, invDenom);
  }`;

const RELIGHT_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tNormal;
  uniform vec3 uSunDir;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  void main() {
    vec4 nd = texture(tNormal, vUv);
    float rel = clamp((0.3 + max(dot(nd.xyz, uSunDir), 0.0)) * nd.w, 0.5, 2.0);
    fragColor = vec4(mix(1.0, rel, 0.7), 0.0, 0.0, 1.0);
  }`;

const STRAND_VS = /* glsl */`
  precision highp float;
  uniform sampler2D tNoise;
  uniform vec2 uInvRes;
  uniform float uT, uAmp, uLean, uRqYMin, uInvRqYRange;

  in vec2 aStrand;   // x: side (-1 | 1), y: segment index 0..SEG
  in vec4 aGeom;     // rootPx.x, rootPx.y, stepLen, halfW
  in vec4 aStatic;   // base, curl, ownPhase, z
  in vec2 aRq;       // windFrame(isoOf(aRoot))

  out vec2 vRestUv;
  out vec2 vDir;
  out float vS, vSide, vGust;

  const float TAU = 6.28318530718;
  const int SEG = ${SEG};
  const float INV_SEG = ${(1 / SEG).toFixed(10)};
  const float DPHI = ${DPHI.toFixed(10)};
  const float HALF_DPHI = ${(0.5 * DPHI).toFixed(10)};
  const float CD = ${COS_DPHI.toFixed(10)};
  const float SD = ${SIN_DPHI.toFixed(10)};
  const float POW_MID[${SEG}] = float[${SEG}](${POW_MID.map((v) => v.toFixed(9)).join(', ')});
  const float POW_VERT[${SEG + 1}] = float[${SEG + 1}](${POW_VERT.map((v) => v.toFixed(9)).join(', ')});

  void main() {
    float noiseV = (aRq.y - uRqYMin) * uInvRqYRange;
    float sub = texture(tNoise, vec2(aRq.x * 0.55 - 2.0 * uT, noiseV)).g;
    float gustNoise = texture(tNoise, vec2(aRq.x * 0.5 - uT, noiseV)).b;
    float gust = smoothstep(0.25, 0.9, (0.5 + 0.5 * sin(TAU * 1.6 * aRq.x - TAU * 3.0 * uT)) * gustNoise);
    float amp = (1.05 + 0.6 * gust) * uAmp;
    float own = 0.12 * sin(TAU * 6.0 * uT + aStatic.z) + 0.06 * sin(TAU * 9.0 * uT + aStatic.z * 1.7);

    int seg = int(aStrand.y + 0.5);
    float sHere = aStrand.y * INV_SEG;
    float base = aStatic.x;
    float curl = aStatic.y;
    float stepLen = aGeom.z;
    float phi0 = TAU * (1.25 * aRq.x + 0.3 * aRq.y) - TAU * 3.0 * uT + 2.0 * sub;
    float baseHeading = 0.38 * sub + uLean;

    vec2 pos = aGeom.xy;
    float ws = sin(phi0 + HALF_DPHI);
    float wc = cos(phi0 + HALF_DPHI);
    float raMid = base + curl * (0.5 * INV_SEG);
    float raStep = curl * INV_SEG;
    for (int i = 0; i < SEG; i++) {
      if (i >= seg) break;
      float bend = clamp((0.62 * ws + baseHeading) * amp + own, -1.45, 1.45) * POW_MID[i];
      float ang = raMid + bend;
      pos += vec2(cos(ang), sin(ang)) * stepLen;
      float nws = ws * CD + wc * SD;
      wc = wc * CD - ws * SD;
      ws = nws;
      raMid += raStep;
    }

    float waveHere = sin(phi0 + (0.09 * TAU) * sHere);
    float bendHere = clamp((0.62 * waveHere + baseHeading) * amp + own, -1.45, 1.45) * POW_VERT[seg];
    float restHere = base + curl * sHere;
    float angHere = restHere + bendHere;

    // Closed-form Dirichlet sum of rest-pose segments (zero loop iterations)
    float halfSpan = 0.5 * curl * sHere;
    float halfD = 0.5 * raStep;
    float gain = abs(halfD) > 1e-5 ? sin(halfSpan) / sin(halfD) : float(seg);
    float midAng = base + halfSpan;
    vec2 rest = aGeom.xy + vec2(cos(midAng), sin(midAng)) * (gain * stepLen);

    vec2 dir = vec2(cos(angHere), sin(angHere));
    vec2 rdir = vec2(cos(restHere), sin(restHere));
    float side = aGeom.w * (1.0 - 0.85 * sHere) * aStrand.x;
    pos += vec2(-dir.y, dir.x) * side;
    rest += vec2(-rdir.y, rdir.x) * side;

    vRestUv = rest * uInvRes;
    vDir = dir;
    vS = sHere;
    vSide = aStrand.x;
    vGust = gust;
    gl_Position = vec4(pos * uInvRes * 2.0 - 1.0, aStatic.w, 1.0);
  }`;

const STRAND_COLOR_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tImg, tRelight, tNoise;
  uniform vec3 uHalfVec, uSheen;
  uniform vec2 uSunU, uSunV;
  uniform float uT, uSunVOff;
  in vec2 vRestUv, vDir;
  in float vS, vSide, vGust;
  layout(location = 0) out vec4 outColor;
  void main() {
    float s = clamp(vS, 0.0, 1.0);
    vec3 c = pow(max(texture(tImg, vRestUv).rgb, 0.0), vec3(2.2));
    float rel = texture(tRelight, vRestUv).r;
    vec2 sunUv = vec2(dot(gl_FragCoord.xy, uSunU) - uT, dot(gl_FragCoord.xy, uSunV) + uSunVOff);
    float sun = smoothstep(0.32, 0.72, texture(tNoise, sunUv).r);
    c *= mix(0.72, 1.18, pow(s, 0.6)) * (1.0 - 0.22 * vSide * vSide) * rel
         * mix(vec3(0.74, 0.84, 0.72), vec3(1.25, 1.2, 0.98), sun);

    float th = (dot(vDir, uHalfVec.xy) + 0.55 * uHalfVec.z) * inversesqrt(dot(vDir, vDir) + 0.3025);
    float x = max(0.0, 1.0 - th * th);
    float x2 = x * x;
    float x4 = x2 * x2;
    float x8 = x4 * x4;
    float x16 = x8 * x8;
    float glint = (x16 * x16 * x2 * x) * smoothstep(0.2, 1.0, s);
    vec3 lightCol = vec3(1.0, 0.94, 0.7) * (0.35 + 0.65 * sun);
    c += lightCol * glint * (0.25 + 0.6 * vGust) * (0.3 + (c.r + c.g + c.b) * 2.0);
    c += uSheen * (vGust * sun * s * 0.6);
    outColor = vec4(c, 1.0);
  }`;

const DIR_ONLY_FS = /* glsl */`
  precision highp float;
  in vec2 vDir;
  in float vS;
  layout(location = 0) out vec4 outDir;
  void main() {
    float w = 0.4 + clamp(vS, 0.0, 1.0);
    outDir = vec4(vec2(vDir.x * vDir.x - vDir.y * vDir.y, 2.0 * vDir.x * vDir.y) * w, w, 1.0);
  }`;

const GROUND_COLOR_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tImg, tNoise;
  uniform vec2 uSunU, uSunV;
  uniform float uT, uSunVOff;
  in vec2 vUv;
  layout(location = 0) out vec4 outColor;
  void main() {
    vec2 sunUv = vec2(dot(gl_FragCoord.xy, uSunU) - uT, dot(gl_FragCoord.xy, uSunV) + uSunVOff);
    float sun = smoothstep(0.32, 0.72, texture(tNoise, sunUv).r);
    vec3 c = pow(max(textureLod(tImg, vUv, 1.5).rgb, 0.0), vec3(2.2)) * 0.62
             * mix(vec3(0.74, 0.84, 0.72), vec3(1.25, 1.2, 0.98), sun);
    outColor = vec4(c, 1.0);
  }`;

const ID_VS = STRAND_VS
  .replace('out float vS, vSide, vGust;', 'out float vS, vSide, vGust;\n  flat out int vInstId;')
  .replace('vGust = gust;', 'vGust = gust;\n    vInstId = gl_InstanceID + 1;');

const ID_FS = /* glsl */`
  precision highp float;
  flat in int vInstId;
  layout(location = 0) out vec4 outId;
  void main() {
    int id = vInstId;
    outId = vec4(float(id & 255) / 255.0, float((id >> 8) & 255) / 255.0, float((id >> 16) & 255) / 255.0, 1.0);
  }`;

const SCATTER_VS = /* glsl */`
  precision highp float;
  uniform sampler2D tId;
  uniform int uSampleW, uStride, uVisW, uVisH;
  void main() {
    int px = (gl_InstanceID % uSampleW) * uStride;
    int py = (gl_InstanceID / uSampleW) * uStride;
    vec3 c = texelFetch(tId, ivec2(px, py), 0).rgb;
    int id = int(c.r * 255.0 + 0.5) + (int(c.g * 255.0 + 0.5) << 8) + (int(c.b * 255.0 + 0.5) << 16);
    if (id <= 0) {
      gl_Position = vec4(2.0, 2.0, 0.0, 1.0);
      gl_PointSize = 1.0;
      return;
    }
    float vx = ((float(id % uVisW) + 0.5) / float(uVisW)) * 2.0 - 1.0;
    float vy = ((float(id / uVisW) + 0.5) / float(uVisH)) * 2.0 - 1.0;
    gl_Position = vec4(vx, vy, 0.0, 1.0);
    gl_PointSize = 1.0;
  }`;

const SCATTER_FS = /* glsl */`
  precision highp float;
  layout(location = 0) out vec4 outMask;
  void main() {
    outMask = vec4(1.0);
  }`;

function cullOccludedStrands(renderer, geo, count, uniforms, W, H, cam) {
  const gl = renderer.getContext();
  if (!(gl instanceof WebGL2RenderingContext) || count <= 20000) return count;

  const prevTarget = renderer.getRenderTarget();
  const prevAutoClear = renderer.autoClear;
  const visW = 1024;
  const visH = Math.ceil((count + 1) / visW);
  const stride = 2;
  const sampleW = Math.ceil(W / stride);
  const sampleH = Math.ceil(H / stride);

  const idRT = new THREE.WebGLRenderTarget(W, H, {
    type: THREE.UnsignedByteType, minFilter: THREE.NearestFilter, magFilter: THREE.NearestFilter,
  });
  const visRT = new THREE.WebGLRenderTarget(visW, visH, {
    type: THREE.UnsignedByteType, minFilter: THREE.NearestFilter, magFilter: THREE.NearestFilter,
    depthBuffer: false, stencilBuffer: false,
  });
  const idMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3, uniforms, vertexShader: ID_VS, fragmentShader: ID_FS,
    side: THREE.DoubleSide, depthFunc: THREE.LessDepth,
  });
  const idMesh = new THREE.Mesh(geo, idMat);
  idMesh.frustumCulled = false;
  const idScene = new THREE.Scene();
  idScene.add(idMesh);

  const scatterGeo = new THREE.InstancedBufferGeometry();
  scatterGeo.setAttribute('position', new THREE.Float32BufferAttribute([0, 0, 0], 3));
  scatterGeo.instanceCount = sampleW * sampleH;
  const scatterMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: {
      tId: { value: idRT.texture },
      uSampleW: { value: sampleW },
      uStride: { value: stride },
      uVisW: { value: visW },
      uVisH: { value: visH },
    },
    vertexShader: SCATTER_VS, fragmentShader: SCATTER_FS, depthTest: false, depthWrite: false,
  });
  const scatterPts = new THREE.Points(scatterGeo, scatterMat);
  scatterPts.frustumCulled = false;
  const scatterScene = new THREE.Scene();
  scatterScene.add(scatterPts);

  renderer.setRenderTarget(visRT);
  renderer.setClearColor(0x000000, 0);
  renderer.clear();

  const phases = 12;
  for (let k = 0; k < phases; k++) {
    const t = k / phases;
    uniforms.uT.value = t;
    uniforms.uLean.value = 0.3 * Math.sin(TAU * t);
    renderer.setRenderTarget(idRT);
    renderer.setClearColor(0x000000, 1);
    renderer.clear();
    renderer.render(idScene, cam);

    renderer.setRenderTarget(visRT);
    renderer.autoClear = false;
    renderer.render(scatterScene, cam);
    renderer.autoClear = prevAutoClear;
  }

  const visBuf = new Uint8Array(visW * visH * 4);
  renderer.readRenderTargetPixels(visRT, 0, 0, visW, visH, visBuf);
  renderer.setRenderTarget(prevTarget);
  uniforms.uT.value = 0;
  uniforms.uLean.value = 0;

  idRT.dispose();
  visRT.dispose();
  idMat.dispose();
  scatterMat.dispose();
  scatterGeo.dispose();

  let kept = 0;
  for (let i = 1; i <= count; i++) if (visBuf[i * 4] > 0) kept++;
  if (kept === 0 || kept >= count * 0.95) return count;

  const srcGeom = geo.getAttribute('aGeom').array;
  const srcStatic = geo.getAttribute('aStatic').array;
  const srcRq = geo.getAttribute('aRq').array;
  const dstGeom = new Float32Array(kept * 4);
  const dstStatic = new Float32Array(kept * 4);
  const dstRq = new Float32Array(kept * 2);
  let dst = 0;
  for (let i = 0; i < count; i++) {
    if (!visBuf[(i + 1) * 4]) continue;
    const s4 = i * 4, d4 = dst * 4;
    dstGeom[d4] = srcGeom[s4];
    dstGeom[d4 + 1] = srcGeom[s4 + 1];
    dstGeom[d4 + 2] = srcGeom[s4 + 2];
    dstGeom[d4 + 3] = srcGeom[s4 + 3];
    dstStatic[d4] = srcStatic[s4];
    dstStatic[d4 + 1] = srcStatic[s4 + 1];
    dstStatic[d4 + 2] = srcStatic[s4 + 2];
    dstStatic[d4 + 3] = srcStatic[s4 + 3];
    dstRq[dst * 2] = srcRq[i * 2];
    dstRq[dst * 2 + 1] = srcRq[i * 2 + 1];
    dst++;
  }
  geo.setAttribute('aGeom', new THREE.InstancedBufferAttribute(dstGeom, 4));
  geo.setAttribute('aStatic', new THREE.InstancedBufferAttribute(dstStatic, 4));
  geo.setAttribute('aRq', new THREE.InstancedBufferAttribute(dstRq, 2));
  geo.instanceCount = kept;
  return kept;
}

function strandGeometry(rand, W, H, density, windRad, maps) {
  const count = Math.round(REF_STRANDS * density * (W * H) / (REF_W * REF_H));
  const scale = Math.sqrt((W * H) / (REF_W * REF_H));
  const baseVerts = [];
  for (let i = 0; i <= SEG; i++) baseVerts.push(-1, i, 1, i);
  const index = [];
  for (let i = 0; i < SEG; i++) { const a = i * 2; index.push(a, a + 1, a + 2, a + 1, a + 3, a + 2); }

  const windX = Math.cos(windRad), windY = Math.sin(windRad);
  const aspect = W / H;
  const cols = Math.ceil(Math.sqrt(count * aspect)), rows = Math.ceil(count / cols);
  const invSqrtDens = 1 / Math.sqrt(density);
  const mw = maps.width, mh = maps.height, mdata = maps.data;

  const rawGeom = new Float32Array(count * 4);
  const rawStatic = new Float32Array(count * 4);
  const rawRq = new Float32Array(count * 2);
  const zVals = new Float32Array(count);
  const order = new Uint32Array(count);

  for (let i = 0; i < count; i++) {
    const cx = i % cols, cy = Math.floor(i / cols) % rows;
    const rx = -0.04 + ((cx + rand()) / cols) * 1.06;
    const ry = -0.03 + ((cy + rand()) / rows) * 1.05;
    const lenParam = (48 + 62 * rand()) * scale;
    const widParam = (3.0 + 2.4 * rand()) * scale * invSqrtDens;
    const ownPhase = rand() * TAU;
    const curl = (rand() - 0.5) * 0.6;
    const depth = rand();

    const [mg, mb, ma] = sampleMapBilinear(mdata, mw, mh, rx, ry);
    const svx = mb * 2 - 1, svy = ma * 2 - 1;
    const svLen = Math.hypot(svx, svy);
    let combed = windRad;
    if (svLen > 1e-4) {
      const th = 0.5 * Math.atan2(svy, svx);
      let dx = Math.cos(th), dy = Math.sin(th);
      if (dx * windX + dy * windY < 0) { dx = -dx; dy = -dy; }
      combed = Math.atan2(dy, dx);
    }
    const phFrac = ownPhase * 0.731 - Math.floor(ownPhase * 0.731);
    const scattered = windRad + (phFrac - 0.5) * 0.9;
    const blend = smoothstep(0.04, 0.3, svLen);
    const baseAng = scattered + (combed - scattered) * blend;

    const L = lenParam * (0.8 + 0.5 * mg);
    const z = 0.9 - 0.85 * (0.65 * mg + 0.35 * depth);
    const ix = rx * aspect, iy = ry;
    const rqx = ix * windX + iy * windY;
    const rqy = -ix * windY + iy * windX;

    const o4 = i * 4, o2 = i * 2;
    rawGeom[o4] = rx * W;
    rawGeom[o4 + 1] = ry * H;
    rawGeom[o4 + 2] = L / SEG;
    rawGeom[o4 + 3] = 0.5 * widParam;
    rawStatic[o4] = baseAng;
    rawStatic[o4 + 1] = curl;
    rawStatic[o4 + 2] = ownPhase;
    rawStatic[o4 + 3] = z;
    rawRq[o2] = rqx;
    rawRq[o2 + 1] = rqy;
    zVals[i] = z;
    order[i] = i;
  }

  // Sort strands front-to-back (ascending z) for hardware Early-Z rejection;
  // reverse index tie-break preserves original LEQUAL draw precedence.
  order.sort((a, b) => (zVals[a] - zVals[b]) || (b - a));

  const geomAttr = new Float32Array(count * 4);
  const staticAttr = new Float32Array(count * 4);
  const rqAttr = new Float32Array(count * 2);
  for (let i = 0; i < count; i++) {
    const src = order[i];
    const d4 = i * 4, s4 = src * 4;
    geomAttr[d4] = rawGeom[s4];
    geomAttr[d4 + 1] = rawGeom[s4 + 1];
    geomAttr[d4 + 2] = rawGeom[s4 + 2];
    geomAttr[d4 + 3] = rawGeom[s4 + 3];
    staticAttr[d4] = rawStatic[s4];
    staticAttr[d4 + 1] = rawStatic[s4 + 1];
    staticAttr[d4 + 2] = rawStatic[s4 + 2];
    staticAttr[d4 + 3] = rawStatic[s4 + 3];
    rqAttr[i * 2] = rawRq[src * 2];
    rqAttr[i * 2 + 1] = rawRq[src * 2 + 1];
  }

  const geo = new THREE.InstancedBufferGeometry();
  geo.setIndex(index);
  geo.setAttribute('aStrand', new THREE.Float32BufferAttribute(baseVerts, 2));
  geo.setAttribute('position', new THREE.Float32BufferAttribute(new Float32Array((SEG + 1) * 2 * 3), 3));
  geo.setAttribute('aGeom', new THREE.InstancedBufferAttribute(geomAttr, 4));
  geo.setAttribute('aStatic', new THREE.InstancedBufferAttribute(staticAttr, 4));
  geo.setAttribute('aRq', new THREE.InstancedBufferAttribute(rqAttr, 2));
  geo.instanceCount = count;
  return { geo, count };
}

function computeSunVectors(lightRad, t, outSun, outHalf) {
  const az = lightRad + 0.7 * Math.sin(TAU * t) + 0.15 * Math.sin(TAU * 2.0 * t + 1.3);
  const el = 0.8 + 0.25 * Math.sin(TAU * t + 2.1);
  const sx = Math.cos(az), sy = Math.sin(az), sz = el;
  const invLen = 1 / Math.hypot(sx, sy, sz);
  outSun.set(sx * invLen, sy * invLen, sz * invLen);
  const hx = outSun.x, hy = outSun.y, hz = outSun.z + 1.0;
  const hInv = 1 / Math.hypot(hx, hy, hz);
  outHalf.set(hx * hInv, hy * hInv, hz * hInv);
}

// opts: { image, maps, width, height, wind (rad), light (rad), amp, density }
export function buildField(renderer, opts) {
  const { width: W, height: H } = opts;
  const windX = Math.cos(opts.wind), windY = Math.sin(opts.wind);
  const aspect = W / H;

  // Compute exact rq.y bounds over padded image corners so noise lookup never clips.
  let rqYMin = Infinity, rqYMax = -Infinity;
  for (const ux of [-0.08, 1.10]) for (const uy of [-0.06, 1.08]) {
    const rqy = -(ux * aspect) * windY + uy * windX;
    if (rqy < rqYMin) rqYMin = rqy;
    if (rqy > rqYMax) rqYMax = rqy;
  }
  const rqYRange = Math.max(rqYMax - rqYMin, 1e-4);
  const invRqYRange = 1 / rqYRange;

  const bakeQuadGeo = new THREE.PlaneGeometry(2, 2);
  const bakeQuad = new THREE.Mesh(bakeQuadGeo);
  bakeQuad.frustumCulled = false;
  const bakeScene = new THREE.Scene();
  bakeScene.add(bakeQuad);
  const cam = new THREE.OrthographicCamera(-1, 1, 1, -1, 0, 1);
  const prevTarget = renderer.getRenderTarget();

  // 1. Upload source photo directly (RGBA8, half the bandwidth of HalfFloat).
  const photo = new THREE.Texture(opts.image);
  photo.minFilter = THREE.LinearMipmapLinearFilter;
  photo.generateMipmaps = true;
  photo.needsUpdate = true;

  // 2. Pre-bake all three periodic pfbm fields once into one tileable texture.
  const noiseRT = new THREE.WebGLRenderTarget(NOISE_W, NOISE_H, {
    type: THREE.HalfFloatType,
    minFilter: THREE.LinearFilter,
    magFilter: THREE.LinearFilter,
    wrapS: THREE.RepeatWrapping,
    wrapT: THREE.ClampToEdgeWrapping,
    depthBuffer: false,
    stencilBuffer: false,
  });
  const bakeNoiseMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: {
      uNoiseSize: { value: new THREE.Vector2(NOISE_W, NOISE_H) },
      uRqYMin: { value: rqYMin },
      uRqYRange: { value: rqYRange },
    },
    vertexShader: BAKE_VS, fragmentShader: BAKE_NOISE_FS, depthTest: false, depthWrite: false,
  });
  bakeQuad.material = bakeNoiseMat;
  renderer.setRenderTarget(noiseRT);
  renderer.render(bakeScene, cam);
  bakeNoiseMat.dispose();

  // 3. Pre-bake static terrain normals + baseline light denominator once.
  const mw = opts.maps.width, mh = opts.maps.height;
  const normalRT = new THREE.WebGLRenderTarget(mw, mh, {
    type: THREE.HalfFloatType,
    minFilter: THREE.LinearFilter,
    magFilter: THREE.LinearFilter,
    depthBuffer: false,
    stencilBuffer: false,
  });
  const l0 = new THREE.Vector3(Math.cos(opts.light), Math.sin(opts.light), 0.75).normalize();
  const bakeNormalMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: {
      tMap: { value: opts.maps.tex },
      uPx: { value: new THREE.Vector2(5.0 / W, 5.0 / H) },
      uL0: { value: l0 },
    },
    vertexShader: BAKE_VS, fragmentShader: BAKE_NORMAL_FS, depthTest: false, depthWrite: false,
  });
  bakeQuad.material = bakeNormalMat;
  renderer.setRenderTarget(normalRT);
  renderer.render(bakeScene, cam);
  bakeNormalMat.dispose();

  // 4. Per-frame relight LUT (640 × mh), updated lazily only before strand draw.
  const relightRT = new THREE.WebGLRenderTarget(mw, mh, {
    type: THREE.HalfFloatType,
    minFilter: THREE.LinearFilter,
    magFilter: THREE.LinearFilter,
    depthBuffer: false,
    stencilBuffer: false,
  });
  const sunDir = new THREE.Vector3();
  const halfVec = new THREE.Vector3();
  computeSunVectors(opts.light, 0, sunDir, halfVec);
  const relightMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tNormal: { value: normalRT.texture }, uSunDir: { value: sunDir } },
    vertexShader: BAKE_VS, fragmentShader: RELIGHT_FS, depthTest: false, depthWrite: false,
  });
  renderer.setRenderTarget(prevTarget);

  // Screen-space affine transform: gl_FragCoord.xy → sunPool noise UV
  const sunU = new THREE.Vector2((0.65 * windX) / H, (0.65 * windY) / H);
  const sunV = new THREE.Vector2((-windY * invRqYRange) / H, (windX * invRqYRange) / H);
  const sunVOff = -rqYMin * invRqYRange;

  const uniforms = {
    tImg: { value: photo },
    tRelight: { value: relightRT.texture },
    tNoise: { value: noiseRT.texture },
    uInvRes: { value: new THREE.Vector2(1 / W, 1 / H) },
    uT: { value: 0 },
    uAmp: { value: opts.amp },
    uLean: { value: 0 },
    uRqYMin: { value: rqYMin },
    uInvRqYRange: { value: invRqYRange },
    uHalfVec: { value: halfVec },
    uSheen: { value: new THREE.Vector3(...opts.maps.tint).multiplyScalar(0.36) },
    uSunU: { value: sunU },
    uSunV: { value: sunV },
    uSunVOff: { value: sunVOff },
  };

  const { geo, count: totalCount } = strandGeometry(mulberry32(640), W, H, opts.density, opts.wind, opts.maps);
  const count = cullOccludedStrands(renderer, geo, totalCount, uniforms, W, H, cam);
  const groundGeo = new THREE.PlaneGeometry(2, 2);

  const colorMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3, uniforms, vertexShader: STRAND_VS, fragmentShader: STRAND_COLOR_FS,
    side: THREE.DoubleSide, depthFunc: THREE.LessDepth,
  });
  const dirMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3, uniforms, vertexShader: STRAND_VS, fragmentShader: DIR_ONLY_FS,
    side: THREE.DoubleSide, depthFunc: THREE.LessDepth,
  });
  const groundColorMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3, uniforms, vertexShader: QUAD3_VS, fragmentShader: GROUND_COLOR_FS,
    depthTest: true, depthWrite: false,
  });

  // Draw strands first (front-to-back) and ground last (z = 0.999) so Early-Z
  // rejects both occluded strands and covered undergrowth fragments.
  const scene = new THREE.Scene();
  const strands = new THREE.Mesh(geo, colorMat);
  const ground = new THREE.Mesh(groundGeo, groundColorMat);
  strands.frustumCulled = ground.frustumCulled = false;
  strands.renderOrder = 0;
  ground.renderOrder = 1;
  scene.add(strands, ground);

  let relightDirty = true;
  let lastT = NaN;

  function update(t) {
    if (t === lastT) return;
    lastT = t;
    uniforms.uT.value = t;
    uniforms.uLean.value = 0.3 * Math.sin(TAU * t);
    computeSunVectors(opts.light, t, sunDir, halfVec);
    relightDirty = true;
  }

  function prepareRender() {
    if (!relightDirty) return;
    const saved = renderer.getRenderTarget();
    bakeQuad.material = relightMat;
    renderer.setRenderTarget(relightRT);
    renderer.render(bakeScene, cam);
    renderer.setRenderTarget(saved);
    relightDirty = false;
  }

  function renderDirection(target) {
    strands.material = dirMat;
    ground.visible = false;
    renderer.setRenderTarget(target);
    renderer.setClearColor(0x000000, 0);
    renderer.clear();
    renderer.render(scene, cam);
    strands.material = colorMat;
    ground.visible = true;
  }

  return {
    scene,
    camera: cam,
    count,
    totalCount,
    uniforms,
    update,
    prepareRender,
    renderDirection,
  };
}
