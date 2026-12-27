export type ResolutionPreset = 'auto' | '720p' | '1080p' | '1440p' | '4k';
export type FpsOption = 'auto' | 30 | 60 | 90 | 120;
export type BitrateMode = 'auto' | 'manual';
export type StreamingMode = 'low-latency' | 'balanced' | 'high-quality';
export type ControlMode = 'smart' | 'manual';
export type StreamingProfile = 'smart' | 'remote-work' | 'gaming' | 'high-quality';
export type CodecPreference = 'auto' | 'h264' | 'h264-baseline' | 'vp9' | 'av1' | 'vp8' | 'hevc';
export type UpscalingMode = 'auto' | 'off' | 'cas' | 'lanczos-cas';
export type DeviceType = 'ipad' | 'iphone' | 'mac' | 'windows' | 'other';

export interface SmartStreamingOptions {
  enabled: boolean;
  autoResolution: boolean;
  autoFps: boolean;
  autoBitrate: boolean;
  contentAware: boolean;
}

export interface SmartStreamingHostState {
  enabled: boolean;
  active: boolean;
  qualityTierLabel: string;
  networkGradeLabel: string;
  sceneLabel: string;
  targetBitrateKbps: number;
  measuredBandwidthKbps: number;
  targetWidth: number;
  targetHeight: number;
  targetFps: number;
  adaptationCount: number;
  lastAdjustmentSummary: string;
  lastAdjustmentReason: string;
  protocolVersion: number;
}

export interface ClientTelemetryPayload {
  protocolVersion: number;
  timestampMs: number;
  fps: number;
  decodeTimeMs: number;
  framesDropped: number;
  rttMs?: number;
  jitterMs: number;
  jitterBufferDelayMs: number;
  packetLossPct?: number;
  measuredBitrateKbps: number;
  availableDownlinkKbps?: number;
}

export interface GpuUpscaleCapabilities {
  supported: boolean;
  hardwareAccelerated: boolean;
  webgpuAvailable: boolean;
  maxTextureSize: number;
  renderer: string;
}

export interface StreamConfig {
  profile: StreamingProfile;
  resolution: ResolutionPreset;
  fps: FpsOption;
  bitrateMode: BitrateMode;
  manualBitrateKbps: number;
  streamingMode: StreamingMode;
  codec: CodecPreference;
  upscaling: UpscalingMode;
  hardwareEncoding: boolean;
  touchMode: boolean;
  hideRemoteCursor?: boolean;
  performanceOverlay: boolean;
  pointerLock: boolean;
  mapCtrlToCmd: boolean;
  unicodeTextMode: boolean;
  smartStreaming: SmartStreamingOptions;
}

export interface ClientCapabilities {
  maxWidth: number;
  maxHeight: number;
  dpr: number;
  refreshRateHz: number;
  supportsHevc: boolean;
  supportsH264: boolean;
  supportsPointerLock: boolean;
  touchCapable: boolean;
  protocolVersion: number;
  features: string[];
  gpuUpscaleSupported: boolean;
  gpuHardwareAccelerated: boolean;
}

export interface DisplayInfo {
  id: number;
  name: string;
  width: number;
  height: number;
  scaleFactor: number;
  refreshRateHz: number;
  isMain: boolean;
}

export interface HostCapabilities {
  supportedResolutions: ResolutionPreset[];
  supportedFps: number[];
  maxRefreshRateHz: number;
  hardwareH264: boolean;
  hardwareHevc: boolean;
  hevcWebRtcSupported: boolean;
  supportedWebRtcCodecs: string[];
  displays: DisplayInfo[];
}

export interface RemoteAccessStatus {
  tailscaleInstalled: boolean;
  tailscaleRunning: boolean;
  tailscaleDnsName: string | null;
  tailscaleUrl: string | null;
  funnelActive: boolean;
  cloudflaredInstalled: boolean;
  recommendedFunnelCommand: string;
}

export interface HostPublicInfo {
  hostName: string;
  macModel: string;
  macOSVersion: string;
  version: string;
  protocolVersion?: number;
  supportedFeatures?: string[];
  online: boolean;
  requiresApproval: boolean;
  authConfigured?: boolean;
  passkeyCount?: number;
  allowLocalPin?: boolean;
  screenRecordingGranted: boolean;
  accessibilityGranted: boolean;
  activeSessionsCount: number;
  capabilities: HostCapabilities;
  urls: {
    http?: string;
    https?: string;
    mdns?: string;
  };
  remoteAccess?: RemoteAccessStatus;
  iceServers: RTCIceServer[];
}

export interface AuthStatusInfo {
  configured: boolean;
  username: string;
  authenticated: boolean;
  preAuthActive: boolean;
  passkeyCount: number;
  requiresPasskey: boolean;
  allowLocalPin: boolean;
  rpId: string;
  isSecureContext: boolean;
  session?: {
    id: string;
    deviceName: string;
    clientIP: string;
    createdAt: number;
    expiresAt: number;
    untrustedDevice: boolean;
  };
}

export interface PublicSessionInfo {
  id: string;
  deviceName: string;
  userAgent: string;
  clientIP: string;
  createdAt: number;
  lastSeenAt: number;
  expiresAt: number;
  durationSec: number;
  isCurrent: boolean;
  untrustedDevice: boolean;
}

export interface PublicPasskeyInfo {
  id: string;
  label: string;
  transports: string[];
  createdAt: number;
  lastUsedAt?: number | null;
}

export interface HostStatsPayload {
  type: 'host_stats';
  captureFps: number;
  encodedFps: number;
  encodeTimeMs: number;
  targetBitrateKbps: number;
  width: number;
  height: number;
  codec: string;
  hardwareAccelerated: boolean;
  cpuUsagePct: number;
  droppedCaptureFrames: number;
  activeResolutionLabel: string;
  adaptiveScaleFactor: number;
  smartStreaming?: SmartStreamingHostState;
}

export interface PerformanceMetrics {
  fps: number;
  captureFps: number;
  bitrateKbps: number;
  targetBitrateKbps: number;
  width: number;
  height: number;
  rttMs: number;
  jitterMs: number;
  jitterBufferDelayMs?: number;
  decodeTimeMs: number;
  decoderImplementation: string;
  encodeTimeMs: number;
  estimatedLatencyMs: number;
  packetLossPct: number;
  framesDropped: number;
  codec: string;
  hardwareAccelerated: boolean;
  networkQuality: 'excellent' | 'good' | 'fair' | 'poor';
  iceCandidateType: string;
  cpuUsagePct: number;
  upscaleLabel?: string;
  smartStreaming?: SmartStreamingHostState;
}

export interface BenchmarkResult {
  profile: StreamingProfile;
  label: string;
  avgFps: number;
  minFps: number;
  fpsStabilityPct: number;
  avgRttMs: number;
  avgJitterMs: number;
  avgPacketLossPct: number;
  avgLatencyMs: number;
  avgBitrateKbps: number;
  avgEncodeTimeMs: number;
  avgDecodeTimeMs: number;
  framesDroppedDelta: number;
  adaptationCount: number;
  resolution: string;
  transport: string;
}

export type ConnectionPhase =
  | 'disconnected'
  | 'authenticating'
  | 'awaiting_approval'
  | 'negotiating'
  | 'connected'
  | 'reconnecting'
  | 'error';

export type SignalingIncoming =
  | { type: 'auth_ok'; sessionToken: string; hostInfo: HostPublicInfo }
  | { type: 'auth_error'; message: string }
  | { type: 'awaiting_approval'; message: string }
  | { type: 'approval_denied'; message: string }
  | { type: 'offer'; sdp: string }
  | { type: 'ice_candidate'; candidate: string; sdpMid: string | null; sdpMLineIndex: number }
  | { type: 'host_status'; hostInfo: HostPublicInfo }
  | { type: 'session_terminated'; reason: string }
  | { type: 'error'; message: string };

export const BINARY_INPUT = {
  MOUSE_MOVE_ABS: 0x01,
  MOUSE_MOVE_REL: 0x02,
  MOUSE_BUTTON: 0x03,
  WHEEL: 0x04,
  PING: 0x05,
  PONG: 0x85,
} as const;
