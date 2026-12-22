import React, { useMemo, useState } from 'react';
import { HomeView } from './components/HomeView';
import { RemoteStage } from './components/RemoteStage';
import { SettingsModal } from './components/SettingsModal';
import { useRemoteSession } from './hooks/useRemoteSession';

export const App: React.FC = () => {
  const [settingsOpen, setSettingsOpen] = useState(false);
  const {
    hostInfo,
    hostReachable,
    phase,
    statusMessage,
    errorMessage,
    config,
    metrics,
    remoteStream,
    hasSavedToken,
    connect,
    disconnect,
    updateConfig,
    sendBinaryInput,
    sendControlMessage,
    clearSavedSession,
  } = useRemoteSession();

  const initialPin = useMemo(() => {
    const params = new URLSearchParams(window.location.search);
    return (params.get('pin') || '').replace(/\D/g, '').slice(0, 6);
  }, []);

  const isStreamingView =
    (phase === 'connected' || phase === 'reconnecting' || Boolean(remoteStream)) &&
    phase !== 'disconnected' &&
    phase !== 'error';

  return (
    <>
      {isStreamingView ? (
        <RemoteStage
          stream={remoteStream}
          config={config}
          metrics={metrics}
          statusMessage={statusMessage}
          onDisconnect={disconnect}
          onOpenSettings={() => setSettingsOpen(true)}
          onUpdateConfig={updateConfig}
          sendBinaryInput={sendBinaryInput}
          sendControlMessage={sendControlMessage}
        />
      ) : (
        <HomeView
          hostInfo={hostInfo}
          hostReachable={hostReachable}
          phase={phase}
          statusMessage={statusMessage}
          errorMessage={errorMessage}
          initialPin={initialPin}
          hasSavedToken={hasSavedToken}
          onConnect={connect}
          onOpenSettings={() => setSettingsOpen(true)}
          onClearSavedToken={clearSavedSession}
        />
      )}

      <SettingsModal
        open={settingsOpen}
        onClose={() => setSettingsOpen(false)}
        config={config}
        hostInfo={hostInfo}
        onChange={updateConfig}
      />
    </>
  );
};

export default App;
