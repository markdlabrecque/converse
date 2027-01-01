// Starts the fake Kokoro, the adapter (adapter.mjs: pi-voice-mode on Pi Roam's testing server, or
// E2E_ADAPTER_CMD) and the Converse server. Child output goes only to stderr.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import net from 'node:net';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { startFakeKokoro } from './fake-kokoro.mjs';
import { AGENT_KEY } from './scripted-model.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
export const repoRoot = path.resolve(here, '../..');
export const AGENT_MODEL = 'pi-voice-mode';
export const agentHeaders = { authorization: `Bearer ${AGENT_KEY}` };

export function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.on('error', reject);
    s.listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
  });
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Polls `url` until `ok(response)` or the deadline; throws naming `what`. */
export async function waitForHttp(what, url, { deadlineMs = 60_000, ok = (r) => r.ok, headers, child } = {}) {
  const end = Date.now() + deadlineMs;
  while (Date.now() < end) {
    if (child && child.exitCode !== null) throw new Error(`${what} exited with ${child.exitCode} before it was ready`);
    try {
      const r = await fetch(url, { headers, signal: AbortSignal.timeout(2000) });
      if (await ok(r)) return;
    } catch {}
    await sleep(250);
  }
  throw new Error(`${what} not ready at ${url} within ${deadlineMs / 1000} s`);
}

function spawnChild(name, cmd, args, env, children, cwd = repoRoot) {
  const child = spawn(cmd, args, { cwd, env: { ...process.env, ...env }, stdio: ['ignore', 'pipe', 'pipe'] });
  const prefix = (chunk) => process.stderr.write(chunk.toString().replace(/^(?=.)/gm, `[${name}] `));
  child.stdout.on('data', prefix);
  child.stderr.on('data', prefix);
  child.on('error', (e) => process.stderr.write(`[${name}] failed to start: ${e.message}\n`));
  children.push(child);
  return child;
}

/** Starts everything. Returns the URLs the phone needs and `stop()`, which kills every child. */
export async function start(env = process.env) {
  const children = [];
  const historyDir = mkdtempSync(path.join(tmpdir(), 'converse-e2e-history-'));
  let kokoro;
  const stop = async () => {
    // SIGTERM lets the adapter close its session workers; SIGKILL follows if it hangs.
    await Promise.all(children.filter((c) => c.exitCode === null && c.signalCode === null).map(async (c) => {
      const gone = new Promise((r) => c.once('exit', r));
      c.kill('SIGTERM');
      const timer = setTimeout(() => c.kill('SIGKILL'), 10_000);
      await gone;
      clearTimeout(timer);
    }));
    await kokoro?.close();
    rmSync(historyDir, { recursive: true, force: true });
  };
  try {
    kokoro = await startFakeKokoro();
    const adapterPort = await freePort();
    let adapterBase, report = null;
    if (env.E2E_ADAPTER_CMD) {
      const [cmd, ...args] = env.E2E_ADAPTER_CMD.trim().split(/\s+/);
      const adapter = spawnChild('adapter', cmd, args, { E2E_ADAPTER_PORT: String(adapterPort) }, children);
      adapterBase = `http://127.0.0.1:${adapterPort}/v1`;
      await waitForHttp('adapter', `${adapterBase}/converse`, { child: adapter, headers: agentHeaders, deadlineMs: 90_000 });
    } else {
      if (!env.PI_VOICE_MODE_DIR) throw new Error('PI_VOICE_MODE_DIR is not set (checkout of markdlabrecque/pi-voice-mode)');
      const adapter = spawnChild('pi-roam', process.execPath,
        ['--import', '@earendil-works/pi-roam/v1/testing/register', path.join(here, 'adapter.mjs')],
        { PI_VOICE_MODE_DIR: path.resolve(env.PI_VOICE_MODE_DIR), E2E_CONTROL_PORT: String(adapterPort) }, children, here);
      const control = `http://127.0.0.1:${adapterPort}`;
      await waitForHttp('adapter', `${control}/`, { child: adapter, deadlineMs: 180_000 });
      adapterBase = (await (await fetch(`${control}/`)).json()).base;
      report = `${control}/report`;
    }

    const port = await freePort();
    const bin = env.CONVERSE_SERVER_BIN ?? path.join(repoRoot, 'server/.build/debug/ConverseServer');
    const server = spawnChild('converse', bin, ['serve'], {
      CONVERSE_AGENT_BASE_URL: adapterBase,
      CONVERSE_AGENT_MODEL: AGENT_MODEL,
      CONVERSE_AGENT_API_KEY: AGENT_KEY,
      CONVERSE_HISTORY_DIR: historyDir,
      CONVERSE_KOKORO_URL: kokoro.url,
      CONVERSE_BIND_HOST: '127.0.0.1',
      CONVERSE_TURN_TIMEOUT_SECONDS: '30',
      PORT: String(port),
    }, children);
    const serverUrl = `http://127.0.0.1:${port}`;
    await waitForHttp('converse server', `${serverUrl}/v1/choices`, { child: server, deadlineMs: 60_000 });
    return { serverUrl, adapterBase, historyDir, report, kokoro, stop };
  } catch (e) {
    await stop();
    throw Object.assign(e, { step: e.step ?? 'start' });
  }
}
