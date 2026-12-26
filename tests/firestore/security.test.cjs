// Attacks that must be refused, and the exact writes the app makes that must
// keep working. Runs in its own project so it cannot disturb the other suites.
const { before, beforeEach, after, test } = require('node:test');
const { readFileSync } = require('node:fs');
const { join } = require('node:path');
const { initializeTestEnvironment, assertFails, assertSucceeds } =
  require('@firebase/rules-unit-testing');
const { collection, deleteField, doc, getDoc, getDocs, limit, orderBy, query, serverTimestamp,
  setDoc, updateDoc, where } = require('firebase/firestore');

let env;
const as = {};
const seed = work => env.withSecurityRulesDisabled(context => work(context.firestore()));

before(async () => {
  if (process.env.FIRESTORE_EMULATOR_HOST !== '127.0.0.1:8089') {
    throw new Error('Run through npm test with the local Firestore emulator.');
  }
  env = await initializeTestEnvironment({
    projectId: 'demo-busbuddy-security',
    firestore: { rules: readFileSync(join(__dirname, '../../firestore.rules'), 'utf8') }
  });
  const people = {
    admin: 'admin', driver: 'driver', other: 'driver', student: 'student',
    'off-admin': 'admin', 'off-driver': 'driver', 'off-student': 'student',
    // Demoted after signing in: the token still says admin.
    demoted: 'admin',
    // Has a token but no profile.
    ghost: 'student'
  };
  for (const [uid, role] of Object.entries(people)) {
    as[uid] = env.authenticatedContext(uid, { role }).firestore();
  }
  as['no-role'] = env.authenticatedContext('no-role').firestore();
});

beforeEach(async () => {
  await env.clearFirestore();
  await seed(async db => {
    const users = {
      admin: ['admin', true], driver: ['driver', true], other: ['driver', true],
      student: ['student', true], 'off-admin': ['admin', false],
      'off-driver': ['driver', false], 'off-student': ['student', false],
      demoted: ['student', true]
    };
    for (const [uid, [role, active]] of Object.entries(users)) {
      await setDoc(doc(db, 'users', uid), { role, active });
    }
    const bus = (busId, driverId) => ({
      busId, active: true, assignment: { driverId },
      // The shape left by the migration script: no capturedAt.
      tracking: { busId, driverId, isActive: false, status: 'stopped',
        currentPoint: { latitude: 0, longitude: 0 } }
    });
    await setDoc(doc(db, 'buses/one'), bus('one', 'driver'));
    await setDoc(doc(db, 'buses/two'), bus('two', 'other'));
    await setDoc(doc(db, 'buses/off'), bus('off', 'off-driver'));
    await setDoc(doc(db, 'emergencies/sos-one'), { driverId: 'driver', busId: 'one', createdAt: new Date() });
    await setDoc(doc(db, 'smartsync_runtime/one'), { driverId: 'driver', busId: 'one' });
    await setDoc(doc(db, 'routes/one'), { busId: 'one' });
    await setDoc(doc(db, 'tracking/one'), { busId: 'one' });
    await setDoc(doc(db, 'trips/one'), { busId: 'one', driverId: 'driver' });
    await setDoc(doc(db, 'app_settings/operations'), { gpsLostTimeoutSeconds: 120 });
  });
});

after(async () => { if (env) await env.cleanup(); });

// What SmartSyncDriverTrackingService writes.
const locationWrite = (busId, driverId, { start = false, ...changes } = {}) => ({
  'tracking.busId': busId,
  'tracking.driverId': driverId,
  'tracking.currentPoint.latitude': 11.27,
  'tracking.currentPoint.longitude': 77.58,
  'tracking.currentPoint.speed': 8.4,
  'tracking.currentPoint.heading': 182.5,
  'tracking.currentPoint.accuracy': 6.2,
  'tracking.currentPoint.capturedAt': new Date(),
  ...(start ? { 'tracking.isActive': true, 'tracking.status': 'running',
    'tracking.tripStartedAt': serverTimestamp() } : {}),
  'tracking.serviceHeartbeatAt': serverTimestamp(),
  'tracking.source': 'background_service',
  'tracking.lastUpdatedAt': serverTimestamp(),
  updatedAt: serverTimestamp(),
  'tracking.smartSync': { engine: 'ByZra', packetId: busId + '-1', decision: 'sendNow',
    reason: 'accepted', compressed: false, estimatedBytes: 210, security: { validated: true } },
  ...changes
});
const stopWrite = (busId, driverId) => ({
  'tracking.busId': busId, 'tracking.driverId': driverId, 'tracking.isActive': false,
  'tracking.status': 'stopped', 'tracking.tripStoppedAt': serverTimestamp(),
  'tracking.serviceHeartbeatAt': deleteField(), 'tracking.lastUpdatedAt': serverTimestamp(),
  updatedAt: serverTimestamp(),
  'tracking.smartSync': { engine: 'ByZra', decision: 'stop_trip', queuedOffline: false }
});
const sos = (eventId, busId, driverId, changes = {}) => ({
  eventId, busId, driverId, type: 'sos', priority: 'critical', status: 'active',
  acknowledged: false, cleared: false, createdAt: serverTimestamp(), updatedAt: serverTimestamp(),
  ...changes
});
const move = (who, busId, data) => updateDoc(doc(as[who], 'buses', busId), data);
const raise = (who, id, data) => setDoc(doc(as[who], 'emergencies', id), data);

// --- What the app does must keep working ---

test('a trip runs from start to stop, and can start again', async () => {
  await assertSucceeds(move('driver', 'one', locationWrite('one', 'driver', { start: true })));
  await assertSucceeds(move('driver', 'one', locationWrite('one', 'driver')));
  await assertSucceeds(move('driver', 'one', {
    'tracking.serviceHeartbeatAt': serverTimestamp(),
    'tracking.smartSync.engine': 'ByZra', 'tracking.smartSync.serviceConnected': true
  }));
  await assertSucceeds(move('driver', 'one', stopWrite('one', 'driver')));
  await assertSucceeds(move('driver', 'one', locationWrite('one', 'driver', { start: true })));
});

test('a location without speed, heading or accuracy is accepted', async () => {
  const data = locationWrite('one', 'driver', { start: true });
  for (const key of ['speed', 'heading', 'accuracy']) delete data['tracking.currentPoint.' + key];
  await assertSucceeds(move('driver', 'one', data));
});

test('a location captured long ago, sent after an outage, is accepted', () =>
  assertSucceeds(move('driver', 'one', locationWrite('one', 'driver', {
    'tracking.currentPoint.capturedAt': new Date(Date.now() - 6 * 3600e3)
  }))));

test('the installed app version can reset a trip when a driver opens it', () =>
  assertSucceeds(move('driver', 'one', {
    'tracking.busId': 'one', 'tracking.driverId': 'driver', 'tracking.isActive': false,
    'tracking.status': 'stopped', 'tracking.tripStoppedAt': serverTimestamp(),
    'tracking.serviceHeartbeatAt': deleteField(), 'tracking.lastUpdatedAt': serverTimestamp(),
    'tracking.smartSync.engine': 'ByZra', 'tracking.smartSync.decision': 'fresh_driver_session',
    'tracking.smartSync.queuedOffline': false, updatedAt: serverTimestamp()
  })));

test('unusual values left in a bus document do not block its driver', async () => {
  await seed(db => updateDoc(doc(db, 'buses/one'), { tracking: {
    busId: 'OLD', driverId: 'someone', status: 'Idle', isActive: 'no', legacy: 1,
    currentPoint: { latitude: '11', longitude: null }
  } }));
  await assertSucceeds(move('driver', 'one', { 'tracking.serviceHeartbeatAt': serverTimestamp() }));
  await assertSucceeds(move('driver', 'one', locationWrite('one', 'driver', { start: true })));
});

test('a bus with no tracking yet accepts its first trip', async () => {
  await seed(db => updateDoc(doc(db, 'buses/one'), { tracking: deleteField() }));
  await assertSucceeds(move('driver', 'one', locationWrite('one', 'driver', { start: true })));
});

test('an SOS is accepted with or without a location, from both app versions', async () => {
  const location = { latitude: 11.27, longitude: 77.58, capturedAt: new Date() };
  await assertSucceeds(raise('driver', 'a', sos('a', 'one', 'driver', { triggeredAt: new Date() })));
  await assertSucceeds(raise('driver', 'b', sos('b', 'one', 'driver', { triggeredAt: new Date(), location })));
  await assertSucceeds(raise('driver', 'c', sos('c', 'one', 'driver', { location })));
});

test('an active student lists the active buses', async () => {
  await assertSucceeds(getDocs(query(collection(as.student, 'buses'), where('active', '==', true))));
  await assertSucceeds(getDoc(doc(as.student, 'buses/two')));
});

test('an administrator stops a trip, reassigns a bus and lists alerts', async () => {
  await assertSucceeds(move('admin', 'one', { 'tracking.isActive': false, 'tracking.status': 'stopped' }));
  await assertSucceeds(move('admin', 'one', { assignment: { driverId: 'other' }, 'tracking.driverId': 'other' }));
  await assertSucceeds(getDocs(query(collection(as.admin, 'emergencies'), orderBy('createdAt', 'desc'), limit(50))));
});

test('a deactivated user can still read their own profile, so the app can say why', () =>
  assertSucceeds(getDoc(doc(as['off-driver'], 'users/off-driver'))));

test('telemetry follows the bus to its new driver', async () => {
  const runtime = who => setDoc(doc(as[who], 'smartsync_runtime/one'),
    { busId: 'one', driverId: who, updatedAt: serverTimestamp() }, { merge: true });
  await assertSucceeds(runtime('driver'));
  await assertFails(runtime('other'));
  await seed(db => updateDoc(doc(db, 'buses/one'), { assignment: { driverId: 'other' } }));
  await assertSucceeds(runtime('other'));
  await assertFails(runtime('driver'));
});

// --- S-2: only active accounts with a role see the fleet ---

for (const who of ['no-role', 'ghost', 'off-student', 'off-driver', 'off-admin']) {
  test(who + ' cannot see buses, routes or tracking', async () => {
    await assertFails(getDocs(collection(as[who], 'buses')));
    for (const path of ['buses/one', 'routes/one', 'tracking/one']) {
      await assertFails(getDoc(doc(as[who], path)));
    }
  });
}

// --- S-3: deactivation and demotion apply at once, not when the token expires ---

test('a deactivated driver cannot start a trip or raise an SOS', async () => {
  await assertFails(move('off-driver', 'off', locationWrite('off', 'off-driver', { start: true })));
  await assertFails(raise('off-driver', 'x', sos('x', 'off', 'off-driver')));
});

for (const who of ['off-admin', 'demoted']) {
  test(who + ' has no administrator access', async () => {
    await assertFails(getDoc(doc(as[who], 'users/driver')));
    await assertFails(updateDoc(doc(as[who], 'users/driver'), { active: false }));
    await assertFails(move(who, 'one', { active: false }));
    await assertFails(getDoc(doc(as[who], 'app_settings/operations')));
    await assertFails(updateDoc(doc(as[who], 'emergencies/sos-one'), { cleared: true }));
  });
}

// --- S-4: tracking data is checked ---

const inTenYears = new Date(Date.now() + 10 * 365 * 86400e3);
const badWrites = {
  'latitude 9999': { 'tracking.currentPoint.latitude': 9999 },
  'latitude that is not a number': { 'tracking.currentPoint.latitude': NaN },
  'longitude as text': { 'tracking.currentPoint.longitude': 'east' },
  'speed as text': { 'tracking.currentPoint.speed': 'fast' },
  'capture time far in the future': { 'tracking.currentPoint.capturedAt': inTenYears },
  'capture time as text': { 'tracking.currentPoint.capturedAt': 'now' },
  'another driver ID': { 'tracking.driverId': 'other' },
  'another bus ID': { 'tracking.busId': 'two' },
  'unknown status': { 'tracking.status': 'hijacked' },
  'active flag as text': { 'tracking.isActive': 'yes' },
  'invented heartbeat time': { 'tracking.serviceHeartbeatAt': inTenYears },
  'invented update time': { updatedAt: inTenYears },
  'unknown tracking field': { 'tracking.message': 'hello' },
  'very long source': { 'tracking.source': 'x'.repeat(500) },
  'change of assignment': { assignment: { driverId: 'other' } },
  'change of route': { route: { routeName: 'X' } }
};
for (const [name, changes] of Object.entries(badWrites)) {
  test('driver location refused: ' + name, () =>
    assertFails(move('driver', 'one', locationWrite('one', 'driver', changes))));
}

test('a driver cannot remove or replace tracking with something else', async () => {
  await assertFails(move('driver', 'one', { tracking: deleteField() }));
  await assertFails(move('driver', 'one', { tracking: 'gone' }));
  await assertFails(move('driver', 'one', { 'tracking.currentPoint': 'here' }));
});

test('a driver cannot update a bus assigned to someone else', () =>
  assertFails(move('driver', 'two', locationWrite('two', 'driver', { start: true }))));

// --- S-5: an SOS or trip belongs to the driver's own bus ---

test('an SOS for another bus or in another name is refused', async () => {
  await assertFails(raise('driver', 'x', sos('x', 'two', 'driver')));
  await assertFails(raise('driver', 'x', sos('x', 'missing', 'driver')));
  await assertFails(raise('driver', 'x', sos('x', 'one', 'other')));
  await assertFails(raise('student', 'x', sos('x', 'one', 'student')));
});

const badSos = {
  'already cleared': { status: 'cleared', cleared: true },
  'already acknowledged': { acknowledged: true },
  'another event ID': { eventId: 'y' },
  'another type': { type: 'gps_lost' },
  'invented creation time': { createdAt: inTenYears },
  'impossible location': { location: { latitude: 9999, longitude: 0 } },
  'extra field': { note: 'x' }
};
for (const [name, changes] of Object.entries(badSos)) {
  test('SOS refused: ' + name, () =>
    assertFails(raise('driver', 'x', sos('x', 'one', 'driver', changes))));
}

test('trip records belong to the assigned driver', async () => {
  const create = (who, busId, driverId) =>
    setDoc(doc(collection(as[who], 'trips')), { busId, driverId });
  await assertSucceeds(create('driver', 'one', 'driver'));
  await assertFails(create('driver', 'two', 'driver'));
  await assertFails(create('driver', 'one', 'other'));
  await assertFails(updateDoc(doc(as.driver, 'trips/one'), { driverId: 'other' }));
  await assertFails(updateDoc(doc(as.driver, 'trips/one'), { busId: 'two' }));
  await assertSucceeds(updateDoc(doc(as.driver, 'trips/one'), { distance: 4 }));
  await assertSucceeds(getDoc(doc(as.driver, 'trips/one')));
  await assertFails(getDoc(doc(as.other, 'trips/one')));
});

// --- S-7: SOS alerts are private to the driver and administrators ---

test('a driver reads their own SOS but not another driver\'s', async () => {
  await assertSucceeds(getDoc(doc(as.driver, 'emergencies/sos-one')));
  await assertFails(getDoc(doc(as.other, 'emergencies/sos-one')));
  await assertFails(getDocs(collection(as.other, 'emergencies')));
});
