# Converse server

The server reads the reply from an OpenAI-compatible chat endpoint as a stream and speaks each sentence as soon as it is complete, streaming Kokoro PCM to incremental iPhone playback. With Kokoro unset, it uses the buffered macOS voice adapter where available. The setup and verification guide is [`docs/development.md`](../docs/development.md).

For project language, see the [glossary](../GLOSSARY.md) and [domain model](../docs/domain-model.md). The server's `Conversation` class represents a session and its shared history, not one Start-to-End hands-free conversation.

## Run

Use a Mac running macOS 13 or later with Swift 6.4 or later, plus either the Docker Kokoro sidecar below or an installed system speech voice. The committed dependency resolution currently requires Swift 6.4.

Set the agent base URL, the model and the history directory first. The server will not start without them:

| Variable | Meaning |
| --- | --- |
| `CONVERSE_AGENT_BASE_URL` | Endpoint base, up to and including `/v1`. The server posts to `<base>/chat/completions`. |
| `CONVERSE_AGENT_MODEL` | Model name sent in each request. |
| `CONVERSE_AGENT_API_KEY` | Optional. Sent as a Bearer token. |
| `CONVERSE_BIND_HOST` | Optional. Defaults to `127.0.0.1` (loopback) when unset or blank. |
| `CONVERSE_TURN_TIMEOUT_SECONDS` | Optional. The longest silent wait in a turn, in seconds; it starts again whenever the agent sends a status or reply text. Defaults to `120`; if set, it must be an integer from `10` to `3600` or startup fails. |
| `CONVERSE_TURN_MAX_SECONDS` | Optional. The longest a turn may run, in seconds, however busy the agent is; also the agent request's own timeout. Defaults to `600`, or to `CONVERSE_TURN_TIMEOUT_SECONDS` if that is larger. If set, it must be an integer from `10` to `3600` and not below `CONVERSE_TURN_TIMEOUT_SECONDS`, or startup fails. |
| `CONVERSE_HISTORY_DIR` | Directory holding each phone's [conversation history](#conversation-history). It must exist and be writable by the server; unset, empty, not a directory or not writable stops startup. |
| `CONVERSE_HISTORY_MAX_BYTES` | Optional. Cap on one phone's stored history, counted in UTF-8 bytes of message text. Defaults to `1048576` (1 MiB); if set, it must be an integer from `65536` to `16777216` or startup fails. |

```sh
# Ollama (ollama serve; ollama pull llama3.2)
export CONVERSE_AGENT_BASE_URL=http://localhost:11434/v1
export CONVERSE_AGENT_MODEL=llama3.2
# llama.cpp (llama-server -m model.gguf --port 8081); the model name is mostly ignored
# export CONVERSE_AGENT_BASE_URL=http://localhost:8081/v1
# export CONVERSE_AGENT_MODEL=local
export CONVERSE_HISTORY_DIR="$PWD/server/.history"  # git-ignored
mkdir -p "$CONVERSE_HISTORY_DIR"

cd server
swift run ConverseServer serve
# Optional port override:
PORT=9090 swift run ConverseServer serve
```

Connect locally at `ws://127.0.0.1:8080/conversation`. For direct phone access, set `CONVERSE_BIND_HOST` to the Mac's numeric tailnet address before starting the server, then connect to `ws://<Mac-Tailscale-address>:8080/conversation`.

The loopback default keeps the server local. The server has **no application authentication or TLS**. If you override the bind host, restrict access with the Mac's firewall and tailnet ACLs. Tailscale does not protect other reachable interfaces. Do not expose this server to untrusted networks.

## Conversation history

Each phone has one persistent history, kept as text on the server's disk and shared by every connection from that phone. The phone names itself with the `phone=<UUID>` query item; a connection to `/conversation` without one that parses as a UUID is refused with HTTP 400 before the WebSocket upgrade.

- **Layout.** One JSON file per phone in `CONVERSE_HISTORY_DIR`, named `<lowercased UUID>.json` and holding `[{"role":"user","content":"..."},{"role":"assistant","content":"..."}, ...]`. Files are written atomically (a temporary file, then a rename) with mode `0600`. Nothing else is stored: no audio, no system prompt, no timestamps.
- **Turns.** A turn sends the system prompt, the stored history and the new user text to the agent. The user text and the reply are appended together when the phone reports with `user.heard` how many sentences it played. If it heard every sentence of a complete reply, the agent's text is stored as written; otherwise the heard sentences as spoken plus ` [cut off]`, or just `[cut off]` when it heard none. A turn whose connection is lost, timed out or replaced before the report leaves the file unchanged. The file is read again at every turn.
- **Cap.** If the stored history plus the new user text would exceed `CONVERSE_HISTORY_MAX_BYTES`, the agent is not called. If the finished reply would take it past the cap, the reply is still spoken and `agent.done` sent. Either way nothing is stored, the server logs an error with the cap, the stored bytes and the message count, sends `{"type":"history.full"}`, and closes the connection normally. History is never trimmed or summarized: delete it to start over.
- **One connection per phone.** A newer connection from the same phone closes the older one (normal closure); the older connection's unfinished turn stores nothing.
- **Delete.** `swift run ConverseServer delete-history` (or the built binary with the argument `delete-history`) deletes every history file in `CONVERSE_HISTORY_DIR`, prints how many it removed, and exits. It needs only `CONVERSE_HISTORY_DIR`, not the agent settings, and can run while the server is running: the next turn starts with no history.
- **Containers.** A container running the server needs a writable volume mounted at `CONVERSE_HISTORY_DIR`; without one, history is lost with the container, and a read-only path stops startup.

## Linux

The server builds and tests on Linux; see the [automated checks guide](../docs/development.md#automated-checks) for root-relative commands and CI check names. Speech goes through the `SpeechSynthesizer` protocol (`Sources/ConverseServer/SpeechSynthesizer.swift`). Without Kokoro, only macOS has a synthesizer, so on Linux (unless `CONVERSE_KOKORO_URL` is set) each turn sends the first `agent.sentence`, logs `No speech synthesizer is available on this platform`, and closes the connection without audio. The chunked-audio tests read frames with WebSocketKit's client, because Linux's `URLSessionWebSocketTask` truncates large messages.

## Kokoro speech (optional sidecar)

Set `CONVERSE_KOKORO_URL` and the server speaks with [Kokoro](https://github.com/remsky/Kokoro-FastAPI) on every platform, Mac included. Unset, a Mac uses the macOS voice and Linux logs that no synthesizer is available.

| Variable | Meaning |
| --- | --- |
| `CONVERSE_KOKORO_URL` | Sidecar root, for example `http://127.0.0.1:8880`. The server posts to `<url>/v1/audio/speech` with `response_format: pcm`, which is 24 kHz mono signed 16-bit PCM, the same bytes the wire carries. |
| `CONVERSE_KOKORO_VOICE` | Optional. Defaults to `af_heart`. |

Run development services in Rex, not tmux. In a Rex terminal, run the pinned CPU sidecar in the foreground, bound to this machine only. The server has no authentication, and neither does the sidecar, so never publish its port beyond `127.0.0.1`. Disable Docker log persistence and discard sidecar output so third-party diagnostics cannot persist request content:

```sh
docker run --rm --log-driver none --name converse-kokoro \
  -p 127.0.0.1:8880:8880 ghcr.io/remsky/kokoro-fastapi-cpu:v0.10.0 >/dev/null 2>&1
# In a second Rex terminal, retry health until healthy:
curl --fail http://127.0.0.1:8880/health
docker port converse-kokoro # must show only 127.0.0.1:8880
docker image inspect ghcr.io/remsky/kokoro-fastapi-cpu:v0.10.0 \
  --format '{{json .RepoDigests}}' # record the digest for this session
export CONVERSE_KOKORO_URL=http://127.0.0.1:8880
unset CONVERSE_KOKORO_VOICE               # use the default af_heart
# Start Converse in this shell using the Run instructions above.
# In another shell, when finished with Converse:
# docker stop converse-kokoro
```

The same command works on an Apple Silicon Mac. Docker must be running; the first pull and startup can take time. Keep this development sidecar local and verify the published binding with `docker port converse-kokoro`, which must show `127.0.0.1:8880`. Restart Converse after setting the environment variables; exporting them in a different shell does not change an already-running server. An unreachable or failing sidecar logs the reason (a status code or error type, never text or audio) and closes the turn with WebSocket code 1011 (server error); there is no fallback to another voice. Accepted PCM content types are `audio/pcm`, `audio/l16` and `audio/x-pcm`, with optional parameters. MP3, WAV and other content types are rejected. Raw PCM is not inspected for container signatures.

## Pi (reference adapter)

[pi-voice-mode](https://github.com/markdlabrecque/pi-voice-mode) is the reference adapter and the worked example of one: a [Pi Roam](https://github.com/earendil-works/pi) plugin that presents the OpenAI-compatible endpoint and the [Converse extension protocol](../protocol/README.md) (status, news and choices). Install it and set its key and session as the "Converse" part of its README describes, then point Converse at it:

```sh
export CONVERSE_AGENT_BASE_URL=http://127.0.0.1:<pi-roam-port>/x/mark.voice/v1
export CONVERSE_AGENT_MODEL=pi
export CONVERSE_AGENT_API_KEY=<CONVERSE_KEY from the adapter's .env>
```

Then start the server as in [Run](#run); on Linux, use [Kokoro](#kokoro-speech-optional-sidecar) for speech. The [`Pi adapter` CI job](../e2e/pi/README.md) checks every pull request against one pinned pi-voice-mode commit, with a scripted model and a fake Kokoro server: one streamed turn, one status and one announced result.

## Hermes (historical)

**Historical.** This section is kept for the record; Hermes is no longer the reference adapter. Use [Pi](#pi-reference-adapter).

**Deferred and untested with a physical iPhone.** This setup is retained for reference; it is not part of [server and iOS completion](../docs/development.md#current-priority-finish-the-server-and-ios-app). This configuration uses Hermes' existing OpenAI-compatible API; it does not enable the API or change Hermes configuration. Use a Linux development machine already running the main Hermes agent with its API on IPv4 loopback, port `8642` (`localhost` must resolve to that listener).

1. On that machine, use the [Linux notes](#linux) and start the [Kokoro sidecar](#kokoro-speech-optional-sidecar). Set `CONVERSE_KOKORO_URL` in the Rex terminal where you'll start Converse. Kokoro is required for speech on Linux.
2. From the repository root in that Bash terminal, adapt the [Run command](#run) as follows. At the hidden prompt, enter only the existing `API_SERVER_KEY` value from `~/.hermes/.env`. Do not source the file or paste the key into a command, the phone, or any notes. The prompt does not echo the key, and the export is confined to the server's launch subshell and its children.

   ```bash
   (
     set +x
     export CONVERSE_AGENT_BASE_URL=http://localhost:8642/v1
     export CONVERSE_AGENT_MODEL=hermes-agent
     unset CONVERSE_BIND_HOST PORT  # use the default loopback bind and port 8080
     export CONVERSE_TURN_TIMEOUT_SECONDS=600
     export CONVERSE_HISTORY_DIR="${CONVERSE_HISTORY_DIR:-$PWD/server/.history}"
     mkdir -p "$CONVERSE_HISTORY_DIR" || exit 1
     IFS= read -rs -p 'Hermes API_SERVER_KEY: ' CONVERSE_AGENT_API_KEY || exit 1
     printf '\n'
     [[ -n "$CONVERSE_AGENT_API_KEY" ]] || exit 1
     export CONVERSE_AGENT_API_KEY
     cd server || exit 1
     exec swift run ConverseServer serve
   )
   ```

   The suggested `600` seconds gives tool-using turns more time; the default is `120`. The deadline covers the agent reply, synthesis, and socket writes, not just Hermes' work.
3. With the phone and Linux machine on the same trusted tailnet, use [Tailscale Serve](https://tailscale.com/kb/1242/tailscale-serve) in a separate terminal on the Linux machine. With tailnet HTTPS enabled, this example forwards tailnet HTTPS port `8443` to Converse's loopback port `8080`:

   ```sh
   tailscale serve --https=8443 8080
   ```

   In the iPhone app, enter `wss://<machine>.<tailnet>.ts.net:<port>/conversation`. Use the DNS name shown by Serve and replace `<port>` with `8443` (or the HTTPS port you chose), not `8080`. This WSS connection is **untested with Converse**. Serve terminates TLS, but Converse has **no client token authentication**: any tailnet client allowed to reach this port can use the Hermes agent through it. Restrict access to the intended user/device with tailnet access rules. Do not use Funnel or expose the server publicly.

Known limits (Hermes behavior inferred from source, not confirmed by this setup):

- The phone cannot approve guarded actions. They are expected to be refused, but this is unconfirmed. Do not treat approval guards as a sandbox.
- Hanging up or hitting the turn deadline stops speech on the phone, not necessarily the Hermes run. Hermes may finish the turn, including tool calls.
- Hermes derives its session from the system prompt and first user message. Two conversations that open with the same words may share a Hermes session even after reconnecting.
- Memory is shared with the main Hermes agent. A new conversation is not a memory reset. Use only harmless, non-sensitive content.

See the [owner's live checklist](../docs/hermes-basic-check.md) for pending verification and [deferred native Hermes work (#91)](https://github.com/markdlabrecque/converse/issues/91) for features this configuration does not provide.

## Internal exchange

Send a JSON text message containing only `type` and `text`:

```json
{"type":"user.text","text":"hello"}
```

The server trims whitespace and sends the text, with the phone's stored [history](#conversation-history), to the agent. A short system prompt asks for brief, plain spoken replies without markdown. The server asks for `stream: true` and reads the reply as server-sent events, or as one JSON completion if the endpoint answers that way. It splits the text into sentences as it arrives and speaks each one as soon as it is complete: it sends the sentence's text, synthesizes it and sends its PCM as it is produced, and only then reads more of the reply, so speech can start before the agent has finished writing. A sentence ends at a line break, at `.`, `!` or `?` followed by whitespace and then an uppercase letter or a digit, or at the end of the reply; pieces are trimmed, empty ones dropped, and a sentence over 4096 UTF-8 bytes is split at its last space that fits (or, with no space, at the last character that fits). Abbreviations such as "Dr. Smith" also split. Each sentence is then cleaned for speech: a URL is spoken as "link", a Markdown link as its text, a fenced code block as "code omitted" and a table as "table omitted"; inline code loses its backticks, and emphasis, heading, blockquote, list and rule markers are dropped. A reply with text of which nothing is left to speak is spoken as "code omitted". Only speech is cleaned: history stores the reply as the agent wrote it. With Kokoro, it requests `stream: true` and forwards each part of the HTTP body as `agent.audio` frames, so the phone can start playing before synthesis finishes. The next body part is read only after the previous frame has been written (backpressure). The macOS voice still produces the whole reply first, which is then sent in the same frames, and Kokoro failures never fall back to it. Frames:

- `agent.sentence` with zero-based `index` and the sentence `text` as cleaned for speech (at most 4096 UTF-8 bytes), before that sentence's audio.
- `agent.audio` with zero-based `sequence` (counted across the whole reply), `sentence` (the index of the sentence it speaks) and base64 `data`. The decoded bytes are headerless, 24 kHz mono signed 16-bit little-endian PCM.
- `agent.done` with `sentences` equal to the number of sentences and `chunks` equal to the number of audio messages sent.
- `agent.failed` (no other keys) when the agent or speech fails after some of the reply's audio was sent. The server waits for `user.heard`, stores, then closes with 1011.
- `agent.cancelled` (no other keys) answers a `user.heard` that arrives before `agent.done`: the agent request is cancelled and nothing more of the reply is sent.
- `agent.status` with `text` (1 to 80 characters), at any point before the reply ends, when the agent sends a status line. When an app connects, the server asks `GET <base>/converse` once (5 s limit); only an answer of `200` with `{"version":1}` turns statuses on for that connection. Each valid `converse.status` event is then forwarded as it arrives; a malformed or over-long one is dropped and logged by size only. A plain endpoint (a `404`, not logged, or any other answer, logged in one line) behaves as before, and status-named events from it are never forwarded or read as reply text. Status text is never logged. See [the protocol](../protocol/README.md#status).

The phone sends `{"type":"user.heard","sentences":2}` exactly once per turn, when playback finishes or stops early, and before its next `user.text`. A sentence that started playing counts as heard. A count above the sentences sent, `user.text` before the report, or a report with no turn open closes the connection (1008). The wait for the report has no time limit.

The phone adds the query item `phone=<UUID>` (a random per-phone identifier) to the connection URL, next to any other query items; the server refuses connections without it. The server sends `{"type":"history.full"}` (no other keys) when storing the turn would pass the history cap, then closes the connection normally. It is the first and only frame of the response when the user text alone passes the cap, or follows `agent.done` when the reply does, after the reply has been spoken; the phone plays the rest of that reply first. Then the phone speaks "Conversation history is full", does not reconnect, and ends the conversation as failed.

**News.** An app opts in with `{"type":"news.ready"}` (no other keys), accepted in any state; a repeat is ignored. Only then, and only if the endpoint answered discovery, does the server hold `GET <base>/converse/events` open ([protocol](../protocol/README.md#news)), closing it when the connection closes. An app that never sends `news.ready` sees no change. Each valid agent item is relayed as `{"type":"news.item","id":"job-42","headline":"Backup finished","source":"agent","urgent":false}`; the result stays on the server. The server holds at most 20 unheard items per connection and drops them all when it closes; an item past that cap, or with an id it already holds, is neither relayed nor acknowledged, so the adapter sends it again on a later connection. `outside` and malformed items are dropped and logged by size only. When idle the phone may send:

- `{"type":"news.heard","id":"job-42"}`: the server stores the headline as one assistant message in history, then acknowledges it upstream (`POST <base>/converse/events/{id}/ack`; a failed ack is logged, not retried). If history is full it stores nothing, still acknowledges, sends `history.full` and closes normally.
- `{"type":"news.details","id":"job-42"}`: the server speaks the item's headline, then its result (only the headline if the result is empty), as a normal reply, `agent.sentence`, `agent.audio` and `agent.done`, without asking the agent. `user.heard`, barge-in and `agent.cancelled` apply, and the heard text is stored as one assistant message with no user message before it; a result that would pass the cap is spoken, then `history.full` follows.

While history is being stored these frames wait, like `user.text`, and are handled in order; up to 21 may wait (a grouped announcement sends several `news.heard` at once), and one more closes the connection with 1008. In any other state, or for an id the connection does not hold (`news.heard` needs an unheard item), the connection closes with 1008. Logs carry headline and result sizes only.

**Start choices.** `GET /v1/choices` answers `{"choices":[{"id":"c1","label":"…"}],"omitted":N}` with the list the agent adapter offers at `<base>/converse/choices` ([protocol](../protocol/README.md#choices)), checked against the protocol caps; a plain endpoint, a failure or an invalid list gives `{"choices":[],"omitted":0}`. Like `/conversation` it has no authentication. A connection may add the query item `choice=<id>`; the server sends it as top-level `converse_choice` on every chat request of that connection, and only when the endpoint answered discovery. An id that breaks the protocol rule is dropped (logged by its byte length) and the connection still starts.

The iPhone receives while playing on one audio engine per reply. It starts at 9600 PCM bytes, about 200 ms, or flushes a shorter completed reply at EOF. It keeps capture off during buffering, playback and temporary underruns. A turn finishes only after validated `agent.done` AND actual playback of the last scheduled sample. An empty queue before done is not completion. Neither multiple network frames nor first wire audio proves early speaker output.

End conversation before validated done stops playback and disconnects to cancel unfinished server work. After done, End stops queued playback but can keep the connection ready. Backgrounding, disconnect and audio interruption stop capture/playback; stale callbacks cannot restart them. There is no barge-in, automatic reconnect or voice fallback.

Limits are 16384 UTF-8 bytes of trimmed input, 32768 UTF-8 bytes per JSON message, 16384 decoded bytes per audio chunk, and 8 MiB of accumulated PCM per turn. Fragmented incoming messages share the same 32768-byte limit. The deadline covers the whole turn, including the agent request, synthesis and socket writes. It closes the turn after `CONVERSE_TURN_TIMEOUT_SECONDS` (default 120) without a status or reply text from the agent, and in any case after `CONVERSE_TURN_MAX_SECONDS` (default 600). Invalid input, binary messages, overlapping turns, conversion or synthesis errors, oversized audio, and timeouts close the connection. An agent or synthesis failure after some audio was sent sends `{"type":"agent.failed"}` without `agent.done`, then closes the connection (1011) once the heard report is stored; the phone says "The reply was cut short" and ends the conversation as failed. A failure before any audio closes with 1011 and no `agent.failed`. The 8 MiB cap covers the whole reply, across sentences, and is enforced as audio arrives. A close handshake has a one-second deadline, after which TCP is forcibly closed even if the peer does not acknowledge or a write is stalled. No further application or ping messages are processed while closing. Client frames must be masked and must not set reserved bits, since no extensions are negotiated. A disconnect, failed socket write or turn deadline cancels the agent request and synthesis, including the actual upstream agent and Kokoro HTTP requests, and releases the conversation. The deadline stays active through the final done write, then stops while the server waits for `user.heard`. Cancellation and partial failures cannot send successful done or later audio after closure. Reconnecting continues the phone's stored history; interrupted turns are not resumed, and are stored only if the phone reported what it heard.

Audio stays in memory and is never written to disk. Conversation text is written to disk only as each phone's [history](#conversation-history) in `CONVERSE_HISTORY_DIR`, kept until `delete-history` removes it. The agent behind the endpoint may store the conversation text it receives under its own settings (an agent may, for example, keep the sessions it receives in its own database). Converse neither controls nor deletes that copy. Logs carry sizes, counts and status codes, never transcript or reply text; turn log lines include `historyMessages` and `historyBytes`. If the endpoint is unreachable, returns an error, or sends an empty reply before any audio was sent, the server logs the reason and closes the connection with WebSocket code 1011 (server error); after audio it sends `agent.failed` first. It never falls back to an echo. Kokoro voice selection uses `CONVERSE_KOKORO_VOICE`. Agent text and Kokoro audio are both streamed.

## Tests

Use the [automated checks guide](../docs/development.md#automated-checks) for server build/test commands, prerequisites, actual CI names, optional Kokoro smoke and system-voice reproduction links. Run the server build on a Mac to compile the macOS voice adapter, which Linux excludes. The shared Apple app command does not run the server suite. See the [ongoing physical-device smoke checklist](../docs/development.md#ongoing-physical-device-smoke) for audio changes and releases; unrelated server changes do not require the complete phone checklist.

The default XCTest suite injects the agent and synthesis and needs no audio hardware or model. A stubbed endpoint checks the agent request shape, auth header and error handling. It covers validation, wire and fragmented-message limits, persistent history (continuation across connections and restarts, interrupted turns, the cap on user text and on replies, takeover, `delete-history`, settings validation and refusal without a phone identifier), invalid UTF-8, ordering and chunk counts, sequential turns, failure closure, timeout and disconnect cancellation. News tests cover opt-in, relay without the result, the 20-item cap, acknowledgement after storing, several heard reports in a row, a full history, spoken details starting with the headline, the events client against a made-up stub stream (dropping `outside`, malformed and over-long items) and its reconnect wait. Regression tests check conversation deallocation, unacknowledged close handshakes, stalled writes, and masking/reserved-bit violations on complete and fragmented wire frames. Converter tests use generated PCM buffers to check resampling, mono Int16 little-endian output, and the cap during accumulation. Tests bind loopback on an ephemeral port, regardless of the run-time host and port configuration.

The Kokoro smoke test uses a stub agent with the real sidecar. It verifies non-silent PCM over a local WebSocket and reports first source PCM, synthesis EOF, first wire audio and wire done relative to one monotonic request start. Output contains sizes, durations and counts only. It does not prove real agent generation, physical early playback or Tailscale connectivity. Record those separately in the [Slice 4 verification and owner handoff](../docs/development.md#slice-4-streaming-verification). The earlier Kokoro section is historical complete-reply baseline evidence, not streaming acceptance.

The [Slice 4 regression matrix](../docs/slice-4-29-verification.md) maps deterministic HTTP, source and socket gates to completion, boundary, cancellation and cleanup tests. The historical five Mac upstream-close assertion failures were resolved by the [test-peer observation correction and passing hosted gate](../docs/development.md#passing-result-after-peer-observation-correction), without a production cancellation change. The later [opt-in simulator rerun](../docs/slice-4-27-verification.md#acceptance-evidence-review) passed; as of the December 10, 2026 owner-reported UAT, route changes Pass, and real phone-call interruption Pass on main at `f1aa8bd` through the [call checklist](../docs/development.md#call-checklist-107).

The [November 16 physical session](../docs/slice-4-30-device-session.md) records owner-reported early playback, hands-free turns, both End windows, controlled underrun, background/Disconnect and privacy passes. Actual server and sidecar loss stopped playback and allowed explicit recovery, but the app showed only Disconnected without a failure explanation, so both failure subcases remain Fail overall. Real interruption and route/configuration tests are deferred/Pending. Issue #30 is closed at owner request, not fully accepted; epic #25 remains open. Temporary relays/probes were stopped and the ordinary direct-to-Kokoro development server restored. Session-local helpers are not permanent server modes. On December 10, 2026 the owner reported (main at or after `05845eb`, server started with `scripts/start-uat-server.sh`, Ollama on the Mac) that server loss mid-reply now shows the failure message (Pass) and audio-route changes Pass; Kokoro-loss retest remains waived. Real phone-call interruption, first waived, passed later that day on main at `f1aa8bd` through the [call checklist](../docs/development.md#call-checklist-107).
