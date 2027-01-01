// The phone: a WebSocket client that drives one streamed turn, one status and one
// announced result, then checks the stored history. Failures name the step and the frame
// types seen, never text content.
import Ajv from 'ajv/dist/2020.js';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { repoRoot } from './start.mjs';
import { HEADLINE, PLUGIN_INPUT, REPLY, USER_TEXT } from './scripted-model.mjs';

export class StepError extends Error {
  constructor(step, message) { super(message); this.step = step; }
}
const check = (step, ok, message) => { if (!ok) throw new StepError(step, message); };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Collects every frame; `next(step, pred, ms)` waits for the first unconsumed match. */
function frames(ws) {
  const seen = [];
  let closed = null;
  let wake = () => {};
  ws.addEventListener('message', (e) => { seen.push(typeof e.data === 'string' ? JSON.parse(e.data) : { type: '(binary)' }); wake(); });
  ws.addEventListener('close', (e) => { closed = e.code; wake(); });
  const types = () => [...new Set(seen.map((f) => f.type))].join(', ') || 'none';
  return {
    seen, types,
    async next(step, pred, ms) {
      const end = Date.now() + ms;
      for (;;) {
        const i = seen.findIndex(pred);
        if (i >= 0) return seen[i];
        if (closed !== null) throw new StepError(step, `connection closed (${closed}); frame types seen: ${types()}`);
        const left = end - Date.now();
        if (left <= 0) throw new StepError(step, `nothing within ${ms / 1000} s; frame types seen: ${types()}`);
        await new Promise((r) => { wake = r; setTimeout(r, Math.min(left, 500)); });
      }
    },
  };
}

export async function phone({ serverUrl, adapterBase, historyDir, trigger, kokoro }) {
  // Discovery, as the server will see it.
  const ajv = new Ajv({ strict: false });
  const schema = JSON.parse(readFileSync(path.join(repoRoot, 'protocol/schemas/discovery.schema.json'), 'utf8'));
  const res = await fetch(`${adapterBase}/converse`, { signal: AbortSignal.timeout(5000) }).catch(() => null);
  check('discovery', res?.status === 200, `GET <base>/converse answered ${res?.status ?? 'nothing'}`);
  check('discovery', ajv.validate(schema, await res.json().catch(() => null)), 'answer does not match discovery.schema.json');

  const id = randomUUID();
  const ws = new WebSocket(`${serverUrl.replace(/^http/, 'ws')}/conversation?phone=${id}`);
  const f = frames(ws);
  await new Promise((resolve, reject) => {
    ws.addEventListener('open', resolve, { once: true });
    ws.addEventListener('error', () => reject(new StepError('connect', 'WebSocket did not open')), { once: true });
  });
  try {
    ws.send(JSON.stringify({ type: 'news.ready' }));

    // (a) One streamed turn with a status.
    ws.send(JSON.stringify({ type: 'user.text', text: USER_TEXT }));
    const done = await f.next('turn', (x) => x.type === 'agent.done' || x.type === 'agent.failed', 60_000);
    check('turn', done.type === 'agent.done', `got ${done.type}; frame types seen: ${f.types()}`);
    const turn = f.seen.slice(0, f.seen.indexOf(done) + 1);
    const statuses = turn.filter((x) => x.type === 'agent.status');
    const sentences = turn.filter((x) => x.type === 'agent.sentence');
    const audio = turn.filter((x) => x.type === 'agent.audio');
    check('status', statuses.length >= 1, `no agent.status before agent.done; frame types seen: ${f.types()}`);
    check('status', statuses.every((s) => typeof s.text === 'string' && [...s.text].length >= 1 && [...s.text].length <= 80), 'agent.status text is not 1 to 80 characters');
    check('sentences', sentences.length >= 2, `${sentences.length} agent.sentence frames, expected at least 2`);
    check('sentences', sentences.every((s, i) => s.index === i), 'agent.sentence indices are not 0..n-1');
    check('audio', audio.length >= 1, 'no agent.audio frames');
    check('audio', audio.every((a, i) => a.sequence === i && Number.isInteger(a.sentence) && a.sentence >= 0 && a.sentence < sentences.length && Buffer.from(a.data, 'base64').length > 0),
      'agent.audio sequence does not increase from 0, or its sentence index is invalid');
    check('done', done.sentences === sentences.length && done.chunks === audio.length,
      `agent.done says ${done.sentences} sentences / ${done.chunks} chunks, got ${sentences.length} / ${audio.length}`);
    check('speech', kokoro.state.requests >= sentences.length, `fake Kokoro got ${kokoro.state.requests} speech requests for ${sentences.length} sentences`);
    ws.send(JSON.stringify({ type: 'user.heard', sentences: sentences.length }));

    // (b) One announced result, from a plugin-authored input.
    if (trigger) {
      const r = await fetch(trigger, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify(PLUGIN_INPUT), signal: AbortSignal.timeout(10_000) }).catch(() => null);
      check('trigger', r?.ok, `plugin-authored input answered ${r?.status ?? 'nothing'}`);
    }
    const item = await f.next('news', (x) => x.type === 'news.item', 60_000);
    check('news', item.headline === HEADLINE && item.source === 'agent' && item.urgent === false, 'news.item headline, source or urgent differs from the script');
    ws.send(JSON.stringify({ type: 'news.heard', id: item.id }));

    // (c) History: the user text, the reply and the headline as an assistant message.
    const file = path.join(historyDir, `${id.toLowerCase()}.json`);
    const end = Date.now() + 15_000;
    let history = [];
    for (;;) {
      try { history = JSON.parse(readFileSync(file, 'utf8')); } catch {}
      const has = (role, content) => history.some((m) => m.role === role && m.content === content);
      if (has('user', USER_TEXT) && has('assistant', REPLY) && has('assistant', HEADLINE)) break;
      check('history', Date.now() < end, `history holds ${history.length} messages without the turn and headline after 15 s`);
      await sleep(250);
    }
  } finally {
    ws.close();
  }
}
