import { GpuUpscaleCapabilities, UpscalingMode } from '../types/protocol';

const SOFTWARE_RENDERER_RE = /swiftshader|llvmpipe|softpipe|microsoft basic render|gdi generic/i;

let cachedCaps: GpuUpscaleCapabilities | null = null;

/** Returns cached GPU capabilities without creating a WebGL context on latency-critical paths. */
export function getCachedGpuUpscaleCapabilities(): GpuUpscaleCapabilities | null {
  return cachedCaps;
}

/** Probes browser WebGL2/GPU capabilities once and reports if hardware shader upscaling is supported. */
export function detectGpuUpscaleCapabilities(): GpuUpscaleCapabilities {
  if (cachedCaps) return cachedCaps;
  if (typeof document === 'undefined') {
    return {
      supported: false,
      hardwareAccelerated: false,
      webgpuAvailable: false,
      maxTextureSize: 0,
      renderer: 'SSR',
    };
  }

  let supported = false;
  let hardwareAccelerated = false;
  let maxTextureSize = 0;
  let renderer = 'Nicht verfügbar';
  const webgpuAvailable = typeof navigator !== 'undefined' && 'gpu' in navigator;

  try {
    const canvas = document.createElement('canvas');
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
    });
    if (gl) {
      maxTextureSize = Number(gl.getParameter(gl.MAX_TEXTURE_SIZE)) || 0;
      const dbg = gl.getExtension('WEBGL_debug_renderer_info');
      const unmasked = dbg ? gl.getParameter(dbg.UNMASKED_RENDERER_WEBGL) : null;
      renderer = String(unmasked || gl.getParameter(gl.RENDERER) || 'WebGL2 GPU');
      hardwareAccelerated = !SOFTWARE_RENDERER_RE.test(renderer);
      supported = maxTextureSize >= 2048;
      // Release probe context cleanly
      gl.getExtension('WEBGL_lose_context')?.loseContext();
    }
  } catch {
    supported = false;
  }

  cachedCaps = { supported, hardwareAccelerated, webgpuAvailable, maxTextureSize, renderer };
  return cachedCaps;
}

/** Resolves effective upscaling mode for the current source/target dimensions and client device capabilities. */
export function resolveEffectiveUpscaleMode(
  requested: UpscalingMode,
  caps: GpuUpscaleCapabilities,
  videoWidth: number,
  videoHeight: number,
  targetWidth: number,
  targetHeight: number
): 'off' | 'cas' | 'lanczos-cas' {
  if (requested === 'off' || !caps.supported) return 'off';
  if (requested === 'cas') return 'cas';
  if (requested === 'lanczos-cas') return 'lanczos-cas';
  // Auto mode: enable GPU upscaling when hardware-accelerated and either upscaling pixels (> 5%) or Retina sharpening helps
  if (!caps.hardwareAccelerated) return 'off';
  if (videoWidth <= 0 || videoHeight <= 0 || targetWidth <= 0 || targetHeight <= 0) return 'off';
  const isUpscaling = targetWidth > videoWidth * 1.05 || targetHeight > videoHeight * 1.05;
  return isUpscaling ? 'lanczos-cas' : 'cas';
}

const VERT_SRC = `#version 300 es
precision highp float;
in vec2 aPos;
out vec2 vUv;
void main() {
  gl_Position = vec4(aPos, 0.0, 1.0);
  vUv = vec2(aPos.x * 0.5 + 0.5, 0.5 - aPos.y * 0.5);
}
`;

// Single-pass Catmull-Rom 16-tap Bicubic Upscaler + Anti-Ringing Contrast-Adaptive Sharpening (CAS)
const FRAG_SRC = `#version 300 es
precision highp float;
uniform sampler2D uTex;
uniform vec2 uTexSize;
uniform int uMode; // 1 = CAS only, 2 = Catmull-Rom Bicubic + CAS
uniform float uSharpness;
in vec2 vUv;
out vec4 fragColor;

float luma(vec3 c) {
  return dot(c, vec3(0.299, 0.587, 0.114));
}

vec4 cubicWeights(float f) {
  float f2 = f * f;
  float f3 = f2 * f;
  // Catmull-Rom spline (a = -0.5) for crisp text edges without ringing
  return vec4(
    -0.5 * f + f2 - 0.5 * f3,
     1.0 - 2.5 * f2 + 1.5 * f3,
     0.5 * f + 2.0 * f2 - 1.5 * f3,
    -0.5 * f2 + 0.5 * f3
  );
}

vec3 sampleBicubic(vec2 uv, vec2 texSize, out vec3 localMin, out vec3 localMax) {
  vec2 invSize = 1.0 / texSize;
  vec2 coord = uv * texSize - 0.5;
  vec2 f = fract(coord);
  vec2 base = (floor(coord) + 0.5) * invSize;

  vec4 wx = cubicWeights(f.x);
  vec4 wy = cubicWeights(f.y);

  vec3 c00 = texture(uTex, base + vec2(-1.0, -1.0) * invSize).rgb;
  vec3 c10 = texture(uTex, base + vec2( 0.0, -1.0) * invSize).rgb;
  vec3 c20 = texture(uTex, base + vec2( 1.0, -1.0) * invSize).rgb;
  vec3 c30 = texture(uTex, base + vec2( 2.0, -1.0) * invSize).rgb;

  vec3 c01 = texture(uTex, base + vec2(-1.0,  0.0) * invSize).rgb;
  vec3 c11 = texture(uTex, base + vec2( 0.0,  0.0) * invSize).rgb;
  vec3 c21 = texture(uTex, base + vec2( 1.0,  0.0) * invSize).rgb;
  vec3 c31 = texture(uTex, base + vec2( 2.0,  0.0) * invSize).rgb;

  vec3 c02 = texture(uTex, base + vec2(-1.0,  1.0) * invSize).rgb;
  vec3 c12 = texture(uTex, base + vec2( 0.0,  1.0) * invSize).rgb;
  vec3 c22 = texture(uTex, base + vec2( 1.0,  1.0) * invSize).rgb;
  vec3 c32 = texture(uTex, base + vec2( 2.0,  1.0) * invSize).rgb;

  vec3 c03 = texture(uTex, base + vec2(-1.0,  2.0) * invSize).rgb;
  vec3 c13 = texture(uTex, base + vec2( 0.0,  2.0) * invSize).rgb;
  vec3 c23 = texture(uTex, base + vec2( 1.0,  2.0) * invSize).rgb;
  vec3 c33 = texture(uTex, base + vec2( 2.0,  2.0) * invSize).rgb;

  // Anti-ringing neighborhood bounds from inner 2x2 texels
  localMin = min(min(c11, c21), min(c12, c22));
  localMax = max(max(c11, c21), max(c12, c22));

  vec3 row0 = c00 * wx.x + c10 * wx.y + c20 * wx.z + c30 * wx.w;
  vec3 row1 = c01 * wx.x + c11 * wx.y + c21 * wx.z + c31 * wx.w;
  vec3 row2 = c02 * wx.x + c12 * wx.y + c22 * wx.z + c32 * wx.w;
  vec3 row3 = c03 * wx.x + c13 * wx.y + c23 * wx.z + c33 * wx.w;

  vec3 res = row0 * wy.x + row1 * wy.y + row2 * wy.z + row3 * wy.w;
  return clamp(res, localMin, localMax);
}

void main() {
  vec2 invSize = 1.0 / max(uTexSize, vec2(1.0));
  vec3 mn;
  vec3 mx;
  vec3 center = (uMode == 2)
    ? sampleBicubic(vUv, uTexSize, mn, mx)
    : texture(uTex, vUv).rgb;

  vec3 n = texture(uTex, vUv + vec2(0.0, -invSize.y)).rgb;
  vec3 s = texture(uTex, vUv + vec2(0.0,  invSize.y)).rgb;
  vec3 w = texture(uTex, vUv + vec2(-invSize.x, 0.0)).rgb;
  vec3 e = texture(uTex, vUv + vec2( invSize.x, 0.0)).rgb;

  vec3 minNbr = min(center, min(min(n, s), min(w, e)));
  vec3 maxNbr = max(center, max(max(n, s), max(w, e)));

  // Contrast-Adaptive Sharpening (CAS-style adaptive negative lobe)
  float amp = clamp(min(luma(minNbr), 1.0 - luma(maxNbr)) / max(luma(maxNbr), 1e-4), 0.0, 1.0);
  float weight = -sqrt(amp) * mix(0.04, 0.19, clamp(uSharpness, 0.0, 1.0));
  vec3 sharpened = (center + (n + s + w + e) * weight) / (1.0 + 4.0 * weight);
  fragColor = vec4(clamp(sharpened, minNbr, maxNbr), 1.0);
}
`;

export class WebGL2GpuUpscaler {
  private gl: WebGL2RenderingContext;
  private program: WebGLProgram;
  private texture: WebGLTexture;
  private vao: WebGLVertexArrayObject;
  private uTexSizeLoc: WebGLUniformLocation | null;
  private uModeLoc: WebGLUniformLocation | null;
  private uSharpnessLoc: WebGLUniformLocation | null;
  private disposed = false;

  constructor(canvas: HTMLCanvasElement) {
    const gl = canvas.getContext('webgl2', {
      alpha: false,
      antialias: false,
      depth: false,
      stencil: false,
      preserveDrawingBuffer: false,
    });
    if (!gl) {
      throw new Error('WebGL2 nicht verfügbar');
    }
    this.gl = gl;

    const vs = compileShader(gl, gl.VERTEX_SHADER, VERT_SRC);
    const fs = compileShader(gl, gl.FRAGMENT_SHADER, FRAG_SRC);
    const prog = gl.createProgram();
    if (!prog) throw new Error('WebGLProgram konnte nicht erstellt werden');
    gl.attachShader(prog, vs);
    gl.attachShader(prog, fs);
    gl.linkProgram(prog);
    gl.deleteShader(vs);
    gl.deleteShader(fs);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      const msg = gl.getProgramInfoLog(prog) || 'Link-Fehler';
      gl.deleteProgram(prog);
      throw new Error(msg);
    }
    this.program = prog;

    const vao = gl.createVertexArray();
    if (!vao) throw new Error('VAO Fehler');
    this.vao = vao;
    gl.bindVertexArray(vao);

    const vbo = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, vbo);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1]), gl.STATIC_DRAW);
    const loc = gl.getAttribLocation(prog, 'aPos');
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);

    const tex = gl.createTexture();
    if (!tex) throw new Error('Texture Fehler');
    this.texture = tex;
    gl.bindTexture(gl.TEXTURE_2D, tex);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);

    this.uTexSizeLoc = gl.getUniformLocation(prog, 'uTexSize');
    this.uModeLoc = gl.getUniformLocation(prog, 'uMode');
    this.uSharpnessLoc = gl.getUniformLocation(prog, 'uSharpness');
  }

  renderFrame(
    video: HTMLVideoElement,
    targetW: number,
    targetH: number,
    mode: 'cas' | 'lanczos-cas',
    sharpness = 0.72
  ): void {
    if (this.disposed) return;
    const vw = video.videoWidth;
    const vh = video.videoHeight;
    if (vw <= 0 || vh <= 0 || targetW <= 0 || targetH <= 0) return;

    const { gl } = this;
    const canvas = gl.canvas as HTMLCanvasElement;
    if (canvas.width !== targetW || canvas.height !== targetH) {
      canvas.width = targetW;
      canvas.height = targetH;
    }

    gl.viewport(0, 0, targetW, targetH);
    gl.useProgram(this.program);
    gl.bindVertexArray(this.vao);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, this.texture);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);

    gl.uniform2f(this.uTexSizeLoc, vw, vh);
    gl.uniform1i(this.uModeLoc, mode === 'lanczos-cas' ? 2 : 1);
    gl.uniform1f(this.uSharpnessLoc, sharpness);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    try {
      this.gl.deleteTexture(this.texture);
      this.gl.deleteVertexArray(this.vao);
      this.gl.deleteProgram(this.program);
      this.gl.getExtension('WEBGL_lose_context')?.loseContext();
    } catch {
      // ignore
    }
  }
}

function compileShader(gl: WebGL2RenderingContext, type: number, src: string): WebGLShader {
  const s = gl.createShader(type);
  if (!s) throw new Error('Shader Fehler');
  gl.shaderSource(s, src);
  gl.compileShader(s);
  if (!gl.getShaderParameter(s, gl.COMPILE_STATUS)) {
    const info = gl.getShaderInfoLog(s) || 'Compile Fehler';
    gl.deleteShader(s);
    throw new Error(info);
  }
  return s;
}
