import { useCallback, useEffect, useRef, useState } from 'react';
import {
  AuthStatusInfo,
  ClientCapabilities,
  ConnectionPhase,
  DeviceType,
  HostPublicInfo,
  HostStatsPayload,
  PerformanceMetrics,
  PublicPasskeyInfo,
  PublicSessionInfo,
  SignalingIncoming,
  StreamConfig,
  StreamingProfile,
} from '../types/protocol';
import { decodePong, encodePing } from '../utils/binaryInput';
import { getCachedGpuUpscaleCapabilities } from '../utils/gpuUpscaler';
import {
  buildHostStreamPayload,
  CLIENT_PROTOCOL_VERSION,
  DEFAULT_SMART_OPTIONS,
  isHostSmartStreamingSupported,
  normalizeStreamConfig,
  sanitizeClientTelemetry,
} from '../utils/smartStreaming';
import { performPasskeyLogin, performPasskeyRegistration } from '../utils/webauthn';

const CONFIG_STORAGE_KEY = 'macremote.streamConfig';

interface LowLatencyReceiver extends RTCRtpReceiver {
  playoutDelayHint?: number;
}

export function detectDeviceType(): DeviceType {
  const ua = navigator.userAgent || '';
  const touchPoints = navigator.maxTouchPoints || 0;
  if (/iPad/i.test(ua) || (/Macintosh/i.test(ua) && touchPoints > 1)) return 'ipad';
  if (/iPhone|iPod/i.test(ua)) return 'iphone';
  if (/Macintosh/i.test(ua)) return 'mac';
  if (/Windows/i.test(ua)) return 'windows';
  return 'other';
}

export function getDeviceLabel(): string {
  const type = detectDeviceType();
  const browser = /Edg\//.test(navigator.userAgent)
    ? 'Edge'
    : /Chrome\//.test(navigator.userAgent)
      ? 'Chrome'
      : /Safari\//.test(navigator.userAgent)
        ? 'Safari'
        : 'Browser';
  const osLabel =
    type === 'ipad'
      ? 'iPad'
      : type === 'iphone'
        ? 'iPhone'
        : type === 'mac'
          ? 'Mac'
          : type === 'windows'
            ? 'Windows'
            : 'Gerät';
  return `${osLabel} (${browser})`;
}

export function profilePresetPatch(
  profile: StreamingProfile,
  currentSmart = DEFAULT_SMART_OPTIONS
): Partial<StreamConfig> {
  switch (profile) {
    case 'smart':
      return {
        profile: 'smart',
        streamingMode: 'low-latency',
        resolution: 'auto',
        fps: 'auto',
        bitrateMode: 'auto',
        smartStreaming: {
          ...currentSmart,
          enabled: true,
        },
      };
    case 'gaming':
      return {
        profile: 'gaming',
        streamingMode: 'low-latency',
        resolution: 'auto',
        fps: 'auto',
        bitrateMode: 'auto',
        smartStreaming: {
          ...currentSmart,
          enabled: false,
        },
      };
    case 'high-quality':
      return {
        profile: 'high-quality',
        streamingMode: 'high-quality',
        resolution: '1440p',
        fps: 'auto',
        bitrateMode: 'auto',
        smartStreaming: {
          ...currentSmart,
          enabled: false,
        },
      };
    case 'remote-work':
    default:
      return {
        profile: 'remote-work',
        streamingMode: 'low-latency',
        resolution: 'auto',
        fps: 'auto',
        bitrateMode: 'auto',
        smartStreaming: {
          ...currentSmart,
          enabled: false,
        },
      };
  }
}

export function defaultStreamConfig(): StreamConfig {
  const device = detectDeviceType();
  const touch = device === 'ipad' || device === 'iphone' || (navigator.maxTouchPoints || 0) > 0;
  const saved = localStorage.getItem(CONFIG_STORAGE_KEY);
  const base: StreamConfig = {
    profile: 'smart',
    resolution: 'auto',
    fps: 'auto',
    bitrateMode: 'auto',
    manualBitrateKbps: 14000,
    streamingMode: 'low-latency',
    codec: 'h264',
    upscaling: 'auto',
    hardwareEncoding: true,
    touchMode: touch,
    performanceOverlay: true,
    pointerLock: false,
    mapCtrlToCmd: device === 'windows',
    unicodeTextMode: false,
    smartStreaming: { ...DEFAULT_SMART_OPTIONS },
  };
  if (!saved) return base;
  try {
    return normalizeStreamConfig(JSON.parse(saved) as Partial<StreamConfig>, base);
  } catch {
    return base;
  }
}

export function detectClientCapabilities(): ClientCapabilities {
  let supportsHevc = false;
  let supportsH264 = true;
  try {
    const caps = RTCRtpReceiver.getCapabilities?.('video');
    if (caps?.codecs) {
      supportsHevc = caps.codecs.some((c) => /h265|hevc/i.test(c.mimeType));
      supportsH264 = caps.codecs.some((c) => /h264/i.test(c.mimeType));
    }
  } catch {
    // ignore
  }
  const cachedGpu = getCachedGpuUpscaleCapabilities();
  const webgl2Available = cachedGpu ? cachedGpu.supported : typeof WebGL2RenderingContext !== 'undefined';
  const features = ['smart-streaming-v1'];
  if (webgl2Available) features.push('gpu-upscale-v1');
  return {
    maxWidth: Math.max(window.screen.width || 1920, window.innerWidth),
    maxHeight: Math.max(window.screen.height || 1080, window.innerHeight),
    dpr: Math.min(2, window.devicePixelRatio || 1),
    refreshRateHz: 60,
    supportsHevc,
    supportsH264,
    supportsPointerLock: typeof document.documentElement.requestPointerLock === 'function',
    touchCapable: (navigator.maxTouchPoints || 0) > 0,
    protocolVersion: CLIENT_PROTOCOL_VERSION,
    features,
    gpuUpscaleSupported: webgl2Available,
    gpuHardwareAccelerated: cachedGpu?.hardwareAccelerated ?? webgl2Available,
  };
}

const INITIAL_METRICS: PerformanceMetrics = {
  fps: 0,
  captureFps: 0,
  bitrateKbps: 0,
  targetBitrateKbps: 0,
  width: 0,
  height: 0,
  rttMs: 0,
  jitterMs: 0,
  decodeTimeMs: 0,
  decoderImplementation: '—',
  encodeTimeMs: 0,
  estimatedLatencyMs: 0,
  packetLossPct: 0,
  framesDropped: 0,
  codec: 'H.264',
  hardwareAccelerated: true,
  networkQuality: 'excellent',
  iceCandidateType: '—',
  cpuUsagePct: 0,
};

export function useRemoteSession() {
  const [hostInfo, setHostInfo] = useState<HostPublicInfo | null>(null);
  const [hostReachable, setHostReachable] = useState<boolean>(false);
  const [authStatus, setAuthStatus] = useState<AuthStatusInfo | null>(null);
  const [authLoading, setAuthLoading] = useState<boolean>(true);
  const [lanPinAuthorized, setLanPinAuthorized] = useState<boolean>(false);
  const [activeLanPin, setActiveLanPin] = useState<string>('');
  const [phase, setPhase] = useState<ConnectionPhase>('disconnected');
  const [statusMessage, setStatusMessage] = useState<string>('');
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const [config, setConfig] = useState<StreamConfig>(() => defaultStreamConfig());
  const [metrics, setMetrics] = useState<PerformanceMetrics>(INITIAL_METRICS);
  const [remoteStream, setRemoteStream] = useState<MediaStream | null>(null);
  const [sessions, setSessions] = useState<PublicSessionInfo[]>([]);
  const [passkeys, setPasskeys] = useState<PublicPasskeyInfo[]>([]);

  const wsRef = useRef<WebSocket | null>(null);
  const pcRef = useRef<RTCPeerConnection | null>(null);
  const inputChannelRef = useRef<RTCDataChannel | null>(null);
  const controlChannelRef = useRef<RTCDataChannel | null>(null);
  const hostStatsRef = useRef<HostStatsPayload | null>(null);
  const latestHostInfoRef = useRef<HostPublicInfo | null>(null);
  const pingRttRef = useRef<number | null>(null);
  const pingSeqRef = useRef<number>(0);
  const prevStatsSampleRef = useRef<{
    ts: number;
    bytes: number;
    framesDecoded: number;
    totalDecodeTime: number;
    jitterDelaySec: number;
    jitterEmitted: number;
    packetsLost: number;
    packetsReceived: number;
  } | null>(null);
  const configRef = useRef<StreamConfig>(config);
  configRef.current = config;

  const refreshHostAndAuth = useCallback(async () => {
    try {
      const [infoRes, authRes] = await Promise.all([
        fetch('/api/info', { cache: 'no-store' }),
        fetch('/api/auth/status', { cache: 'no-store', credentials: 'same-origin' }),
      ]);
      if (infoRes.ok) {
        const data = (await infoRes.json()) as HostPublicInfo;
        latestHostInfoRef.current = data;
        setHostInfo(data);
        setHostReachable(true);
      } else {
        setHostReachable(false);
      }
      if (authRes.ok) {
        const aData = (await authRes.json()) as AuthStatusInfo;
        setAuthStatus(aData);
      }
    } catch {
      setHostReachable(false);
    } finally {
      setAuthLoading(false);
    }
  }, []);

  useEffect(() => {
    refreshHostAndAuth();
    const id = window.setInterval(refreshHostAndAuth, 5000);
    return () => window.clearInterval(id);
  }, [refreshHostAndAuth]);

  const cleanupPeer = useCallback(() => {
    inputChannelRef.current?.close();
    controlChannelRef.current?.close();
    inputChannelRef.current = null;
    controlChannelRef.current = null;
    if (pcRef.current) {
      pcRef.current.ontrack = null;
      pcRef.current.onicecandidate = null;
      pcRef.current.onconnectionstatechange = null;
      pcRef.current.ondatachannel = null;
      pcRef.current.close();
      pcRef.current = null;
    }
    setRemoteStream(null);
    prevStatsSampleRef.current = null;
    pingRttRef.current = null;
    hostStatsRef.current = null;
  }, []);

  const disconnect = useCallback(() => {
    try {
      if (controlChannelRef.current?.readyState === 'open') {
        controlChannelRef.current.send(JSON.stringify({ type: 'release_all_keys' }));
      }
      if (wsRef.current?.readyState === WebSocket.OPEN) {
        wsRef.current.send(JSON.stringify({ type: 'disconnect' }));
      }
    } catch {
      // ignore
    }
    wsRef.current?.close();
    wsRef.current = null;
    cleanupPeer();
    setPhase('disconnected');
    setStatusMessage('');
  }, [cleanupPeer]);

  // Auth API Actions
  const setupAccount = useCallback(
    async (username: string, password: string) => {
      const res = await fetch('/api/auth/setup', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ username, password }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || 'Konto-Einrichtung fehlgeschlagen.');
      await refreshHostAndAuth();
    },
    [refreshHostAndAuth]
  );

  const loginPassword = useCallback(
    async (username: string, password: string, untrustedDevice: boolean) => {
      const res = await fetch('/api/auth/login/password', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({
          username,
          password,
          deviceName: getDeviceLabel(),
          untrustedDevice,
        }),
      });
      const data = await res.json();
      if (!res.ok) throw new Error(data.error || 'Anmeldung fehlgeschlagen.');
      await refreshHostAndAuth();
      return data as { authenticated: boolean; requiresPasskey: boolean };
    },
    [refreshHostAndAuth]
  );

  const loginPasskey = useCallback(async () => {
    const optRes = await fetch('/api/auth/webauthn/login/options', {
      method: 'POST',
      credentials: 'same-origin',
    });
    const optData = await optRes.json();
    if (!optRes.ok) throw new Error(optData.error || 'Passkey-Optionen konnten nicht geladen werden.');

    const assertion = await performPasskeyLogin(optData);
    const verifyRes = await fetch('/api/auth/webauthn/login/verify', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      credentials: 'same-origin',
      body: JSON.stringify(assertion),
    });
    const verifyData = await verifyRes.json();
    if (!verifyRes.ok) throw new Error(verifyData.error || 'Passkey-Prüfung fehlgeschlagen.');
    await refreshHostAndAuth();
  }, [refreshHostAndAuth]);

  const registerPasskey = useCallback(
    async (label: string) => {
      const optRes = await fetch('/api/auth/webauthn/register/options', {
        method: 'POST',
        credentials: 'same-origin',
      });
      const optData = await optRes.json();
      if (!optRes.ok) throw new Error(optData.error || 'Registrierungs-Optionen fehlgeschlagen.');

      const attestation = await performPasskeyRegistration(optData, label);
      const verifyRes = await fetch('/api/auth/webauthn/register/verify', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify(attestation),
      });
      const verifyData = await verifyRes.json();
      if (!verifyRes.ok) throw new Error(verifyData.error || 'Passkey konnte nicht registriert werden.');
      await refreshHostAndAuth();
      return verifyData as PublicPasskeyInfo;
    },
    [refreshHostAndAuth]
  );

  const fetchSessionsAndPasskeys = useCallback(async () => {
    const [sRes, pRes] = await Promise.all([
      fetch('/api/sessions', { cache: 'no-store', credentials: 'same-origin' }),
      fetch('/api/auth/passkeys', { cache: 'no-store', credentials: 'same-origin' }),
    ]);
    if (sRes.ok) {
      const sData = await sRes.json();
      setSessions(sData.sessions || []);
    }
    if (pRes.ok) {
      const pData = await pRes.json();
      setPasskeys(pData.passkeys || []);
    }
  }, []);

  const terminateSession = useCallback(
    async (id: string) => {
      await fetch('/api/sessions/terminate', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ id }),
      });
      await fetchSessionsAndPasskeys();
      await refreshHostAndAuth();
    },
    [fetchSessionsAndPasskeys, refreshHostAndAuth]
  );

  const terminateAllSessions = useCallback(
    async (keepCurrent: boolean) => {
      await fetch('/api/sessions/terminate-all', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ keepCurrent }),
      });
      if (!keepCurrent) {
        disconnect();
      }
      await refreshHostAndAuth();
    },
    [disconnect, refreshHostAndAuth]
  );

  const revokePasskey = useCallback(
    async (id: string) => {
      await fetch('/api/auth/passkeys/revoke', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        credentials: 'same-origin',
        body: JSON.stringify({ id }),
      });
      await fetchSessionsAndPasskeys();
      await refreshHostAndAuth();
    },
    [fetchSessionsAndPasskeys, refreshHostAndAuth]
  );

  const logout = useCallback(async () => {
    disconnect();
    setLanPinAuthorized(false);
    setActiveLanPin('');
    await fetch('/api/auth/logout', { method: 'POST', credentials: 'same-origin' }).catch(() => undefined);
    await refreshHostAndAuth();
  }, [disconnect, refreshHostAndAuth]);

  const applyReceiverLatencyHints = useCallback((pc: RTCPeerConnection, streamingMode: StreamConfig['streamingMode']) => {
    const targetSec = streamingMode === 'low-latency' ? 0 : streamingMode === 'balanced' ? 0.005 : 0.018;
    const hint = configRef.current.profile === 'gaming' ? 'motion' : 'detail';
    for (const t of pc.getTransceivers()) {
      const receiver = t.receiver as LowLatencyReceiver | undefined;
      if (!receiver) continue;
      if (receiver.track && 'contentHint' in receiver.track) {
        try {
          receiver.track.contentHint = hint;
        } catch {
          // ignore
        }
      }
      if ('playoutDelayHint' in receiver) {
        try {
          receiver.playoutDelayHint = targetSec;
        } catch {
          // ignore
        }
      }
      if ('jitterBufferTarget' in receiver) {
        try {
          receiver.jitterBufferTarget = targetSec * 1000;
        } catch {
          // ignore
        }
      }
    }
  }, []);

  const sendBinaryInput = useCallback((buf: ArrayBuffer) => {
    const ch = inputChannelRef.current;
    if (ch && ch.readyState === 'open') {
      ch.send(buf);
    }
  }, []);

  const sendControlMessage = useCallback((payload: Record<string, unknown>) => {
    const ch = controlChannelRef.current;
    if (ch && ch.readyState === 'open') {
      ch.send(JSON.stringify(payload));
    }
  }, []);

  const syncClipboardToMac = useCallback(async () => {
    try {
      const text = await navigator.clipboard.readText();
      if (text) sendControlMessage({ type: 'clipboard_set', text });
    } catch {
      // clipboard permission may be denied in some browsers
    }
  }, [sendControlMessage]);

  const pullClipboardFromMac = useCallback(() => {
    sendControlMessage({ type: 'clipboard_get' });
  }, [sendControlMessage]);

  const updateConfig = useCallback(
    (patch: Partial<StreamConfig>) => {
      setConfig((prev) => {
        const mergedSmart = patch.smartStreaming
          ? { ...prev.smartStreaming, ...patch.smartStreaming }
          : prev.smartStreaming;
        let nextProfile = patch.profile ?? prev.profile;
        if (patch.smartStreaming?.enabled === true && nextProfile !== 'smart') {
          nextProfile = 'smart';
        } else if (patch.smartStreaming?.enabled === false && nextProfile === 'smart') {
          nextProfile = 'remote-work';
        }
        const next = normalizeStreamConfig(
          { ...prev, ...patch, profile: nextProfile, smartStreaming: mergedSmart },
          prev
        );
        configRef.current = next;
        localStorage.setItem(CONFIG_STORAGE_KEY, JSON.stringify(next));

        const hostSupportsSmart = isHostSmartStreamingSupported(latestHostInfoRef.current);
        const hostPayload = buildHostStreamPayload(next, hostSupportsSmart);
        if (controlChannelRef.current?.readyState === 'open') {
          controlChannelRef.current.send(JSON.stringify({ type: 'update_config', config: hostPayload }));
        } else if (wsRef.current?.readyState === WebSocket.OPEN) {
          wsRef.current.send(JSON.stringify({ type: 'update_config', config: hostPayload }));
        }
        if (pcRef.current) {
          applyReceiverLatencyHints(pcRef.current, next.streamingMode);
        }
        return next;
      });
    },
    [applyReceiverLatencyHints]
  );

  const applyProfile = useCallback(
    (profile: StreamingProfile) => {
      updateConfig(profilePresetPatch(profile, configRef.current.smartStreaming));
    },
    [updateConfig]
  );

  const connect = useCallback(
    (lanPin?: string) => {
      cleanupPeer();
      wsRef.current?.close();
      setErrorMessage(null);
      setPhase('authenticating');
      setStatusMessage('Verbinde mit Mac Host…');

      const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
      const ws = new WebSocket(`${wsProto}//${window.location.host}/ws`);
      wsRef.current = ws;

      const deviceType = detectDeviceType();
      const deviceLabel = getDeviceLabel();
      const effectivePin = lanPin?.trim() || activeLanPin;

      ws.onopen = () => {
        ws.send(
          JSON.stringify({
            type: 'auth',
            pin: effectivePin || undefined,
            deviceName: deviceLabel,
            deviceType,
            capabilities: detectClientCapabilities(),
          })
        );
      };

      ws.onmessage = async (event) => {
        let msg: SignalingIncoming;
        try {
          msg = JSON.parse(String(event.data)) as SignalingIncoming;
        } catch {
          return;
        }

        switch (msg.type) {
          case 'auth_ok': {
            if (effectivePin) {
              setLanPinAuthorized(true);
              setActiveLanPin(effectivePin);
            }
            latestHostInfoRef.current = msg.hostInfo;
            setHostInfo(msg.hostInfo);
            setPhase('negotiating');
            setStatusMessage('Starte Stream…');
            const cfg = configRef.current;
            const hostSupportsSmart = isHostSmartStreamingSupported(msg.hostInfo);
            ws.send(
              JSON.stringify({
                type: 'start_stream',
                config: buildHostStreamPayload(cfg, hostSupportsSmart),
              })
            );
            break;
          }

          case 'auth_error': {
            setLanPinAuthorized(false);
            setActiveLanPin('');
            setPhase('error');
            setErrorMessage(msg.message);
            ws.close();
            break;
          }

          case 'awaiting_approval': {
            setPhase('awaiting_approval');
            setStatusMessage(msg.message);
            break;
          }

          case 'approval_denied': {
            setPhase('error');
            setErrorMessage(msg.message);
            ws.close();
            break;
          }

          case 'host_status': {
            latestHostInfoRef.current = msg.hostInfo;
            setHostInfo(msg.hostInfo);
            break;
          }

          case 'offer': {
            setPhase('negotiating');
            setStatusMessage('Verhandle WebRTC-Verbindung…');

            const iceServers = latestHostInfoRef.current?.iceServers ?? [
              { urls: ['stun:stun.l.google.com:19302'] },
            ];
            const pc = new RTCPeerConnection({
              iceServers,
              bundlePolicy: 'max-bundle',
            });
            pcRef.current = pc;

            pc.ontrack = (e) => {
              if ('contentHint' in e.track) {
                try {
                  e.track.contentHint = configRef.current.profile === 'gaming' ? 'motion' : 'detail';
                } catch {
                  // ignore
                }
              }
              const stream = e.streams[0] || new MediaStream([e.track]);
              setRemoteStream(stream);
              applyReceiverLatencyHints(pc, configRef.current.streamingMode);
            };

            pc.onicecandidate = (e) => {
              if (e.candidate && ws.readyState === WebSocket.OPEN) {
                ws.send(
                  JSON.stringify({
                    type: 'ice_candidate',
                    candidate: e.candidate.candidate,
                    sdpMid: e.candidate.sdpMid,
                    sdpMLineIndex: e.candidate.sdpMLineIndex ?? 0,
                  })
                );
              }
            };

            pc.ondatachannel = (e) => {
              const ch = e.channel;
              ch.binaryType = 'arraybuffer';
              if (ch.label === 'input') {
                inputChannelRef.current = ch;
                ch.onmessage = (ev) => {
                  if (ev.data instanceof ArrayBuffer) {
                    const pong = decodePong(ev.data);
                    if (pong) {
                      const now = Math.round(performance.now()) >>> 0;
                      const rtt = Math.max(0, (now - pong.clientTsMs) >>> 0);
                      if (rtt < 5000) {
                        pingRttRef.current = rtt;
                      }
                    }
                  }
                };
              } else if (ch.label === 'control') {
                controlChannelRef.current = ch;
                ch.onmessage = (ev) => {
                  if (typeof ev.data === 'string') {
                    try {
                      const obj = JSON.parse(ev.data);
                      if (obj.type === 'host_stats') {
                        hostStatsRef.current = obj as HostStatsPayload;
                      } else if (obj.type === 'clipboard_value' && typeof obj.text === 'string') {
                        navigator.clipboard?.writeText(obj.text).catch(() => undefined);
                      }
                    } catch {
                      // ignore
                    }
                  }
                };
              }
            };

            pc.onconnectionstatechange = () => {
              if (pc.connectionState === 'connected') {
                setPhase('connected');
                setStatusMessage('');
                applyReceiverLatencyHints(pc, configRef.current.streamingMode);
              } else if (pc.connectionState === 'failed' || pc.connectionState === 'disconnected') {
                setPhase('reconnecting');
                setStatusMessage('Verbindung unterbrochen…');
              } else if (pc.connectionState === 'closed') {
                setPhase('disconnected');
              }
            };

            await pc.setRemoteDescription({ type: 'offer', sdp: msg.sdp });
            const answer = await pc.createAnswer();
            await pc.setLocalDescription(answer);
            ws.send(JSON.stringify({ type: 'answer', sdp: answer.sdp }));
            break;
          }

          case 'ice_candidate': {
            if (pcRef.current && msg.candidate) {
              try {
                await pcRef.current.addIceCandidate({
                  candidate: msg.candidate,
                  sdpMid: msg.sdpMid,
                  sdpMLineIndex: msg.sdpMLineIndex,
                });
              } catch {
                // ignore
              }
            }
            break;
          }

          case 'session_terminated': {
            cleanupPeer();
            setPhase('error');
            setErrorMessage(msg.reason);
            ws.close();
            refreshHostAndAuth();
            break;
          }

          case 'error': {
            setPhase('error');
            setErrorMessage(msg.message);
            break;
          }
        }
      };

      ws.onerror = () => {
        setPhase('error');
        setErrorMessage('Signalisierungsverbindung zum Mac fehlgeschlagen.');
      };

      ws.onclose = () => {
        if (pcRef.current?.connectionState !== 'connected') {
          setPhase((prev) => (prev === 'error' ? 'error' : 'disconnected'));
        }
      };
    },
    [activeLanPin, applyReceiverLatencyHints, cleanupPeer, refreshHostAndAuth]
  );

  // Poll WebRTC getStats() + send DataChannel ping for live telemetry
  useEffect(() => {
    if (phase !== 'connected') return;
    const timer = window.setInterval(async () => {
      const ch = inputChannelRef.current;
      if (ch && ch.readyState === 'open') {
        pingSeqRef.current = (pingSeqRef.current + 1) >>> 0;
        ch.send(encodePing(pingSeqRef.current, Math.round(performance.now())));
      }

      const pc = pcRef.current;
      if (!pc) return;
      try {
        const stats = await pc.getStats();
        let bytesReceived = 0;
        let framesPerSecond = 0;
        let frameWidth = 0;
        let frameHeight = 0;
        let framesDecoded = 0;
        let framesDropped = 0;
        let totalDecodeTime = 0;
        let decoderImpl = 'Hardware/Browser';
        let jitterSec = 0;
        let jitterDelaySec = 0;
        let jitterEmitted = 0;
        let packetsLost = 0;
        let packetsReceived = 0;
        let rttSec = 0;
        let codecName = 'H.264';
        let codecId: string | undefined;
        let candidateType = '—';
        let availableIncomingKbps: number | undefined;

        const candidateTypes = new Map<string, string>();
        const codecs = new Map<string, string>();

        stats.forEach((report) => {
          if (report.type === 'local-candidate' || report.type === 'remote-candidate') {
            candidateTypes.set(report.id, report.candidateType || 'host');
          } else if (report.type === 'codec') {
            codecs.set(report.id, report.mimeType || '');
          }
        });

        stats.forEach((report) => {
          if (report.type === 'inbound-rtp' && report.kind === 'video') {
            bytesReceived = report.bytesReceived ?? 0;
            framesPerSecond = report.framesPerSecond ?? 0;
            frameWidth = report.frameWidth ?? 0;
            frameHeight = report.frameHeight ?? 0;
            framesDecoded = report.framesDecoded ?? 0;
            framesDropped = report.framesDropped ?? 0;
            totalDecodeTime = report.totalDecodeTime ?? 0;
            if (report.decoderImplementation) {
              decoderImpl = String(report.decoderImplementation);
            }
            jitterSec = report.jitter ?? 0;
            jitterDelaySec = report.jitterBufferDelay ?? 0;
            jitterEmitted = report.jitterBufferEmittedCount ?? 0;
            packetsLost = report.packetsLost ?? 0;
            packetsReceived = report.packetsReceived ?? 0;
            codecId = report.codecId;
          } else if (report.type === 'candidate-pair' && report.state === 'succeeded' && report.nominated) {
            if (typeof report.currentRoundTripTime === 'number') {
              rttSec = report.currentRoundTripTime;
            }
            if (typeof report.availableIncomingBitrate === 'number' && report.availableIncomingBitrate > 0) {
              availableIncomingKbps = Math.round(report.availableIncomingBitrate / 1000);
            }
            const remType = candidateTypes.get(report.remoteCandidateId) || candidateTypes.get(report.localCandidateId);
            if (remType) {
              candidateType =
                remType === 'host'
                  ? 'LAN Direkt'
                  : remType === 'srflx' || remType === 'prflx'
                    ? 'P2P Direkt (STUN)'
                    : remType === 'relay'
                      ? 'TURN Relay'
                      : remType;
            }
          }
        });

        if (codecId && codecs.has(codecId)) {
          codecName = (codecs.get(codecId) || 'video/H264').replace('video/', '');
        }

        const now = performance.now();
        const prev = prevStatsSampleRef.current;
        let bitrateKbps = 0;
        let decodeTimeMs = 0;
        let jbMs = 0;
        let lossPct = 0;

        if (prev) {
          const dtSec = Math.max(0.1, (now - prev.ts) / 1000);
          bitrateKbps = Math.max(0, Math.round(((bytesReceived - prev.bytes) * 8) / dtSec / 1000));
          const dFrames = Math.max(0, framesDecoded - prev.framesDecoded);
          if (dFrames > 0) {
            decodeTimeMs = Math.round(((totalDecodeTime - prev.totalDecodeTime) / dFrames) * 10000) / 10;
          }
          const dJEmitted = Math.max(0, jitterEmitted - prev.jitterEmitted);
          if (dJEmitted > 0) {
            const dJDelay = Math.max(0, jitterDelaySec - prev.jitterDelaySec);
            jbMs = Math.round((dJDelay / dJEmitted) * 1000 * 10) / 10;
          }
          const dLost = Math.max(0, packetsLost - prev.packetsLost);
          const dRecv = Math.max(0, packetsReceived - prev.packetsReceived);
          if (dLost + dRecv > 0) {
            lossPct = Math.round((dLost / (dLost + dRecv)) * 1000) / 10;
          }
        }
        prevStatsSampleRef.current = {
          ts: now,
          bytes: bytesReceived,
          framesDecoded,
          totalDecodeTime,
          jitterDelaySec,
          jitterEmitted,
          packetsLost,
          packetsReceived,
        };

        const hostStats = hostStatsRef.current;
        const rttMs = pingRttRef.current ?? Math.round(rttSec * 1000 * 10) / 10;
        const jitterMs = Math.round(jitterSec * 1000 * 10) / 10;
        const encodeTimeMs = hostStats?.encodeTimeMs ?? 0;
        const estimatedLatencyMs =
          Math.round((rttMs / 2 + encodeTimeMs + decodeTimeMs + Math.max(jbMs, jitterMs)) * 10) / 10;

        let networkQuality: PerformanceMetrics['networkQuality'] = 'excellent';
        if (rttMs > 80 || lossPct > 2.5) networkQuality = 'poor';
        else if (rttMs > 40 || lossPct > 0.8) networkQuality = 'fair';
        else if (rttMs > 18 || lossPct > 0.1) networkQuality = 'good';

        const measuredFps = Math.round(framesPerSecond) || Math.round(hostStats?.encodedFps ?? 0);

        if (
          controlChannelRef.current?.readyState === 'open' &&
          isHostSmartStreamingSupported(latestHostInfoRef.current)
        ) {
          const telemetryPayload = sanitizeClientTelemetry({
            fps: measuredFps,
            decodeTimeMs,
            framesDropped,
            rttMs,
            jitterMs,
            jitterBufferDelayMs: jbMs,
            packetLossPct: lossPct,
            measuredBitrateKbps: bitrateKbps,
            availableDownlinkKbps: availableIncomingKbps,
          });
          if (telemetryPayload) {
            controlChannelRef.current.send(
              JSON.stringify({ type: 'client_telemetry', telemetry: telemetryPayload })
            );
          }
        }

        setMetrics({
          fps: measuredFps,
          captureFps: Math.round(hostStats?.captureFps ?? 0),
          bitrateKbps,
          targetBitrateKbps: hostStats?.targetBitrateKbps ?? 0,
          width: frameWidth || hostStats?.width || 0,
          height: frameHeight || hostStats?.height || 0,
          rttMs,
          jitterMs,
          jitterBufferDelayMs: jbMs,
          decodeTimeMs,
          decoderImplementation: decoderImpl,
          encodeTimeMs,
          estimatedLatencyMs,
          packetLossPct: lossPct,
          framesDropped,
          codec: codecName,
          hardwareAccelerated: hostStats?.hardwareAccelerated ?? true,
          networkQuality,
          iceCandidateType: candidateType,
          cpuUsagePct: hostStats?.cpuUsagePct ?? 0,
          smartStreaming: hostStats?.smartStreaming,
        });
      } catch {
        // ignore
      }
    }, 1000);

    return () => window.clearInterval(timer);
  }, [phase]);

  const isLoggedIn = Boolean(authStatus?.authenticated) || lanPinAuthorized;

  return {
    hostInfo,
    hostReachable,
    authStatus,
    authLoading,
    isLoggedIn,
    phase,
    statusMessage,
    errorMessage,
    config,
    metrics,
    remoteStream,
    sessions,
    passkeys,
    refreshHostAndAuth,
    setupAccount,
    loginPassword,
    loginPasskey,
    registerPasskey,
    fetchSessionsAndPasskeys,
    terminateSession,
    terminateAllSessions,
    revokePasskey,
    logout,
    connect,
    disconnect,
    updateConfig,
    applyProfile,
    sendBinaryInput,
    sendControlMessage,
    syncClipboardToMac,
    pullClipboardFromMac,
  };
}
