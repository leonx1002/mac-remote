import { useCallback, useEffect, useRef, useState } from 'react';
import {
  ClientCapabilities,
  ConnectionPhase,
  DeviceType,
  HostPublicInfo,
  HostStatsPayload,
  PerformanceMetrics,
  SignalingIncoming,
  StreamConfig,
} from '../types/protocol';
import { decodePong, encodePing } from '../utils/binaryInput';

const TOKEN_STORAGE_KEY = 'macremote.sessionToken';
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

export function defaultStreamConfig(): StreamConfig {
  const device = detectDeviceType();
  const touch = device === 'ipad' || device === 'iphone' || (navigator.maxTouchPoints || 0) > 0;
  const saved = localStorage.getItem(CONFIG_STORAGE_KEY);
  const base: StreamConfig = {
    resolution: 'auto',
    fps: 'auto',
    bitrateMode: 'auto',
    manualBitrateKbps: 16000,
    streamingMode: 'low-latency',
    codec: 'h264',
    hardwareEncoding: true,
    touchMode: touch,
    performanceOverlay: true,
    pointerLock: false,
    mapCtrlToCmd: device === 'windows',
    unicodeTextMode: false,
  };
  if (!saved) return base;
  try {
    return { ...base, ...JSON.parse(saved) };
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
    // Fallback
  }
  return {
    maxWidth: Math.max(window.screen.width || 1920, window.innerWidth),
    maxHeight: Math.max(window.screen.height || 1080, window.innerHeight),
    dpr: Math.min(2, window.devicePixelRatio || 1),
    refreshRateHz: 60,
    supportsHevc,
    supportsH264,
    supportsPointerLock: typeof document.documentElement.requestPointerLock === 'function',
    touchCapable: (navigator.maxTouchPoints || 0) > 0,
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
  const [phase, setPhase] = useState<ConnectionPhase>('disconnected');
  const [statusMessage, setStatusMessage] = useState<string>('');
  const [errorMessage, setErrorMessage] = useState<string | null>(null);
  const [config, setConfig] = useState<StreamConfig>(() => defaultStreamConfig());
  const [metrics, setMetrics] = useState<PerformanceMetrics>(INITIAL_METRICS);
  const [remoteStream, setRemoteStream] = useState<MediaStream | null>(null);
  const [hasSavedToken, setHasSavedToken] = useState<boolean>(() => Boolean(localStorage.getItem(TOKEN_STORAGE_KEY)));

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
    packetsLost: number;
    packetsReceived: number;
  } | null>(null);
  const configRef = useRef<StreamConfig>(config);
  configRef.current = config;

  const refreshHostInfo = useCallback(async () => {
    try {
      const resp = await fetch('/api/info', { cache: 'no-store' });
      if (!resp.ok) throw new Error(`HTTP ${resp.status}`);
      const data = (await resp.json()) as HostPublicInfo;
      latestHostInfoRef.current = data;
      setHostInfo(data);
      setHostReachable(true);
    } catch {
      setHostReachable(false);
    }
  }, []);

  useEffect(() => {
    refreshHostInfo();
    const id = window.setInterval(refreshHostInfo, 4000);
    return () => window.clearInterval(id);
  }, [refreshHostInfo]);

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

  const applyReceiverLatencyHints = useCallback((pc: RTCPeerConnection, streamingMode: StreamConfig['streamingMode']) => {
    const targetSec = streamingMode === 'low-latency' ? 0 : streamingMode === 'balanced' ? 0.016 : 0.035;
    for (const t of pc.getTransceivers()) {
      const receiver = t.receiver as LowLatencyReceiver | undefined;
      if (!receiver) continue;
      if ('playoutDelayHint' in receiver) {
        try {
          receiver.playoutDelayHint = targetSec;
        } catch {
          // ignore browser rejection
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

  const updateConfig = useCallback(
    (patch: Partial<StreamConfig>) => {
      setConfig((prev) => {
        const next = { ...prev, ...patch };
        configRef.current = next;
        localStorage.setItem(CONFIG_STORAGE_KEY, JSON.stringify(next));

        const hostPayload = {
          resolution: next.resolution,
          fps: String(next.fps),
          bitrateMode: next.bitrateMode,
          manualBitrateKbps: next.manualBitrateKbps,
          streamingMode: next.streamingMode,
          codec: next.codec,
          hardwareEncoding: next.hardwareEncoding,
        };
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

  const connect = useCallback(
    (pin?: string) => {
      cleanupPeer();
      wsRef.current?.close();
      setErrorMessage(null);
      setPhase('authenticating');
      setStatusMessage('Verbinde mit Mac Host…');

      const wsProto = window.location.protocol === 'https:' ? 'wss:' : 'ws:';
      const ws = new WebSocket(`${wsProto}//${window.location.host}/ws`);
      wsRef.current = ws;

      const deviceType = detectDeviceType();
      const deviceLabel =
        deviceType === 'ipad'
          ? 'iPad'
          : deviceType === 'iphone'
            ? 'iPhone'
            : deviceType === 'mac'
              ? 'Mac Browser'
              : deviceType === 'windows'
                ? 'Windows Laptop'
                : 'Web Browser';

      ws.onopen = () => {
        const savedToken = localStorage.getItem(TOKEN_STORAGE_KEY);
        ws.send(
          JSON.stringify({
            type: 'auth',
            pin: pin?.trim() || undefined,
            token: pin?.trim() ? undefined : savedToken || undefined,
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
            localStorage.setItem(TOKEN_STORAGE_KEY, msg.sessionToken);
            setHasSavedToken(true);
            latestHostInfoRef.current = msg.hostInfo;
            setHostInfo(msg.hostInfo);
            setPhase('negotiating');
            setStatusMessage('Starte Stream…');
            const cfg = configRef.current;
            ws.send(
              JSON.stringify({
                type: 'start_stream',
                config: {
                  resolution: cfg.resolution,
                  fps: String(cfg.fps),
                  bitrateMode: cfg.bitrateMode,
                  manualBitrateKbps: cfg.manualBitrateKbps,
                  streamingMode: cfg.streamingMode,
                  codec: cfg.codec,
                  hardwareEncoding: cfg.hardwareEncoding,
                },
              })
            );
            break;
          }

          case 'auth_error': {
            localStorage.removeItem(TOKEN_STORAGE_KEY);
            setHasSavedToken(false);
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
                // ignore late/stale candidates
              }
            }
            break;
          }

          case 'session_terminated': {
            cleanupPeer();
            setPhase('error');
            setErrorMessage(msg.reason);
            ws.close();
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
    [applyReceiverLatencyHints, cleanupPeer]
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
        let jitterSec = 0;
        let jitterDelaySec = 0;
        let jitterEmitted = 0;
        let packetsLost = 0;
        let packetsReceived = 0;
        let rttSec = 0;
        let codecName = 'H.264';
        let codecId: string | undefined;
        let candidateType = '—';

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
            const remType = candidateTypes.get(report.remoteCandidateId) || candidateTypes.get(report.localCandidateId);
            if (remType) {
              candidateType = remType === 'host' ? 'LAN Direkt' : remType === 'srflx' ? 'STUN P2P' : remType === 'relay' ? 'TURN Relay' : remType;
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
        let lossPct = 0;

        if (prev) {
          const dtSec = Math.max(0.1, (now - prev.ts) / 1000);
          bitrateKbps = Math.max(0, Math.round(((bytesReceived - prev.bytes) * 8) / dtSec / 1000));
          const dFrames = Math.max(0, framesDecoded - prev.framesDecoded);
          if (dFrames > 0) {
            decodeTimeMs = Math.round(((totalDecodeTime - prev.totalDecodeTime) / dFrames) * 10000) / 10;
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
          packetsLost,
          packetsReceived,
        };

        const hostStats = hostStatsRef.current;
        const rttMs = pingRttRef.current ?? Math.round(rttSec * 1000 * 10) / 10;
        const jitterMs = Math.round(jitterSec * 1000 * 10) / 10;
        const jbMs = jitterEmitted > 0 ? Math.round((jitterDelaySec / jitterEmitted) * 1000 * 10) / 10 : 0;
        const encodeTimeMs = hostStats?.encodeTimeMs ?? 0;
        const estimatedLatencyMs = Math.round((rttMs / 2 + encodeTimeMs + decodeTimeMs + Math.max(jbMs, jitterMs)) * 10) / 10;

        let networkQuality: PerformanceMetrics['networkQuality'] = 'excellent';
        if (rttMs > 80 || lossPct > 2.5) networkQuality = 'poor';
        else if (rttMs > 40 || lossPct > 0.8) networkQuality = 'fair';
        else if (rttMs > 18 || lossPct > 0.1) networkQuality = 'good';

        setMetrics({
          fps: Math.round(framesPerSecond) || Math.round(hostStats?.encodedFps ?? 0),
          captureFps: Math.round(hostStats?.captureFps ?? 0),
          bitrateKbps,
          targetBitrateKbps: hostStats?.targetBitrateKbps ?? 0,
          width: frameWidth || hostStats?.width || 0,
          height: frameHeight || hostStats?.height || 0,
          rttMs,
          jitterMs,
          decodeTimeMs,
          encodeTimeMs,
          estimatedLatencyMs,
          packetLossPct: lossPct,
          framesDropped,
          codec: codecName,
          hardwareAccelerated: hostStats?.hardwareAccelerated ?? true,
          networkQuality,
          iceCandidateType: candidateType,
          cpuUsagePct: hostStats?.cpuUsagePct ?? 0,
        });
      } catch {
        // ignore transient stats failures
      }
    }, 1000);

    return () => window.clearInterval(timer);
  }, [phase]);

  const clearSavedSession = useCallback(() => {
    localStorage.removeItem(TOKEN_STORAGE_KEY);
    setHasSavedToken(false);
  }, []);

  return {
    hostInfo,
    hostReachable,
    phase,
    statusMessage,
    errorMessage,
    config,
    metrics,
    remoteStream,
    hasSavedToken,
    refreshHostInfo,
    connect,
    disconnect,
    updateConfig,
    sendBinaryInput,
    sendControlMessage,
    clearSavedSession,
  };
}
