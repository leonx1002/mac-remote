import {
  ClientTelemetryPayload,
  HostPublicInfo,
  SmartStreamingOptions,
  StreamConfig,
  StreamingProfile,
} from '../types/protocol';

export const CLIENT_PROTOCOL_VERSION = 2;
export const SMART_STREAMING_FEATURE = 'smart-streaming-v1';

export const DEFAULT_SMART_OPTIONS: SmartStreamingOptions = {
  enabled: true,
  autoResolution: true,
  autoFps: true,
  autoBitrate: true,
  contentAware: true,
};

const VALID_PROFILES: ReadonlySet<StreamingProfile> = new Set([
  'smart',
  'remote-work',
  'gaming',
  'high-quality',
]);

export function isHostSmartStreamingSupported(hostInfo: HostPublicInfo | null | undefined): boolean {
  if (!hostInfo) return false;
  if (Array.isArray(hostInfo.supportedFeatures)) {
    return hostInfo.supportedFeatures.includes(SMART_STREAMING_FEATURE);
  }
  return (hostInfo.protocolVersion ?? 1) >= 2;
}

export function normalizeStreamConfig(
  raw: Partial<StreamConfig> | null | undefined,
  base: StreamConfig
): StreamConfig {
  if (!raw || typeof raw !== 'object') return base;
  const profile: StreamingProfile = VALID_PROFILES.has(raw.profile as StreamingProfile)
    ? (raw.profile as StreamingProfile)
    : base.profile;

  const rawSmart = raw.smartStreaming;
  const smartStreaming: SmartStreamingOptions = {
    enabled:
      typeof rawSmart?.enabled === 'boolean'
        ? rawSmart.enabled
        : profile === 'smart',
    autoResolution:
      typeof rawSmart?.autoResolution === 'boolean'
        ? rawSmart.autoResolution
        : base.smartStreaming.autoResolution,
    autoFps:
      typeof rawSmart?.autoFps === 'boolean'
        ? rawSmart.autoFps
        : base.smartStreaming.autoFps,
    autoBitrate:
      typeof rawSmart?.autoBitrate === 'boolean'
        ? rawSmart.autoBitrate
        : base.smartStreaming.autoBitrate,
    contentAware:
      typeof rawSmart?.contentAware === 'boolean'
        ? rawSmart.contentAware
        : base.smartStreaming.contentAware,
  };

  const manualBitrate =
    typeof raw.manualBitrateKbps === 'number' && Number.isFinite(raw.manualBitrateKbps)
      ? Math.max(1000, Math.min(50000, Math.round(raw.manualBitrateKbps)))
      : base.manualBitrateKbps;

  return {
    ...base,
    ...raw,
    profile,
    manualBitrateKbps: manualBitrate,
    smartStreaming,
  };
}

export function buildHostStreamPayload(cfg: StreamConfig, hostSupportsSmart: boolean) {
  const smartEnabled = Boolean(cfg.smartStreaming?.enabled) && hostSupportsSmart;
  const profile = !hostSupportsSmart && cfg.profile === 'smart' ? 'remote-work' : cfg.profile;

  return {
    profile,
    resolution: cfg.resolution,
    fps: String(cfg.fps),
    bitrateMode: cfg.bitrateMode,
    manualBitrateKbps: Math.max(1000, Math.min(50000, Math.round(cfg.manualBitrateKbps || 14000))),
    streamingMode: cfg.streamingMode,
    codec: cfg.codec,
    hardwareEncoding: Boolean(cfg.hardwareEncoding),
    hideRemoteCursor: Boolean(cfg.hideRemoteCursor),
    ...(hostSupportsSmart
      ? {
          smartStreaming: {
            enabled: smartEnabled,
            autoResolution: Boolean(cfg.smartStreaming?.autoResolution ?? true),
            autoFps: Boolean(cfg.smartStreaming?.autoFps ?? true),
            autoBitrate: Boolean(cfg.smartStreaming?.autoBitrate ?? true),
            contentAware: Boolean(cfg.smartStreaming?.contentAware ?? true),
          },
        }
      : {}),
  };
}

export function sanitizeClientTelemetry(raw: Partial<ClientTelemetryPayload>): ClientTelemetryPayload | null {
  const isPlausible = (v: unknown, min: number, max: number): v is number =>
    typeof v === 'number' && Number.isFinite(v) && v >= min && v <= max;

  if (!isPlausible(raw.fps, 0, 240)) return null;
  if (!isPlausible(raw.decodeTimeMs, 0, 2500)) return null;
  if (!isPlausible(raw.framesDropped, 0, 10_000_000)) return null;
  if (!isPlausible(raw.jitterMs, 0, 5000)) return null;
  if (!isPlausible(raw.jitterBufferDelayMs, 0, 5000)) return null;
  if (!isPlausible(raw.measuredBitrateKbps, 0, 300_000)) return null;

  const rttMs = raw.rttMs !== undefined ? (isPlausible(raw.rttMs, 0, 15_000) ? raw.rttMs : undefined) : undefined;
  const packetLossPct =
    raw.packetLossPct !== undefined
      ? isPlausible(raw.packetLossPct, 0, 100)
        ? raw.packetLossPct
        : undefined
      : undefined;
  const availableDownlinkKbps =
    raw.availableDownlinkKbps !== undefined
      ? isPlausible(raw.availableDownlinkKbps, 0, 500_000)
        ? raw.availableDownlinkKbps
        : undefined
      : undefined;

  return {
    protocolVersion: CLIENT_PROTOCOL_VERSION,
    timestampMs: Date.now(),
    fps: Math.round(raw.fps * 10) / 10,
    decodeTimeMs: Math.round(raw.decodeTimeMs * 10) / 10,
    framesDropped: Math.round(raw.framesDropped),
    ...(rttMs !== undefined ? { rttMs: Math.round(rttMs * 10) / 10 } : {}),
    jitterMs: Math.round(raw.jitterMs * 10) / 10,
    jitterBufferDelayMs: Math.round(raw.jitterBufferDelayMs * 10) / 10,
    ...(packetLossPct !== undefined ? { packetLossPct: Math.round(packetLossPct * 10) / 10 } : {}),
    measuredBitrateKbps: Math.round(raw.measuredBitrateKbps),
    ...(availableDownlinkKbps !== undefined
      ? { availableDownlinkKbps: Math.round(availableDownlinkKbps) }
      : {}),
  };
}

export function calculateFpsStabilityPct(fpsSamples: number[]): number {
  const valid = fpsSamples.filter((v) => typeof v === 'number' && Number.isFinite(v) && v >= 0);
  if (valid.length <= 1) return 100;
  const mean = valid.reduce((a, b) => a + b, 0) / valid.length;
  if (mean <= 1) return 0;
  const variance = valid.reduce((sum, v) => sum + (v - mean) * (v - mean), 0) / valid.length;
  const cv = Math.sqrt(variance) / mean;
  const stability = Math.max(0, Math.min(100, 100 - cv * 140));
  return Math.round(stability * 10) / 10;
}
