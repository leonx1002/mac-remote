import React, { useEffect, useState } from 'react';
import { KeyRound, Laptop, LogOut, ShieldAlert, Trash2, X } from 'lucide-react';
import { PublicPasskeyInfo, PublicSessionInfo } from '../types/protocol';
import { isWebAuthnSupported } from '../utils/webauthn';

interface Props {
  open: boolean;
  onClose: () => void;
  sessions: PublicSessionInfo[];
  passkeys: PublicPasskeyInfo[];
  onRefresh: () => Promise<void>;
  onRegisterPasskey: (label: string) => Promise<PublicPasskeyInfo>;
  onRevokePasskey: (id: string) => Promise<void>;
  onTerminateSession: (id: string) => Promise<void>;
  onTerminateAll: (keepCurrent: boolean) => Promise<void>;
}

function formatDuration(sec: number): string {
  if (sec < 60) return `${sec}s`;
  const mins = Math.floor(sec / 60);
  if (mins < 60) return `${mins}m`;
  const hrs = Math.floor(mins / 60);
  return `${hrs}h ${mins % 60}m`;
}

export const SessionManagerModal: React.FC<Props> = ({
  open,
  onClose,
  sessions,
  passkeys,
  onRefresh,
  onRegisterPasskey,
  onRevokePasskey,
  onTerminateSession,
  onTerminateAll,
}) => {
  const [label, setLabel] = useState('iPhone Face ID');
  const [busy, setBusy] = useState(false);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);

  useEffect(() => {
    if (open) {
      onRefresh().catch(() => undefined);
    }
  }, [open, onRefresh]);

  if (!open) return null;

  const webAuthnOk = isWebAuthnSupported();

  const handleEnrollPasskey = async () => {
    setError(null);
    setMessage(null);
    setBusy(true);
    try {
      await onRegisterPasskey(label.trim() || 'Apple Passkey');
      setMessage('Passkey erfolgreich registriert.');
      await onRefresh();
    } catch (err) {
      setError(err instanceof Error ? err.message : 'Passkey-Registrierung fehlgeschlagen.');
    } finally {
      setBusy(false);
    }
  };

  return (
    <div className="modal-backdrop" role="dialog" aria-modal="true" aria-label="Geräte und Passkeys">
      <div className="modal-panel" style={{ maxWidth: 620 }}>
        <div className="modal-header">
          <h2>Sitzungen & Apple Passkeys</h2>
          <button className="pill-btn" onClick={onClose} aria-label="Schließen">
            <X size={18} />
          </button>
        </div>

        <div className="setting-group">
          <div style={{ display: 'flex', justifyContent: 'space-between', alignItems: 'center' }}>
            <h3 style={{ margin: 0, fontSize: 14, color: 'var(--text-secondary)' }}>
              Aktive Sitzungen ({sessions.length})
            </h3>
            <button
              className="pill-btn danger"
              onClick={() => onTerminateAll(false)}
              title="Alle Sitzungen inkl. dieser sofort beenden"
            >
              <LogOut size={14} />
              <span>Alle sofort beenden</span>
            </button>
          </div>

          {sessions.map((s) => (
            <div key={s.id} className="setting-row" style={{ alignItems: 'flex-start' }}>
              <div className="setting-label">
                <span className="setting-title" style={{ display: 'flex', alignItems: 'center', gap: 6 }}>
                  <Laptop size={14} />
                  {s.deviceName}
                  {s.isCurrent && <span className="mini-badge good">Diese Sitzung</span>}
                  {s.untrustedDevice && <span className="mini-badge warn">Fremdes Gerät</span>}
                </span>
                <span className="setting-desc">
                  IP: {s.clientIP} • Anmeldung: {new Date(s.createdAt * 1000).toLocaleString()} • Dauer:{' '}
                  {formatDuration(s.durationSec)}
                </span>
              </div>
              <button
                className="pill-btn danger"
                onClick={() => onTerminateSession(s.id)}
                title="Sitzung beenden"
              >
                <Trash2 size={14} />
                <span>Beenden</span>
              </button>
            </div>
          ))}

          <div style={{ marginTop: 10, borderTop: '1px solid var(--border)', paddingTop: 14 }}>
            <h3 style={{ margin: '0 0 10px', fontSize: 14, color: 'var(--text-secondary)' }}>
              Registrierte Apple Passkeys ({passkeys.length})
            </h3>

            <div style={{ display: 'flex', gap: 8, marginBottom: 10 }}>
              <input
                className="auth-input"
                style={{ height: 38, flex: 1 }}
                type="text"
                placeholder="Bezeichnung (z. B. iPhone 15 Pro)"
                value={label}
                onChange={(e) => setLabel(e.target.value)}
              />
              <button
                className="btn-secondary"
                style={{ height: 38 }}
                disabled={busy || !webAuthnOk}
                onClick={handleEnrollPasskey}
              >
                <KeyRound size={15} />
                <span>{busy ? 'Warte…' : 'Passkey hinzufügen'}</span>
              </button>
            </div>

            {!webAuthnOk && (
              <div className="banner warn" style={{ marginTop: 0, marginBottom: 10 }}>
                <ShieldAlert size={16} style={{ flexShrink: 0 }} />
                <span>
                  Passkey-Registrierung erfordert HTTPS (z. B. über Tailscale Funnel oder localhost).
                </span>
              </div>
            )}

            {passkeys.map((pk) => (
              <div key={pk.id} className="setting-row">
                <div className="setting-label">
                  <span className="setting-title">{pk.label}</span>
                  <span className="setting-desc">
                    Erstellt: {new Date(pk.createdAt * 1000).toLocaleDateString()} • Transport:{' '}
                    {pk.transports.join(', ')}
                  </span>
                </div>
                <button className="pill-btn danger" onClick={() => onRevokePasskey(pk.id)}>
                  <Trash2 size={14} />
                  <span>Widerrufen</span>
                </button>
              </div>
            ))}

            {passkeys.length === 0 && (
              <p style={{ margin: 0, fontSize: 12.5, color: 'var(--text-muted)' }}>
                Noch kein Passkey registriert. Öffne diese Seite auf deinem iPhone (oder per QR-Code
                vom Laptop) und füge deinen Apple Passkey hinzu.
              </p>
            )}
          </div>

          {message && <div className="banner info">{message}</div>}
          {error && <div className="banner error">{error}</div>}
        </div>
      </div>
    </div>
  );
};
