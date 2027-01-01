// Scripted model for Pi Roam's testing server, and the values the phone expects.
// MADE UP: written by hand for this check, not output of any real model.
//
// ASSUMED FORMAT: @earendil-works/pi-roam 1.12.0 could not be installed where this was
// written (no network), so the shape of `script` below follows the plan, not pi-roam's
// documentation. If the testing server expects another shape, change only this file and
// PI_ROAM in start.mjs. See README.md, "Assumptions to check".

/** The text the phone sends. */
export const USER_TEXT = 'Please check the backups.';
/** The tool call the adapter is expected to report as a converse.status line. */
export const TOOL_CALL = { name: 'check_backups', arguments: { volumes: 3 } };
/** The reply, streamed in several deltas; two sentences by the server's rules. */
export const REPLY_DELTAS = ['First sen', 'tence here. ', 'Second sen', 'tence here.'];
export const REPLY = REPLY_DELTAS.join('');
/** The plugin-authored input the test submits; it finishes a job, which becomes news. */
export const PLUGIN_INPUT = {
  plugin: 'pi-voice-mode',
  kind: 'job.finished',
  id: 'e2e-job-1',
  headline: 'Backup finished',
  result: 'All 3 volumes copied.',
};
export const HEADLINE = PLUGIN_INPUT.headline;

/** What the testing server plays, turn by turn. */
export const script = {
  turns: [
    {
      // Turn 1 answers USER_TEXT: one tool call, then the reply in several deltas.
      expectUserText: USER_TEXT,
      steps: [
        { type: 'tool_call', ...TOOL_CALL, result: 'ok' },
        ...REPLY_DELTAS.map((text) => ({ type: 'text_delta', text })),
        { type: 'stop' },
      ],
    },
    {
      // Turn 2 answers the plugin-authored input with the finished job's result.
      expectPluginInput: PLUGIN_INPUT.kind,
      steps: [{ type: 'text_delta', text: PLUGIN_INPUT.result }, { type: 'stop' }],
    },
  ],
};

export default script;
