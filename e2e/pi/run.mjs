// Entry point: start everything, play the phone, tear down. Exits 0 on pass, 1 on failure
// with the failing step on stderr.
import { phone } from './phone.mjs';
import { start } from './start.mjs';

let env;
try {
  env = await start();
  await phone(env);
  process.stderr.write('PASS pi adapter end-to-end\n');
  process.exitCode = 0;
} catch (e) {
  process.stderr.write(`FAIL step ${e.step ?? 'unknown'}: ${e.message}\n`);
  process.exitCode = 1;
} finally {
  await env?.stop();
}
process.exit(process.exitCode);
