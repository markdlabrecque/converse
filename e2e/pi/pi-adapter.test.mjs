// Runs run.mjs as the CI job does. The real-adapter test needs PI_VOICE_MODE_DIR and the
// pinned pi-roam; it is skipped locally without them and fails in CI (CI is set there).
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import path from 'node:path';
import test from 'node:test';
import { repoRoot } from './start.mjs';

const run = (env) => spawnSync(process.execPath, [path.join(repoRoot, 'e2e/pi/run.mjs')], {
  cwd: repoRoot, env: { ...process.env, ...env }, encoding: 'utf8', timeout: 5 * 60_000,
});
const withoutPi = { E2E_ADAPTER_CMD: '', PI_VOICE_MODE_DIR: '' };

test('the pi-voice-mode adapter passes one streamed turn, one status and one announced result', {
  skip: !process.env.PI_VOICE_MODE_DIR && !process.env.CI && 'PI_VOICE_MODE_DIR is not set',
}, () => {
  const r = run({ E2E_ADAPTER_CMD: '' });
  assert.equal(r.status, 0, r.stderr);
});

test('the harness passes against a well-shaped stand-in adapter', () => {
  const r = run({ ...withoutPi, E2E_ADAPTER_CMD: 'node e2e/pi/wrong-shape-adapter.mjs --well-shaped' });
  assert.equal(r.status, 0, r.stderr);
});

test('the job fails when the adapter returns a wrong shape', () => {
  const r = run({ ...withoutPi, E2E_ADAPTER_CMD: 'node e2e/pi/wrong-shape-adapter.mjs' });
  assert.notEqual(r.status, 0, r.stderr);
  assert.match(r.stderr, /FAIL step status:/);
});
