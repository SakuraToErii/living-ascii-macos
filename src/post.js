// Strands render into a 4× MSAA HalfFloat colour target (fits on-chip tile
// memory without MRT spill). 'flow' grades it to the canvas; 'ascii' adds a
// lightweight 1× direction pass and either reduces into the GPU loop cache or
// draws directly from a cached TEXTURE_2D_ARRAY layer in a single pass.
import * as THREE from 'three';
import { AsciiStrokes } from './ascii.js';

const FINAL_VS = /* glsl */`
  out vec2 vUv;
  void main() {
    vUv = position.xy * 0.5 + 0.5;
    gl_Position = vec4(position.xy, 0.0, 1.0);
  }`;

const FINAL_FS = /* glsl */`
  precision highp float;
  uniform sampler2D tScene;
  uniform float uFrame;
  in vec2 vUv;
  layout(location = 0) out vec4 fragColor;
  float hash(vec2 p) { p = fract(p * vec2(123.34, 456.21)); p += dot(p, p + 45.32); return fract(p.x * p.y); }
  void main() {
    vec3 c = pow(max(texture(tScene, vUv).rgb, 0.0), vec3(1.0 / 2.2));
    float l = dot(c, vec3(0.2126, 0.7152, 0.0722));
    c = mix(vec3(l), c, 1.2) * 1.06;
    vec2 v = (vUv - 0.5) * vec2(1.15, 0.85);
    c *= 1.0 - 0.22 * pow(clamp(dot(v, v) * 2.4, 0.0, 1.0), 1.6);
    c += (hash(gl_FragCoord.xy + uFrame * 17.31) - 0.5) * 0.02;
    fragColor = vec4(clamp(c, 0.0, 1.0), 1.0);
  }`;

export function makePost(renderer, W, H, field, { loopSeconds = 0, scale = 1 } = {}) {
  const rt = new THREE.WebGLRenderTarget(W, H, { type: THREE.HalfFloatType, samples: 4 });
  const dirRT = new THREE.WebGLRenderTarget(W, H, { type: THREE.HalfFloatType });
  let ascii = new AsciiStrokes(renderer, W, H, { scale });
  if (loopSeconds > 0) ascii.initCache(loopSeconds);

  const finalMat = new THREE.ShaderMaterial({
    glslVersion: THREE.GLSL3,
    uniforms: { tScene: { value: rt.texture }, uFrame: { value: 0 } },
    vertexShader: FINAL_VS,
    fragmentShader: FINAL_FS,
    depthTest: false,
    depthWrite: false,
  });
  const quadScene = new THREE.Scene();
  const triGeo = new THREE.BufferGeometry();
  triGeo.setAttribute('position', new THREE.Float32BufferAttribute([-1, -1, 0, 3, -1, 0, -1, 3, 0], 3));
  const quad = new THREE.Mesh(triGeo, finalMat);
  quad.frustumCulled = false;
  quadScene.add(quad);
  const cam = new THREE.OrthographicCamera(-1, 1, 1, -1, 0, 1);

  let warmCursor = 0;
  let cacheVersion = 0;

  function renderColorPass() {
    field.prepareRender();
    renderer.setRenderTarget(rt);
    renderer.setClearColor(0x000000, 1);
    renderer.clear();
    renderer.render(field.scene, field.camera);
  }

  return {
    rt,
    get ascii() { return ascii; },
    renderScene(frame) {
      finalMat.uniforms.uFrame.value = frame % 997;
      renderColorPass();
    },
    output(mode, style = 'pixel') {
      if (mode === 'ascii') {
        field.renderDirection(dirRT);
        ascii.render(rt.texture, dirRT.texture, style);
        return;
      }
      renderer.setRenderTarget(null);
      renderer.render(quadScene, cam);
    },
    renderAsciiLive(t, style = 'pixel') {
      const layers = ascii.cacheLayers;
      if (!layers) {
        field.update(t);
        renderColorPass();
        field.renderDirection(dirRT);
        ascii.render(rt.texture, dirRT.texture, style);
        return false;
      }
      const layer = ((Math.floor(t * layers) % layers) + layers) % layers;
      if (!ascii.hasCachedLayer(layer)) {
        field.update(layer / layers);
        renderColorPass();
        field.renderDirection(dirRT);
        ascii.bakeLayer(rt.texture, dirRT.texture, layer);
        ascii.drawLayer(layer, style);
        return false;
      }
      ascii.drawLayer(layer, style);
      return true;
    },
    warmOneAsciiLayer() {
      const layers = ascii.cacheLayers;
      if (!layers || ascii.cachedCount >= layers) return false;
      for (let i = 0; i < layers; i++) {
        const layer = (warmCursor + i) % layers;
        if (!ascii.hasCachedLayer(layer)) {
          warmCursor = (layer + 1) % layers;
          field.update(layer / layers);
          renderColorPass();
          field.renderDirection(dirRT);
          ascii.bakeLayer(rt.texture, dirRT.texture, layer);
          return true;
        }
      }
      return false;
    },
    setScale(nextScale) {
      const clamped = Math.max(1, Math.min(4, Math.round(nextScale)));
      if (clamped === ascii.scale) return clamped;
      ascii.dispose();
      ascii = new AsciiStrokes(renderer, W, H, { scale: clamped });
      if (loopSeconds > 0) ascii.initCache(loopSeconds);
      warmCursor = 0;
      cacheVersion++;
      return clamped;
    },
    invalidateCache() {
      ascii.invalidateCache();
      warmCursor = 0;
      cacheVersion++;
    },
    get cacheVersion() { return cacheVersion; },
  };
}
