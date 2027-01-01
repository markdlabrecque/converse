// The reference adapter: pi-voice-mode as a plugin on Pi Roam's testing server, with real
// session workers and the scripted test model. Run with
// `--import @earendil-works/pi-roam/v1/testing/register`. Takes PI_VOICE_MODE_DIR (the
// adapter's checkout) and E2E_CONTROL_PORT. The control port answers `GET /` with the
// adapter's base URL once it is ready, and `POST /report` sends the session a report nobody
// asked for. It mirrors the setup in pi-voice-mode's test/converse.test.ts and events.test.ts.
import { cp, mkdtemp, rm, writeFile } from 'node:fs/promises';
import http from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { BACKGROUND_CONTEXT as context, sessionOf, uuidv7 } from '@earendil-works/pi-roam/v1';
import { Project } from '@earendil-works/pi-roam/v1/coding';
import { makeWorkspace, Things } from '@earendil-works/pi-roam/v1/server';
import { SessionControl, SessionWorkspace } from '@earendil-works/pi-roam/v1/sessions';
import { callAnswer, ids, owner as machineOwner, TEST_MODEL_PROVIDER, testModelProvider, testServer } from '@earendil-works/pi-roam/v1/testing';
import { AGENT_KEY, REPLY, REPORT_ANSWER, REPORT_TEXT, TOOL_CALL } from './scripted-model.mjs';

const checkout = path.resolve(process.env.PI_VOICE_MODE_DIR);
const dir = await mkdtemp(path.join(tmpdir(), 'converse-e2e-pi-'));
// From here on the variable names the plugin's settings folder, which is how it reads it.
process.env.PI_VOICE_MODE_DIR = dir;
// Pi Roam refuses its own files inside a plugin's folder, so the checkout's node_modules stays out.
const plugin = path.join(dir, 'mark-voice');
const skip = new Set(['node_modules', '.git', 'test']);
await cp(checkout, plugin, { recursive: true, filter: (from) => !skip.has(path.relative(checkout, from).split(path.sep)[0]) });

const server = await testServer({ plugins: [plugin, TEST_MODEL_PROVIDER] }, context);
const owner = await machineOwner(server, context);
const asServer = (fn) => server.host.root(fn, context);
const by = { kind: 'person', person: owner.person };
const make = (kind, args) => asServer(async (ctx) => {
  const things = await ctx.get(Things, {});
  const workspace = args.workspace ?? (await things.pi({}, ctx));
  return (await makeWorkspace(things, kind, { ...args, workspace, by }, ctx)).workspace;
});

const home = await make(Project, { name: 'Home', input: { folder: ids.folder(dir) } });
const script = [callAnswer(TOOL_CALL.name, TOOL_CALL.arguments), REPLY, REPORT_ANSWER];
const provider = await testModelProvider(server, { workspace: home, by: owner, script }, context);
const model = { provider, model: ids.model('faux-1'), thinking: 'off' };
const session = sessionOf(await make(SessionWorkspace, { workspace: home, name: 'Converse', input: { model } }));
await writeFile(path.join(dir, '.env'), `CONVERSE_KEY=${AGENT_KEY}\nCONVERSE_SESSION=${session}\n`);

const base = `http://127.0.0.1:${server.port}/x/mark.voice/v1`;
const control = http.createServer(async (req, res) => {
  req.resume();
  try {
    if (req.method === 'GET' && req.url === '/') return res.writeHead(200, { 'Content-Type': 'application/json' }).end(JSON.stringify({ base }));
    if (req.method !== 'POST' || req.url !== '/report') return res.writeHead(404).end();
    // Another plugin's input: neither a person's nor Converse's, so the answer to it is news.
    await asServer(async (ctx) => (await ctx.get(SessionControl, { session })).send(
      { text: REPORT_TEXT, author: { kind: 'plugin', plugin: 'test', name: 'Reports' }, requestId: uuidv7() }, ctx));
    res.writeHead(204).end();
  } catch (e) {
    process.stderr.write(`report failed: ${e.message}\n`);
    res.writeHead(500).end();
  }
});
control.listen(Number(process.env.E2E_CONTROL_PORT), '127.0.0.1');

process.on('SIGTERM', async () => {
  control.close();
  try { await server.close(context); } finally {
    await rm(dir, { recursive: true, force: true });
    process.exit(0);
  }
});
