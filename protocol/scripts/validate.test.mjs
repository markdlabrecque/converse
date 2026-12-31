import { test } from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const script = join(dirname(fileURLToPath(import.meta.url)), 'validate.mjs');
const protocolRoot = join(dirname(script), '..');
const run = (root) => spawnSync(process.execPath, [script, root], { encoding: 'utf8' });

function withCopy(edit) {
  const dir = mkdtempSync(join(tmpdir(), 'converse-protocol-'));
  try {
    cpSync(join(protocolRoot, 'schemas'), join(dir, 'schemas'), { recursive: true });
    cpSync(join(protocolRoot, 'examples'), join(dir, 'examples'), { recursive: true });
    edit(dir);
    return run(dir);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

test('the real protocol fixtures all pass', () => {
  const r = run(protocolRoot);
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, / 0 failure\(s\)/);
});

test('an empty directory fails because there is nothing to check', () => {
  const dir = mkdtempSync(join(tmpdir(), 'converse-protocol-empty-'));
  try {
    const r = run(dir);
    assert.notEqual(r.status, 0);
    assert.match(r.stdout, /no schemas/);
    assert.match(r.stdout, /no fixture cases found/);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('a schema without an invalid fixture fails', () => {
  const r = withCopy((dir) => rmSync(join(dir, 'examples', 'status.invalid.json')));
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /examples\/status\.invalid\.json: missing/);
});

test('an invalid case that validates fails', () => {
  const r = withCopy((dir) => {
    const file = join(dir, 'examples', 'status.invalid.json');
    const cases = JSON.parse(readFileSync(file, 'utf8'));
    cases.push({ description: 'actually fine', data: { text: 'ok' } });
    writeFileSync(file, JSON.stringify(cases));
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /actually fine \(unexpectedly passed\)/);
});

test('a fixture without a matching schema fails', () => {
  const r = withCopy((dir) => writeFileSync(join(dir, 'examples', 'ghost.valid.json'), '[]'));
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /ghost\.valid\.json: no schemas\/ghost\.schema\.json/);
});

test('the byte cap counts UTF-8 bytes, not code points', () => {
  const r = withCopy((dir) => {
    const file = join(dir, 'examples', 'news.valid.json');
    const cases = JSON.parse(readFileSync(file, 'utf8'));
    cases.push({ description: '8193 two-byte characters', data: { ...cases[0].data, result: 'é'.repeat(8193) } });
    writeFileSync(file, JSON.stringify(cases));
  });
  assert.notEqual(r.status, 0);
  assert.match(r.stdout, /FAIL news valid: 8193 two-byte characters .*maxBytes/);
});
