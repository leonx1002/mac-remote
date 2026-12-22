import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import https from 'node:https';
import os from 'node:os';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..');
const HOST_BIN = path.join(ROOT, 'dist', 'MacRemote.app', 'Contents', 'MacOS', 'MacRemoteHost');
const CHROME_BIN = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome';
const HTTP_PORT = 18080;
const HTTPS_PORT = 18443;
const CDP_PORT = 19222;
const TEST_PIN = '654321';

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function httpsRequest(urlPath, method = 'GET', body = null) {
  return new Promise((resolve, reject) => {
    const req = https.request(
      {
        hostname: '127.0.0.1',
        port: HTTPS_PORT,
        path: urlPath,
        method,
        agent: false,
        timeout: 5000,
        rejectUnauthorized: false,
        headers: body ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) } : {},
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      }
    );
    req.on('timeout', () => req.destroy(new Error(`HTTPS request timeout: ${method} ${urlPath}`)));
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

class CDPClient {
  constructor(wsUrl) {
    this.ws = new WebSocket(wsUrl);
    this.nextId = 1;
    this.pending = new Map();
    this.ready = new Promise((resolve, reject) => {
      this.ws.addEventListener('open', resolve);
      this.ws.addEventListener('error', reject);
    });
    this.ws.addEventListener('message', (ev) => {
      const msg = JSON.parse(ev.data);
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(JSON.stringify(msg.error)));
        else resolve(msg.result);
      }
    });
  }

  async send(method, params = {}) {
    await this.ready;
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  async evalJS(expression) {
    const res = await this.send('Runtime.evaluate', {
      expression,
      awaitPromise: true,
      returnByValue: true,
    });
    if (res.exceptionDetails) {
      throw new Error(`JS exception: ${JSON.stringify(res.exceptionDetails)}`);
    }
    return res.result?.value;
  }

  close() {
    this.ws.close();
  }
}

async function main() {
  assert(fs.existsSync(HOST_BIN), `Missing built app binary: ${HOST_BIN}`);
  assert(fs.existsSync(CHROME_BIN), `Missing Chrome binary: ${CHROME_BIN}`);

  console.log('[E2E] Starting MacRemoteHost...');
  const hostProc = spawn(
    HOST_BIN,
    [
      '--headless',
      '--synthetic-test-source',
      '--http-port',
      String(HTTP_PORT),
      '--https-port',
      String(HTTPS_PORT),
      '--pin',
      TEST_PIN,
    ],
    { stdio: ['ignore', 'pipe', 'pipe'] }
  );

  let hostOutput = '';
  hostProc.stdout.on('data', (d) => { hostOutput += d.toString(); });
  hostProc.stderr.on('data', (d) => { hostOutput += d.toString(); });

  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'macremote-cdp-'));
  let chromeProc = null;
  let cdp = null;

  try {
    // 1. Wait for HTTP & HTTPS servers
    let infoResp = null;
    for (let i = 0; i < 30; i++) {
      try {
        const r = await fetch(`http://127.0.0.1:${HTTP_PORT}/api/info`);
        if (r.ok) {
          infoResp = await r.json();
          break;
        }
      } catch {
        // retry
      }
      await sleep(250);
    }
    assert(infoResp, `Host did not become ready. Log:\n${hostOutput}`);
    console.log('[E2E] /api/info OK:', infoResp.hostName, infoResp.macModel, infoResp.urls);
    assert.equal(infoResp.online, true);
    assert.equal(infoResp.capabilities.hardwareH264, true);
    assert.equal(infoResp.capabilities.hevcWebRtcSupported, false);
    assert.ok(!infoResp.urls.mdns.includes('.fritz.box.local'), `Bad mDNS host: ${infoResp.urls.mdns}`);

    // 2. Verify HTTPS PWA endpoints, CA cert, and PIN auth
    const httpsInfo = await httpsRequest('/api/info');
    assert.equal(httpsInfo.status, 200);
    const manifest = await httpsRequest('/manifest.webmanifest');
    assert.equal(manifest.status, 200);
    assert.equal(JSON.parse(manifest.body.toString()).display, 'fullscreen');
    const sw = await httpsRequest('/sw.js');
    assert.equal(sw.status, 200);
    const ca = await httpsRequest('/api/ca.cer');
    assert.equal(ca.status, 200);
    assert.ok(ca.body.length > 200);

    const badPair = await httpsRequest('/api/auth/pair', 'POST', JSON.stringify({ pin: '000000', deviceName: 'Bad' }));
    assert.equal(badPair.status, 401);
    const goodPair = await httpsRequest('/api/auth/pair', 'POST', JSON.stringify({ pin: TEST_PIN, deviceName: 'Good' }));
    assert.equal(goodPair.status, 200);
    assert.ok(JSON.parse(goodPair.body.toString()).token.includes('.'));
    console.log('[E2E] HTTPS, PWA assets, CA cert, and PIN auth verified.');

    // 3. Launch headless Chrome pointing at HTTPS PWA
    chromeProc = spawn(
      CHROME_BIN,
      [
        '--headless=new',
        `--remote-debugging-port=${CDP_PORT}`,
        `--user-data-dir=${userDataDir}`,
        '--ignore-certificate-errors',
        '--autoplay-policy=no-user-gesture-required',
        '--no-first-run',
        '--disable-gpu-sandbox',
        `https://127.0.0.1:${HTTPS_PORT}`,
      ],
      { stdio: ['ignore', 'pipe', 'pipe'] }
    );

    let wsUrl = null;
    for (let i = 0; i < 40; i++) {
      try {
        const targets = await (await fetch(`http://127.0.0.1:${CDP_PORT}/json/list`)).json();
        const page = targets.find((t) => t.type === 'page' && t.url.includes(String(HTTPS_PORT)));
        if (page?.webSocketDebuggerUrl) {
          wsUrl = page.webSocketDebuggerUrl;
          break;
        }
      } catch {
        // retry
      }
      await sleep(250);
    }
    assert(wsUrl, 'Failed to connect to Chrome CDP');
    cdp = new CDPClient(wsUrl);
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');

    // 4. Wait for React lobby UI & check disabled unsupported options in Settings modal
    let lobbyText = '';
    for (let i = 0; i < 20; i++) {
      lobbyText = await cdp.evalJS(`document.body.innerText`);
      if (lobbyText.includes('Mac Remote') && lobbyText.includes('Online')) break;
      await sleep(250);
    }
    assert.ok(lobbyText.includes('Online'), `Unexpected lobby text: ${lobbyText}`);

    // Open settings and verify disabled options
    await cdp.evalJS(`
      Array.from(document.querySelectorAll('button')).find(b => b.innerText.includes('Einstellungen')).click();
    `);
    await sleep(200);
    const disabledChecks = await cdp.evalJS(`(() => {
      const opts = Array.from(document.querySelectorAll('.modal-panel option'));
      const findOpt = (txt) => opts.find(o => o.textContent.includes(txt));
      return {
        fps90Disabled: findOpt('90 FPS')?.disabled,
        fps120Disabled: findOpt('120 FPS')?.disabled,
        hevcDisabled: findOpt('HEVC')?.disabled,
        h264Enabled: !findOpt('H.264 (VideoToolbox)')?.disabled
      };
    })()`);
    console.log('[E2E] Settings capabilities check:', disabledChecks);
    assert.equal(disabledChecks.fps90Disabled, true);
    assert.equal(disabledChecks.fps120Disabled, true);
    assert.equal(disabledChecks.hevcDisabled, true);
    assert.equal(disabledChecks.h264Enabled, true);
    await cdp.evalJS(`document.querySelector('.modal-header button').click()`);
    await sleep(150);

    // 5. Enter PIN & connect WebRTC stream
    await cdp.evalJS(`(() => {
      const input = document.querySelector('.pin-input');
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
      setter.call(input, '${TEST_PIN}');
      input.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    await sleep(100);
    await cdp.evalJS(`document.querySelector('button[type="submit"]').click()`);

    // 6. Wait for live decoded H.264 video frames + PerformanceOverlay telemetry!
    let streamMetrics = null;
    for (let i = 0; i < 40; i++) {
      streamMetrics = await cdp.evalJS(`(() => {
        const video = document.querySelector('video.stream-video');
        const overlay = document.querySelector('.perf-overlay');
        if (!video || !overlay) return null;
        return {
          videoWidth: video.videoWidth,
          videoHeight: video.videoHeight,
          readyState: video.readyState,
          overlayText: overlay.innerText
        };
      })()`);
      if (streamMetrics && streamMetrics.videoWidth > 0 && !streamMetrics.overlayText.includes('0 fps (Host 0)')) {
        break;
      }
      await sleep(350);
    }
    console.log('[E2E] Live WebRTC video + overlay:', streamMetrics);
    assert.ok(streamMetrics && streamMetrics.videoWidth > 0, 'Video element never received frames');
    assert.ok(streamMetrics.videoHeight > 0);
    assert.ok(streamMetrics.overlayText.includes('H264'), `Expected H264 in overlay: ${streamMetrics.overlayText}`);
    assert.ok(streamMetrics.overlayText.includes('HW'), `Expected HW in overlay: ${streamMetrics.overlayText}`);

    // Wait 1.5s to ensure continuous FPS & Ping/RTT sample
    await sleep(1500);
    const sustainedOverlay = await cdp.evalJS(`document.querySelector('.perf-overlay')?.innerText || ''`);
    console.log('[E2E] Sustained telemetry:\n' + sustainedOverlay);
    assert.match(sustainedOverlay, /[1-9]\d*\s+fps/);

    // 7. Test live DataChannel input + dynamic resolution switch to 720p
    await cdp.send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 300, y: 240 });
    await cdp.send('Input.dispatchMouseEvent', { type: 'mousePressed', x: 300, y: 240, button: 'left', clickCount: 1 });
    await cdp.send('Input.dispatchMouseEvent', { type: 'mouseReleased', x: 300, y: 240, button: 'left', clickCount: 1 });
    await cdp.send('Input.dispatchMouseEvent', { type: 'mouseWheel', x: 300, y: 240, deltaX: 0, deltaY: 120 });

    await cdp.evalJS(`
      Array.from(document.querySelectorAll('.control-bar button')).find(b => b.innerText.includes('Qualität')).click();
    `);
    await sleep(200);
    await cdp.evalJS(`(() => {
      const sel = document.querySelectorAll('.modal-panel select')[0];
      const setter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value').set;
      setter.call(sel, '1080p');
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    })()`);
    await sleep(100);
    await cdp.evalJS(`document.querySelector('.modal-header button').click()`);

    let upscaled = null;
    for (let i = 0; i < 25; i++) {
      upscaled = await cdp.evalJS(`(() => {
        const v = document.querySelector('video.stream-video');
        return v ? { w: v.videoWidth, h: v.videoHeight } : null;
      })()`);
      if (upscaled && upscaled.h >= 1000) break;
      await sleep(300);
    }
    console.log('[E2E] Dynamic 1080p upscale:', upscaled);
    if (!upscaled || upscaled.h < 1000) {
      console.error('[E2E] Host output on failure:\n' + hostOutput);
    }
    assert.ok(upscaled && upscaled.h >= 1000, `Expected ~1080p height, got ${JSON.stringify(upscaled)}`);

    await cdp.evalJS(`
      Array.from(document.querySelectorAll('.control-bar button')).find(b => b.innerText.includes('Qualität')).click();
    `);
    await sleep(200);
    await cdp.evalJS(`(() => {
      const sel = document.querySelectorAll('.modal-panel select')[0];
      const setter = Object.getOwnPropertyDescriptor(HTMLSelectElement.prototype, 'value').set;
      setter.call(sel, '720p');
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    })()`);
    await sleep(100);
    await cdp.evalJS(`document.querySelector('.modal-header button').click()`);

    let resized = null;
    for (let i = 0; i < 25; i++) {
      resized = await cdp.evalJS(`(() => {
        const v = document.querySelector('video.stream-video');
        return v ? { w: v.videoWidth, h: v.videoHeight } : null;
      })()`);
      if (resized && resized.h <= 740 && resized.w > 0) break;
      await sleep(300);
    }
    console.log('[E2E] Dynamic 720p downscale:', resized);
    if (!resized || resized.h > 740 || resized.h < 700) {
      console.error('[E2E] Host output on 720p failure:\n' + hostOutput);
    }
    assert.ok(resized && resized.h <= 740 && resized.h >= 700, `Expected ~720p height, got ${JSON.stringify(resized)}`);

    // 8. Verify active session count on host, then disconnect
    const activeInfo = await (await fetch(`http://127.0.0.1:${HTTP_PORT}/api/info`)).json();
    assert.equal(activeInfo.activeSessionsCount, 1);

    await cdp.evalJS(`
      Array.from(document.querySelectorAll('.control-bar button')).find(b => b.innerText.includes('Trennen')).click();
    `);
    await sleep(600);
    const afterInfo = await (await fetch(`http://127.0.0.1:${HTTP_PORT}/api/info`)).json();
    assert.equal(afterInfo.activeSessionsCount, 0);
    console.log('[E2E] Clean disconnect verified. ALL E2E CHECKS PASSED!');
  } finally {
    cdp?.close();
    chromeProc?.kill('SIGKILL');
    hostProc?.kill('SIGKILL');
    await sleep(350);
    fs.rmSync(userDataDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error('[E2E] FAILED:', err);
  process.exit(1);
});
