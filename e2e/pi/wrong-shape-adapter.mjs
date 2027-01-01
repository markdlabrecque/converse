// Stand-in adapter for the harness's own tests. MADE UP: hand-written, not pi-voice-mode.
// It answers discovery {"version":1} and streams a valid two-sentence reply. By default its
// shapes are wrong: converse.status carries `message` instead of `text`, and its news item
// leaves out `urgent`, so the server drops both and the phone never gets agent.status or
// news.item. With --well-shaped it sends both correctly, which shows the harness can pass.
import http from 'node:http';
import { HEADLINE, PLUGIN_INPUT, REPLY_DELTAS } from './scripted-model.mjs';

const well = process.argv.includes('--well-shaped');
const port = Number(process.env.E2E_ADAPTER_PORT);
const status = well ? { text: 'Checking the backups' } : { message: 'Checking the backups' };
const item = { id: PLUGIN_INPUT.id, headline: HEADLINE, result: PLUGIN_INPUT.result, source: 'agent', ...(well ? { urgent: false } : {}) };
let acked = false;
const sse = (res) => res.writeHead(200, { 'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache' });

http.createServer((req, res) => {
  req.resume();
  const url = req.url;
  if (req.method === 'GET' && url === '/v1/converse') return res.writeHead(200, { 'Content-Type': 'application/json' }).end('{"version":1}');
  if (req.method === 'POST' && url === '/v1/chat/completions') {
    return req.on('end', async () => {
      sse(res);
      res.write(`event: converse.status\ndata: ${JSON.stringify(status)}\n\n`);
      for (const content of REPLY_DELTAS) {
        await new Promise((r) => setTimeout(r, 20));
        res.write(`data: ${JSON.stringify({ choices: [{ index: 0, delta: { content } }] })}\n\n`);
      }
      res.end('data: [DONE]\n\n');
    });
  }
  if (req.method === 'GET' && url === '/v1/converse/events') {
    sse(res);
    if (!acked) res.write(`event: converse.news\ndata: ${JSON.stringify(item)}\n\n`);
    const keepalive = setInterval(() => res.write(': keepalive\n\n'), 15_000);
    return res.on('close', () => clearInterval(keepalive));
  }
  if (req.method === 'POST' && url === `/v1/converse/events/${item.id}/ack`) { acked = true; return res.writeHead(204).end(); }
  res.writeHead(404).end();
}).listen(port, '127.0.0.1');
