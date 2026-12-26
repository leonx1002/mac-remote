import React from 'react';
import { PerformanceMetrics } from '../types/protocol';

interface Props {
  metrics: PerformanceMetrics;
  upscaleLabel?: string;
}

export const PerformanceOverlay: React.FC<Props> = ({ metrics, upscaleLabel }) => {
  const fpsClass = metrics.fps >= 55 ? 'good' : metrics.fps >= 28 ? 'warn' : 'bad';
  const latencyClass =
    metrics.estimatedLatencyMs <= 25 ? 'good' : metrics.estimatedLatencyMs <= 50 ? 'warn' : 'bad';
  const bitrateText =
    metrics.bitrateKbps >= 1000
      ? `${(metrics.bitrateKbps / 1000).toFixed(1)} Mbps`
      : `${metrics.bitrateKbps} kbps`;

  return (
    <aside className="perf-overlay" aria-label="Performance Statistiken">
      <div className="perf-header">
        <span className={`status-dot ${fpsClass === 'good' ? 'online' : 'warn'}`} />
        <span>LIVE TELEMETRIE</span>
      </div>
      <div className="perf-row">
        <span className="perf-key">FPS</span>
        <span className={`perf-val ${fpsClass}`}>
          {metrics.fps} fps (Host {metrics.captureFps})
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Auflösung</span>
        <span className="perf-val">
          {metrics.width > 0 ? `${metrics.width}×${metrics.height}` : '—'}
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Bitrate</span>
        <span className="perf-val">{bitrateText}</span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Ping / Jitter</span>
        <span className="perf-val">
          {metrics.rttMs.toFixed(1)} / {metrics.jitterMs.toFixed(1)} ms
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Latenz (ges.)</span>
        <span className={`perf-val ${latencyClass}`}>{metrics.estimatedLatencyMs.toFixed(1)} ms</span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Enc / Dec</span>
        <span className="perf-val">
          {metrics.encodeTimeMs.toFixed(1)} / {metrics.decodeTimeMs.toFixed(1)} ms
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Decoder</span>
        <span className="perf-val">{metrics.decoderImplementation}</span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Codec / CPU</span>
        <span className="perf-val">
          {metrics.codec} {metrics.hardwareAccelerated ? 'HW' : 'SW'} • {metrics.cpuUsagePct.toFixed(0)}%
        </span>
      </div>
      {upscaleLabel && (
        <div className="perf-row">
          <span className="perf-key">Upscaling</span>
          <span className="perf-val">{upscaleLabel}</span>
        </div>
      )}
      <div className="perf-row">
        <span className="perf-key">Verlust / Drop</span>
        <span className="perf-val">
          {metrics.packetLossPct}% / {metrics.framesDropped}
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Pfad</span>
        <span className="perf-val">{metrics.iceCandidateType}</span>
      </div>
    </aside>
  );
};
