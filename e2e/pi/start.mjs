// Starts the fake Kokoro, the adapter (pi-voice-mode on Pi Roam's testing server, or
// E2E_ADAPTER_CMD) and the Converse server. Child output goes only to stderr.
import { spawn } from 'node:child_process';
import { mkdtempSync, readFileSync, rmSync } from 'node:fs';
import net from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { startFakeKokoro } from './fake-kokoro.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
export const repoRoot = path.resolve(here, '../..');
export const AGENT_MODEL = 'pi-voice-mode';

// ASSUMED: how Pi Roam 1.12.0's testing server is started, how it loads an extension
// directory, which port the adapter listens on and how a test submits a plugin-authored
// input. pi-roam 1.12.0 was not installable where this was written; check these against
// node_modules/@earendil-works/pi-roam and fix them here. PI_ROAM_ARGS (a JSON array)
// overrides the arguments without a code change.
const PI_ROAM = {
  args: ['test-server', '--port', '{piPort}', '--model-script', '{script}', '--extension', '{extension}'],
  env: (adapterPort) => ({ PI_VOICE_MODE_PORT: String(adapterPort), PI_VOICE_MODE_HOST: '127.0.0.1' }),
  triggerPath: '/test/plugin-input',
};

export function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Polls `url` until `ok(response)` or the deadline; throws naming `what`. */
export async function waitForHttp(what, url, { deadlineMs = 60_000, ok = (r) => r.ok, child } = {}) {
  const end = Date.now() + deadlineMs;
  while (Date.now() < end) {
    if (child && child.exitCode !== null) throw new Error(`${what} exited with ${child.exitCode} before it was ready`);
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(2000) });
      if (await ok(r)) return;
    } catch {}
    await sleep(250);
  }
  throw new Error(`${what} not ready at ${url} within ${deadlineMs / 1000} s`);
}

function spawnChild(name, cmd, args, env, children) {
  const child = spawn(cmd, args, { cwd: repoRoot, env: { ...process.env, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
  const prefix = (chunk) => process.stderr.write(chunk.toString().replace(/^(?=.)/gm, `[${name}] `));
  child.stdout.on('data', prefix);
  child.stderr.on('data', prefix);
  child.on('error', (e) => process.stderr.write(`[${name}] failed to start: ${e.message}\n`));
  children.push(child);
  return child;
}

function piRoamBin() {
  const dir = path.join(here, 'node_modules/@earendil-works/pi-roam');
  const pkg = JSON.parse(readFileSync(path.join(dir, 'package.json'), 'utf8'));
  const bin = typeof pkg.bin === 'string' ? pkg.bin : Object.values(pkg.bin ?? {})[0];
  if (!bin) throw new Error(`@earendil-works/pi-roam ${pkg.version} has no bin to start its testing server`);
  return path.join(dir, bin);
}

/** Starts everything. Returns the URLs the phone needs and `stop()`, which kills every child. */
export async function start(env = process.env) {
  const children = [];
  const historyDir = mkdtempSync(path.join(tmpdir(), 'converse-e2e-history-'));
  let kokoro;
  const stop = async () => {
    for (const c of children) if (c.exitCode === null && c.signalCode === null) c.kill('SIGKILL');
    await kokoro?.close();
    rmSync(historyDir, { recursive: true, force: true });
  };
  try {
    kokoro = await startFakeKokoro();
    const adapterPort = await freePort();
    let adapter, trigger = null;
    if (env.E2E_ADAPTER_CMD) {
      const [cmd, ...args] = env.E2E_ADAPTER_CMD.trim().split(/\s+/);
      adapter = spawnChild('adapter', cmd, args, { E2E_ADAPTER_PORT: String(adapterPort) }, children);
    } else {
      if (!env.PI_VOICE_MODE_DIR) throw new Error('PI_VOICE_MODE_DIR is not set (checkout of markdlabrecque/pi-voice-mode)');
      const piPort = await freePort();
      const fill = { piPort: String(piPort), script: path.join(here, 'scripted-model.mjs'), extension: path.resolve(env.PI_VOICE_MODE_DIR) };
      const args = (env.PI_ROAM_ARGS ? JSON.parse(env.PI_ROAM_ARGS) : PI_ROAM.args).map((a) => a.replace(/\{(\w+)\}/g, (_, k) => fill[k] ?? _));
      adapter = spawnChild('pi-roam', process.execPath, [piRoamBin(), ...args], PI_ROAM.env(adapterPort), children);
      trigger = `http://127.0.0.1:${piPort}${PI_ROAM.triggerPath}`;
    }
    const adapterBase = `http://127.0.0.1:${adapterPort}/v1`;
    await waitForHttp('adapter', `${adapterBase}/converse`, { child: adapter, deadlineMs: 90_000 });

    const port = await freePort();
    const bin = env.CONVERSE_SERVER_BIN ?? path.join(repoRoot, 'server/.build/debug/ConverseServer');
    const server = spawnChild('converse', bin, ['serve'], {
      CONVERSE_AGENT_BASE_URL: adapterBase,
      CONVERSE_AGENT_MODEL: AGENT_MODEL,
      CONVERSE_HISTORY_DIR: historyDir,
      CONVERSE_KOKORO_URL: kokoro.url,
      CONVERSE_BIND_HOST: '127.0.0.1',
      CONVERSE_TURN_TIMEOUT_SECONDS: '30',
      PORT: String(port),
    }, children);
    const serverUrl = `http://127.0.0.1:${port}`;
    await waitForHttp('converse server', `${serverUrl}/v1/choices`, { child: server, deadlineMs: 60_000 });
    return { serverUrl, adapterBase, historyDir, trigger, kokoro, stop };
  } catch (e) {
    await stop();
    throw Object.assign(e, { step: e.step ?? 'start' });
  }
}
