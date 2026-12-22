import React from 'react';
import {
  AlertTriangle,
  Gamepad2,
  KeyRound,
  Laptop,
  LogOut,
  Monitor,
  Settings,
  ShieldCheck,
  Sparkles,
  Wifi,
  Zap,
} from 'lucide-react';
import {
  AuthStatusInfo,
  ConnectionPhase,
  HostPublicInfo,
  StreamingProfile,
} from '../types/protocol';

interface Props {
  hostInfo: HostPublicInfo | null;
  hostReachable: boolean;
  authStatus: AuthStatusInfo | null;
  activeProfile: StreamingProfile;
  phase: ConnectionPhase;
  statusMessage: string;
  errorMessage: string | null;
  onSelectProfile: (profile: StreamingProfile) => void;
  onConnect: () => void;
  onOpenSettings: () => void;
  onOpenSessions: () => void;
  onLogout: () => void;
}

export const HomeView: React.FC<Props> = ({
  hostInfo,
  hostReachable,
  authStatus,
  activeProfile,
  phase,
  statusMessage,
  errorMessage,
  onSelectProfile,
  onConnect,
  onOpenSettings,
  onOpenSessions,
  onLogout,
}) => {
  const isConnecting =
    phase === 'authenticating' || phase === 'awaiting_approval' || phase === 'negotiating';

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
            <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
              <div className="status-pill">
                <span className={`status-dot ${hostReachable ? 'online' : 'offline'}`} />
                <span>{hostReachable ? 'Online' : 'Offline'}</span>
              </div>
              <button className="pill-btn" onClick={onLogout} title="Abmelden & Sitzung beenden">
                <LogOut size={15} />
              </button>
            </div>
          </div>

          <div className="info-grid">
            <div className="info-tile">
              <div className="info-label">Angemeldet</div>
              <div className="info-value">
                {authStatus?.username || 'Lokaler WLAN-Modus'}
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Passkeys / Sicherheit</div>
              <div className="info-value">
                {authStatus?.passkeyCount ? `${authStatus.passkeyCount} Apple Passkey(s)` : 'Passwort aktiv'}
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Transport</div>
              <div className="info-value" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <Wifi size={14} />
                <span>
                  {hostInfo?.remoteAccess?.funnelActive ? 'Tailscale Funnel + WebRTC' : 'WebRTC P2P / TURN'}
                </span>
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Encoder & Display</div>
              <div className="info-value">
                {hostInfo?.capabilities.hardwareH264 ? 'VideoToolbox HW' : 'SW'} •{' '}
                {hostInfo?.capabilities.maxRefreshRateHz ?? 60} Hz
              </div>
            </div>
          </div>

          <div style={{ marginBottom: 16 }}>
            <div className="info-label" style={{ marginBottom: 8 }}>
              Nutzungsprofil
            </div>
            <div className="profile-pills">
              <button
                type="button"
                className={`profile-pill ${activeProfile === 'remote-work' ? 'active' : ''}`}
                onClick={() => onSelectProfile('remote-work')}
              >
                <Laptop size={15} />
                <span>Remote Work</span>
              </button>
              <button
                type="button"
                className={`profile-pill ${activeProfile === 'gaming' ? 'active' : ''}`}
                onClick={() => onSelectProfile('gaming')}
              >
                <Gamepad2 size={15} />
                <span>Gaming</span>
              </button>
              <button
                type="button"
                className={`profile-pill ${activeProfile === 'high-quality' ? 'active' : ''}`}
                onClick={() => onSelectProfile('high-quality')}
              >
                <Sparkles size={15} />
                <span>High Quality</span>
              </button>
            </div>
          </div>

          <div className="action-row">
            <button
              type="button"
              className="btn-primary"
              onClick={onConnect}
              disabled={!hostReachable || isConnecting}
            >
              <Zap size={17} />
              <span>{isConnecting ? statusMessage || 'Verbinde…' : 'Mit Mac verbinden'}</span>
            </button>
            <button type="button" className="btn-secondary" onClick={onOpenSessions} title="Geräte & Passkeys">
              <KeyRound size={17} />
            </button>
            <button type="button" className="btn-secondary" onClick={onOpenSettings} title="Einstellungen">
              <Settings size={17} />
            </button>
          </div>

          {errorMessage && (
            <div className="banner error" role="alert">
              <AlertTriangle size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <span>{errorMessage}</span>
            </div>
          )}

          {authStatus && authStatus.passkeyCount === 0 && (
            <div className="banner info">
              <ShieldCheck size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <div>
                Empfehlung: Unter <strong>Geräte & Passkeys</strong> deinen Apple Passkey (iPhone
                Face ID) registrieren, damit du dich auf Schul-Laptops per QR-Code anmelden kannst.
              </div>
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
        </section>
      </div>
    </main>
  );
};
