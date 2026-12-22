import React, { useState } from 'react';
import {
  AlertTriangle,
  Monitor,
  Settings,
  ShieldCheck,
  Wifi,
  Zap,
} from 'lucide-react';
import { ConnectionPhase, HostPublicInfo } from '../types/protocol';

interface Props {
  hostInfo: HostPublicInfo | null;
  hostReachable: boolean;
  phase: ConnectionPhase;
  statusMessage: string;
  errorMessage: string | null;
  initialPin: string;
  hasSavedToken: boolean;
  onConnect: (pin?: string) => void;
  onOpenSettings: () => void;
  onClearSavedToken: () => void;
}

export const HomeView: React.FC<Props> = ({
  hostInfo,
  hostReachable,
  phase,
  statusMessage,
  errorMessage,
  initialPin,
  hasSavedToken,
  onConnect,
  onOpenSettings,
  onClearSavedToken,
}) => {
  const [pin, setPin] = useState(initialPin);
  const isConnecting =
    phase === 'authenticating' || phase === 'awaiting_approval' || phase === 'negotiating';

  const isHttps = window.location.protocol === 'https:';
  const showTlsHint = !isHttps && Boolean(hostInfo?.urls.https);

  const handleSubmit = (e: React.FormEvent) => {
    e.preventDefault();
    onConnect(pin);
  };

  return (
    <main className="lobby-shell">
      <div className="lobby-container">
        <section className="glass-card">
          <div className="brand-header">
            <div className="brand-title-wrap">
              <div className="brand-icon">
                <Monitor size={22} />
              </div>
              <div>
                <h1 className="brand-title">Mac Remote</h1>
                <p className="brand-sub">
                  {hostInfo ? `${hostInfo.hostName} • ${hostInfo.macModel}` : 'Suche Mac Host…'}
                </p>
              </div>
            </div>
            <div className="status-pill">
              <span className={`status-dot ${hostReachable ? 'online' : 'offline'}`} />
              <span>{hostReachable ? 'Online' : 'Offline'}</span>
            </div>
          </div>

          <div className="info-grid">
            <div className="info-tile">
              <div className="info-label">Host System</div>
              <div className="info-value">
                {hostInfo ? hostInfo.macOSVersion : 'Nicht erreichbar'}
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Hardware Encoder</div>
              <div className="info-value">
                {hostInfo?.capabilities.hardwareH264
                  ? 'VideoToolbox H.264 HW'
                  : hostInfo
                    ? 'Software Fallback'
                    : '—'}
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Netzwerk & Transport</div>
              <div className="info-value" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <Wifi size={14} />
                <span>{hostReachable ? 'Lokales Netzwerk (WebRTC)' : 'Getrennt'}</span>
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Display Limit</div>
              <div className="info-value">
                {hostInfo?.capabilities.displays[0]
                  ? `${hostInfo.capabilities.displays[0].width}×${hostInfo.capabilities.displays[0].height} @ ${hostInfo.capabilities.maxRefreshRateHz} Hz`
                  : '—'}
              </div>
            </div>
          </div>

          <form onSubmit={handleSubmit}>
            <div className="pin-row">
              <div className="pin-label">
                <span>
                  {hasSavedToken && !pin
                    ? 'Gespeichertes Gerätetoken aktiv (PIN optional)'
                    : '6-stellige Pairing-PIN vom Mac'}
                </span>
                {hasSavedToken && (
                  <button
                    type="button"
                    onClick={onClearSavedToken}
                    style={{
                      background: 'none',
                      border: 'none',
                      color: 'var(--accent)',
                      cursor: 'pointer',
                      fontSize: 12,
                    }}
                  >
                    Token zurücksetzen
                  </button>
                )}
              </div>
              <input
                className="pin-input"
                type="text"
                inputMode="numeric"
                maxLength={6}
                placeholder={hasSavedToken ? '••••••' : '000000'}
                value={pin}
                onChange={(e) => setPin(e.target.value.replace(/\D/g, '').slice(0, 6))}
              />
            </div>

            <div className="action-row">
              <button
                type="submit"
                className="btn-primary"
                disabled={!hostReachable || isConnecting || (!hasSavedToken && pin.length < 6)}
              >
                <Zap size={17} />
                <span>{isConnecting ? statusMessage || 'Verbinde…' : 'Mit Mac verbinden'}</span>
              </button>
              <button type="button" className="btn-secondary" onClick={onOpenSettings}>
                <Settings size={17} />
                <span>Einstellungen</span>
              </button>
            </div>
          </form>

          {errorMessage && (
            <div className="banner error" role="alert">
              <AlertTriangle size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <span>{errorMessage}</span>
            </div>
          )}

          {hostInfo && (!hostInfo.screenRecordingGranted || !hostInfo.accessibilityGranted) && (
            <div className="banner warn">
              <AlertTriangle size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <div>
                <strong>macOS Berechtigung auf dem Host prüfen:</strong>
                <div>
                  {!hostInfo.screenRecordingGranted && '• Bildschirmaufnahme fehlt '}
                  {!hostInfo.accessibilityGranted && '• Bedienungshilfen (Maus/Tastatur) fehlen'}
                </div>
              </div>
            </div>
          )}

          {showTlsHint && (
            <div className="banner info">
              <ShieldCheck size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <div>
                Für die volle iPad/iPhone PWA („Zum Home-Bildschirm“) über HTTPS:{' '}
                <a href="/api/ca.cer">Zertifikat laden</a>, unter iOS/iPadOS installieren &
                vertrauen, dann{' '}
                <a href={hostInfo?.urls.https}>{hostInfo?.urls.https}</a> öffnen.
              </div>
            </div>
          )}
        </section>
      </div>
    </main>
  );
};
