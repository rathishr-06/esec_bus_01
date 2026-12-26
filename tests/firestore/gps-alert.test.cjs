const assert = require('node:assert/strict');
const { test } = require('node:test');
const { createRequire } = require('node:module');
const { resolve } = require('node:path');
const functionsRequire = createRequire(resolve(__dirname, '../../functions/package.json'));

test('GPS-loss alert survives acknowledgement, clears, and reopens cleanly', async t => {
  assert.equal(process.env.FIRESTORE_EMULATOR_HOST, '127.0.0.1:8089');
  assert.equal(process.env.GCLOUD_PROJECT, 'demo-busbuddy');
  const { monitorTrackingHealth } = functionsRequire('./index.js');
  const admin = functionsRequire('firebase-admin');
  t.after(() => admin.app().delete());
  const db = admin.firestore();
  const bus = db.collection('buses').doc();
  const alert = db.doc('emergencies/gps_lost_' + bus.id);
  const run = () => monitorTrackingHealth.run({});
  const oldSignal = admin.firestore.Timestamp.fromMillis(Date.now() - 900000);
  await bus.set({ tracking: { isActive: true, serviceHeartbeatAt: oldSignal } });
  await run();
  const first = (await alert.get()).data();
  assert.equal(first.status, 'active');
  await alert.update({ status: 'acknowledged', acknowledgedBy: 'demo-admin' });
  await run();
  const acknowledged = (await alert.get()).data();
  assert.equal(acknowledged.status, 'acknowledged');
  assert.ok(first.createdAt.isEqual(acknowledged.createdAt));

  await bus.update({ 'tracking.serviceHeartbeatAt': admin.firestore.Timestamp.now() });
  await run();
  const recovered = (await alert.get()).data();
  assert.equal(recovered.status, 'cleared');
  assert.equal(recovered.clearedReason, 'driver_gps_reconnected');
  await bus.update({ 'tracking.serviceHeartbeatAt': oldSignal });
  await run();
  const reopened = (await alert.get()).data();
  assert.equal(reopened.status, 'active');
  assert.equal(reopened.cleared, false);
  for (const field of ['clearedReason', 'clearedAt', 'acknowledgedBy']) {
    assert.equal(Object.hasOwn(reopened, field), false);
  }
  await bus.update({ 'tracking.isActive': false });
  await run();
  const stopped = (await alert.get()).data();
  assert.equal(stopped.status, 'cleared');
  assert.equal(stopped.clearedReason, 'trip_stopped');
});
