import { describe, expect, it } from 'vitest';
import {
  buildHostStreamPayload,
  calculateFpsStabilityPct,
  DEFAULT_SMART_OPTIONS,
  isHostSmartStreamingSupported,
  normalizeStreamConfig,
  sanitizeClientTelemetry,
} from './smartStreaming';
import { HostPublicInfo, StreamConfig } from '../types/protocol';

const BASE_CONFIG: StreamConfig = {
  profile: 'smart',
  resolution: 'auto',
  fps: 'auto',
  bitrateMode: 'auto',
  manualBitrateKbps: 14000,
  streamingMode: 'low-latency',
  codec: 'h264',
  upscaling: 'auto',
  hardwareEncoding: true,
  touchMode: false,
  performanceOverlay: true,
  pointerLock: false,
  mapCtrlToCmd: false,
  unicodeTextMode: false,
  smartStreaming: { ...DEFAULT_SMART_OPTIONS },
};

describe('smartStreaming utilities', () => {
  it('detects Smart Streaming feature negotiation and handles legacy hosts safely', () => {
    const modernHost = {
      protocolVersion: 2,
      supportedFeatures: ['smart-streaming-v1', 'gpu-upscale-v1'],
    } as HostPublicInfo;
    const legacyHost = {
      version: '2.4.0',
    } as HostPublicInfo;

    expect(isHostSmartStreamingSupported(modernHost)).toBe(true);
    expect(isHostSmartStreamingSupported(legacyHost)).toBe(false);

    const legacyPayload = buildHostStreamPayload(BASE_CONFIG, false);
    expect(legacyPayload.profile).toBe('remote-work');
    expect('smartStreaming' in legacyPayload).toBe(false);

    const smartPayload = buildHostStreamPayload(BASE_CONFIG, true);
    expect(smartPayload.profile).toBe('smart');
    expect(smartPayload.smartStreaming?.enabled).toBe(true);
  });

  it('normalizes legacy configs and enforces bitrate safety bounds', () => {
    const migrated = normalizeStreamConfig(
      { profile: 'gaming', manualBitrateKbps: 999_999 } as Partial<StreamConfig>,
      BASE_CONFIG
    );
    expect(migrated.profile).toBe('gaming');
    expect(migrated.smartStreaming.enabled).toBe(false);
    expect(migrated.manualBitrateKbps).toBe(50000);

    const lowClamped = normalizeStreamConfig({ manualBitrateKbps: 10 }, BASE_CONFIG);
    expect(lowClamped.manualBitrateKbps).toBe(1000);
  });

  it('sanitizes valid client telemetry and rejects corrupt/implausible values', () => {
    const valid = sanitizeClientTelemetry({
      fps: 59.9,
      decodeTimeMs: 4.2,
      framesDropped: 1,
      rttMs: 12.4,
      jitterMs: 2.1,
      jitterBufferDelayMs: 6.5,
      packetLossPct: 0.2,
      measuredBitrateKbps: 8400,
      availableDownlinkKbps: 22000,
    });
    expect(valid).not.toBeNull();
    expect(valid?.protocolVersion).toBe(2);
    expect(valid?.fps).toBe(59.9);

    expect(
      sanitizeClientTelemetry({
        fps: 999, // impossible
        decodeTimeMs: 4,
        framesDropped: 0,
        jitterMs: 1,
        jitterBufferDelayMs: 1,
        measuredBitrateKbps: 5000,
      })
    ).toBeNull();

    expect(
      sanitizeClientTelemetry({
        fps: Number.NaN,
        decodeTimeMs: -5,
        framesDropped: 0,
        jitterMs: 1,
        jitterBufferDelayMs: 1,
        measuredBitrateKbps: 5000,
      })
    ).toBeNull();
  });

  it('computes FPS stability percentage accurately', () => {
    expect(calculateFpsStabilityPct([60, 60, 60, 60, 60])).toBe(100);
    const unstable = calculateFpsStabilityPct([60, 20, 58, 15, 60, 24]);
    expect(unstable).toBeLessThan(70);
    expect(unstable).toBeGreaterThanOrEqual(0);
  });
});
