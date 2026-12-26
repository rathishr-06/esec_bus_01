const { before, after, test } = require('node:test');
const { initializeTestEnvironment, assertFails, assertSucceeds } =
  require('@firebase/rules-unit-testing');
const { collection, deleteDoc, doc, getDoc, getDocs, limit, orderBy, query, serverTimestamp, setDoc, updateDoc, where } = require('firebase/firestore');

let env;
const clients = {};
before(async () => {
  if (process.env.FIRESTORE_EMULATOR_HOST !== '127.0.0.1:8089') {
    throw new Error('Run through npm test with the local Firestore emulator.');
  }
  env = await initializeTestEnvironment({ projectId: 'demo-busbuddy' });
  for (const role of ['admin', 'student', 'driver']) {
    clients[role] = env.authenticatedContext(role, { role }).firestore();
  }
  clients.guest = env.unauthenticatedContext().firestore();
  await env.withSecurityRulesDisabled(async context => {
    const db = context.firestore();
    const fixtures = {
      'users/admin': { role: 'admin', active: true },
      'users/student': { role: 'student', active: true },
      'users/driver': { role: 'driver', active: true },
      'users/second-driver': { role: 'driver' },
      'buses/one': { assignment: { driverId: 'driver' } },
      'buses/new': { assignment: { driverId: 'driver' } },
      'emergencies/one': { driverId: 'driver' },
      'smartsync_runtime/one': { driverId: 'driver' }
    };
    for (const [path, data] of Object.entries(fixtures)) {
      await setDoc(doc(db, path), data);
    }
  });
});

after(async () => { if (env) await env.cleanup(); });

const readMatrix = [
  ['users/student', ['admin', 'student']],
  ['users/driver', ['admin', 'driver']],
  ['users/second-driver', ['admin']],
  ['buses/one', ['admin', 'driver', 'student']],
  ['emergencies/one', ['admin', 'driver']],
  ['smartsync_runtime/one', ['admin', 'driver']]
];

for (const [path, allowed] of readMatrix) {
  for (const role of ['admin', 'driver', 'student', 'guest']) {
    test(role + ' read ' + path, async () => {
      const check = allowed.includes(role) ? assertSucceeds : assertFails;
      await check(getDoc(doc(clients[role], path)));
    });
  }
}

const updateMatrix = [
  ['users/student', { active: true }, ['admin']],
  ['buses/one', { tracking: { isActive: true } }, ['admin', 'driver']],
  ['emergencies/one', { acknowledged: true }, ['admin']],
  ['smartsync_runtime/one', { active: true }, ['driver']]
];
for (const [path, fields, allowed] of updateMatrix) {
  for (const role of ['admin', 'driver', 'student', 'guest']) {
    test(role + ' update ' + path, async () => {
      const check = allowed.includes(role) ? assertSucceeds : assertFails;
      await check(updateDoc(doc(clients[role], path), fields));
    });
  }
}

test('admin can list active drivers for bus assignment', async () => {
  const drivers = query(collection(clients.admin, 'users'),
    where('role', '==', 'driver'), where('active', '==', true));
  const snapshot = await assertSucceeds(getDocs(drivers));
  require('node:assert/strict').deepEqual(snapshot.docs.map(row => row.id), ['driver']);
});

const lifecycleCases = [
  { name: 'users', data: { role: 'student' }, creator: 'admin', deleter: 'admin' },
  { name: 'buses', data: { assignment: { driverId: 'driver' } }, creator: 'admin', deleter: 'admin' },
  { name: 'emergencies', creator: 'driver', deleter: null, data: id => ({
    eventId: id, busId: 'one', driverId: 'driver', type: 'sos', priority: 'critical',
    status: 'active', acknowledged: false, cleared: false,
    createdAt: serverTimestamp(), updatedAt: serverTimestamp()
  }) },
  // The document ID is the bus ID, and the bus must belong to the driver.
  { name: 'smartsync_runtime', id: 'new', data: { driverId: 'driver' }, creator: 'driver', deleter: 'admin' }
];
const contents = (data, id) => typeof data === 'function' ? data(id) : data;

for (const { name, id, data, creator, deleter } of lifecycleCases) {
  for (const role of ['admin', 'student', 'driver', 'guest']) {
    test(role + ' create ' + name, async () => {
      const target = id ? doc(clients[role], name, id) : doc(collection(clients[role], name));
      if (id) {
        await env.withSecurityRulesDisabled(context => deleteDoc(doc(context.firestore(), target.path)));
      }
      const check = role === creator ? assertSucceeds : assertFails;
      await check(setDoc(target, contents(data, target.id)));
    });

    test(role + ' delete existing ' + name, async () => {
      const target = doc(collection(clients[role], name));
      await env.withSecurityRulesDisabled(async context => {
        await setDoc(doc(context.firestore(), target.path), contents(data, target.id));
      });
      const check = role === deleter ? assertSucceeds : assertFails;
      await check(deleteDoc(target));
    });
  }
}

test('driver SOS appears in the admin feed and can be acknowledged and cleared', async () => {
  const assert = require('node:assert/strict');
  const event = doc(collection(clients.driver, 'emergencies'));
  await setDoc(event, {
    eventId: event.id, busId: 'one', driverId: 'driver', type: 'sos',
    priority: 'critical', status: 'active', acknowledged: false, cleared: false,
    location: { latitude: 11.2, longitude: 77.5, capturedAt: new Date() },
    createdAt: serverTimestamp(), updatedAt: serverTimestamp()
  });
  const feed = query(collection(clients.admin, 'emergencies'),
    orderBy('createdAt', 'desc'), limit(50));
  const received = (await getDocs(feed)).docs.find(row => row.id === event.id);
  assert.equal(received?.data().status, 'active');
  await updateDoc(received.ref, {
    status: 'acknowledged', acknowledged: true, acknowledgedBy: 'admin',
    acknowledgedAt: serverTimestamp(), updatedAt: serverTimestamp()
  });
  assert.equal((await getDoc(event)).data().status, 'acknowledged');
  await updateDoc(received.ref, {
    status: 'cleared', cleared: true, clearedBy: 'admin',
    clearedAt: serverTimestamp(), updatedAt: serverTimestamp()
  });
  const final = (await getDoc(event)).data();
  assert.equal(final.status, 'cleared');
  assert.equal(final.clearedBy, 'admin');
  assert.equal(final.acknowledgedBy, 'admin');
  assert.ok(final.clearedAt.toMillis() >= final.acknowledgedAt.toMillis());
});

test('driver SOS without a GPS fix is stored and listed for admins', async () => {
  const assert = require('node:assert/strict');
  const event = doc(clients.driver, 'emergencies', 'sos-one-1');
  await setDoc(event, {
    eventId: event.id, busId: 'one', driverId: 'driver', type: 'sos',
    priority: 'critical', status: 'active', acknowledged: false, cleared: false,
    triggeredAt: new Date(), createdAt: serverTimestamp(), updatedAt: serverTimestamp()
  });
  const feed = query(collection(clients.admin, 'emergencies'),
    orderBy('createdAt', 'desc'), limit(50));
  const received = (await getDocs(feed)).docs.find(row => row.id === event.id);
  assert.equal(received?.data().status, 'active');
  assert.equal(received.data().location, undefined);
});
