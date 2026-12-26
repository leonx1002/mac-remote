import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Activity,
  BarChart3,
  ChevronDown,
  ChevronUp,
  Clipboard,
  Keyboard,
  Maximize2,
  Minimize2,
  Power,
  Settings,
} from 'lucide-react';
import { PerformanceMetrics, StreamConfig, UpscalingMode } from '../types/protocol';
import {
  detectGpuUpscaleCapabilities,
  resolveEffectiveUpscaleMode,
  WebGL2GpuUpscaler,
} from '../utils/gpuUpscaler';
import {
  encodeMouseButton,
  encodeMouseMoveAbs,
  encodeMouseMoveRel,
  encodeWheel,
} from '../utils/binaryInput';
import {
  extractModifiers,
  resolveMacKeyCode,
  shouldInjectAsUnicodeText,
} from '../utils/keyMap';
import { PerformanceOverlay } from './PerformanceOverlay';

interface Props {
  stream: MediaStream | null;
  config: StreamConfig;
  metrics: PerformanceMetrics;
  statusMessage: string;
  onDisconnect: () => void;
  onOpenSettings: () => void;
  onOpenBenchmark: () => void;
  onSyncClipboard: () => void;
  onUpdateConfig: (patch: Partial<StreamConfig>) => void;
  sendBinaryInput: (buf: ArrayBuffer) => void;
  sendControlMessage: (payload: Record<string, unknown>) => void;
}

interface TapRipple {
  id: number;
  x: number;
  y: number;
}

export const RemoteStage: React.FC<Props> = ({
  stream,
  config,
  metrics,
  statusMessage,
  onDisconnect,
  onOpenSettings,
  onOpenBenchmark,
  onSyncClipboard,
  onUpdateConfig,
  sendBinaryInput,
  sendControlMessage,
}) => {
  const stageRef = useRef<HTMLDivElement | null>(null);
  const videoRef = useRef<HTMLVideoElement | null>(null);
  const canvasRef = useRef<HTMLCanvasElement | null>(null);
  const upscalerRef = useRef<WebGL2GpuUpscaler | null>(null);
  const hiddenInputRef = useRef<HTMLInputElement | null>(null);

  const gpuCaps = useMemo(() => detectGpuUpscaleCapabilities(), []);
  const [upscaleActive, setUpscaleActive] = useState(false);
  const [upscaleLabel, setUpscaleLabel] = useState<string | undefined>(undefined);
  const [upscaleFailed, setUpscaleFailed] = useState(false);
  const [canvasCssSize, setCanvasCssSize] = useState<{ w: number; h: number }>({ w: 0, h: 0 });

  const [toolbarExpanded, setToolbarExpanded] = useState(true);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [pointerLocked, setPointerLocked] = useState(false);
  const [ipadTrackpadHint, setIpadTrackpadHint] = useState(false);
  const [ripples, setRipples] = useState<TapRipple[]>([]);
  const rippleIdRef = useRef(0);
  const ipadHintShownRef = useRef(false);

  const requestedUpscaling: UpscalingMode = config.upscaling ?? 'auto';

  useEffect(() => {
    setUpscaleFailed(false);
  }, [requestedUpscaling]);

  useEffect(() => {
    const video = videoRef.current;
    const canvas = canvasRef.current;
    const stage = stageRef.current;

    const deactivate = (label: string) => {
      if (upscalerRef.current) {
        upscalerRef.current.dispose();
        upscalerRef.current = null;
      }
      setUpscaleActive(false);
      setUpscaleLabel(label);
    };

    if (requestedUpscaling === 'off') {
      deactivate('Aus');
      return;
    }
    if (!gpuCaps.supported) {
      deactivate('Aus (Kein WebGL2)');
      return;
    }
    if (upscaleFailed || !video || !canvas || !stage) {
      deactivate('Aus (Fallback)');
      return;
    }

    let cancelled = false;
    let rafId = 0;
    let rvfcId = 0;
    let lastDrawnVideoTime = -1;
    let lastForceVersion = 0;
    let renderedVersion = 0;
    let lastLabel = '';
    let lastCssW = 0;
    let lastCssH = 0;
    let lastActive = false;

    type VideoWithRVFC = HTMLVideoElement & {
      requestVideoFrameCallback?: (cb: () => void) => number;
      cancelVideoFrameCallback?: (id: number) => void;
    };
    const rvfcVideo = video as VideoWithRVFC;

    const computeLayout = () => {
      const stageW = stage.clientWidth;
      const stageH = stage.clientHeight;
      const vw = video.videoWidth;
      const vh = video.videoHeight;
      if (stageW <= 0 || stageH <= 0 || vw <= 0 || vh <= 0) {
        return null;
      }
      const containScale = Math.min(stageW / vw, stageH / vh);
      const cssW = Math.max(1, Math.round(vw * containScale));
      const cssH = Math.max(1, Math.round(vh * containScale));
      const dpr = Math.min(2, Math.max(1, window.devicePixelRatio || 1));
      let targetW = Math.max(1, Math.round(cssW * dpr));
      let targetH = Math.max(1, Math.round(cssH * dpr));
      const maxDim = Math.max(targetW, targetH);
      if (maxDim > gpuCaps.maxTextureSize) {
        const clamp = gpuCaps.maxTextureSize / maxDim;
        targetW = Math.max(1, Math.round(targetW * clamp));
        targetH = Math.max(1, Math.round(targetH * clamp));
      }
      return { vw, vh, cssW, cssH, targetW, targetH };
    };

    const setLabelSafe = (label: string) => {
      if (label !== lastLabel) {
        lastLabel = label;
        setUpscaleLabel(label);
      }
    };

    const setActiveSafe = (next: boolean) => {
      if (next !== lastActive) {
        lastActive = next;
        setUpscaleActive(next);
      }
    };

    const renderFrameOnce = (force: boolean) => {
      if (cancelled) return;
      if (video.readyState < 2 || video.videoWidth === 0 || video.videoHeight === 0) {
        return;
      }
      const layout = computeLayout();
      if (!layout) return;

      if (layout.cssW !== lastCssW || layout.cssH !== lastCssH) {
        lastCssW = layout.cssW;
        lastCssH = layout.cssH;
        setCanvasCssSize({ w: layout.cssW, h: layout.cssH });
      }

      const mode = resolveEffectiveUpscaleMode(
        requestedUpscaling,
        gpuCaps,
        layout.vw,
        layout.vh,
        layout.targetW,
        layout.targetH
      );

      if (mode === 'off') {
        setLabelSafe(
          !gpuCaps.hardwareAccelerated && requestedUpscaling === 'auto'
            ? 'Aus (Software-GPU)'
            : 'Aus (1:1 Nativ)'
        );
        setActiveSafe(false);
        return;
      }

      if (!force && lastDrawnVideoTime === video.currentTime && renderedVersion === lastForceVersion) {
        return;
      }

      try {
        if (!upscalerRef.current) {
          upscalerRef.current = new WebGL2GpuUpscaler(canvas);
        }
        upscalerRef.current.renderFrame(
          video,
          layout.targetW,
          layout.targetH,
          mode,
          mode === 'lanczos-cas' ? 0.55 : 0.45
        );
        lastDrawnVideoTime = video.currentTime;
        renderedVersion = lastForceVersion;
        const label =
          mode === 'lanczos-cas'
            ? `Bicubic+CAS (${layout.vw}×${layout.vh} → ${layout.targetW}×${layout.targetH})`
            : `CAS (${layout.targetW}×${layout.targetH})`;
        setLabelSafe(label);
        setActiveSafe(true);
      } catch {
        setActiveSafe(false);
        setLabelSafe('Aus (Fallback)');
        setUpscaleFailed(true);
      }
    };

    const scheduleRedraw = () => {
      lastForceVersion += 1;
      if (rafId === 0) {
        rafId = window.requestAnimationFrame(() => {
          rafId = 0;
          renderFrameOnce(true);
        });
      }
    };

    const onVideoFrame = () => {
      if (cancelled) return;
      renderFrameOnce(true);
      if (typeof rvfcVideo.requestVideoFrameCallback === 'function') {
        rvfcId = rvfcVideo.requestVideoFrameCallback(onVideoFrame);
      }
    };

    let pollRafId = 0;
    const pollLoop = () => {
      if (cancelled) return;
      renderFrameOnce(false);
      pollRafId = window.requestAnimationFrame(pollLoop);
    };

    if (typeof rvfcVideo.requestVideoFrameCallback === 'function') {
      rvfcId = rvfcVideo.requestVideoFrameCallback(onVideoFrame);
      scheduleRedraw();
    } else {
      pollRafId = window.requestAnimationFrame(pollLoop);
    }

    const resizeObserver =
      typeof ResizeObserver !== 'undefined'
        ? new ResizeObserver(() => scheduleRedraw())
        : null;
    resizeObserver?.observe(stage);

    const onContextLost = (e: Event) => {
      e.preventDefault();
      setActiveSafe(false);
      setLabelSafe('Aus (Kontextverlust)');
      setUpscaleFailed(true);
    };
    canvas.addEventListener('webglcontextlost', onContextLost);
    video.addEventListener('loadeddata', scheduleRedraw);
    video.addEventListener('resize', scheduleRedraw);

    return () => {
      cancelled = true;
      resizeObserver?.disconnect();
      canvas.removeEventListener('webglcontextlost', onContextLost);
      video.removeEventListener('loadeddata', scheduleRedraw);
      video.removeEventListener('resize', scheduleRedraw);
      if (rafId) window.cancelAnimationFrame(rafId);
      if (pollRafId) window.cancelAnimationFrame(pollRafId);
      if (rvfcId && typeof rvfcVideo.cancelVideoFrameCallback === 'function') {
        rvfcVideo.cancelVideoFrameCallback(rvfcId);
      }
      if (upscalerRef.current) {
        upscalerRef.current.dispose();
        upscalerRef.current = null;
      }
    };
  }, [requestedUpscaling, gpuCaps, upscaleFailed]);

  const isIPadClient =
    /iPad/i.test(navigator.userAgent || '') ||
    (/Macintosh/i.test(navigator.userAgent || '') && (navigator.maxTouchPoints || 0) > 1);

  // Touch state
  const touchStateRef = useRef<{
    active: Map<number, { x: number; y: number; startX: number; startY: number }>;
    startTime: number;
    maxFingerCount: number;
    moved: boolean;
    draggingLeft: boolean;
    longPressTimer: number | null;
    lastTwoFingerCenter: { x: number; y: number } | null;
    lastTapTime: number;
    lastTapPos: { x: number; y: number };
  }>({
    active: new Map(),
    startTime: 0,
    maxFingerCount: 0,
    moved: false,
    draggingLeft: false,
    longPressTimer: null,
    lastTwoFingerCenter: null,
    lastTapTime: 0,
    lastTapPos: { x: 0, y: 0 },
  });

  useEffect(() => {
    const video = videoRef.current;
    if (!video || !stream) return;
    video.muted = true;
    video.playsInline = true;
    video.autoplay = true;
    video.srcObject = stream;
    video.play().catch(() => undefined);

    // Ensure WebRTC delivers a keyframe if desktop is idle on initial connect and keep playback running on iPadOS Safari
    const timer = window.setInterval(() => {
      if (video.paused && video.readyState >= 2) {
        video.play().catch(() => undefined);
      }
      if (video.videoWidth > 0 && video.readyState >= 2 && !video.paused) {
        window.clearInterval(timer);
        return;
      }
      sendControlMessage({ type: 'request_keyframe' });
      video.play().catch(() => undefined);
    }, 600);
    return () => window.clearInterval(timer);
  }, [stream, sendControlMessage]);

  // Keep screen awake during streaming where supported
  useEffect(() => {
    let sentinel: { release: () => Promise<void> } | null = null;
    const nav = navigator as Navigator & { wakeLock?: { request: (type: 'screen') => Promise<{ release: () => Promise<void> }> } };
    nav.wakeLock?.request('screen').then((s) => { sentinel = s; }).catch(() => undefined);
    return () => {
      sentinel?.release().catch(() => undefined);
    };
  }, []);

  useEffect(() => {
    const onFsChange = () => {
      const doc = document as Document & { webkitFullscreenElement?: Element | null };
      setIsFullscreen(Boolean(doc.fullscreenElement || doc.webkitFullscreenElement));
    };
    const onPlChange = () => {
      setPointerLocked(Boolean(document.pointerLockElement));
    };
    document.addEventListener('fullscreenchange', onFsChange);
    document.addEventListener('webkitfullscreenchange', onFsChange);
    document.addEventListener('pointerlockchange', onPlChange);
    return () => {
      document.removeEventListener('fullscreenchange', onFsChange);
      document.removeEventListener('webkitfullscreenchange', onFsChange);
      document.removeEventListener('pointerlockchange', onPlChange);
    };
  }, []);

  // Compute exact normalized [0, 1] coordinates inside object-fit: contain <video>
  const normalizeClientCoords = useCallback((clientX: number, clientY: number): { xNorm: number; yNorm: number } => {
    const video = videoRef.current;
    if (!video) return { xNorm: 0.5, yNorm: 0.5 };
    const rect = video.getBoundingClientRect();
    const vw = video.videoWidth || rect.width;
    const vh = video.videoHeight || rect.height;
    if (rect.width <= 0 || rect.height <= 0 || vw <= 0 || vh <= 0) {
      return { xNorm: 0.5, yNorm: 0.5 };
    }
    const videoAspect = vw / vh;
    const boxAspect = rect.width / rect.height;

    let renderW = rect.width;
    let renderH = rect.height;
    let offsetX = 0;
    let offsetY = 0;

    if (boxAspect > videoAspect) {
      renderH = rect.height;
      renderW = renderH * videoAspect;
      offsetX = (rect.width - renderW) / 2;
    } else {
      renderW = rect.width;
      renderH = renderW / videoAspect;
      offsetY = (rect.height - renderH) / 2;
    }

    const xNorm = Math.min(1, Math.max(0, (clientX - rect.left - offsetX) / renderW));
    const yNorm = Math.min(1, Math.max(0, (clientY - rect.top - offsetY) / renderH));
    return { xNorm, yNorm };
  }, []);

  const addRipple = useCallback((x: number, y: number) => {
    const id = ++rippleIdRef.current;
    setRipples((prev) => [...prev.slice(-4), { id, x, y }]);
    window.setTimeout(() => {
      setRipples((prev) => prev.filter((r) => r.id !== id));
    }, 360);
  }, []);

  // Keyboard listeners
  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.target === hiddenInputRef.current) {
        if (e.key === 'Backspace' || e.key === 'Enter' || e.key === 'Tab' || e.key === 'Escape' || e.key.startsWith('Arrow')) {
          const vk = resolveMacKeyCode(e.code || e.key, config.mapCtrlToCmd);
          if (vk !== null) {
            e.preventDefault();
            const mods = extractModifiers(e, config.mapCtrlToCmd);
            sendControlMessage({ type: 'key', action: 'down', macKeyCode: vk, modifiers: mods });
          }
        }
        return;
      }

      // Avoid hijacking browser F12 dev tools if needed; handle all desktop shortcuts cleanly
      e.preventDefault();
      if (shouldInjectAsUnicodeText(e, config.unicodeTextMode, config.mapCtrlToCmd)) {
        if (!e.repeat) {
          sendControlMessage({ type: 'text', text: e.key });
        }
        return;
      }

      const vk = resolveMacKeyCode(e.code, config.mapCtrlToCmd);
      if (vk === null) return;
      const mods = extractModifiers(e, config.mapCtrlToCmd);
      sendControlMessage({ type: 'key', action: 'down', macKeyCode: vk, modifiers: mods });
    };

    const onKeyUp = (e: KeyboardEvent) => {
      if (e.target === hiddenInputRef.current) {
        if (e.key === 'Backspace' || e.key === 'Enter' || e.key === 'Tab' || e.key === 'Escape' || e.key.startsWith('Arrow')) {
          const vk = resolveMacKeyCode(e.code || e.key, config.mapCtrlToCmd);
          if (vk !== null) {
            const mods = extractModifiers(e, config.mapCtrlToCmd);
            sendControlMessage({ type: 'key', action: 'up', macKeyCode: vk, modifiers: mods });
          }
        }
        return;
      }
      e.preventDefault();
      const vk = resolveMacKeyCode(e.code, config.mapCtrlToCmd);
      if (vk === null) return;
      const mods = extractModifiers(e, config.mapCtrlToCmd);
      sendControlMessage({ type: 'key', action: 'up', macKeyCode: vk, modifiers: mods });
    };

    const releaseAll = () => {
      sendControlMessage({ type: 'release_all_keys' });
    };

    window.addEventListener('keydown', onKeyDown);
    window.addEventListener('keyup', onKeyUp);
    window.addEventListener('blur', releaseAll);
    document.addEventListener('visibilitychange', releaseAll);
    return () => {
      window.removeEventListener('keydown', onKeyDown);
      window.removeEventListener('keyup', onKeyUp);
      window.removeEventListener('blur', releaseAll);
      document.removeEventListener('visibilitychange', releaseAll);
    };
  }, [config.mapCtrlToCmd, config.unicodeTextMode, sendControlMessage]);

  const handlePointerMove = (e: React.PointerEvent<HTMLVideoElement>) => {
    if (e.pointerType === 'touch') return;
    if (isIPadClient && !ipadHintShownRef.current) {
      ipadHintShownRef.current = true;
      setIpadTrackpadHint(true);
    }
    if (document.pointerLockElement === e.currentTarget) {
      sendBinaryInput(encodeMouseMoveRel(e.movementX, e.movementY, e.buttons));
      return;
    }
    const { xNorm, yNorm } = normalizeClientCoords(e.clientX, e.clientY);
    // Always transmit pointer moves immediately on the unreliable UDP/SCTP channel without rAF delay
    sendBinaryInput(encodeMouseMoveAbs(xNorm, yNorm, e.buttons));
  };

  const handlePointerDown = (e: React.PointerEvent<HTMLVideoElement>) => {
    if (e.pointerType === 'touch') return;
    e.preventDefault();
    if (e.currentTarget.paused) {
      e.currentTarget.play().catch(() => undefined);
    }
    if (config.pointerLock && !document.pointerLockElement && e.currentTarget.requestPointerLock) {
      try {
        e.currentTarget.requestPointerLock();
      } catch {
        // ignore
      }
    }
    const { xNorm, yNorm } = normalizeClientCoords(e.clientX, e.clientY);
    sendBinaryInput(encodeMouseButton(e.button, true, xNorm, yNorm));
  };

  const handlePointerUp = (e: React.PointerEvent<HTMLVideoElement>) => {
    if (e.pointerType === 'touch') return;
    e.preventDefault();
    const { xNorm, yNorm } = normalizeClientCoords(e.clientX, e.clientY);
    sendBinaryInput(encodeMouseButton(e.button, false, xNorm, yNorm));
  };

  const handleWheel = (e: React.WheelEvent<HTMLVideoElement>) => {
    e.preventDefault();
    const isPixel = e.deltaMode === 0;
    sendBinaryInput(encodeWheel(e.deltaX, e.deltaY, isPixel));
  };

  // Touch Gestures for iPad / iPhone
  const clearLongPressTimer = () => {
    const t = touchStateRef.current;
    if (t.longPressTimer !== null) {
      window.clearTimeout(t.longPressTimer);
      t.longPressTimer = null;
    }
  };

  const handleTouchStart = (e: React.TouchEvent<HTMLVideoElement>) => {
    if (e.currentTarget.paused) {
      e.currentTarget.play().catch(() => undefined);
    }
    if (!config.touchMode) return;
    e.preventDefault();
    const ts = touchStateRef.current;
    for (let i = 0; i < e.changedTouches.length; i++) {
      const touch = e.changedTouches[i];
      ts.active.set(touch.identifier, {
        x: touch.clientX,
        y: touch.clientY,
        startX: touch.clientX,
        startY: touch.clientY,
      });
    }
    ts.maxFingerCount = Math.max(ts.maxFingerCount, ts.active.size);

    if (ts.active.size === 1) {
      const [only] = Array.from(ts.active.values());
      ts.startTime = performance.now();
      ts.moved = false;
      ts.draggingLeft = false;
      ts.lastTwoFingerCenter = null;

      clearLongPressTimer();
      ts.longPressTimer = window.setTimeout(() => {
        if (!ts.moved && ts.active.size === 1 && !ts.draggingLeft) {
          const { xNorm, yNorm } = normalizeClientCoords(only.x, only.y);
          addRipple(only.x, only.y);
          sendBinaryInput(encodeMouseButton(2, true, xNorm, yNorm));
          sendBinaryInput(encodeMouseButton(2, false, xNorm, yNorm));
          ts.moved = true; // prevent duplicate left click on lift
        }
      }, 480);
    } else if (ts.active.size === 2) {
      clearLongPressTimer();
      if (ts.draggingLeft) {
        const first = Array.from(ts.active.values())[0];
        const { xNorm, yNorm } = normalizeClientCoords(first.x, first.y);
        sendBinaryInput(encodeMouseButton(0, false, xNorm, yNorm));
        ts.draggingLeft = false;
      }
      const pts = Array.from(ts.active.values());
      ts.lastTwoFingerCenter = {
        x: (pts[0].x + pts[1].x) / 2,
        y: (pts[0].y + pts[1].y) / 2,
      };
    }
  };

  const handleTouchMove = (e: React.TouchEvent<HTMLVideoElement>) => {
    if (!config.touchMode) return;
    e.preventDefault();
    const ts = touchStateRef.current;
    for (let i = 0; i < e.changedTouches.length; i++) {
      const touch = e.changedTouches[i];
      const existing = ts.active.get(touch.identifier);
      if (existing) {
        existing.x = touch.clientX;
        existing.y = touch.clientY;
      }
    }

    if (ts.active.size === 1 && ts.maxFingerCount === 1) {
      const [only] = Array.from(ts.active.values());
      const dist = Math.hypot(only.x - only.startX, only.y - only.startY);
      if (dist > 8) {
        ts.moved = true;
        clearLongPressTimer();
        const { xNorm, yNorm } = normalizeClientCoords(only.x, only.y);
        if (!ts.draggingLeft) {
          const startPos = normalizeClientCoords(only.startX, only.startY);
          sendBinaryInput(encodeMouseButton(0, true, startPos.xNorm, startPos.yNorm));
          ts.draggingLeft = true;
        }
        sendBinaryInput(encodeMouseMoveAbs(xNorm, yNorm, 1));
      }
    } else if (ts.active.size >= 2) {
      const pts = Array.from(ts.active.values());
      const center = { x: (pts[0].x + pts[1].x) / 2, y: (pts[0].y + pts[1].y) / 2 };
      if (ts.lastTwoFingerCenter) {
        const dx = ts.lastTwoFingerCenter.x - center.x;
        const dy = ts.lastTwoFingerCenter.y - center.y;
        if (Math.hypot(dx, dy) > 1.5) {
          ts.moved = true;
          sendBinaryInput(encodeWheel(dx * 1.6, dy * 1.6, true));
        }
      }
      ts.lastTwoFingerCenter = center;
    }
  };

  const handleTouchEnd = (e: React.TouchEvent<HTMLVideoElement>) => {
    if (!config.touchMode) return;
    e.preventDefault();
    const ts = touchStateRef.current;
    clearLongPressTimer();

    const endedTouches: Array<{ x: number; y: number }> = [];
    for (let i = 0; i < e.changedTouches.length; i++) {
      const touch = e.changedTouches[i];
      endedTouches.push({ x: touch.clientX, y: touch.clientY });
      ts.active.delete(touch.identifier);
    }

    if (ts.active.size === 0) {
      const elapsed = performance.now() - ts.startTime;
      const lastPt = endedTouches[0];

      if (ts.draggingLeft && lastPt) {
        const { xNorm, yNorm } = normalizeClientCoords(lastPt.x, lastPt.y);
        sendBinaryInput(encodeMouseButton(0, false, xNorm, yNorm));
        ts.draggingLeft = false;
      } else if (!ts.moved && elapsed < 320 && lastPt) {
        const { xNorm, yNorm } = normalizeClientCoords(lastPt.x, lastPt.y);
        addRipple(lastPt.x, lastPt.y);
        if (ts.maxFingerCount >= 2) {
          // Two-finger tap -> Right click
          sendBinaryInput(encodeMouseButton(2, true, xNorm, yNorm));
          sendBinaryInput(encodeMouseButton(2, false, xNorm, yNorm));
        } else {
          // One-finger tap (or double-tap) -> Left click
          sendBinaryInput(encodeMouseMoveAbs(xNorm, yNorm, 0));
          sendBinaryInput(encodeMouseButton(0, true, xNorm, yNorm));
          sendBinaryInput(encodeMouseButton(0, false, xNorm, yNorm));
          ts.lastTapTime = performance.now();
          ts.lastTapPos = { x: lastPt.x, y: lastPt.y };
        }
      }
      ts.maxFingerCount = 0;
      ts.lastTwoFingerCenter = null;
    }
  };

  const toggleFullscreen = () => {
    const el = stageRef.current as (HTMLDivElement & { webkitRequestFullscreen?: () => Promise<void> | void }) | null;
    const doc = document as Document & {
      webkitFullscreenElement?: Element | null;
      webkitExitFullscreen?: () => Promise<void> | void;
    };
    if (!el) return;
    if (doc.fullscreenElement || doc.webkitFullscreenElement) {
      (doc.exitFullscreen || doc.webkitExitFullscreen)?.call(doc);
    } else {
      (el.requestFullscreen || el.webkitRequestFullscreen)?.call(el);
    }
  };

  const focusVirtualKeyboard = () => {
    hiddenInputRef.current?.focus();
  };

  const handleVirtualInput = (e: React.FormEvent<HTMLInputElement>) => {
    const val = e.currentTarget.value;
    if (val) {
      sendControlMessage({ type: 'text', text: val });
      e.currentTarget.value = '';
    }
  };

  return (
    <div className="stream-root hide-cursor-zone" ref={stageRef}>
      <div className="stream-stage hide-cursor">
        <canvas
          ref={canvasRef}
          className="upscale-canvas hide-cursor"
          aria-hidden="true"
          style={{
            width: canvasCssSize.w > 0 ? `${canvasCssSize.w}px` : '100%',
            height: canvasCssSize.h > 0 ? `${canvasCssSize.h}px` : '100%',
            opacity: upscaleActive ? 1 : 0,
          }}
        />
        <video
          ref={videoRef}
          className="stream-video hide-cursor"
          style={{
            opacity: upscaleActive ? 0.001 : 1,
            background: upscaleActive ? 'transparent' : '#000000',
          }}
          autoPlay
          playsInline
          muted
          disablePictureInPicture
          onLoadedMetadata={() => videoRef.current?.play().catch(() => undefined)}
          onCanPlay={() => videoRef.current?.play().catch(() => undefined)}
          onContextMenu={(e) => e.preventDefault()}
          onPointerMove={handlePointerMove}
          onPointerDown={handlePointerDown}
          onPointerUp={handlePointerUp}
          onWheel={handleWheel}
          onTouchStart={handleTouchStart}
          onTouchMove={handleTouchMove}
          onTouchEnd={handleTouchEnd}
          onTouchCancel={handleTouchEnd}
        />
      </div>

      {config.performanceOverlay && (
        <PerformanceOverlay metrics={metrics} upscaleLabel={upscaleLabel} />
      )}

      {ripples.map((r) => (
        <span key={r.id} className="touch-feedback" style={{ left: r.x, top: r.y }} />
      ))}

      <input
        ref={hiddenInputRef}
        className="virtual-kb-input"
        type="text"
        autoCapitalize="none"
        autoCorrect="off"
        spellCheck={false}
        onInput={handleVirtualInput}
        aria-hidden="true"
      />

      <div className="control-bar-wrap">
        <div className={`control-bar ${toolbarExpanded ? '' : 'collapsed'}`}>
          {toolbarExpanded ? (
            <>
              <button
                className="pill-btn"
                onClick={focusVirtualKeyboard}
                title="Virtuelle Tastatur"
              >
                <Keyboard size={15} />
                <span className="hide-sm">Tastatur</span>
              </button>
              <button
                className="pill-btn"
                onClick={onSyncClipboard}
                title="Zwischenablage an Mac senden"
              >
                <Clipboard size={15} />
                <span className="hide-sm">Clipboard</span>
              </button>
              <button
                className={`pill-btn ${config.performanceOverlay ? 'active' : ''}`}
                onClick={() => onUpdateConfig({ performanceOverlay: !config.performanceOverlay })}
                title="Performance-Statistiken"
              >
                <Activity size={15} />
                <span className="hide-sm">Stats</span>
              </button>
              <button
                className="pill-btn"
                onClick={onOpenBenchmark}
                title="Benchmark & Profilvergleich"
              >
                <BarChart3 size={15} />
                <span className="hide-sm">Test</span>
              </button>
              <button
                className="pill-btn"
                onClick={toggleFullscreen}
                title="Vollbild"
              >
                {isFullscreen ? <Minimize2 size={15} /> : <Maximize2 size={15} />}
                <span className="hide-sm">{isFullscreen ? 'Beenden' : 'Vollbild'}</span>
              </button>
              <button
                className="pill-btn"
                onClick={onOpenSettings}
                title="Qualität & Einstellungen"
              >
                <Settings size={15} />
                <span className="hide-sm">Qualität</span>
              </button>
              <button
                className="pill-btn danger"
                onClick={onDisconnect}
                title="Verbindung trennen"
              >
                <Power size={15} />
                <span className="hide-sm">Trennen</span>
              </button>
              <button
                className="pill-btn"
                onClick={() => setToolbarExpanded(false)}
                aria-label="Steuerungsleiste ausblenden"
                title="Leiste einklappen"
              >
                <ChevronUp size={15} />
              </button>
            </>
          ) : (
            <button
              className="pill-btn"
              onClick={() => setToolbarExpanded(true)}
              aria-label="Steuerungsleiste einblenden"
            >
              <ChevronDown size={15} />
              <span>Steuerung</span>
            </button>
          )}
        </div>

        {(statusMessage || pointerLocked) && (
          <div className="status-pill" style={{ fontSize: 11.5 }}>
            {statusMessage || 'Maus gefangen (Esc zum Lösen)'}
          </div>
        )}
        {ipadTrackpadHint && (
          <div className="status-pill trackpad-hint-pill">
            <span>
              iPad-Trackpad aktiv · Tipp für 1 Zeiger: Vollbild nutzen oder iPad-Einstellungen → Bedienungshilfen → Zeigersteuerung → „Zeiger automatisch ausblenden“
            </span>
            <button
              type="button"
              className="hint-close-btn"
              onClick={() => setIpadTrackpadHint(false)}
            >
              OK
            </button>
          </div>
        )}
      </div>
    </div>
  );
};
