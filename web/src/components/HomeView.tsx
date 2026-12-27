import React from 'react';
import {
  AlertTriangle,
  Cpu,
  Gamepad2,
  KeyRound,
  Laptop,
  LogOut,
  Monitor,
  Settings,
  ShieldCheck,
  Sliders,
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

  const mainDisplay =
    hostInfo?.capabilities.displays.find((d) => d.isMain) ?? hostInfo?.capabilities.displays[0];

  return (
    <main className="lobby-shell">
      <div className="lobby-container wide">
        <section className="glass-card hero-card">
          <div className="brand-header">
            <div className="brand-title-wrap">
              <div className="brand-icon">
                <Monitor size={22} />
              </div>
              <div>
                <h1 className="brand-title">{hostInfo ? hostInfo.hostName : 'Mac Remote'}</h1>
                <p className="brand-sub">
                  {hostInfo
                    ? `${hostInfo.macModel} • ${hostInfo.macOSVersion}${mainDisplay ? ` • ${mainDisplay.width}×${mainDisplay.height}` : ''}`
                    : 'Suche Mac Host…'}
                </p>
              </div>
            </div>
            <div style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
              <div className="status-pill">
                <span className={`status-dot ${hostReachable ? 'online' : 'offline'}`} />
                <span>{hostReachable ? 'Bereit' : 'Offline'}</span>
              </div>
              <button className="icon-btn" onClick={onLogout} title="Abmelden & Sitzung beenden">
                <LogOut size={16} />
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
              <div className="info-label">Passkeys & Schutz</div>
              <div className="info-value" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <ShieldCheck size={14} style={{ color: 'var(--text)' }} />
                <span>
                  {authStatus?.passkeyCount ? `${authStatus.passkeyCount} Apple Passkey(s)` : 'Argon2id aktiv'}
                </span>
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Netzwerk & Pfad</div>
              <div className="info-value" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <Wifi size={14} style={{ color: 'var(--text)' }} />
                <span>
                  {hostInfo?.remoteAccess?.funnelActive ? 'Tailscale Funnel + P2P' : 'WebRTC P2P / TURN'}
                </span>
              </div>
            </div>
            <div className="info-tile">
              <div className="info-label">Hardware-Pipeline</div>
              <div className="info-value" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                <Cpu size={14} style={{ color: 'var(--text)' }} />
                <span>
                  {hostInfo?.capabilities.hardwareH264 ? 'VideoToolbox Low-Lat' : 'SW'} •{' '}
                  {hostInfo?.capabilities.maxRefreshRateHz ?? 60} Hz
                </span>
              </div>
            </div>
          </div>

          <div style={{ marginBottom: 18 }}>
            <div className="info-label" style={{ marginBottom: 10 }}>
              Streaming-Profil wählen
            </div>
            <div className="profile-cards four">
              <button
                type="button"
                className={`profile-pill profile-card ${activeProfile === 'smart' ? 'active' : ''}`}
                onClick={() => onSelectProfile('smart')}
              >
                <div className="profile-card-top">
                  <Sliders size={16} />
                  <span>Smart Streaming</span>
                </div>
                <span className="profile-card-sub">Auto • Adaptiv & Inhalt</span>
              </button>
              <button
                type="button"
                className={`profile-pill profile-card ${activeProfile === 'remote-work' ? 'active' : ''}`}
                onClick={() => onSelectProfile('remote-work')}
              >
                <div className="profile-card-top">
                  <Laptop size={16} />
                  <span>Remote Work</span>
                </div>
                <span className="profile-card-sub">Manuell • 1080p Textfokus</span>
              </button>
              <button
                type="button"
                className={`profile-pill profile-card ${activeProfile === 'gaming' ? 'active' : ''}`}
                onClick={() => onSelectProfile('gaming')}
              >
                <div className="profile-card-top">
                  <Gamepad2 size={16} />
                  <span>Gaming</span>
                </div>
                <span className="profile-card-sub">Manuell • Ultra-Low Latency</span>
              </button>
              <button
                type="button"
                className={`profile-pill profile-card ${activeProfile === 'high-quality' ? 'active' : ''}`}
                onClick={() => onSelectProfile('high-quality')}
              >
                <div className="profile-card-top">
                  <Sparkles size={16} />
                  <span>High Quality</span>
                </div>
                <span className="profile-card-sub">Manuell • 1440p Detail</span>
              </button>
            </div>
          </div>

          <div className="action-row">
            <button
              type="button"
              className="btn-primary hero-connect-btn"
              onClick={onConnect}
              disabled={!hostReachable || isConnecting}
            >
              <Zap size={18} />
              <span>{isConnecting ? statusMessage || 'Verbinde…' : 'Mit Mac verbinden'}</span>
            </button>
            <button type="button" className="btn-secondary" onClick={onOpenSessions} title="Geräte & Passkeys">
              <KeyRound size={16} />
              <span className="hide-sm">Geräte</span>
            </button>
            <button type="button" className="btn-secondary" onClick={onOpenSettings} title="Einstellungen">
              <Settings size={16} />
              <span className="hide-sm">Optionen</span>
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
                Tipp: Unter <strong>Geräte</strong> deinen Apple Passkey (iPhone Face ID) registrieren,
                um dich an fremden Laptops bequem per QR-Code anzumelden.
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
