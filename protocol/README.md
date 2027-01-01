# Converse extension protocol, version 1

This protocol lets an agent adapter send status lines, news about finished work and a list of choices to the Converse server. It sits on top of the OpenAI-compatible chat completions endpoint the server already uses. An adapter that does not implement it stays a plain endpoint.

This is version `1`. Permission approvals are out of scope ([#71](https://github.com/markdlabrecque/converse/issues/71) is superseded).

## Conventions

- **Base URL.** Every path below is relative to the configured base URL, which ends in `/v1` (for example `https://agent.example/v1`). `<base>/converse` means `https://agent.example/v1/converse`.
- **Auth.** Every call carries the chat endpoint's key as `Authorization: Bearer <key>`.
- **Characters** means Unicode code points: `🙂` is one character, not two UTF-16 units.
- **Ids** are 1 to 64 printable ASCII characters without space, `!` to `~` (regex `^[!-~]{1,64}$`). They are percent-encoded when used in a path.
- **JSON.** Bodies and SSE `data` are UTF-8 JSON objects. Receivers ignore properties they do not know, so later versions can add fields.
- **Failure rule.** A malformed or over-cap status, news item or choice list is dropped and logged by its size only, never its content. The stream and the turn continue. Nothing is truncated.

## Discovery

`GET <base>/converse` returns `200` with `{"version":1}`. The server asks this every time an app connects, with a 5 s limit.

Any other outcome means the endpoint is a plain one for that connection. A `404` is silent. Every other outcome is logged in one line: another status code, a timeout, a network error, malformed JSON or an unknown version such as `{"version":2}`. Schema: [`discovery.schema.json`](schemas/discovery.schema.json).

## Status

During a `stream: true` chat completion, the adapter may interleave SSE events named `converse.status` with the normal OpenAI chunks:

```
event: converse.status
data: {"text":"Reading the repository"}
```

`text` is 1 to 80 characters. The latest status replaces the previous one. Status events are never sent for non-streaming completions. Schema: [`status.schema.json`](schemas/status.schema.json).

## News

`GET <base>/converse/events` is a long-lived SSE stream (`Content-Type: text/event-stream`). The adapter sends a comment line (`:` followed by anything) every 15 s as keepalive, and events oldest first:

```
event: converse.news
data: {"id":"job-42","headline":"Backup finished","result":"All 3 volumes copied.","source":"agent","urgent":false}
```

| Field | Type | Rule |
|---|---|---|
| `id` | string | Id rules above; unique per item |
| `headline` | string | 1 to 80 characters |
| `result` | string | At most 16384 UTF-8 bytes; may be empty |
| `source` | `"agent"` or `"outside"` | `agent`: work the agent did; `outside`: something that came from outside |
| `urgent` | boolean | Whether the news should interrupt |

All five fields are required. Schema: [`news.schema.json`](schemas/news.schema.json). Standard JSON Schema cannot express a byte cap, so the schema uses a custom `maxBytes` keyword. A stock validator skips it, so adapters must check the byte length themselves.

When the stream ends or fails, the server reconnects after 5 s, doubling the wait on each failure up to 60 s, and goes back to 5 s after a successful connection.

The Converse server holds this stream only while an app connection that sent `news.ready` is open, and for now drops `outside` items as it drops malformed ones.

### Acknowledgement

`POST <base>/converse/events/{id}/ack` with an empty body answers `204`, also for unknown or already acknowledged ids. News that was not acknowledged is sent again on the next connection. With several listeners connected, every listener receives each item and the first ack wins: later acks still get `204`.

## Choices

`GET <base>/converse/choices` returns the choices the agent currently offers:

```json
{"choices":[{"id":"c1","label":"Deploy now"},{"id":"c2","label":"Wait until tonight"}],"omitted":0}
```

There are at most 12 choices. `label` is 1 to 40 characters. `omitted` is an integer of 0 or more counting the choices that did not fit. Both fields are required, and an empty list is valid. Schema: [`choices.schema.json`](schemas/choices.schema.json).

To pick one, the server sends the chosen id in the next chat request body as a top-level string `converse_choice`, next to the standard OpenAI fields:

```json
{"model":"agent","stream":true,"messages":[{"role":"user","content":"The first one"}],"converse_choice":"c1"}
```

Schema: [`chat-request.schema.json`](schemas/chat-request.schema.json) (checks only `converse_choice`).

## Cancellation

The server cancels a turn by closing the chat request. There is no separate cancel call.

## Caps

| Item | Cap |
|---|---|
| Discovery timeout | 5 s per app connection |
| Status `text` | 1–80 characters |
| News `headline` | 1–80 characters |
| News `result` | ≤ 16384 UTF-8 bytes |
| Ids | 1–64 characters `!`–`~` |
| Choices | ≤ 12 |
| Choice `label` | 1–40 characters |
| Keepalive | every 15 s |
| News reconnect | 5 s, doubling to 60 s |

## Example transcript

The following example is illustrative and was written by hand; it is not a recording of a real adapter. It shows a streamed chat completion with status lines:

```
data: {"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"role":"assistant"}}]}

event: converse.status
data: {"text":"Running the tests"}

data: {"id":"chatcmpl-1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"All tests pass."}}]}

data: [DONE]
```

## Schemas and fixtures

- `schemas/<name>.schema.json`: JSON Schema draft 2020-12, one per message.
- `examples/<name>.valid.json` and `examples/<name>.invalid.json`: non-empty arrays of `{"description", "data"}` cases. Every valid case must pass and every invalid case must fail.
- `scripts/validate.mjs` checks every fixture with ajv and fails when there are no schemas, no cases, a missing fixture file or a fixture without a schema. `scripts/validate.test.mjs` tests the validator itself.

Run locally from the repository root: `npm ci --prefix protocol && npm run check:protocol`. CI runs the same checks in [`.github/workflows/protocol.yml`](../.github/workflows/protocol.yml) on every pull request.
