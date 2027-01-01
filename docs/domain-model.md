# Converse domain model

Converse lets a user speak to an agent and hear its replies without submitting each utterance manually. The iPhone handles listening and playback; the server obtains agent replies and synthesizes their speech.

Use [GLOSSARY.md](../GLOSSARY.md) for definitions. This document describes relationships, lifecycle rules and their mapping to the current code. It is not a test-results record or a claim that physical playback acceptance has passed.

## One domain, two cooperating applications

The iPhone and server use the same interaction language. They are not separate domain contexts just because they run on different devices.

```text
Phone
  Conversation history, persistent, shared by all of the phone's sessions
  Session, at most one connected at a time
    Conversation, zero or more over the session's lifetime
      Turn, repeated sequentially
        User utterance
          Transcript, provisional during recognition, finalized before submission
        Agent reply
          Reply text
          Spoken rendering using a voice
```

This is a conceptual relationship diagram, not a storage schema. A session may end before any conversation starts. A conversation may end without submitting an utterance, and a submitted turn may be interrupted before its reply is heard. Conversations and turns are not persisted records in the current implementation; only the history's message text is stored.

## Boundaries agreed for this model

- **Session** names the shared interaction context. **Conversation** names a single period of hands-free interaction inside it. Ending a conversation does not inherently mean forgetting its history.
- **Turn** names the whole user/agent exchange, including playback. **Utterance** names only the user's spoken contribution. Do not call an utterance and its reply two separate turns.
- **Reply** names the agent's answer, not a transport response. Its text and audio are representations of the same answer.
- **Conversation history** names context available to the agent, not a recording of what the user heard. A finalized transcript is the user's recognized text, not both sides of the interaction.

These naming choices were confirmed with the owner. They clarify the model without changing current behavior or renaming code in this documentation pass.

## Session and conversation are different lifetimes

In the current implementation, a successful connection establishes a session. It does not start microphone capture. Starting a conversation activates the sequential listen/reply loop in that session.

Ending a conversation can leave the session available for another conversation. Earlier context is then still available to the agent. Disconnecting ends both the conversation and the session; connecting again establishes a new session that continues the phone's stored history.

There is an important implementation constraint. The phone cancels an unfinished reply only by reporting what it heard, which it does on barge-in and route changes. If the user ends a conversation before reply delivery is complete, the app disconnects instead, with no report. In that case End conversation ends the session too. Once delivery is complete, stopping the remaining playback reports what was heard and preserves the session.

```text
Connect successfully
  Session exists, no conversation active, microphone off

Start conversation
  Call requested; if iOS refuses it, nothing starts and the session is unchanged
  Conversation active once iOS has started the call
    listen for an utterance
    finalize its transcript
    submit accepted text
    receive and play the agent's reply
    complete the turn
    listen again

End conversation
  if reply delivery is unfinished: end session as well
  otherwise: stop listening/playback, retain session

Disconnect
  end conversation and call; the phone's history stays on the server

Call ended by iOS (End control, headset, another call)
  in the foreground: as End conversation
  in the background: as Disconnect
```

The server does not receive Start conversation or End conversation events. It cannot identify or count the separate conversations within a session. The app tracks whether a conversation is active; the server retains history for the phone, across its connections and server restarts.

## A conversation is carried by a call

On the iPhone, each conversation runs inside one system call (CallKit), from Start conversation until the conversation ends. The call is how iOS lets the conversation continue in the background and on the lock screen, and it gives the user system controls without opening Converse. Backgrounding the app no longer ends a conversation; it only closes a session that has no call.

- Starting a conversation requests the call first. Capture begins only after iOS has started it and activated its audio. A refused or late call starts no conversation and leaves the session as it was.
- Every way a conversation ends also ends its call, exactly once. Failures of the connection, capture or playback end it as failed.
- The call can also end the conversation: the user's End control, a headset button, or another call replacing it. If Converse is in the background then, the session ends too.
- Mute is a call state, not an end. Muting discards an utterance in progress so nothing is submitted, and keeps listening off until unmuted. A reply already under way still plays; the turn it belongs to is not affected.
- The call owns the device audio session for its whole lifetime, so listening and playback do not hand the session back between turns.

The server is unaware of the call, just as it is unaware of conversations.

## From utterance to turn

While listening, recognition produces provisional text and committed segments. Converse ends audio input and waits for the finalized transcript before submitting a contribution. Provisional text is not a substitute if finalization fails.

A silent capture attempt or an empty finalized transcript produces no submitted turn. An oversized utterance is rejected locally rather than sent as a partial contribution. Capture timing, size limits and error messages are specified in [the iPhone guide](../ios/Converse/README.md), not in the glossary.

After a valid utterance is submitted, Converse keeps the microphone off while waiting for the reply. Once the reply starts playing, listening starts again with echo cancellation. The first recognized words stop playback and become the next utterance (barge-in). The phone reports how many sentences it played, which cancels a reply still being generated; anything of it already on its way is received and discarded, and the new utterance is sent only after the server answers with `agent.cancelled` (or `agent.done`, if the reply had already finished). If the reply finishes playing with no barge-in, the listening already running becomes the next turn. Speaking while Waiting does nothing, except over a status line: an agent with the Converse extension may send short `converse.status` lines, which the phone speaks while it waits (the newest replaces one not yet spoken; none while muted or once reply audio has arrived), and speaking over one interrupts the turn like a barge-in with nothing heard. A status or reply text restarts the server's silent wait; the turn maximum still ends it.

A turn can finish successfully, fail or be stopped. Stopping playback is not successful completion of that turn, even if the entire reply has already arrived.

## A reply has several completion boundaries

The agent's reply text is streamed. The server splits it into sentences as it arrives (at line breaks, and at `.`, `!` or `?` followed by whitespace and an uppercase letter or digit) and speaks each sentence as soon as it is complete: the sentence is sent as `agent.sentence`, then synthesized and its audio sent, before more of the reply is read. Speech can start once the first sentence has arrived and been synthesized, while the agent is still writing the rest. An endpoint that answers with a whole JSON completion is spoken the same way. Kokoro can produce reply audio incrementally, and the iPhone can receive audio while playing earlier audio. The macOS speech adapter still buffers its synthesis internally.

Keep these boundaries distinct:

| Boundary | What has finished | What it does not establish |
| --- | --- | --- |
| Reply text generated | The agent has supplied the whole answer's text; earlier sentences may already be spoken | Audio generation, delivery or playback of the last sentences |
| Synthesis EOF | The server has consumed the audio source successfully | That the phone received or played every sample |
| Reply delivery complete | The phone validated `agent.done {sentences, chunks}` against the received sentences, audio sequence and count | That queued audio has played |
| Playback drained | All scheduled audio has received the player's played-back completion callbacks | Successful delivery if EOF is still unvalidated; independent proof of audible speaker output |
| Successful turn completion | Delivery is validated and playback is drained for the same current reply | Physical-device acceptance or proof that speech was intelligible |

Listening resumes only after successful turn completion, and only while the conversation is still active. Empty playback buffers before delivery completes mean an underrun, not the end of a turn. Later audio belongs to the same reply; it is not a new turn. If the agent or speech synthesis fails after some of the reply's audio was sent, the server sends `agent.failed`, stores what the phone reports it heard, and closes the connection; the phone stops playback, sends its heard report, says "The reply was cut short", does not reconnect, and ends the conversation as failed.

Playback-start notification means the player node started. It is not a claim that the first sound physically reached the user's ears. Multiple network frames are likewise not proof of early audible playback.

## Conversation history is context, not a hearing record

The server asks the agent for a reply using the phone's stored history plus the user's accepted text. It stores the turn when the phone sends its heard report, `user.heard {sentences}`: the agent's whole text if every sentence of a complete reply was heard, otherwise the heard sentences as spoken, marked `[cut off]`. A sentence that started playing counts as heard. A report that arrives while the reply is still being generated cancels the agent request. A connection lost or replaced before the report stores nothing.

The count is the phone's account of playback, not proof that the user listened. The iPhone app sends it once per turn: when playback finishes, or when it stops early on barge-in, a route change, `agent.failed`, or End conversation after `agent.done`. It always precedes the next utterance. A dropped connection, full history, playback failure or audio interruption sends none.

History belongs to the phone, not to a connection. The server keeps it as message text on its own disk, one file per phone identifier, across disconnects and restarts. It is never trimmed or summarized: once storing a turn would pass the configured cap, the server stores nothing and the phone hears that the history is full. If only the reply passes the cap, it is still spoken first. Only the server's `delete-history` command removes it. A newer connection from the same phone replaces the older one. Audio is never stored.

Announcements enter history too, but not as turns. When the phone reports a headline heard (`news.heard`), the server stores it as a single assistant message with no user message before it, and only then acknowledges it to the agent adapter, so news the adapter considers handled is always in history unless history was full. Details asked for with `news.details` start with the headline and are spoken like a reply and stored the same way from the phone's heard report, again as a single assistant message. News is collected only while an app connection that opted in with `news.ready` is open; pending news is dropped when that connection closes, and the adapter sends unacknowledged items again later.

The agent, recognizer and voice have different roles. The recognizer supplies the user's text; the agent generates an answer using available context; the voice renders that answer as speech. A speech-synthesis failure is not permission to change voices automatically. Current configuration details belong in [the server guide](../server/README.md).

## Scenarios that test the boundaries

These are model expectations and code-derived behavior, not a new record of executed acceptance tests.

| Scenario | Interpretation |
| --- | --- |
| The user ends the call from the lock screen Live Activity while listening | The conversation ends; Converse was in the background, so the session ends too |
| The user ends the call with the headset button while the phone is locked and listening | The conversation ends; Converse was in the background, so the session ends too |
| The user mutes while speaking, then unmutes | The utterance in progress is discarded and nothing is submitted; listening resumes in the same conversation after unmuting |
| The user switches apps during a conversation | The conversation and its call continue; turns keep running in the background |
| The user connects and waits without starting | A session exists, but there is no active conversation and no microphone capture |
| The user completes three exchanges without touching the phone | One conversation contains three turns in the same session; listening resumes after each complete reply |
| The user stops while listening, then starts again | The first conversation ends and another begins in the same session; available history is retained |
| The user stops after validated delivery but before playback drains | The conversation ends and the turn is stopped, not successfully completed; the phone reports the sentences it played, history keeps those, and the session remains |
| The user stops during playback while the reply is still arriving | The conversation and session end: End conversation disconnects instead of reporting what was heard |
| The audio queue runs dry before delivery completes | The turn is still in progress; no new turn starts and later audio continues the same reply |
| The user speaks over a reply that has finished arriving | Playback stops; the speech is the next utterance and is sent when finalized |
| The user speaks over a reply that is still arriving | Playback stops; the rest of the reply is discarded; the phone reports the sentences it played, which cancels the reply; the utterance is held until `agent.cancelled` (or `agent.done`) arrives, then sent; the session stays connected |
| Permission or recognition preparation fails before submission | The conversation stops without a submitted turn; an otherwise open session can remain ready |
| A final transcript contains a recognition mistake | It is still finalized text; finalization is not a guarantee of linguistic accuracy |
| The server or audio source fails after some speech was delivered | The turn fails; partial speech is not successful completion and no automatic voice fallback is allowed |
| A callback from a stopped reply arrives after another reply starts | It belongs to the old interaction and must not complete the new turn or restart listening |
| The user disconnects and manually connects again | A new session begins and continues the phone's stored history; turns without a heard report were not stored, and none are resumed |
| Storing a turn would pass the history cap | Nothing is stored. If the user text alone passes it, the agent is not asked; if the reply passes it, the reply is still spoken and `history.full` follows `agent.done`. The server then closes, and after any reply has played the conversation ends as failed until the history is deleted on the server |
| The same phone connects again while an older connection is open | The newer connection replaces the older one, whose turn stores nothing unless its heard report had already arrived |
| The phone reports a headline heard | History gains one assistant message with the headline, then the server acknowledges the item upstream; no turn is counted |
| The phone reports a headline heard while history is full | Nothing is stored, the item is still acknowledged, and the phone hears `history.full` as for a turn |
| The user asks for an announcement's details and stops halfway | The agent is not asked; history keeps the heard sentences, marked `[cut off]`, as one assistant message |
| Urgent news arrives while a reply plays | The reply is cut off as if the user spoke over it (heard sentences reported, the rest discarded); the urgent headline plays, and its `news.heard` follows the cut-off reply's report |
| The user asks for details after a grouped announcement | Each item's details are spoken in arrival order, each starting with its headline and stored as its own assistant message; speaking over one stops the rest |
| The connection closes with news the phone has not reported heard | That pending news is dropped without acknowledgement, so the adapter sends it again on a later connection |

## Mapping the language to the code

Existing names do not all match this model. Use this table when reading the code; do not infer a domain boundary from a class name alone.

| Domain concept or boundary | Current implementation | Naming caveat |
| --- | --- | --- |
| Session | Server [`Conversation`](../server/Sources/ConverseServer/Conversation.swift), one instance per connection | Despite its name, this class covers the session, not one Start-to-End conversation |
| Conversation history | Server [`HistoryStore`](../server/Sources/ConverseServer/HistoryStore.swift), one file per phone identifier | It also records which connection currently owns each phone |
| Active conversation | iPhone [`SessionController`](../ios/Converse/Core/SessionController.swift), `isConversationActive`, `startConversation`, `endConversation` | The controller manages both session and conversation lifetimes |
| User utterance and transcript | [`SpeechCapture`](../ios/Converse/Core/SessionController.swift), [`AppleSpeechCapture`](../ios/Converse/App/AppleSpeechCapture.swift) | Capture comments sometimes call the user's contribution a turn; prefer utterance in new documentation |
| Agent and reply text | Server [`Agent`](../server/Sources/ConverseServer/Agent.swift), `reply(to:)`, `ChatMessage` | Agent is the answering participant, not the synthesizer or voice |
| Reply delivery validation | [`ResponseAccumulator`](../ios/Converse/Core/ResponseAccumulator.swift) | Response is a protocol/implementation name; it does not define another domain entity |
| Current reply and completion | `SessionController.Reply`, `networkFinished`, `playerDrained` | These flags describe separate completion conditions, not different replies |
| Reply speech | Server [`SpeechSynthesizer`](../server/Sources/ConverseServer/SpeechSynthesizer.swift), [`KokoroSpeechSynthesizer`](../server/Sources/ConverseServer/KokoroSpeechSynthesizer.swift), [`MacSpeechSynthesizer`](../server/Sources/ConverseServer/MacSpeechSynthesizer.swift) | Synthesizer is a technical role; voice names the speaking identity |
| Reply playback | iPhone [`PCMPlayer`](../ios/Converse/App/PCMPlayer.swift), [`PCMPlaybackQueue`](../ios/Converse/Core/PCMPlaybackQueue.swift), [`PCMPlaybackLifetime`](../ios/Converse/Core/PCMPlaybackQueue.swift) | Scheduling and draining audio are not independent proof of audible output |
| Call carrying a conversation | [`ConversationCall`](../ios/Converse/Core/SessionController.swift), [`CallKitCall`](../ios/Converse/App/CallKitCall.swift), `SessionController.isCallActive`, `isMuted` | The call is a system integration, not a domain entity; it has the same lifetime as the conversation |
| Announcement, headline and pending news | Server [`NewsItem`](../server/Sources/ConverseServer/News.swift) and per-connection [`NewsBook`](../server/Sources/ConverseServer/News.swift) | `NewsItem.result` is what details speak; the phone receives only the headline |
| News from the agent | Server `Agent.news(onItem:)` and `acknowledge(news:)`, the events client in [`OpenAIChatAgent`](../server/Sources/ConverseServer/Agent.swift) | Events is the adapter's transport name; only agent news is kept for now |
| Visible Listening state | `SessionController.State.recording` | Recording here means live capture for recognition, not a persisted audio recording |

## Model versus verification

Definitions and lifecycle expectations are not proof that every adapter obeys them. In particular, the Mac verification in [PR #36](https://github.com/markdlabrecque/converse/pull/36) records failed upstream-cancellation assertions and failed opt-in simulator audio initialization. Physical early playback and the remaining device checks are not established by this domain model.

Use [development and verification records](development.md) and the individual Slice 4 verification documents for executed results. Do not turn a desired invariant in this document into a Pass entry without running the appropriate check.
