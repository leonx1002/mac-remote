import React, { useEffect, useRef, useState } from 'react';
import { BarChart3, Play, X } from 'lucide-react';
import {
  BenchmarkResult,
  PerformanceMetrics,
  StreamConfig,
  StreamingProfile,
} from '../types/protocol';
import { calculateFpsStabilityPct } from '../utils/smartStreaming';

interface Props {
  open: boolean;
  onClose: () => void;
  connected: boolean;
  metrics: PerformanceMetrics;
  currentConfig: StreamConfig;
  onSelectProfile: (p: StreamingProfile) => void;
  onRestoreConfig: (cfg: StreamConfig) => void;
}

const PROFILES: { id: StreamingProfile; name: string }[] = [
  { id: 'remote-work', name: 'Remote Work (Manuell)' },
  { id: 'gaming', name: 'Gaming (Manuell)' },
  { id: 'high-quality', name: 'High Quality (Manuell)' },
  { id: 'smart', name: 'Smart Streaming (Auto)' },
];

export const BenchmarkModal: React.FC<Props> = ({
  open,
  onClose,
  connected,
  metrics,
  currentConfig,
  onSelectProfile,
  onRestoreConfig,
}) => {
  const [running, setRunning] = useState(false);
  const [currentLabel, setCurrentLabel] = useState('');
  const [results, setResults] = useState<BenchmarkResult[]>([]);
  const metricsRef = useRef(metrics);
  metricsRef.current = metrics;

  useEffect(() => {
    if (!open) setRunning(false);
  }, [open]);

  if (!open) return null;

  const runSuite = async () => {
    if (!connected || running) return;
    setRunning(true);
    setResults([]);
    const originalConfig = currentConfig;
    const collected: BenchmarkResult[] = [];

    for (const p of PROFILES) {
      setCurrentLabel(`Teste ${p.name} (6s)…`);
      onSelectProfile(p.id);
      await new Promise((r) => setTimeout(r, 1500)); // settle
      const samples: PerformanceMetrics[] = [];
      const startDrops = metricsRef.current.framesDropped;
      const startAdaptations = metricsRef.current.smartStreaming?.adaptationCount ?? 0;
      for (let i = 0; i < 6; i++) {
        await new Promise((r) => setTimeout(r, 1000));
        samples.push(metricsRef.current);
      }
      const avg = (arr: number[]) =>
        Math.round((arr.reduce((a, b) => a + b, 0) / Math.max(1, arr.length)) * 10) / 10;
      const last = samples[samples.length - 1] || metricsRef.current;
      const fpsList = samples.map((s) => s.fps);
      const endAdaptations = last.smartStreaming?.adaptationCount ?? startAdaptations;
      collected.push({
        profile: p.id,
        label: p.name,
        avgFps: avg(fpsList),
        minFps: Math.min(...fpsList),
        fpsStabilityPct: calculateFpsStabilityPct(fpsList),
        avgRttMs: avg(samples.map((s) => s.rttMs)),
        avgJitterMs: avg(samples.map((s) => s.jitterMs)),
        avgPacketLossPct: avg(samples.map((s) => s.packetLossPct)),
        avgLatencyMs: avg(samples.map((s) => s.estimatedLatencyMs)),
        avgBitrateKbps: Math.round(avg(samples.map((s) => s.bitrateKbps))),
        avgEncodeTimeMs: avg(samples.map((s) => s.encodeTimeMs)),
        avgDecodeTimeMs: avg(samples.map((s) => s.decodeTimeMs)),
        framesDroppedDelta: Math.max(0, last.framesDropped - startDrops),
        adaptationCount: Math.max(0, endAdaptations - startAdaptations),
        resolution: last.width > 0 ? `${last.width}×${last.height}` : '—',
        transport: last.iceCandidateType,
      });
      setResults([...collected]);
    }

    onRestoreConfig(originalConfig);
    setCurrentLabel('Benchmark abgeschlossen.');
    setRunning(false);
  };

  const smartRes = results.find((r) => r.profile === 'smart');
  const manualRes = results.filter((r) => r.profile !== 'smart');
  const bestManualLatency =
    manualRes.length > 0 ? Math.min(...manualRes.map((m) => m.avgLatencyMs)) : null;

  return (
    <div className="modal-backdrop" role="dialog" aria-modal="true" aria-label="Streaming Benchmark">
      <div className="modal-panel" style={{ maxWidth: 820 }}>
        <div className="modal-header">
          <h2 style={{ display: 'flex', alignItems: 'center', gap: 8 }}>
            <BarChart3 size={19} />
            Streaming-Benchmark & Vergleich
          </h2>
          <button className="pill-btn" onClick={onClose} aria-label="Schließen">
            <X size={18} />
          </button>
        </div>

        <p style={{ margin: '0 0 14px', fontSize: 13, color: 'var(--text-secondary)' }}>
          Vergleicht Remote Work, Gaming, High Quality (manuell) direkt mit Smart Streaming
          (automatisch) über jeweils 6 Sekunden Live-Betrieb.
        </p>

        <div style={{ display: 'flex', alignItems: 'center', gap: 12, marginBottom: 16 }}>
          <button className="btn-primary" disabled={!connected || running} onClick={runSuite}>
            <Play size={16} />
            <span>
              {!connected
                ? 'Zuerst Stream starten'
                : running
                  ? currentLabel
                  : '4-Modi-Benchmark starten'}
            </span>
          </button>
        </div>

        {results.length > 0 && (
          <div style={{ overflowX: 'auto' }}>
            <table className="bench-table">
              <thead>
                <tr>
                  <th>Modus</th>
                  <th>Auflösung</th>
                  <th>Ø FPS (Stab.)</th>
                  <th>Ø RTT / Jitter</th>
                  <th>Verlust</th>
                  <th>Latenz</th>
                  <th>Bitrate</th>
                  <th>Enc / Dec</th>
                  <th>Anpass.</th>
                </tr>
              </thead>
              <tbody>
                {results.map((r) => (
                  <tr key={r.profile} className={r.profile === 'smart' ? 'bench-row-highlight' : ''}>
                    <td>{r.label}</td>
                    <td>{r.resolution}</td>
                    <td>
                      {r.avgFps} ({r.fpsStabilityPct}%)
                    </td>
                    <td>
                      {r.avgRttMs} / {r.avgJitterMs} ms
                    </td>
                    <td>{r.avgPacketLossPct}%</td>
                    <td>{r.avgLatencyMs} ms</td>
                    <td>{(r.avgBitrateKbps / 1000).toFixed(1)} Mbps</td>
                    <td>
                      {r.avgEncodeTimeMs} / {r.avgDecodeTimeMs} ms
                    </td>
                    <td>{r.adaptationCount}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}

        {smartRes && bestManualLatency !== null && (
          <div className="banner info" style={{ marginTop: 14 }}>
            <span>
              <strong>Direktvergleich:</strong> Smart Streaming erreichte{' '}
              <strong>{smartRes.avgFps} FPS</strong> ({smartRes.fpsStabilityPct}% Stabilität) bei{' '}
              <strong>{smartRes.avgLatencyMs} ms</strong> Latenz (bestes manuelles Profil:{' '}
              <strong>{bestManualLatency} ms</strong>) mit{' '}
              <strong>{smartRes.adaptationCount}</strong> automatischen Anpassungen.
            </span>
          </div>
        )}
      </div>
    </div>
  );
};
