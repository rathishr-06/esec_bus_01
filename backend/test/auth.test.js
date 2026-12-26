const assert = require('node:assert/strict');
const { test } = require('node:test');

// Isolate the credential verifier before loading the existing middleware.
const servicePath = require.resolve('../services/firebase.service');
const auth = {};
require.cache[servicePath] = { exports: { auth } };
const authenticate = require('../middleware/auth.middleware');
delete require.cache[servicePath];

async function request(authorization) {
  const req = { headers: { authorization } };
  const res = {
    status(code) { this.code = code; return this; },
    json(body) { this.body = body; },
  };
  let forwarded = false;
  await authenticate(req, res, () => { forwarded = true; });
  return { req, res, forwarded };
}

test('missing bearer credential ends the request', async () => {
  const { res, forwarded } = await request();
  assert.equal(res.code, 401);
  assert.equal(forwarded, false);
});

test('rejected token ends the request', async () => {
  auth.verifyIdToken = async () => { throw new Error('test rejection'); };
  const { res, forwarded } = await request('Bearer synthetic');
  assert.equal(res.code, 401);
  assert.equal(forwarded, false);
});

test('verified identity and role reach the handler', async () => {
  const identity = { uid: 'synthetic-driver', role: 'driver' };
  auth.verifyIdToken = async (token, checkRevoked) => {
    assert.equal(token, 'synthetic');
    assert.equal(checkRevoked, true);
    return identity;
  };
  const { req, forwarded } = await request('Bearer synthetic');
  assert.equal(forwarded, true);
  assert.deepEqual(req.user, identity);
  assert.equal(req.role, 'driver');
});
