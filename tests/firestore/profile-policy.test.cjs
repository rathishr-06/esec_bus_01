const { test } = require('node:test');
const assert = require('node:assert/strict');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');

test('canonical profile rule omits the known blanket driver-role exception', () => {
  const rules = readFileSync(join(__dirname, '../../firestore.rules'), 'utf8');
  const start = rules.indexOf('match /users/{userId}');
  assert.ok(start >= 0, 'Expected the canonical profile rule');
  const block = rules.slice(start).split(/\n\s*match /, 1)[0];
  assert.doesNotMatch(block, /resource\.data\.role\s*==\s*'driver'/);
});
