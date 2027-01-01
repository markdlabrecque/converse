// What the scripted model says, and the values the phone expects.
// MADE UP: written by hand for this check, not output of any real model. Pi Roam's test model
// plays these answers in turn, so the real adapter and agent harness run around them.

/** The text the phone sends. */
export const USER_TEXT = 'Please check the backups.';
/** The tool call the adapter reports as a converse.status line. */
// The sleep keeps the run in the tool long enough for the adapter to see it and say so.
export const TOOL_CALL = { name: 'bash', arguments: { command: 'sleep 2' } };
/** The reply; two sentences by the server's rules. */
export const REPLY = 'First sentence here. Second sentence here.';
/** The message of the report nobody asked for, which makes the next answer news. */
export const REPORT_TEXT = 'The backup job finished.';
export const HEADLINE = 'Backup finished';
export const RESULT = 'All 3 volumes copied.';
/** The answer to the report: a headline line, then the result, as the adapter asks for it. */
export const REPORT_ANSWER = `${HEADLINE}\n\n${RESULT}`;
/** The key the adapter asks Converse for. Made up; the adapter listens on loopback only. */
export const AGENT_KEY = 'e2e-converse-key-0123456789';
