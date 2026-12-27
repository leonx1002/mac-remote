import React from 'react';
import { X } from 'lucide-react';
import {
  CodecPreference,
  ControlMode,
  FpsOption,
  HostPublicInfo,
  ResolutionPreset,
  StreamConfig,
  StreamingMode,
  UpscalingMode,
} from '../types/protocol';
import { detectGpuUpscaleCapabilities } from '../utils/gpuUpscaler';
import { isHostSmartStreamingSupported } from '../utils/smartStreaming';

interface Props {
  open: boolean;
  onClose: () => void;
  config: StreamConfig;
  hostInfo: HostPublicInfo | null;
  onChange: (patch: Partial<StreamConfig>) => void;
}

const ALL_RESOLUTIONS: { value: ResolutionPreset; label: string }[] = [
  { value: 'auto', label: 'Auto (Optimiert)' },
  { value: '720p', label: '720p' },
  { value: '1080p', label: '1080p Full HD' },
  { value: '1440p', label: '1440p QHD' },
  { value: '4k', label: '4K UHD' },
];

const ALL_FPS: { value: FpsOption; label: string }[] = [
  { value: 'auto', label: 'Auto (Display-nativ)' },
  { value: 30, label: '30 FPS' },
  { value: 60, label: '60 FPS' },
  { value: 90, label: '90 FPS' },
  { value: 120, label: '120 FPS' },
];

export const SettingsModal: React.FC<Props> = ({ open, onClose, config, hostInfo, onChange }) => {
  if (!open) return null;

  const supportedRes = hostInfo?.capabilities.supportedResolutions ?? ['auto', '720p', '1080p', '1440p'];
  const supportedFps = hostInfo?.capabilities.supportedFps ?? [30, 60];
  const supportedCodecs = hostInfo?.capabilities.supportedWebRtcCodecs ?? ['h264', 'h264-baseline', 'vp9', 'av1', 'vp8'];
  const hwH264 = hostInfo?.capabilities.hardwareH264 ?? true;
  const hevcSupported = hostInfo?.capabilities.hevcWebRtcSupported ?? false;
  const pointerLockSupported = typeof document.documentElement.requestPointerLock === 'function';
  const gpuCaps = detectGpuUpscaleCapabilities();
  const hostSupportsSmart = hostInfo ? isHostSmartStreamingSupported(hostInfo) : true;
  const controlMode: ControlMode = config.smartStreaming?.enabled && hostSupportsSmart ? 'smart' : 'manual';

  const updateSmartToggle = (key: keyof StreamConfig['smartStreaming'], val: boolean) => {
    onChange({
      smartStreaming: {
        ...config.smartStreaming,
        [key]: val,
      },
    });
  };

  return (
    <div className="modal-backdrop" role="dialog" aria-modal="true" aria-label="Streaming Einstellungen">
      <div className="modal-panel">
        <div className="modal-header">
          <h2>Einstellungen</h2>
          <button className="pill-btn" onClick={onClose} aria-label="Schließen">
            <X size={18} />
          </button>
        </div>

        <div className="setting-group">
          <div className="setting-section-title">Streaming-Modus</div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Steuerungsmodus</span>
              <span className="setting-desc">
                {controlMode === 'smart'
                  ? 'Passt Bitrate, Auflösung, FPS & Inhaltsmodus live an.'
                  : !hostSupportsSmart
                    ? 'Host-Version unterstützt Smart Streaming nicht (Manuell aktiv).'
                    : 'Feste Vorgaben durch manuelles Profil oder eigene Limits.'}
              </span>
            </div>
            <select
              className="setting-select"
              value={controlMode}
              onChange={(e) => {
                const nextMode = e.target.value as ControlMode;
                if (nextMode === 'smart') {
                  onChange({
                    profile: 'smart',
                    smartStreaming: { ...config.smartStreaming, enabled: true },
                  });
                } else {
                  onChange({
                    profile: config.profile === 'smart' ? 'remote-work' : config.profile,
                    smartStreaming: { ...config.smartStreaming, enabled: false },
                  });
                }
              }}
            >
              <option value="smart" disabled={!hostSupportsSmart}>
                Automatisch (Smart Streaming){!hostSupportsSmart ? ' (Nicht unterstützt)' : ''}
              </option>
              <option value="manual">Manuell</option>
            </select>
          </div>

          {controlMode === 'smart' ? (
            <>
              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Automatische Auflösungsanpassung</span>
                  <span className="setting-desc">Skaliert dynamisch je nach Bandbreite, Encoder & Decoder</span>
                </div>
                <input
                  type="checkbox"
                  checked={config.smartStreaming.autoResolution}
                  onChange={(e) => updateSmartToggle('autoResolution', e.target.checked)}
                />
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Automatische FPS-Anpassung</span>
                  <span className="setting-desc">Wechselt kontrolliert zwischen 60 / 30 / 24 FPS bei Engpässen</span>
                </div>
                <input
                  type="checkbox"
                  checked={config.smartStreaming.autoFps}
                  onChange={(e) => updateSmartToggle('autoFps', e.target.checked)}
                />
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Adaptive Bitrate</span>
                  <span className="setting-desc">Gleitende Bitratensteuerung mit Paketverlust- & Jitter-Hysterese</span>
                </div>
                <input
                  type="checkbox"
                  checked={config.smartStreaming.autoBitrate}
                  onChange={(e) => updateSmartToggle('autoBitrate', e.target.checked)}
                />
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Inhaltsabhängige Optimierung</span>
                  <span className="setting-desc">Unterscheidet Desktop/Text, Gaming/Bewegung & statische Screens</span>
                </div>
                <input
                  type="checkbox"
                  checked={config.smartStreaming.contentAware}
                  onChange={(e) => updateSmartToggle('contentAware', e.target.checked)}
                />
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Maximale Auflösung (Obergrenze)</span>
                  <span className="setting-desc">Smart Streaming überschreitet diese Grenze niemals</span>
                </div>
                <select
                  className="setting-select"
                  value={config.resolution}
                  onChange={(e) => onChange({ resolution: e.target.value as ResolutionPreset })}
                >
                  {ALL_RESOLUTIONS.map((opt) => {
                    const disabled = !supportedRes.includes(opt.value);
                    return (
                      <option key={opt.value} value={opt.value} disabled={disabled}>
                        {opt.value === 'auto' ? 'Auto (bis 1440p)' : opt.label}
                        {disabled ? ' (Nicht unterstützt)' : ''}
                      </option>
                    );
                  })}
                </select>
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Maximale Bildrate (Obergrenze)</span>
                  <span className="setting-desc">
                    Host-Display unterstützt maximal {hostInfo?.capabilities.maxRefreshRateHz ?? 60} Hz.
                  </span>
                </div>
                <select
                  className="setting-select"
                  value={String(config.fps)}
                  onChange={(e) => {
                    const v = e.target.value;
                    onChange({ fps: v === 'auto' ? 'auto' : (Number(v) as FpsOption) });
                  }}
                >
                  {ALL_FPS.map((opt) => {
                    const disabled = opt.value !== 'auto' && !supportedFps.includes(opt.value);
                    return (
                      <option key={String(opt.value)} value={String(opt.value)} disabled={disabled}>
                        {opt.label}
                        {disabled ? ' (Display < ' + opt.value + ' Hz)' : ''}
                      </option>
                    );
                  })}
                </select>
              </div>
            </>
          ) : (
            <>
              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Auflösung</span>
                  <span className="setting-desc">
                    Nicht vom Host-Display unterstützte Stufen sind deaktiviert.
                  </span>
                </div>
                <select
                  className="setting-select"
                  value={config.resolution}
                  onChange={(e) => onChange({ resolution: e.target.value as ResolutionPreset })}
                >
                  {ALL_RESOLUTIONS.map((opt) => {
                    const disabled = !supportedRes.includes(opt.value);
                    return (
                      <option key={opt.value} value={opt.value} disabled={disabled}>
                        {opt.label}
                        {disabled ? ' (Nicht unterstützt)' : ''}
                      </option>
                    );
                  })}
                </select>
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Bildrate (FPS)</span>
                  <span className="setting-desc">
                    Host-Display unterstützt maximal {hostInfo?.capabilities.maxRefreshRateHz ?? 60} Hz.
                  </span>
                </div>
                <select
                  className="setting-select"
                  value={String(config.fps)}
                  onChange={(e) => {
                    const v = e.target.value;
                    onChange({ fps: v === 'auto' ? 'auto' : (Number(v) as FpsOption) });
                  }}
                >
                  {ALL_FPS.map((opt) => {
                    const disabled = opt.value !== 'auto' && !supportedFps.includes(opt.value);
                    return (
                      <option key={String(opt.value)} value={String(opt.value)} disabled={disabled}>
                        {opt.label}
                        {disabled ? ' (Display < ' + opt.value + ' Hz)' : ''}
                      </option>
                    );
                  })}
                </select>
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Latenz-Strategie</span>
                  <span className="setting-desc">
                    Niedrige Latenz minimiert Puffer & B-Frames für direkte Steuerung.
                  </span>
                </div>
                <select
                  className="setting-select"
                  value={config.streamingMode}
                  onChange={(e) => onChange({ streamingMode: e.target.value as StreamingMode })}
                >
                  <option value="low-latency">Niedrige Latenz</option>
                  <option value="balanced">Ausgewogen</option>
                  <option value="high-quality">Hohe Bildqualität</option>
                </select>
              </div>

              <div className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">Bitrate</span>
                  <span className="setting-desc">
                    {config.bitrateMode === 'auto'
                      ? 'Adaptive Anpassung an WLAN & Encoder'
                      : `${(config.manualBitrateKbps / 1000).toFixed(0)} Mbps fest`}
                  </span>
                </div>
                <div style={{ display: 'flex', flexDirection: 'column', gap: 6, alignItems: 'flex-end' }}>
                  <select
                    className="setting-select"
                    value={config.bitrateMode}
                    onChange={(e) => onChange({ bitrateMode: e.target.value as 'auto' | 'manual' })}
                  >
                    <option value="auto">Automatisch</option>
                    <option value="manual">Manuell</option>
                  </select>
                  {config.bitrateMode === 'manual' && (
                    <input
                      type="range"
                      min={2000}
                      max={50000}
                      step={1000}
                      value={config.manualBitrateKbps}
                      onChange={(e) => onChange({ manualBitrateKbps: Number(e.target.value) })}
                      style={{ width: 140 }}
                    />
                  )}
                </div>
              </div>
            </>
          )}

          <div className="setting-section-title" style={{ marginTop: 6 }}>
            Codec, GPU & Steuerung
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Videocodec (Aushandlung beim Verbinden)</span>
              <span className="setting-desc">
                H.264 High (VideoToolbox HW) bietet schnellstes Hardware-Encoding ohne B-Frames; VP9/AV1 laufen per CPU.
              </span>
            </div>
            <select
              className="setting-select"
              value={config.codec}
              onChange={(e) => onChange({ codec: e.target.value as CodecPreference })}
            >
              <option value="auto">Auto (H.264 High HW)</option>
              <option value="h264" disabled={!supportedCodecs.includes('h264')}>
                H.264 High CABAC (VideoToolbox HW)
              </option>
              <option value="h264-baseline" disabled={!supportedCodecs.includes('h264-baseline')}>
                H.264 Baseline (Max. Kompatibilität)
              </option>
              <option value="vp9" disabled={!supportedCodecs.includes('vp9')}>
                VP9 {supportedCodecs.includes('vp9') ? '(Scharfer Text / SW)' : '(Nicht unterstützt)'}
              </option>
              <option value="av1" disabled={!supportedCodecs.includes('av1')}>
                AV1 {supportedCodecs.includes('av1') ? '(Kompakt / SW)' : '(Nicht unterstützt)'}
              </option>
              <option value="vp8" disabled={!supportedCodecs.includes('vp8')}>
                VP8 {supportedCodecs.includes('vp8') ? '(Fallback / SW)' : '(Nicht unterstützt)'}
              </option>
              <option value="hevc" disabled={!hevcSupported}>
                HEVC / H.265 (Nicht im WebRTC-Stack)
              </option>
            </select>
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">GPU-Upscaling & Schärfung</span>
              <span className="setting-desc">
                {gpuCaps.supported
                  ? `${gpuCaps.hardwareAccelerated ? 'Hardware WebGL2' : 'Software WebGL2'} (${gpuCaps.renderer.slice(0, 40)})`
                  : 'WebGL2 GPU-Shader von diesem Gerät nicht unterstützt'}
              </span>
            </div>
            <select
              className="setting-select"
              value={gpuCaps.supported ? config.upscaling : 'off'}
              disabled={!gpuCaps.supported}
              onChange={(e) => onChange({ upscaling: e.target.value as UpscalingMode })}
            >
              <option value="auto">
                Auto ({gpuCaps.hardwareAccelerated ? 'Aktiv bei GPU' : 'Aus auf Software-GPU'})
              </option>
              <option value="off">Aus (Natives Video)</option>
              <option value="cas" disabled={!gpuCaps.supported}>
                CAS Schärfung (Text & UI)
              </option>
              <option value="lanczos-cas" disabled={!gpuCaps.supported}>
                Ultra (Bicubic + CAS)
              </option>
            </select>
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Hardware-Encoding (VideoToolbox)</span>
              <span className="setting-desc">
                {hwH264 ? 'Intel Quick Sync / Mac GPU verfügbar' : 'Hardware-Encoder nicht erkannt'}
              </span>
            </div>
            <input
              type="checkbox"
              checked={hwH264 ? config.hardwareEncoding : false}
              disabled={!hwH264}
              onChange={(e) => onChange({ hardwareEncoding: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Touch-Steuerung (iPad / iPhone)</span>
              <span className="setting-desc">1-Finger Tippen/Ziehen, 2-Finger Scrollen & Rechtsklick</span>
            </div>
            <input
              type="checkbox"
              checked={config.touchMode}
              onChange={(e) => onChange({ touchMode: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Nur eigenen Zeiger anzeigen (Mac-Maus ausblenden)</span>
              <span className="setting-desc">
                Falls iPadOS trotz Vollbild seinen runden Trackpad-Punkt zeigt, bleibt so nur ein Zeiger sichtbar.
              </span>
            </div>
            <input
              type="checkbox"
              checked={Boolean(config.hideRemoteCursor)}
              onChange={(e) => onChange({ hideRemoteCursor: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Maus-Fangmodus (Pointer Lock)</span>
              <span className="setting-desc">Relative Mausbewegungen für Desktop-Browser</span>
            </div>
            <input
              type="checkbox"
              checked={pointerLockSupported ? config.pointerLock : false}
              disabled={!pointerLockSupported}
              onChange={(e) => onChange({ pointerLock: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Windows Ctrl als Mac Cmd senden</span>
              <span className="setting-desc">Ctrl+C / Ctrl+V automatisch auf Cmd+C / Cmd+V abbilden</span>
            </div>
            <input
              type="checkbox"
              checked={config.mapCtrlToCmd}
              onChange={(e) => onChange({ mapCtrlToCmd: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Client-Tastaturlayout (Unicode-Text)</span>
              <span className="setting-desc">Zeichen direkt übertragen, falls Host- und Client-Layout abweichen</span>
            </div>
            <input
              type="checkbox"
              checked={config.unicodeTextMode}
              onChange={(e) => onChange({ unicodeTextMode: e.target.checked })}
            />
          </div>

          <div className="setting-row">
            <div className="setting-label">
              <span className="setting-title">Performance-Overlay</span>
              <span className="setting-desc">Live-FPS, Bitrate, Auflösung, Smart Streaming & Latenz einblenden</span>
            </div>
            <input
              type="checkbox"
              checked={config.performanceOverlay}
              onChange={(e) => onChange({ performanceOverlay: e.target.checked })}
            />
          </div>
        </div>
      </div>
    </div>
  );
};
