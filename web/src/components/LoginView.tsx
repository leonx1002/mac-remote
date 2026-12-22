import React, { useState } from 'react';
import {
  AlertTriangle,
  KeyRound,
  Lock,
  Monitor,
  QrCode,
  ShieldCheck,
  Smartphone,
  User,
} from 'lucide-react';
import { AuthStatusInfo, HostPublicInfo } from '../types/protocol';
import { isWebAuthnSupported } from '../utils/webauthn';

interface Props {
  hostInfo: HostPublicInfo | null;
  hostReachable: boolean;
  authStatus: AuthStatusInfo | null;
  initialPin: string;
  onSetupAccount: (username: string, password: string) => Promise<void>;
  onLoginPassword: (
    username: string,
    password: string,
    untrustedDevice: boolean
  ) => Promise<{ authenticated: boolean; requiresPasskey: boolean }>;
  onLoginPasskey: () => Promise<void>;
  onConnectWithPin: (pin: string) => void;
}

export const LoginView: React.FC<Props> = ({
  hostInfo,
  hostReachable,
  authStatus,
  initialPin,
  onSetupAccount,
  onLoginPassword,
  onLoginPasskey,
  onConnectWithPin,
}) => {
  const [username, setUsername] = useState(authStatus?.username || '');
  const [password, setPassword] = useState('');
  const [untrustedDevice, setUntrustedDevice] = useState(true);
  const [step2Required, setStep2Required] = useState(Boolean(authStatus?.preAuthActive));
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [lanPin, setLanPin] = useState(initialPin);
  const [showLanPin, setShowLanPin] = useState(Boolean(initialPin));

  const webAuthnOk = isWebAuthnSupported();
  const needsSetup = authStatus !== null && !authStatus.configured;

  const handleSetup = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      await onSetupAccount(username, password);
      setPassword('');
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Einrichtung fehlgeschlagen.');
    } finally {
      setBusy(false);
    }
  };

  const handlePasswordSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    setError(null);
    setBusy(true);
    try {
      const res = await onLoginPassword(username, password, untrustedDevice);
      setPassword('');
      if (res.requiresPasskey) {
        setStep2Required(true);
        if (webAuthnOk) {
          await onLoginPasskey();
        }
      }
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Anmeldung fehlgeschlagen.');
    } finally {
      setBusy(false);
    }
  };

  const handlePasskeyStep = async () => {
    setError(null);
    setBusy(true);
    try {
      await onLoginPasskey();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Passkey-Bestätigung fehlgeschlagen.');
    } finally {
      setBusy(false);
    }
  };

  return (
    <main className="lobby-shell">
      <div className="lobby-container">
        <section className="glass-card hero-card">
          <div className="brand-header">
            <div className="brand-title-wrap">
              <div className="brand-icon">
                <Monitor size={22} />
              </div>
              <div>
                <h1 className="brand-title">Mac Remote</h1>
                <p className="brand-sub">
                  {hostInfo ? `${hostInfo.hostName} • ${hostInfo.macModel}` : 'Verbinde mit Host…'}
                </p>
              </div>
            </div>
            <div className="status-pill">
              <span className={`status-dot ${hostReachable ? 'online' : 'offline'}`} />
              <span>{hostReachable ? 'Online' : 'Offline'}</span>
            </div>
          </div>

          {!needsSetup && (
            <div className="step-tracker" aria-label="Anmeldeschritte">
              <div className={`step-chip ${!step2Required ? 'active' : 'done'}`}>
                <span className="step-num">1</span>
                <span>Passwort</span>
              </div>
              <div className="step-line" />
              <div className={`step-chip ${step2Required ? 'active' : ''}`}>
                <span className="step-num">2</span>
                <span>Apple Passkey</span>
              </div>
            </div>
          )}

          {needsSetup ? (
            <form onSubmit={handleSetup} className="auth-form">
              <div className="banner info" style={{ marginTop: 0 }}>
                <ShieldCheck size={18} style={{ flexShrink: 0, marginTop: 2 }} />
                <div>
                  <strong>Ersteinrichtung (Argon2id + Passkey)</strong>
                  <div>
                    Erstelle jetzt deinen persönlichen Zugang auf dem Host (min. 8 Zeichen). Danach
                    kannst du deinen iPhone-Passkey hinzufügen.
                  </div>
                </div>
              </div>
              <div className="input-wrap">
                <User size={16} className="input-icon" />
                <input
                  className="auth-input with-icon"
                  type="text"
                  placeholder="Benutzername oder E-Mail"
                  autoComplete="username"
                  value={username}
                  onChange={(e) => setUsername(e.target.value)}
                  required
                />
              </div>
              <div className="input-wrap">
                <Lock size={16} className="input-icon" />
                <input
                  className="auth-input with-icon"
                  type="password"
                  placeholder="Sicheres Passwort (min. 8 Zeichen)"
                  autoComplete="new-password"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  minLength={8}
                  required
                />
              </div>
              <button className="btn-primary" type="submit" disabled={busy || !hostReachable}>
                <Lock size={16} />
                <span>{busy ? 'Speichere (Argon2id)…' : 'Konto erstellen'}</span>
              </button>
            </form>
          ) : step2Required ? (
            <div className="auth-form">
              <div className="banner info" style={{ marginTop: 0 }}>
                <QrCode size={18} style={{ flexShrink: 0, marginTop: 2 }} />
                <div>
                  <strong>Schritt 2: Apple Passkey / WebAuthn</strong>
                  <div>
                    Wähle im Browser-Dialog <strong>„iPhone, iPad oder anderes Gerät“</strong>,
                    scanne den angezeigten QR-Code mit deinem iPhone und bestätige per Face ID.
                  </div>
                </div>
              </div>

              {!webAuthnOk && (
                <div className="banner warn" style={{ marginTop: 0 }}>
                  <AlertTriangle size={17} style={{ flexShrink: 0, marginTop: 2 }} />
                  <span>
                    WebAuthn benötigt eine HTTPS-Domain (z. B. über Tailscale Funnel oder localhost).
                  </span>
                </div>
              )}

              <button
                type="button"
                className="btn-primary"
                onClick={handlePasskeyStep}
                disabled={busy || !webAuthnOk}
              >
                <Smartphone size={17} />
                <span>{busy ? 'Warte auf iPhone Face ID…' : 'Passkey-Dialog / QR-Code öffnen'}</span>
              </button>

              <button
                type="button"
                className="btn-secondary"
                onClick={() => {
                  setStep2Required(false);
                  setError(null);
                }}
              >
                Zurück zur Passwort-Eingabe
              </button>
            </div>
          ) : (
            <form onSubmit={handlePasswordSubmit} className="auth-form">
              <div className="input-wrap">
                <User size={16} className="input-icon" />
                <input
                  className="auth-input with-icon"
                  type="text"
                  placeholder="Benutzername oder E-Mail"
                  autoComplete="username"
                  value={username}
                  onChange={(e) => setUsername(e.target.value)}
                  required
                />
              </div>
              <div className="input-wrap">
                <Lock size={16} className="input-icon" />
                <input
                  className="auth-input with-icon"
                  type="password"
                  placeholder="Passwort"
                  autoComplete="current-password"
                  value={password}
                  onChange={(e) => setPassword(e.target.value)}
                  required
                />
              </div>

              <label className="checkbox-row">
                <input
                  type="checkbox"
                  checked={untrustedDevice}
                  onChange={(e) => setUntrustedDevice(e.target.checked)}
                />
                <span>
                  Fremdes Gerät (z. B. Schul-Laptop) — kurze Sitzung, keine dauerhafte Speicherung
                </span>
              </label>

              <button className="btn-primary" type="submit" disabled={busy || !hostReachable}>
                <KeyRound size={17} />
                <span>
                  {busy
                    ? 'Prüfe…'
                    : authStatus?.requiresPasskey
                      ? 'Weiter zu Passkey (Schritt 2)'
                      : 'Anmelden'}
                </span>
              </button>
            </form>
          )}

          {error && (
            <div className="banner error" role="alert">
              <AlertTriangle size={17} style={{ flexShrink: 0, marginTop: 2 }} />
              <span>{error}</span>
            </div>
          )}

          {authStatus?.allowLocalPin && (
            <div className="lan-pin-box">
              <button
                type="button"
                className="lan-pin-toggle"
                onClick={() => setShowLanPin((v) => !v)}
              >
                {showLanPin ? '▼ Lokaler WLAN-PIN ausblenden' : '▶ Lokaler WLAN-PIN (nur im Heimnetz)'}
              </button>
              {showLanPin && (
                <div style={{ display: 'flex', gap: 8, marginTop: 10 }}>
                  <input
                    className="pin-input"
                    style={{ height: 42, fontSize: 16 }}
                    type="text"
                    inputMode="numeric"
                    maxLength={6}
                    placeholder="6-stellige PIN"
                    value={lanPin}
                    onChange={(e) => setLanPin(e.target.value.replace(/\D/g, '').slice(0, 6))}
                  />
                  <button
                    type="button"
                    className="btn-secondary"
                    style={{ height: 42 }}
                    disabled={lanPin.length < 6 || !hostReachable}
                    onClick={() => onConnectWithPin(lanPin)}
                  >
                    LAN-Start
                  </button>
                </div>
              )}
            </div>
          )}
        </section>
      </div>
    </main>
  );
};
