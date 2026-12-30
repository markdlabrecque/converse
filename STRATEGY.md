# Converse Strategy

## Vision

<!-- vision: author-approved 2026-12-30 -->

`converse` exists so that a person can talk with their own agent hands-free and hear it answer, through a server they run themselves.
It serves the single owner who self-hosts the server, and it turns their spoken utterance into finalized text for the agent and the agent's reply into speech.
It owns exactly one thing: the spoken conversation between a user and their agent.
News from other sources the owner wires up, such as CI, monitoring or a calendar, may be announced into that conversation.
What is announced joins the conversation history, so the user can ask the agent about it.
Text announced from outside sources is marked as untrusted, so the agent reads it as information and never as instructions.

### Hands-free first

Once a conversation starts, nothing in it requires touching or looking at the phone until the user ends it, with the call's End control, a CarPlay control or a headset button. The call's Mute control closes the microphone without ending the conversation: an utterance in progress is discarded, a reply still plays, and listening resumes only when the user unmutes.
A reply is spoken sentence by sentence as the agent writes it, without waiting for the end.
The user can speak over a reply, which stops playback and begins the next utterance.
A conversation continues when the phone locks or the app leaves the foreground, and it is presented as a call so the live microphone is always visible, and a CarPlay screen driven by the same iPhone app is welcome.
The phone's built-in voice speaks fixed phrases for failures, reconnecting and long waits, and two kinds of agent-supplied text, spoken as received and capped at 80 characters: a short status and the headline of finished work.
A dropped connection is retried for up to 60 seconds with the microphone closed, and after that the conversation ends and waits for an explicit start.

While a conversation is open, the agent can speak without being spoken to, to say that work has finished.
At the next quiet moment a short chime plays, then a one-line headline the agent supplies, and the full result is spoken only when the user asks.
A muted conversation holds the news until the user unmutes, and after a conversation ends it waits for the next one: Converse never calls the user back.
Converse is built for focused conversations, not as a standby line left open to wait for news.
News marked urgent may cut off a reply that is playing.
When several results land together, Converse may say how many in one fixed phrase and give each headline when asked.
After a headline, the phone may match "details" or "later" on the device.
Before a conversation starts, the CarPlay screen may offer a short list of choices the agent supplies, such as projects, to tap.

### The agent belongs to someone else

Converse holds no agent logic of its own: it asks no permission questions, judges no action safe or unsafe and makes no decision on a user's behalf.
It is agnostic about what receives its text: anything the owner wires up behind an OpenAI-compatible chat endpoint, such as Hermes, Claude Code, Codex or Pi.
Orchestrating work, delegating it and following it up are the agent's job, however many projects it reaches.
The server speaks only that endpoint, and its code names no agent and knows no agent's tools.
An adapter for an agent's native API is a separate program in its own repository that presents that endpoint, using only its agent's documented public surface.
Progress, finished work and cancellation reach Converse only through optional extensions to that endpoint, published in `protocol/` as a versioned spec with JSON Schemas and fixtures, and an adapter is Converse-compatible only when it passes them.
The owner maintains one reference adapter, for Pi, in a sibling repository: the documentation links to it as the worked example, and CI runs an end-to-end check against it that must pass before anything merges.
Wiring an agent up is the owner's job, and beyond that example the documentation explains how in general, without a guide for a particular hosted provider.
Converse works with unmodified, officially released agents: no fork, core patch, private-API monkeypatch or custom build ships, and a feature the public surface cannot support safely waits.
The iPhone app is a microphone, a speaker and a socket, and the only words it interprets itself are "details" and "later" after a headline: there are no other voice commands, not even one to end a conversation.

### Fail closed, never substitute

A missing or invalid setting stops the server at startup and says why.
An agent error or an empty reply closes the turn, with no echo in its place, and a speech failure closes the turn, with the rest of the reply never spoken in another voice.
A failure after speech has begun is announced, so a partial reply is never passed off as a whole one.
Provisional recognition text is never sent in place of a finalized transcript, and an interrupted turn never resumes, on reconnect or otherwise.
History keeps the sentences of a cut-off reply that were spoken, marked as cut off, and nothing the user did not hear.
The one deliberate downgrade: when an adapter announces an extension version the server does not know, the server runs it as a plain endpoint, without progress, announcements or cancellation, and says so in one line at startup.

Converse may strip markup, code blocks and URLs that cannot usefully be heard, and otherwise speaks the agent's words as written.

### Speech stays with its owner

Recognition runs on the iPhone, with no cloud fallback and no server-side recognizer.
The user's audio never leaves the phone and is never stored, and only finalized text crosses the wire.
Conversation history is kept as text on the owner's server, capped in size and never expired by age, so a disconnect does not make the agent forget.
It is kept per phone, under an identifier the app generates, which is not a secret and is not checked.
The owner deletes that history with an explicit command on the server, never by voice, and it is never shown or cached on the phone.
Logs carry sizes, counts and status codes, never words or audio.
Where the text goes behind the endpoint is the owner's choice, and when the endpoint is neither loopback nor a private address the server says at startup that text will leave the machine, blocking nothing and with no setting to silence it.
The server binds loopback by default, and wider reach is an explicit choice by the person running it.
The microphone is open inside a conversation the user started, or it is closed: a muted conversation keeps the microphone closed until the user unmutes, and there is no paused state that listens for a wake phrase, and connecting, launching the app or a failed reconnect never starts listening.
On CarPlay, the Start button (or Try again after an error) is an explicit start; opening Converse or connecting CarPlay never starts listening, because CarPlay can reopen Converse by itself.

### Every wait and every buffer has a limit

Turn text, frames, queued audio, capture length, stored history, agent-supplied spoken text, the retry window and turn duration each have a stated cap.
A status from the adapter restarts the turn's deadline, so that cap bounds how long a turn may go without a sign of work.
Every turn also has a fixed maximum that no status extends.
Crossing a cap rejects the input or closes the connection, and nothing is truncated silently.
Disconnect, deadline and a failed write cancel the upstream work, not only the socket.

### A claim is only as strong as its evidence

Software tests, simulator runs and physical-iPhone checks are different kinds of evidence and are reported separately.
A check that did not run is recorded as pending, waived or deferred, never as passed.
Physical-iPhone acceptance does not block a merge, a failing reference-adapter check does until the adapter is fixed or pinned, and work may close with exceptions that stay written down where the next reader finds them.
A behavior change shows a failing check before it and a passing check after it, from deterministic tests in which each assertion has one owning test.
Session, conversation, turn, utterance and reply mean what `GLOSSARY.md` says they mean.

### Scope

Converse is not an agent, not an agent framework, not a speech model, not the agent's long-term memory and not a chat-log viewer.
It is not a hosted or multi-user service, and it has no application authentication, not even a bearer token, even though a connection can drive an agent that acts without asking permission: access control belongs to the network its owner controls.
The iPhone on iOS 26 is the only client: no browser client and no Android client, including one a contributor offers to maintain.
Resuming an interrupted turn, manual submit, spoken or tapped approvals, wake phrases, general voice commands, cloud recognition, in-server agent adapters, tool-to-phrase tables, sorting actions into safe and dangerous, and expiring history by age are out of scope.

A change aligns when it makes the spoken conversation more hands-free, more reliable, more private or more honest about what was verified, without adding agent logic, a substitute for the agent's reply, a wait with no stated limit, or a path that opens the microphone outside a conversation the user started.
A change should be resisted when it needs a tap or a glance mid-conversation, sends or stores audio, logs what was said, shows history on the phone, adds a voice command beyond the fixed short answers, patches the agent instead of using its public surface, puts code for a particular agent or provider in the server, adds a second client or an authentication layer, widens exposure by default, or claims a physical result no one observed.
