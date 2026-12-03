// Tests for the teardown trigger's script (deploy/platform/teardown-trigger/script.yaml, ADR 0118), run by
// deploy/test/render.sh with node --test. SCRIPT names the script as render.sh extracted it from the
// ConfigMap, so the text under test is the text the CronJob runs. A fake GitHub answers on localhost, and a
// key pair made here signs: no key is in git, and nothing reaches GitHub.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createServer } from 'node:http';
import { generateKeyPairSync, createVerify } from 'node:crypto';
import { execFile } from 'node:child_process';
import { mkdtempSync, writeFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const script = process.env.SCRIPT;
assert.ok(script, 'SCRIPT names the extracted dispatch.mjs');

const { privateKey, publicKey } = generateKeyPairSync('rsa', {
  modulusLength: 2048,
  privateKeyEncoding: { type: 'pkcs1', format: 'pem' },
  publicKeyEncoding: { type: 'spki', format: 'pem' },
});

// fake(answers): a fake GitHub API; answers maps "METHOD path" to [status, body]. Records every request.
async function fake(answers) {
  const calls = [];
  const server = createServer((req, res) => {
    let body = '';
    req.on('data', (c) => { body += c; });
    req.on('end', () => {
      const key = `${req.method} ${req.url}`;
      calls.push({ key, auth: req.headers.authorization, body: body ? JSON.parse(body) : null });
      if (answers[key] === 'drop') { req.socket.destroy(); return; } // no answer at all
      const [status, out] = answers[key] ?? [404, { message: 'Not Found' }];
      res.writeHead(status, { 'content-type': 'application/json' });
      res.end(out === undefined ? '' : JSON.stringify(out));
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return { calls, url: `http://127.0.0.1:${server.address().port}`, close: () => new Promise((r) => server.close(r)) };
}

const ok = {
  'GET /repos/acme/demo/installation': [200, { id: 77 }],
  'POST /app/installations/77/access_tokens': [201, { token: 'ghs_faketoken' }],
  'POST /repos/acme/demo/actions/workflows/teardown.yml/dispatches': [204],
  'GET /repos/acme/demo/actions/workflows/teardown.yml': [200, { state: 'active' }],
  'DELETE /installation/token': [204],
};

function run(api, { mode = 'dispatch', appId = '1234567', key = privateKey, files = true } = {}) {
  const dir = mkdtempSync(join(tmpdir(), 'trigger-'));
  if (files) {
    writeFileSync(join(dir, 'app-id'), `${appId}\n`);
    writeFileSync(join(dir, 'private-key'), key);
  }
  const env = {
    PATH: process.env.PATH, GITHUB_API: api, GITHUB_REPOSITORY: 'acme/demo', WORKFLOW: 'teardown.yml',
    REF: 'main', MODE: mode, APP_DIR: dir,
  };
  return new Promise((resolve) => {
    execFile(process.execPath, [script], { env, timeout: 30000 }, (err, stdout, stderr) => {
      rmSync(dir, { recursive: true, force: true });
      resolve({ code: err ? err.code : 0, out: stdout + stderr });
    });
  });
}

function jwtOf(auth) {
  const [h, p, s] = auth.replace(/^Bearer /, '').split('.');
  const valid = createVerify('RSA-SHA256').update(`${h}.${p}`).verify(publicKey, s, 'base64url');
  return { header: JSON.parse(Buffer.from(h, 'base64url')), payload: JSON.parse(Buffer.from(p, 'base64url')), valid };
}

test('dispatches teardown.yml on main with a scoped token, then revokes it', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url);
  await gh.close();
  assert.equal(r.code, 0, r.out);
  assert.deepEqual(gh.calls.map((c) => c.key), [
    'GET /repos/acme/demo/installation',
    'POST /app/installations/77/access_tokens',
    'POST /repos/acme/demo/actions/workflows/teardown.yml/dispatches',
    'DELETE /installation/token',
  ]);
  const jwt = jwtOf(gh.calls[0].auth);
  assert.ok(jwt.valid, 'the JWT is signed with the App key');
  assert.equal(jwt.header.alg, 'RS256');
  assert.equal(jwt.payload.iss, '1234567');
  assert.ok(jwt.payload.exp - jwt.payload.iat <= 600, 'GitHub refuses a JWT longer than 10 minutes');
  assert.deepEqual(gh.calls[1].body, { repositories: ['demo'], permissions: { actions: 'write' } });
  assert.equal(gh.calls[2].auth, 'Bearer ghs_faketoken');
  assert.deepEqual(gh.calls[2].body, { ref: 'main' });
  assert.equal(gh.calls[3].auth, 'Bearer ghs_faketoken');
  assert.ok(!r.out.includes('ghs_faketoken'), 'the token is never printed');
  assert.ok(!r.out.includes('PRIVATE KEY'), 'the key is never printed');
  for (const line of r.out.trim().split('\n')) JSON.parse(line); // JSON logs only
});

test('check mode starts nothing', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url, { mode: 'check' });
  await gh.close();
  assert.equal(r.code, 0, r.out);
  assert.ok(!gh.calls.some((c) => c.key.endsWith('/dispatches')), 'no dispatch');
  assert.ok(gh.calls.some((c) => c.key === 'GET /repos/acme/demo/actions/workflows/teardown.yml'));
  assert.deepEqual(gh.calls[1].body.permissions, { actions: 'read' }, 'checking needs only read');
  assert.equal(gh.calls.at(-1).key, 'DELETE /installation/token');
});

test('no answer to the dispatch fails, and the token is still revoked', async () => {
  const gh = await fake({ ...ok, 'POST /repos/acme/demo/actions/workflows/teardown.yml/dispatches': 'drop' });
  const r = await run(gh.url);
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.match(r.out, /no answer/);
  assert.equal(gh.calls.at(-1).key, 'DELETE /installation/token');
});

test('check mode fails on a disabled workflow', async () => {
  const gh = await fake({ ...ok, 'GET /repos/acme/demo/actions/workflows/teardown.yml': [200, { state: 'disabled_manually' }] });
  const r = await run(gh.url, { mode: 'check' });
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.equal(gh.calls.at(-1).key, 'DELETE /installation/token', 'the token is still revoked');
});

test('a refused dispatch fails, and the token is still revoked', async () => {
  const gh = await fake({ ...ok, 'POST /repos/acme/demo/actions/workflows/teardown.yml/dispatches': [422, { message: 'No ref found' }] });
  const r = await run(gh.url);
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.match(r.out, /HTTP 422/);
  assert.equal(gh.calls.at(-1).key, 'DELETE /installation/token');
});

test('an App not installed on the repository fails before any token', async () => {
  const gh = await fake({ ...ok, 'GET /repos/acme/demo/installation': [404, { message: 'Not Found' }] });
  const r = await run(gh.url);
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.equal(gh.calls.length, 1);
});

test('no credentials: fails with the runbook, and calls nothing', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url, { files: false });
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.match(r.out, /docs\/runbooks\/eks\.md/);
  assert.equal(gh.calls.length, 0);
});

test('an App ID that is not a number fails, and calls nothing', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url, { appId: 'Iv23liExample' });
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.equal(gh.calls.length, 0);
});

test('a key that is not a key fails, and calls nothing', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url, { key: 'not a key' });
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.equal(gh.calls.length, 0);
});

test('an unknown mode fails, and calls nothing', async () => {
  const gh = await fake(ok);
  const r = await run(gh.url, { mode: 'destroy' });
  await gh.close();
  assert.equal(r.code, 1, r.out);
  assert.equal(gh.calls.length, 0);
});
