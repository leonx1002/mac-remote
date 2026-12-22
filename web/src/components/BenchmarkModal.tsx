import React, { useEffect, useRef, useState } from 'react';
import { BarChart3, Play, X } from 'lucide-react';
import { BenchmarkResult, PerformanceMetrics, StreamingProfile } from '../types/protocol';

interface Props {
  open: boolean;
  onClose: () => void;
  connected: boolean;
  metrics: PerformanceMetrics;
  activeProfile: StreamingProfile;
  onSelectProfile: (p: StreamingProfile) => void;
}

const PROFILES: { id: StreamingProfile; name: string }[] = [
  { id: 'gaming', name: 'Gaming (Ultra-Low Latency)' },
  { id: 'remote-work', name: 'Remote Work' },
  { id: 'high-quality', name: 'High Quality' },
];

export const BenchmarkModal: React.FC<Props> = ({
  open,
  onClose,
  connected,
  metrics,
  activeProfile,
  onSelectProfile,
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
    const original = activeProfile;
    const collected: BenchmarkResult[] = [];

    for (const p of PROFILES) {
      setCurrentLabel(`Teste ${p.name} (6s)…`);
      onSelectProfile(p.id);
      await new Promise((r) => setTimeout(r, 1500)); // settle
      const samples: PerformanceMetrics[] = [];
      const startDrops = metricsRef.current.framesDropped;
      for (let i = 0; i < 6; i++) {
        await new Promise((r) => setTimeout(r, 1000));
        samples.push(metricsRef.current);
      }
      const avg = (arr: number[]) =>
        Math.round((arr.reduce((a, b) => a + b, 0) / Math.max(1, arr.length)) * 10) / 10;
      const last = samples[samples.length - 1] || metricsRef.current;
      collected.push({
        profile: p.id,
        avgFps: avg(samples.map((s) => s.fps)),
        minFps: Math.min(...samples.map((s) => s.fps)),
        avgRttMs: avg(samples.map((s) => s.rttMs)),
        avgJitterMs: avg(samples.map((s) => s.jitterMs)),
        avgLatencyMs: avg(samples.map((s) => s.estimatedLatencyMs)),
        avgBitrateKbps: Math.round(avg(samples.map((s) => s.bitrateKbps))),
        framesDroppedDelta: Math.max(0, last.framesDropped - startDrops),
        resolution: last.width > 0 ? `${last.width}×${last.height}` : '—',
        transport: last.iceCandidateType,
      });
      setResults([...collected]);
    }

    onSelectProfile(original);
    setCurrentLabel('Benchmark abgeschlossen.');
    setRunning(false);
  };

  return (
    <div className="modal-backdrop" role="dialog" aria-modal="true" aria-label="Streaming Benchmark">
      <div className="modal-panel" style={{ maxWidth: 660 }}>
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
          Misst objektiv FPS, RTT, Jitter, geschätzte Ende-zu-Ende-Latenz, Bitrate und Frame-Drops
          über alle drei Profile hinweg.
        </p>

        <div style={{ display: 'flex', alignItems: 'center', gap: 12, marginBottom: 16 }}>
          <button className="btn-primary" disabled={!connected || running} onClick={runSuite}>
            <Play size={16} />
            <span>
              {!connected
                ? 'Zuerst Stream starten'
                : running
                  ? currentLabel
                  : 'Vergleichs-Benchmark starten'}
            </span>
          </button>
        </div>

        {results.length > 0 && (
          <div style={{ overflowX: 'auto' }}>
            <table className="bench-table">
              <thead>
                <tr>
                  <th>Profil</th>
                  <th>Auflösung</th>
                  <th>Ø FPS (Min)</th>
                  <th>Ø Ping</th>
                  <th>Ø Jitter</th>
                  <th>Ø Latenz</th>
                  <th>Bitrate</th>
                  <th>Drops</th>
                </tr>
              </thead>
              <tbody>
                {results.map((r) => (
                  <tr key={r.profile}>
                    <td>{r.profile}</td>
                    <td>{r.resolution}</td>
                    <td>
                      {r.avgFps} ({r.minFps})
                    </td>
                    <td>{r.avgRttMs} ms</td>
                    <td>{r.avgJitterMs} ms</td>
                    <td>{r.avgLatencyMs} ms</td>
                    <td>{(r.avgBitrateKbps / 1000).toFixed(1)} Mbps</td>
                    <td>{r.framesDroppedDelta}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </div>
    </div>
  );
};
