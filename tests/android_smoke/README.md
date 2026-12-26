# Android role-screen smoke check

Use a disposable copy of this working tree (including local changes) and a fresh Android virtual device with Google APIs. Start in esec_bus-main. Use Flutter 3.35.6, Java 21, Node and an Android SDK. The demo accounts and bus live only in the local emulator session.

1. In the disposable copy, copy tests/android_smoke/google-services.demo.json to android/app/src/debug/google-services.json. In android/app/src/main/AndroidManifest.xml in **this copy only**, replace the value of com.google.android.geo.API_KEY with a dummy value. Basemap tile service is outside this offline check.
2. Start the virtual device. In PowerShell run the following from the app root. Leave the emulator terminal running.

```powershell
npm --prefix tests/firestore ci
& ./tests/firestore/node_modules/.bin/firebase.cmd emulators:start --config firebase.test.json --project demo-busbuddy --only auth,firestore
```

3. In a second PowerShell terminal at the same app root, seed the local session and start the test entry point. Select the Android emulator if Flutter asks for a device. Keep the generated local password in this terminal.

```powershell
$env:FIREBASE_AUTH_EMULATOR_HOST = '127.0.0.1:9099'
$env:FIRESTORE_EMULATOR_HOST = '127.0.0.1:8089'
node tests/android_smoke/seed.cjs
flutter pub get
flutter run --debug -t tests/android_smoke/main.dart
```

4. Sign in with each ID below using the seed output. Sign out between roles. Record each observed result and any exception.

| ID | Action and expected observation |
| --- | --- |
| student | Open Track Bus. Find SMOKE-01 as the assigned bus. Tap it and verify the tracking screen opens for smoke-bus. The seed has no live GPS fix. |
| driver | Open the dashboard and verify SMOKE-01 and the S1 Test Route assignment. Leave the trip stopped. |
| admin | Open Assign Driver and open the bus and driver selectors. Verify SMOKE-01 and Smoke driver are available. Leave the assignment as seeded. |

The launcher checks the demo project ID before starting the app. Stop the emulator terminal after the run and discard the disposable copy.
