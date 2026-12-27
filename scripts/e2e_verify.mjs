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
const TEST_USER = 'admin@example.local';
const TEST_PASS = 'MacRemote2026!';
const TEST_PIN = '654321';

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function httpsRequest(urlPath, method = 'GET', body = null, extraHeaders = {}) {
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
        headers: {
          ...(body ? { 'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(body) } : {}),
          ...extraHeaders,
        },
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
    this.ws.addEventListener('close', () => {
      for (const { reject } of this.pending.values()) {
        reject(new Error('CDP WebSocket closed unexpectedly'));
      }
      this.pending.clear();
    });
  }

  async send(method, params = {}) {
    await this.ready;
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (this.pending.has(id)) {
          this.pending.delete(id);
          reject(new Error(`CDP timeout calling ${method}`));
        }
      }, 20000);
      this.pending.set(id, {
        resolve: (v) => {
          clearTimeout(timer);
          resolve(v);
        },
        reject: (e) => {
          clearTimeout(timer);
          reject(e);
        },
      });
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

  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'macremote-data-'));
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'macremote-cdp-'));

  console.log('[E2E] Starting MacRemoteHost with isolated data-dir...');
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
      '--data-dir',
      dataDir,
      '--set-user',
      TEST_USER,
      '--set-password',
      TEST_PASS,
    ],
    { stdio: ['ignore', 'pipe', 'pipe'] }
  );

  let hostOutput = '';
  hostProc.stdout.on('data', (d) => { hostOutput += d.toString(); });
  hostProc.stderr.on('data', (d) => { hostOutput += d.toString(); });

  let chromeProc = null;
  let cdp = null;

  try {
    // 1. Wait for HTTP & HTTPS servers
    let infoResp = null;
    for (let i = 0; i < 40; i++) {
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
    console.log('[E2E] /api/info OK:', infoResp.hostName, infoResp.macModel, 'authConfigured=', infoResp.authConfigured);
    assert.equal(infoResp.online, true);
    assert.equal(infoResp.authConfigured, true);
    assert.equal(infoResp.capabilities.hardwareH264, true);

    // 2. Verify Argon2id password login, HttpOnly cookie, session listing, and logout invalidation
    const badLogin = await httpsRequest(
      '/api/auth/login/password',
      'POST',
      JSON.stringify({ username: TEST_USER, password: 'WrongPassword!', untrustedDevice: true })
    );
    assert.equal(badLogin.status, 401);

    const goodLogin = await httpsRequest(
      '/api/auth/login/password',
      'POST',
      JSON.stringify({ username: TEST_USER, password: TEST_PASS, deviceName: 'API Test', untrustedDevice: true })
    );
    assert.equal(goodLogin.status, 200);
    const setCookies = goodLogin.headers['set-cookie'] || [];
    const sidCookie = setCookies.find((c) => c.startsWith('macremote_sid='));
    assert.ok(sidCookie, 'Missing macremote_sid cookie');
    assert.ok(sidCookie.includes('HttpOnly') && sidCookie.includes('SameSite=Strict'), `Insecure cookie flags: ${sidCookie}`);
    const cookiePair = sidCookie.split(';')[0];

    const sessList = await httpsRequest('/api/sessions', 'GET', null, { Cookie: cookiePair });
    assert.equal(sessList.status, 200);
    const parsedSessions = JSON.parse(sessList.body.toString()).sessions;
    assert.equal(parsedSessions.length, 1);
    assert.equal(parsedSessions[0].untrustedDevice, true);

    const logoutRes = await httpsRequest('/api/auth/logout', 'POST', '{}', { Cookie: cookiePair });
    assert.equal(logoutRes.status, 200);
    const afterLogout = await httpsRequest('/api/sessions', 'GET', null, { Cookie: cookiePair });
    assert.equal(afterLogout.status, 401);
    console.log('[E2E] Argon2id login, HttpOnly SameSite=Strict cookie, session listing & logout invalidation verified.');

    // 3. Verify PWA endpoints & CA cert
    const manifest = await httpsRequest('/manifest.webmanifest');
    assert.equal(manifest.status, 200);
    const sw = await httpsRequest('/sw.js');
    assert.equal(sw.status, 200);
    const ca = await httpsRequest('/api/ca.cer');
    assert.equal(ca.status, 200);

    // 4. Launch headless Chrome on HTTPS PWA & log in through UI
    chromeProc = spawn(
      CHROME_BIN,
      [
        '--headless=new',
        `--remote-debugging-port=${CDP_PORT}`,
        `--user-data-dir=${userDataDir}`,
        '--ignore-certificate-errors',
        '--autoplay-policy=no-user-gesture-required',
        '--no-first-run',
        '--disable-component-update',
        '--disable-background-networking',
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
    console.log('[E2E] CDP connected, enabling Page & Runtime...');
    cdp = new CDPClient(wsUrl);
    await cdp.send('Page.enable');
    await cdp.send('Runtime.enable');

    // Wait for LoginView
    let bodyText = '';
    for (let i = 0; i < 30; i++) {
      try {
        bodyText = (await cdp.evalJS(`document.body ? document.body.innerText : ''`)) || '';
        if (bodyText.includes('Mac Remote') && bodyText.includes('Anmelden')) break;
      } catch {
        // Initial navigation context may still be initializing
      }
      await sleep(250);
    }
    assert.ok(bodyText.includes('Anmelden'), `Expected LoginView, got: ${bodyText}`);
    console.log('[E2E] LoginView loaded, submitting credentials...');

    // Fill username + password & submit
    await cdp.evalJS(`(() => {
      const inputs = document.querySelectorAll('input.auth-input');
      const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
      setter.call(inputs[0], '${TEST_USER}');
      inputs[0].dispatchEvent(new Event('input', { bubbles: true }));
      setter.call(inputs[1], '${TEST_PASS}');
      inputs[1].dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    await sleep(100);
    await cdp.evalJS(`document.querySelector('button[type="submit"]').click()`);

    // Wait for authenticated HomeView with Smart Streaming & manual profiles
    for (let i = 0; i < 25; i++) {
      bodyText = await cdp.evalJS(`document.body.innerText`);
      if (bodyText.includes('Mit Mac verbinden') && bodyText.includes('Smart Streaming') && bodyText.includes('Gaming')) break;
      await sleep(250);
    }
    assert.ok(bodyText.includes('Mit Mac verbinden'), `Expected HomeView after login, got: ${bodyText}`);
    console.log('[E2E] HomeView loaded, selecting Smart Streaming & connecting...');

    // Select Smart Streaming profile and connect WebRTC
    await cdp.evalJS(`Array.from(document.querySelectorAll('.profile-pill')).find(b => b.innerText.includes('Smart Streaming')).click()`);
    await sleep(100);
    await cdp.evalJS(`Array.from(document.querySelectorAll('button')).find(b => b.innerText.includes('Mit Mac verbinden')).click()`);

    // Wait for live decoded H.264 video + expanded PerformanceOverlay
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
    console.log('[E2E] Live WebRTC stream:', streamMetrics);
    if (!streamMetrics || streamMetrics.videoWidth === 0) {
      console.log('[E2E] Host logs:\n' + hostOutput);
    }
    assert.ok(streamMetrics && streamMetrics.videoWidth > 0, 'Video element never received frames');
    assert.ok(streamMetrics.videoHeight >= 1080, `Expected >= 1080p under local LAN, got ${streamMetrics.videoWidth}x${streamMetrics.videoHeight}`);
    assert.ok(streamMetrics.overlayText.includes('Smart Streaming'));
    assert.ok(streamMetrics.overlayText.includes('Qualitätsstufe'));
    assert.ok(streamMetrics.overlayText.includes('Zielbitrate'));
    assert.ok(streamMetrics.overlayText.includes('Netzwerk-BW'));
    assert.ok(streamMetrics.overlayText.includes('Ping / Jitter'));
    assert.ok(streamMetrics.overlayText.includes('Decoder'));
    assert.ok(streamMetrics.overlayText.includes('H264 HW'));

    await sleep(2200);
    const sustained = await cdp.evalJS(`document.querySelector('.perf-overlay')?.innerText || ''`);
    console.log('[E2E] Sustained Smart Streaming telemetry:\n' + sustained);
    assert.ok(sustained.includes('Aktiv'), `Expected active Smart Streaming HUD, got: ${sustained}`);
    assert.match(sustained, /([4-9]\d|\d{3})\s+fps/);

    // Verify SettingsModal switch to Manual disables Smart Streaming cleanly and exposes manual controls
    await cdp.evalJS(`document.querySelector('button[title="Qualität & Einstellungen"]').click()`);
    await sleep(150);
    const settingsText = await cdp.evalJS(`document.querySelector('.modal-panel')?.innerText || ''`);
    assert.ok(settingsText.includes('Automatische Auflösungsanpassung'), 'Expected Smart toggles in SettingsModal');
    await cdp.evalJS(`(() => {
      const sel = document.querySelector('.modal-panel select.setting-select');
      sel.value = 'manual';
      sel.dispatchEvent(new Event('change', { bubbles: true }));
    })()`);
    await sleep(600);
    const manualSettingsText = await cdp.evalJS(`document.querySelector('.modal-panel')?.innerText || ''`);
    assert.ok(manualSettingsText.includes('Latenz-Strategie'), 'Expected manual strategy selector after switching to manual');
    await cdp.evalJS(`document.querySelector('.modal-panel button[aria-label="Schließen"]').click()`);
    await sleep(600);
    const manualOverlayText = await cdp.evalJS(`document.querySelector('.perf-overlay')?.innerText || ''`);
    assert.ok(manualOverlayText.includes('Inaktiv'), `Expected Inaktiv after manual switch, got: ${manualOverlayText}`);

    // Verify 4-mode BenchmarkModal UI renders cleanly
    await cdp.evalJS(`document.querySelector('button[title="Benchmark & Profilvergleich"]').click()`);
    await sleep(150);
    const benchText = await cdp.evalJS(`document.querySelector('.modal-panel')?.innerText || ''`);
    assert.ok(benchText.includes('4-Modi-Benchmark starten'), 'Expected 4-mode Benchmark CTA');
    await cdp.evalJS(`document.querySelector('.modal-panel button[aria-label="Schließen"]').click()`);
    await sleep(150);

    // Disconnect & Logout
    await cdp.evalJS(`Array.from(document.querySelectorAll('.control-bar button')).find(b => b.innerText.includes('Trennen')).click()`);
    await sleep(500);
    await cdp.evalJS(`document.querySelector('button[title="Abmelden & Sitzung beenden"]').click()`);
    await sleep(500);
    const afterLogoutText = await cdp.evalJS(`document.body.innerText`);
    assert.ok(afterLogoutText.includes('Anmelden'), 'Expected return to LoginView after logout');
    console.log('[E2E] Clean disconnect & logout verified. ALL E2E CHECKS PASSED!');
  } catch (err) {
    console.log('[E2E] Host logs on failure:\n' + hostOutput);
    throw err;
  } finally {
    cdp?.close();
    chromeProc?.kill('SIGKILL');
    hostProc?.kill('SIGKILL');
    await sleep(350);
    fs.rmSync(userDataDir, { recursive: true, force: true });
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
}

main().catch((err) => {

  console.error('[E2E] FAILED:', err);
  process.exit(1);
});
