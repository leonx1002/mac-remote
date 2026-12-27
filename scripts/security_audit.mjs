import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..');
const HOST_BIN = path.join(ROOT, 'dist', 'MacRemote.app', 'Contents', 'MacOS', 'MacRemoteHost');
const HTTP_PORT = 18090;
const HTTPS_PORT = 18453;
const TEST_USER = 'admin@example.local';
const TEST_PASS = 'MacRemote2026!';
const TEST_PIN = '654321';

function sleep(ms) {
  return new Promise((r) => setTimeout(r, ms));
}

function httpsReq(urlPath, method = 'GET', body = null, headers = {}) {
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
          ...headers,
        },
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => resolve({ status: res.statusCode, headers: res.headers, body: Buffer.concat(chunks) }));
      }
    );
    req.on('error', reject);
    if (body) req.write(body);
    req.end();
  });
}

function rawHttpUpgrade({ origin }) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: '127.0.0.1', port: HTTP_PORT }, () => {
      sock.write(
        [
          'GET /ws HTTP/1.1',
          `Host: 127.0.0.1:${HTTP_PORT}`,
          'Upgrade: websocket',
          'Connection: Upgrade',
          'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
          'Sec-WebSocket-Version: 13',
          `Origin: ${origin}`,
          '',
          '',
        ].join('\r\n')
      );
    });
    let out = '';
    sock.on('data', (d) => {
      out += d.toString();
      if (out.includes('\r\n\r\n')) {
        sock.destroy();
        resolve(out);
      }
    });
    sock.on('close', () => resolve(out));
    sock.on('error', reject);
  });
}

function rawOversizedPost() {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: '127.0.0.1', port: HTTP_PORT }, () => {
      sock.write(
        [
          'POST /api/auth/login/password HTTP/1.1',
          `Host: 127.0.0.1:${HTTP_PORT}`,
          'Content-Type: application/json',
          'Content-Length: 50000000',
          '',
          '{}',
        ].join('\r\n')
      );
    });
    let out = '';
    sock.on('data', (d) => {
      out += d.toString();
      if (out.includes('\r\n\r\n')) {
        sock.destroy();
        resolve(out);
      }
    });
    sock.on('close', () => resolve(out));
    sock.on('error', reject);
  });
}

async function main() {
  assert(fs.existsSync(HOST_BIN), `Missing host binary: ${HOST_BIN}`);
  const dataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'macremote-sec-'));
  fs.writeFileSync(
    path.join(dataDir, 'config.json'),
    JSON.stringify({
      httpPort: HTTP_PORT,
      httpsPort: HTTPS_PORT,
      enableTLS: true,
      requireManualApproval: false,
      hmacSecretHex: '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef',
      iceServers: [
        { urls: ['turn:turn.example.invalid:3478'], username: 'turn_secret_user', credential: 'turn_secret_password' },
      ],
    }),
    { mode: 0o600 }
  );

  const proc = spawn(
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

  try {
    let ready = false;
    for (let i = 0; i < 40; i++) {
      try {
        const r = await httpsReq('/api/health');
        if (r.status === 200) {
          ready = true;
          break;
        }
      } catch {
        // retry
      }
      await sleep(250);
    }
    assert(ready, 'Host did not start in time');

    // 1. Security headers + CSP
    const htmlRes = await httpsReq('/');
    assert.equal(htmlRes.status, 200);
    assert.equal(htmlRes.headers['x-content-type-options'], 'nosniff');
    assert.equal(htmlRes.headers['x-frame-options'], 'DENY');
    assert.equal(htmlRes.headers['referrer-policy'], 'no-referrer');
    assert.ok(htmlRes.headers['content-security-policy']?.includes("frame-ancestors 'none'"));
    console.log('[SEC] Security headers & CSP verified.');

    // 2. Unauthenticated data minimization (no username leak, no TURN credential leak)
    const authStatus = JSON.parse((await httpsReq('/api/auth/status')).body.toString());
    assert.equal(authStatus.authenticated, false);
    assert.equal(authStatus.username, '');
    const publicInfo = JSON.parse((await httpsReq('/api/info')).body.toString());
    assert.equal(publicInfo.iceServers[0].username, undefined);
    assert.equal(publicInfo.iceServers[0].credential, undefined);
    assert.equal(publicInfo.protocolVersion, 2);
    assert.ok(Array.isArray(publicInfo.supportedFeatures) && publicInfo.supportedFeatures.includes('smart-streaming-v1'));
    console.log('[SEC] Unauthenticated username & TURN secret minimization + feature negotiation verified.');

    // 3. Protected routes require authentication
    for (const [m, p] of [
      ['GET', '/api/sessions'],
      ['GET', '/api/auth/passkeys'],
      ['POST', '/api/auth/webauthn/register/options'],
      ['POST', '/api/sessions/terminate'],
      ['POST', '/api/sessions/terminate-all'],
      ['POST', '/api/auth/passkeys/revoke'],
    ]) {
      const r = await httpsReq(p, m, m === 'POST' ? '{}' : null);
      assert.equal(r.status, 401, `Expected 401 on ${m} ${p}, got ${r.status}`);
    }
    console.log('[SEC] Protected route 401 enforcement verified.');

    // 4. CSRF & Cross-Site WebSocket Hijacking defense
    const csrfOrigin = await httpsReq(
      '/api/auth/login/password',
      'POST',
      JSON.stringify({ username: TEST_USER, password: TEST_PASS }),
      { Origin: 'https://evil.example' }
    );
    assert.equal(csrfOrigin.status, 403);

    const csrfFetchSite = await httpsReq(
      '/api/auth/login/password',
      'POST',
      JSON.stringify({ username: TEST_USER, password: TEST_PASS }),
      { 'Sec-Fetch-Site': 'cross-site' }
    );
    assert.equal(csrfFetchSite.status, 403);

    const wsCrossOrigin = await rawHttpUpgrade({ origin: 'https://evil.example' });
    assert.ok(wsCrossOrigin.startsWith('HTTP/1.1 403 Forbidden'), `Expected 403 on cross-origin /ws, got: ${wsCrossOrigin}`);
    console.log('[SEC] CSRF Origin / Sec-Fetch-Site & CSWSH /ws blocking verified.');

    // 5. Path traversal & Oversized DoS protection & Proxy-spoofed /api/auth/setup block
    const trav1 = await httpsReq('/..%2f..%2fetc/passwd');
    assert.equal(trav1.status, 404);
    const oversized = await rawOversizedPost();
    assert.ok(oversized.startsWith('HTTP/1.1 413 Payload Too Large'), `Expected 413, got: ${oversized}`);
    const setupSpoof = await httpsReq(
      '/api/auth/setup',
      'POST',
      JSON.stringify({ username: 'hacker', password: 'Password123!' }),
      { 'X-Forwarded-For': '127.0.0.1' }
    );
    assert.ok(setupSpoof.status === 403 || setupSpoof.status === 409);
    console.log('[SEC] Path traversal, 413 payload limit & setup lock verified.');

    // 6. Rate-limit & global IP-rotation brute-force defense
    let locked429 = false;
    for (let i = 1; i <= 18; i++) {
      const r = await httpsReq(
        '/api/auth/login/password',
        'POST',
        JSON.stringify({ username: TEST_USER, password: `WrongPass_${i}` }),
        { 'X-Forwarded-For': `198.51.100.${i}` }
      );
      if (r.status === 429) {
        locked429 = true;
        break;
      }
    }
    assert(locked429, 'Expected global brute-force lockout (429) across rotated IPs');
    console.log('[SEC] Distributed IP-rotation brute-force lockout (429) verified.');

    // 7. File permissions (0600 on secrets & keys)
    for (const rel of ['auth.json', 'config.json', 'certs/ca.key', 'certs/server.key', 'certs/server.p12']) {
      const fp = path.join(dataDir, rel);
      assert(fs.existsSync(fp), `Missing secret file ${fp}`);
      const mode = fs.statSync(fp).mode & 0o777;
      assert.equal(mode, 0o600, `Expected 0600 on ${rel}, got ${mode.toString(8)}`);
    }
    console.log('[SEC] File permissions (0600) on auth DB & TLS keys verified.');

    // 8. Unauthenticated WebSocket cannot mutate stream settings
    await new Promise((resolve, reject) => {
      const ws = new WebSocket(`ws://127.0.0.1:${HTTP_PORT}/ws`);
      const timer = setTimeout(() => {
        ws.close();
        reject(new Error('Unauthenticated WS check timed out'));
      }, 4000);
      ws.addEventListener('open', () => {
        ws.send(JSON.stringify({ type: 'update_config', config: { resolution: '4k', manualBitrateKbps: 999999 } }));
      });
      ws.addEventListener('message', (ev) => {
        const msg = JSON.parse(String(ev.data));
        if (msg.type === 'auth_error') {
          clearTimeout(timer);
          ws.close();
          resolve();
        }
      });
      ws.addEventListener('error', (err) => {
        clearTimeout(timer);
        reject(err);
      });
    });
    console.log('[SEC] Unauthenticated WebSocket stream config change blocked.');
    console.log('[SEC] ALL SECURITY AUDIT CHECKS PASSED!');
  } finally {
    proc.kill('SIGTERM');
    await sleep(300);
    if (!proc.killed) proc.kill('SIGKILL');
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
}

main().catch((err) => {
  console.error('[SEC] FAILED:', err);
  process.exit(1);
});
