# Converse

Converse is a hands-free spoken interface to an agent. This glossary defines the language shared by the iPhone app and the server; [the domain model](docs/domain-model.md) describes their relationships and current behavior.

## Language

### Participants

**User**:
The person speaking to the agent and hearing its replies.
_Avoid_: Client when referring to the person

**Agent**:
The participant that answers the user's utterances using the session's conversation history. It is distinct from the voice that speaks its replies.
_Avoid_: Voice, speech model

**Voice**:
The speaking identity used to render the agent's replies as speech. Changing a voice does not make it a different agent.
_Avoid_: Agent, speech recognizer

### Interaction

**Session**:
The shared interaction context in which the agent can refer to earlier contributions. A session can contain multiple conversations.
_Avoid_: Conversation when referring to the entire shared-context lifetime

**Conversation**:
A continuous period of hands-free interaction within a session. Ending a conversation does not necessarily end its session.
_Avoid_: Session, connection

**Turn**:
One exchange consisting of a user utterance and the agent's reply, including hearing the spoken reply. A turn can be interrupted rather than completed.
_Avoid_: User turn, agent turn, request when referring to the whole exchange

**Utterance**:
The user's spoken contribution to a turn. Silence alone is not an utterance.
_Avoid_: Turn when referring only to the user's contribution

**Reply**:
The agent's answer to a submitted utterance. Its text and spoken rendering are two forms of the same reply, not separate turns.
_Avoid_: Response when referring to the domain answer rather than a transport response

**Announcement**:
News spoken during a conversation without a preceding utterance, such as finished work. It is not a turn and not a reply to one.
_Avoid_: Notification, push when referring to what is spoken in the conversation

**Headline**:
The one short line that opens an announcement. The announcement's full result is spoken only when the user asks. The server sends it to the phone in `news.item`; once the phone reports it with `news.heard`, history keeps it as one assistant message.
_Avoid_: Status when referring to finished work

**Pending news**:
Finished-work news relayed to an opted-in connection whose headline the phone has not yet reported heard. A connection holds at most 20 and drops them when it closes.
_Avoid_: Queue, inbox

**Urgent news**:
An announcement marked `urgent`. It does not wait for a quiet moment: it cuts off an ordinary reply that is playing and plays while a reply is awaited, but never over words the user is saying, over another announcement or details, or while muted. It is never grouped.
_Avoid_: Alert, interruption

**Grouped announcement**:
Two or more ordinary announcements waiting at the same quiet moment, spoken together as a chime and "N things finished". Each headline is reported heard and joins history; "details" then speaks each item's details in arrival order.
_Avoid_: Summary, digest

**Details**:
An announcement's headline followed by its full result, spoken as a reply without asking the agent when the user asks for it (`news.details`).
_Avoid_: Result when referring to what is spoken, expansion

**Status**:
A short line saying what the agent is doing while a turn is still waiting.
_Avoid_: Headline, progress report

### Text and context

**Heard report**:
The phone's one message per turn (`user.heard`) saying how many of the reply's sentences it played.
_Avoid_: Acknowledgement, playback receipt

**Cut off**:
A reply the user heard only in part. History keeps the heard sentences and marks them `[cut off]`.
_Avoid_: Truncated, cancelled reply

**Transcript**:
The text recognized from a user utterance, whether provisional or finalized. It is not a record of both sides of a conversation.
_Avoid_: Conversation history, recording

**Finalized transcript**:
The recognizer's committed text for an utterance, as distinct from provisional recognition results. Finalized does not imply that every word was recognized correctly.
_Avoid_: Partial transcript, live transcript when referring to the submitted text

**Conversation history**:
The retained user and agent messages, and what was announced, that provide context for later replies. It belongs to the phone and outlives sessions.
_Avoid_: Transcript, audio history, conversation recording
