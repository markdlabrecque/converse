#!/usr/bin/env node
// Validates every protocol fixture against its schema.
// Usage: node scripts/validate.mjs [protocol-root]   (default: this script's parent directory)
import { readdirSync, readFileSync, existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const root = resolve(process.argv[2] ?? join(dirname(fileURLToPath(import.meta.url)), '..'));
const require = createRequire(import.meta.url);
let Ajv2020;
try {
  Ajv2020 = require('ajv/dist/2020.js').default;
} catch {
  console.error('ajv is not installed. Run: npm ci --prefix protocol');
  process.exit(2);
}

const ajv = new Ajv2020({ allErrors: true, strict: true });
ajv.addKeyword({
  keyword: 'maxBytes',
  type: 'string',
  schemaType: 'number',
  validate: (max, data) => Buffer.byteLength(data, 'utf8') <= max,
});

let failures = 0;
let cases = 0;
const fail = (msg) => { failures++; console.log(`FAIL ${msg}`); };
const readJSON = (path) => {
  try { return JSON.parse(readFileSync(path, 'utf8')); } catch (e) { fail(`${path}: ${e.message}`); return undefined; }
};
const list = (dir, suffix) => (existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(suffix)).sort() : []);

const schemaDir = join(root, 'schemas');
const exampleDir = join(root, 'examples');
const names = list(schemaDir, '.schema.json').map((f) => f.slice(0, -'.schema.json'.length));
if (names.length === 0) fail(`no schemas in ${schemaDir}`);

for (const f of list(exampleDir, '.json')) {
  const m = f.match(/^(.+)\.(valid|invalid)\.json$/);
  if (!m) fail(`examples/${f}: name must be <schema>.valid.json or <schema>.invalid.json`);
  else if (!names.includes(m[1])) fail(`examples/${f}: no schemas/${m[1]}.schema.json`);
}

for (const name of names) {
  const schema = readJSON(join(schemaDir, `${name}.schema.json`));
  if (schema === undefined) continue;
  let validate;
  try { validate = ajv.compile(schema); } catch (e) { fail(`schemas/${name}.schema.json: ${e.message}`); continue; }
  for (const kind of ['valid', 'invalid']) {
    const file = `examples/${name}.${kind}.json`;
    if (!existsSync(join(root, file))) { fail(`${file}: missing`); continue; }
    const list = readJSON(join(root, file));
    if (list === undefined) continue;
    if (!Array.isArray(list) || list.length === 0) { fail(`${file}: must be a non-empty array of cases`); continue; }
    list.forEach((c, i) => {
      if (typeof c?.description !== 'string' || !('data' in c)) { fail(`${file}[${i}]: needs "description" and "data"`); return; }
      cases++;
      const ok = validate(c.data);
      if (ok === (kind === 'valid')) console.log(`ok   ${name} ${kind}: ${c.description}`);
      else fail(`${name} ${kind}: ${c.description}${ok ? ' (unexpectedly passed)' : ` ${ajv.errorsText(validate.errors)}`}`);
    });
  }
}

if (cases === 0) fail('no fixture cases found');
console.log(`${cases} case(s), ${names.length} schema(s), ${failures} failure(s)`);
process.exit(failures === 0 ? 0 : 1);
