import { describe, expect, it } from 'vitest';
import { resolveEffectiveUpscaleMode } from './gpuUpscaler';
import { GpuUpscaleCapabilities } from '../types/protocol';

const HW_CAPS: GpuUpscaleCapabilities = {
  supported: true,
  hardwareAccelerated: true,
  webgpuAvailable: true,
  maxTextureSize: 16384,
  renderer: 'Apple GPU',
};

const SW_CAPS: GpuUpscaleCapabilities = {
  supported: true,
  hardwareAccelerated: false,
  webgpuAvailable: false,
  maxTextureSize: 8192,
  renderer: 'Google SwiftShader',
};

const UNSUPPORTED_CAPS: GpuUpscaleCapabilities = {
  supported: false,
  hardwareAccelerated: false,
  webgpuAvailable: false,
  maxTextureSize: 0,
  renderer: 'Nicht verfügbar',
};

describe('gpuUpscaler capability resolution', () => {
  it('auto enables lanczos-cas when target display exceeds video dimensions on hardware GPU', () => {
    expect(resolveEffectiveUpscaleMode('auto', HW_CAPS, 1728, 1080, 2560, 1600)).toBe('lanczos-cas');
  });

  it('auto falls back to lightweight cas sharpening when pixel dimensions match 1:1', () => {
    expect(resolveEffectiveUpscaleMode('auto', HW_CAPS, 1728, 1080, 1728, 1080)).toBe('cas');
  });

  it('auto disables upscaling on software-only renderers', () => {
    expect(resolveEffectiveUpscaleMode('auto', SW_CAPS, 1728, 1080, 2560, 1600)).toBe('off');
  });

  it('turns off when device lacks WebGL2 support even if user requested upscaling', () => {
    expect(resolveEffectiveUpscaleMode('lanczos-cas', UNSUPPORTED_CAPS, 1728, 1080, 2560, 1600)).toBe('off');
  });
});
