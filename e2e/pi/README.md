# Pi adapter end-to-end check

The `Pi adapter` workflow ([`pi-adapter.yml`](../../.github/workflows/pi-adapter.yml), job **Pi reference adapter end-to-end (Linux)**) runs on every pull request, with no path filter, and on pushes to main. It is meant to check each change against [pi-voice-mode](https://github.com/markdlabrecque/pi-voice-mode), the reference adapter, pinned to one commit. **The pin is still a placeholder and the Pi Roam testing-server interface in `start.mjs` and `scripted-model.mjs` is unverified, so the job does not pass yet.**

## What it proves

It starts the Converse server, the pi-voice-mode adapter on Pi Roam's testing server (`@earendil-works/pi-roam` 1.12.0) with a scripted model, and a fake Kokoro server. A WebSocket client plays the phone (`phone.mjs`) and checks:

- discovery: `GET <adapter>/v1/converse` matches `protocol/schemas/discovery.schema.json`;
- one streamed turn: at least one `agent.status` (1 to 80 characters), at least two `agent.sentence` frames indexed from 0, `agent.audio` with increasing `sequence` and valid `sentence`, and an `agent.done` whose counts match;
- one announced result: after the test submits a plugin-authored input, a `news.item` with the scripted headline, `source: "agent"` and `urgent: false`;
- the stored history holds the user text, the reply and the headline.

Two more cases use `wrong-shape-adapter.mjs`, a hand-written stand-in: with `--well-shaped` the check passes, and with its default wrong shapes (status with `message`, news without `urgent`) the check must fail at the status step. A failure names the step and the frame types seen, never text.

It does **not** cover a real model, real Kokoro, the iOS app or a device.

## Made-up data

`scripted-model.mjs` (the model's turns), `fake-kokoro.mjs` (a generated sine wave served as PCM) and `wrong-shape-adapter.mjs` are made up by hand. Nothing here is output from a real model, Kokoro or pi-voice-mode.

## Assumptions to check

`@earendil-works/pi-roam` 1.12.0 could not be installed where this harness was written, and neither pi-voice-mode#3 nor its commit was visible. So these are assumed, and kept in one place:

- how the testing server starts, loads the extension directory and plays the script, and where the adapter listens: `PI_ROAM` in `start.mjs` (the arguments can be overridden with `PI_ROAM_ARGS`, a JSON array using `{piPort}`, `{script}` and `{extension}`);
- the script's shape and the plugin-authored input: `scripted-model.mjs`;
- Node 22.23.2 (what the repository's other jobs use) and `engines.node` `>=22`: set both to what pi-roam's `package.json` `engines` requires;
- `e2e/pi/package-lock.json` is missing; until it is generated with `npm install --prefix e2e/pi`, the workflow uses `npm install` instead of `npm ci`.

No hosted run has been observed yet. Record one before making the job a required check.

## Run locally

```sh
swift build --package-path server --product ConverseServer
git clone https://github.com/markdlabrecque/pi-voice-mode .pi-voice-mode   # git-ignored
git -C .pi-voice-mode checkout <PI_VOICE_MODE_COMMIT from the workflow>
npm install --prefix e2e/pi
PI_VOICE_MODE_DIR="$PWD/.pi-voice-mode" node --test e2e/pi/pi-adapter.test.mjs
```

Without `PI_VOICE_MODE_DIR` the real-adapter test is skipped (outside CI) and only the stand-in cases run. `E2E_ADAPTER_CMD` runs `run.mjs` against any command that serves an OpenAI-compatible base at `http://127.0.0.1:$E2E_ADAPTER_PORT/v1`; `CONVERSE_SERVER_BIN` overrides the server binary.

## Moving the adapter pin

Set `PI_VOICE_MODE_COMMIT` at the top of the workflow to the full 40-character SHA of the new pi-voice-mode commit, run the check locally at that commit, and open a pull request: the job runs on it.
