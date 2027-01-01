// Fake Kokoro sidecar for the Pi adapter end-to-end check.
// MADE UP: the audio is a generated sine wave, not Kokoro output, and no real Kokoro
// response was captured. It only has the shape the server accepts: raw 24 kHz mono
// signed 16-bit little-endian PCM with Content-Type audio/pcm.
import http from 'node:http';

function sine(samples, offset) {
  const buf = Buffer.alloc(samples * 2);
  for (let i = 0; i < samples; i++) {
    buf.writeInt16LE(Math.round(8000 * Math.sin(((offset + i) * 2 * Math.PI * 440) / 24000)), i * 2);
  }
  return buf;
}

/** Starts on an ephemeral loopback port. `requests` counts accepted speech requests. */
export async function startFakeKokoro() {
  const state = { requests: 0, rejected: 0 };
  const server = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/health') return res.writeHead(200).end('{"status":"healthy"}');
    if (req.method !== 'POST' || req.url !== '/v1/audio/speech') return res.writeHead(404).end();
    let body = '';
    req.on('data', (c) => (body += c));
    req.on('end', async () => {
      let json;
      try { json = JSON.parse(body); } catch { json = null; }
      if (typeof json?.input !== 'string' || json.response_format !== 'pcm') {
        state.rejected++;
        return res.writeHead(400).end();
      }
      state.requests++;
      res.writeHead(200, { 'Content-Type': 'audio/pcm' });
      for (let i = 0; i < 3; i++) {
        res.write(sine(2400, i * 2400));
        await new Promise((r) => setTimeout(r, 5));
      }
      res.end();
    });
  });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  return {
    url: `http://127.0.0.1:${server.address().port}`,
    state,
    close: () => new Promise((r) => { server.closeAllConnections(); server.close(r); }),
  };
}
