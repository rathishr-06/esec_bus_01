const { randomBytes } = require('node:crypto');
const { createRequire } = require('node:module');
const { resolve } = require('node:path');
const backendRequire = createRequire(resolve(__dirname, '../../backend/package.json'));
const admin = backendRequire('firebase-admin');

async function seed() {
  if (process.env.FIREBASE_AUTH_EMULATOR_HOST !== '127.0.0.1:9099' ||
      process.env.FIRESTORE_EMULATOR_HOST !== '127.0.0.1:8089') {
    throw new Error('Start both local demo emulators before seeding.');
  }
  const app = admin.initializeApp({ projectId: 'demo-busbuddy' });
  try {
    const password = randomBytes(15).toString('hex');
    const db = app.firestore();
    const batch = db.batch();
    for (const role of ['student', 'driver', 'admin']) {
      const email = role + '@auth.busbuddy.bytbeta.com';
      try {
        await app.auth().createUser({ uid: role, email, password });
      } catch (error) {
        if (error.code !== 'auth/uid-already-exists') throw error;
        await app.auth().updateUser(role, { email, password });
      }
      await app.auth().setCustomUserClaims(role, { role });
      batch.set(db.doc('users/' + role), {
        role, active: true, profile: { name: 'Smoke ' + role },
        assignment: role === 'admin' ? {} : { busId: 'smoke-bus' }
      });
    }
    batch.set(db.doc('buses/smoke-bus'), {
      busNo: 'SMOKE-01', active: true, assignment: { driverId: 'driver' },
      route: { routeNo: 'S1', routeName: 'Test Route' }
    });
    await batch.commit();
    console.log('Demo IDs: student, driver, admin. Local session password:', password);
  } finally {
    await app.delete();
  }
}

seed().catch(error => { console.error(error.message); process.exitCode = 1; });
