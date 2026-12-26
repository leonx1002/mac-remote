import React, { useCallback, useEffect, useRef, useState } from 'react';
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
import { PerformanceMetrics, StreamConfig } from '../types/protocol';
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
  const hiddenInputRef = useRef<HTMLInputElement | null>(null);

  const [toolbarExpanded, setToolbarExpanded] = useState(true);
  const [isFullscreen, setIsFullscreen] = useState(false);
  const [pointerLocked, setPointerLocked] = useState(false);
  const [ipadTrackpadHint, setIpadTrackpadHint] = useState(false);
  const [ripples, setRipples] = useState<TapRipple[]>([]);
  const rippleIdRef = useRef(0);
  const ipadHintShownRef = useRef(false);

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

  const pendingMoveRef = useRef<{ xNorm: number; yNorm: number; mask: number } | null>(null);
  const moveRafRef = useRef<number | null>(null);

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

  // Desktop Mouse Handlers
  const scheduleAbsMove = useCallback(
    (xNorm: number, yNorm: number, mask: number) => {
      pendingMoveRef.current = { xNorm, yNorm, mask };
      if (moveRafRef.current !== null) return;
      moveRafRef.current = window.requestAnimationFrame(() => {
        moveRafRef.current = null;
        const p = pendingMoveRef.current;
        if (p) {
          pendingMoveRef.current = null;
          sendBinaryInput(encodeMouseMoveAbs(p.xNorm, p.yNorm, p.mask));
        }
      });
    },
    [sendBinaryInput]
  );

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
    if (config.profile === 'gaming' || config.streamingMode === 'low-latency') {
      // Direct immediate send for ultra-low input latency without waiting for next rAF tick
      sendBinaryInput(encodeMouseMoveAbs(xNorm, yNorm, e.buttons));
    } else {
      scheduleAbsMove(xNorm, yNorm, e.buttons);
    }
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
        <video
          ref={videoRef}
          className="stream-video hide-cursor"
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

      {config.performanceOverlay && <PerformanceOverlay metrics={metrics} />}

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
