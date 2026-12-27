import React, { useMemo, useState } from 'react';
import { BenchmarkModal } from './components/BenchmarkModal';
import { HomeView } from './components/HomeView';
import { LoginView } from './components/LoginView';
import { RemoteStage } from './components/RemoteStage';
import { SessionManagerModal } from './components/SessionManagerModal';
import { SettingsModal } from './components/SettingsModal';
import { useRemoteSession } from './hooks/useRemoteSession';

export const App: React.FC = () => {
  const [settingsOpen, setSettingsOpen] = useState(false);
  const [sessionsOpen, setSessionsOpen] = useState(false);
  const [benchmarkOpen, setBenchmarkOpen] = useState(false);

  const {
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
  } = useRemoteSession();

  const initialPin = useMemo(() => {
    const params = new URLSearchParams(window.location.search);
    return (params.get('pin') || '').replace(/\D/g, '').slice(0, 6);
  }, []);

  const isStreamingView =
    isLoggedIn &&
    (phase === 'connected' || phase === 'reconnecting' || Boolean(remoteStream)) &&
    phase !== 'disconnected' &&
    phase !== 'error';

  return (
    <>
      {authLoading ? (
        <main className="lobby-shell">
          <div className="status-pill">Prüfe Sitzung…</div>
        </main>
      ) : !isLoggedIn ? (
        <LoginView
          hostInfo={hostInfo}
          hostReachable={hostReachable}
          authStatus={authStatus}
          initialPin={initialPin}
          onSetupAccount={setupAccount}
          onLoginPassword={loginPassword}
          onLoginPasskey={loginPasskey}
          onConnectWithPin={(pin) => connect(pin)}
        />
      ) : isStreamingView ? (
        <RemoteStage
          stream={remoteStream}
          config={config}
          metrics={metrics}
          statusMessage={statusMessage}
          onDisconnect={disconnect}
          onOpenSettings={() => setSettingsOpen(true)}
          onOpenBenchmark={() => setBenchmarkOpen(true)}
          onSyncClipboard={syncClipboardToMac}
          onUpdateConfig={updateConfig}
          sendBinaryInput={sendBinaryInput}
          sendControlMessage={sendControlMessage}
        />
      ) : (
        <HomeView
          hostInfo={hostInfo}
          hostReachable={hostReachable}
          authStatus={authStatus}
          activeProfile={config.profile}
          phase={phase}
          statusMessage={statusMessage}
          errorMessage={errorMessage}
          onSelectProfile={applyProfile}
          onConnect={() => connect()}
          onOpenSettings={() => setSettingsOpen(true)}
          onOpenSessions={() => setSessionsOpen(true)}
          onLogout={logout}
        />
      )}

      <SettingsModal
        open={settingsOpen}
        onClose={() => setSettingsOpen(false)}
        config={config}
        hostInfo={hostInfo}
        onChange={updateConfig}
      />

      <SessionManagerModal
        open={sessionsOpen}
        onClose={() => setSessionsOpen(false)}
        sessions={sessions}
        passkeys={passkeys}
        onRefresh={fetchSessionsAndPasskeys}
        onRegisterPasskey={registerPasskey}
        onRevokePasskey={revokePasskey}
        onTerminateSession={terminateSession}
        onTerminateAll={terminateAllSessions}
      />

      <BenchmarkModal
        open={benchmarkOpen}
        onClose={() => setBenchmarkOpen(false)}
        connected={phase === 'connected'}
        metrics={metrics}
        currentConfig={config}
        onSelectProfile={applyProfile}
        onRestoreConfig={updateConfig}
      />
    </>
  );
};

export default App;
