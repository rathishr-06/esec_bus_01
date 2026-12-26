const assert = require('node:assert/strict');
const { before, after, test } = require('node:test');
const { randomUUID } = require('node:crypto');
const { createRequire } = require('node:module');
const { resolve } = require('node:path');
const { initializeApp, deleteApp } = require('firebase/app');
const { getAuth, connectAuthEmulator, signInWithEmailAndPassword } = require('firebase/auth');
const { getFirestore, connectFirestoreEmulator, doc, getDocFromServer, terminate } = require('firebase/firestore');
const admin = createRequire(resolve(__dirname, '../../backend/package.json'))('firebase-admin');

let server;
let client;
let auth;
let db;
const projectId = 'demo-busbuddy';
const password = randomUUID();

before(() => {
  assert.equal(process.env.FIREBASE_AUTH_EMULATOR_HOST, '127.0.0.1:9099');
  assert.equal(process.env.FIRESTORE_EMULATOR_HOST, '127.0.0.1:8089');
  server = admin.initializeApp({ projectId });
  client = initializeApp({ projectId, apiKey: 'demo-only' });
  auth = getAuth(client);
  connectAuthEmulator(auth, 'http://127.0.0.1:9099', { disableWarnings: true });
  db = getFirestore(client);
  connectFirestoreEmulator(db, '127.0.0.1', 8089);
});

after(async () => {
  if (db) await terminate(db);
  if (client) await deleteApp(client);
  if (server) await server.delete();
});

test('disabled Firebase account cannot sign in', async () => {
  const email = 'disabled-' + randomUUID() + '@example.invalid';
  await server.auth().createUser({ email, password, disabled: true });
  await assert.rejects(signInWithEmailAndPassword(auth, email, password),
    { code: 'auth/user-disabled' });
});

test('privileged read requires a recognized claim and refreshed token', async () => {
  const email = 'claims-' + randomUUID() + '@example.invalid';
  const { uid } = await server.auth().createUser({ email, password });
  await server.auth().setCustomUserClaims(uid, { role: 'unknown' });
  const { user } = await signInWithEmailAndPassword(auth, email, password);
  const path = 'app_settings/' + uid;
  await server.firestore().doc(path).set({ synthetic: true });
  await server.firestore().doc('users/' + uid).set({ role: 'admin', active: true });
  const read = () => getDocFromServer(doc(db, path));
  assert.equal((await user.getIdTokenResult()).claims.role, 'unknown');
  await assert.rejects(read, { code: 'permission-denied' });
  await server.auth().setCustomUserClaims(uid, { role: 'admin' });
  assert.equal((await user.getIdTokenResult()).claims.role, 'unknown');
  await assert.rejects(read, { code: 'permission-denied' });
  assert.equal((await user.getIdTokenResult(true)).claims.role, 'admin');
  assert.equal((await read()).data().synthetic, true);
});
