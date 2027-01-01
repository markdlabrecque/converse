# Pi adapter end-to-end check

The `Pi adapter` workflow ([`pi-adapter.yml`](../../.github/workflows/pi-adapter.yml), job **Pi reference adapter end-to-end (Linux)**) runs on every pull request, with no path filter, and on pushes to main. It is meant to check each change against [pi-voice-mode](https://github.com/markdlabrecque/pi-voice-mode), the reference adapter, pinned to one commit.

## What it proves

It starts the Converse server, the pi-voice-mode adapter as a plugin on Pi Roam's testing server (`adapter.mjs`, `@earendil-works/pi-roam` 1.12.0) with its test model playing a script, and a fake Kokoro server. A WebSocket client plays the phone (`phone.mjs`) and checks:

- discovery: `GET <adapter>/v1/converse` matches `protocol/schemas/discovery.schema.json`;
- one streamed turn: at least one `agent.status` (1 to 80 characters), at least two `agent.sentence` frames indexed from 0, `agent.audio` with increasing `sequence` and valid `sentence`, and an `agent.done` whose counts match;
- one announced result: after the test sends the session a report as another plugin, a `news.item` with the scripted headline, `source: "agent"` and `urgent: false`;
- the stored history holds the user text, the reply and the headline.

Two more cases use `wrong-shape-adapter.mjs`, a hand-written stand-in: with `--well-shaped` the check passes, and with its default wrong shapes (status with `message`, news without `urgent`) the check must fail at the status step. A failure names the step and the frame types seen, never text.

It does **not** cover a real model, real Kokoro, the iOS app or a device.

## Made-up data

`scripted-model.mjs` (the model's turns), `fake-kokoro.mjs` (a generated sine wave served as PCM) and `wrong-shape-adapter.mjs` are made up by hand. Nothing here is output from a real model, Kokoro or pi-voice-mode.

## What it leans on

`adapter.mjs` sets the session up through Pi Roam's `v1/testing` API, the same way pi-voice-mode's own tests do. The adapter's routes sit under `/x/mark.voice/v1`, and its key and session come from a `.env` that `adapter.mjs` writes to a temporary folder. A new pin that renames the plugin or changes those settings needs `adapter.mjs` changed too. Node 26.15.1 is the lowest version Pi Roam and the adapter accept.

## Run locally

```sh
swift build --package-path server --product ConverseServer
git clone https://github.com/markdlabrecque/pi-voice-mode .pi-voice-mode   # git-ignored
git -C .pi-voice-mode checkout <PI_VOICE_MODE_COMMIT from the workflow>
npm ci --prefix e2e/pi
PI_VOICE_MODE_DIR="$PWD/.pi-voice-mode" node --test e2e/pi/pi-adapter.test.mjs
```

Without `PI_VOICE_MODE_DIR` the real-adapter test is skipped (outside CI) and only the stand-in cases run. `E2E_ADAPTER_CMD` runs `run.mjs` against any command that serves an OpenAI-compatible base at `http://127.0.0.1:$E2E_ADAPTER_PORT/v1` (the report step is skipped, so it must send news by itself); `CONVERSE_SERVER_BIN` overrides the server binary.

## Moving the adapter pin

Set `PI_VOICE_MODE_COMMIT` at the top of the workflow to the full 40-character SHA of the new pi-voice-mode commit, run the check locally at that commit, and open a pull request: the job runs on it.
