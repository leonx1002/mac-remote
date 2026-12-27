import React from 'react';
import { PerformanceMetrics } from '../types/protocol';

interface Props {
  metrics: PerformanceMetrics;
  upscaleLabel?: string;
}

function formatKbps(kbps: number): string {
  if (kbps <= 0) return '—';
  return kbps >= 1000 ? `${(kbps / 1000).toFixed(1)} Mbps` : `${kbps} kbps`;
}

export const PerformanceOverlay: React.FC<Props> = ({ metrics, upscaleLabel }) => {
  const fpsClass = metrics.fps >= 55 ? 'good' : metrics.fps >= 28 ? 'warn' : 'bad';
  const latencyClass =
    metrics.estimatedLatencyMs <= 25 ? 'good' : metrics.estimatedLatencyMs <= 50 ? 'warn' : 'bad';
  const bitrateText =
    metrics.bitrateKbps >= 1000
      ? `${(metrics.bitrateKbps / 1000).toFixed(1)} Mbps`
      : `${metrics.bitrateKbps} kbps`;
  const smart = metrics.smartStreaming;
  const smartActive = Boolean(smart?.active);

  return (
    <aside className="perf-overlay" aria-label="Performance Statistiken">
      <div className="perf-header">
        <span className={`status-dot ${fpsClass === 'good' ? 'online' : 'warn'}`} />
        <span>LIVE TELEMETRIE</span>
      </div>
      <div className="perf-row">
        <span className="perf-key">Smart Streaming</span>
        <span className={`perf-val ${smartActive ? 'good' : 'warn'}`}>
          {smartActive ? 'Aktiv' : 'Inaktiv'}
        </span>
      </div>
      {smart && (
        <>
          <div className="perf-row">
            <span className="perf-key">Qualitätsstufe</span>
            <span className="perf-val">
              {smart.qualityTierLabel} • {smart.sceneLabel}
            </span>
          </div>
          <div className="perf-row">
            <span className="perf-key">Zielbitrate</span>
            <span className="perf-val">{formatKbps(smart.targetBitrateKbps)}</span>
          </div>
          <div className="perf-row">
            <span className="perf-key">Netzwerk-BW</span>
            <span className="perf-val">
              {formatKbps(smart.measuredBandwidthKbps)} ({smart.networkGradeLabel})
            </span>
          </div>
        </>
      )}
      <div className="perf-row">
        <span className="perf-key">Auflösung</span>
        <span className="perf-val">
          {metrics.width > 0 ? `${metrics.width}×${metrics.height}` : '—'}
        </span>
      </div>
      <div className="perf-row">
        <span className="perf-key">FPS</span>
        <span className={`perf-val ${fpsClass}`}>
          {metrics.fps} fps (Host {metrics.captureFps})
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
      {smart && smartActive && (
        <>
          <div className="perf-row">
            <span className="perf-key">Anpassung</span>
            <span className="perf-val perf-truncate" title={smart.lastAdjustmentSummary}>
              {smart.lastAdjustmentSummary}
            </span>
          </div>
          <div className="perf-row">
            <span className="perf-key">Grund</span>
            <span className="perf-val perf-truncate" title={smart.lastAdjustmentReason}>
              {smart.lastAdjustmentReason}
            </span>
          </div>
        </>
      )}
    </aside>
  );
};
