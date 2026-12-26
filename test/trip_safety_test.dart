import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:esec_bus/core/services/auth_service.dart';
import 'package:esec_bus/features/tracking/services/delivery_error_status.dart';
import 'package:esec_bus/features/tracking/services/driver_tracking_service.dart';
import 'package:esec_bus/features/tracking/services/emergency_sos_service.dart';
import 'package:esec_bus/features/tracking/services/tracking_store.dart';
import 'package:esec_bus/features/tracking/services/trip_lifecycle.dart';
import 'package:esec_bus/smartsync/models/location_sample.dart';
import 'package:flutter_test/flutter_test.dart';

const _driver = 'driver-under-test';

void main() {
  group('B-1: SOS', () {
    late _SosStore store;
    late EmergencySosService sos;

    setUp(() {
      store = _SosStore();
      sos = EmergencySosService(
        store: store,
        signedInUserId: () => _driver,
        confirmationTimeout: const Duration(milliseconds: 20),
      );
    });

    test('is reported as accepted only after the server stores it', () async {
      store.response.complete();
      final receipt = await sos.send(
        busId: 'BUS_01',
        driverId: _driver,
        location: _sample(),
      );

      expect(receipt.status, SosStatus.accepted);
      final event = store.events[receipt.eventId]!;
      expect(event['type'], 'sos');
      expect(event['status'], 'active');
      expect(event['driverId'], _driver);
      expect((event['location'] as Map)['latitude'], 11.341);
    });

    test('is not reported as sent while the phone is offline', () async {
      final receipt = await sos.send(busId: 'BUS_01', driverId: _driver);
      expect(receipt.status, SosStatus.waitingForNetwork);

      store.response.complete();
      await receipt.accepted;
      expect(store.events, hasLength(1));
    });

    test('throws when the server rejects it', () async {
      store.response.completeError(_firestoreError('permission-denied'));
      await expectLater(
        sos.send(busId: 'BUS_01', driverId: _driver),
        throwsA(isA<FirebaseException>()),
      );
    });

    test('is sent without a location when there is no GPS fix', () async {
      store.response.complete();
      final location = await resolveSosLocation(
        current: () => Completer<LocationSample?>().future,
        lastKnown: () async => throw Exception('no permission'),
        timeout: const Duration(milliseconds: 20),
      );
      final receipt = await sos.send(
        busId: 'BUS_01',
        driverId: _driver,
        location: location,
      );

      expect(location, isNull);
      expect(store.events[receipt.eventId], isNot(contains('location')));
    });

    test('falls back to the last known location', () async {
      final location = await resolveSosLocation(
        current: () => Completer<LocationSample?>().future,
        lastKnown: () async => _sample(),
        timeout: const Duration(milliseconds: 20),
      );
      expect(location?.latitude, 11.341);
    });

    test('cannot be raised for another driver', () {
      expect(
        sos.send(busId: 'BUS_01', driverId: 'someone_else'),
        throwsStateError,
      );
      expect(store.events, isEmpty);
    });
  });

  group('B-3: trips ended by the server', () {
    late StreamController<BusSnapshot> snapshots;
    late List<void> ended;

    setUp(() {
      snapshots = StreamController<BusSnapshot>();
      ended = [];
      final sub = watchTripEndedRemotely(
        store: _WatchStore(snapshots.stream),
        busId: 'BUS_01',
        driverId: _driver,
      ).listen(ended.add);
      addTearDown(sub.cancel);
    });

    Future<void> emit(
      Map<String, dynamic>? data, {
      bool fromCache = false,
    }) async {
      snapshots.add(BusSnapshot(data: data, isFromCache: fromCache));
      await pumpEventQueue();
    }

    test('tracking ends when an administrator stops the trip', () async {
      await emit(_bus());
      expect(ended, isEmpty);
      await emit(_bus(isActive: false));
      expect(ended, hasLength(1));
    });

    test('tracking ends when the bus is reassigned or deleted', () async {
      await emit(_bus(assignedTo: 'other_driver'));
      expect(ended, hasLength(1));
      expect(isTripActiveFor(null, _driver), isFalse);
    });

    test('stale cached data does not end a new trip', () async {
      await emit(_bus(isActive: false), fromCache: true);
      await emit(_bus());
      expect(ended, isEmpty);
    });

    test('tracking ends when the driver is signed out', () async {
      snapshots.addError(_firestoreError('permission-denied'));
      await pumpEventQueue();
      expect(ended, hasLength(1));
    });
  });

  test('B-3: the trip watcher can be cancelled while offline', () async {
    final silent = StreamController<BusSnapshot>();
    final sub = watchTripEndedRemotely(
      store: _WatchStore(silent.stream),
      busId: 'BUS_01',
      driverId: _driver,
    ).listen((_) {});
    await pumpEventQueue();

    await sub.cancel().timeout(const Duration(seconds: 1));
    expect(silent.hasListener, isFalse);
  });

  group('B-4: stopping a trip', () {
    test('turns GPS off before contacting the server', () async {
      final calls = <String>[];
      final status = await stopTripSafely(
        stopLocalTracking: () async => calls.add('gps'),
        recordStop: () async => calls.add('server'),
      );
      expect(calls, ['gps', 'server']);
      expect(status, TripStopStatus.confirmed);
    });

    test('finishes while offline, with GPS already off', () async {
      var gpsOff = false;
      final status = await stopTripSafely(
        stopLocalTracking: () async => gpsOff = true,
        recordStop: () => Completer<void>().future,
        confirmationTimeout: const Duration(milliseconds: 20),
      );
      expect(gpsOff, isTrue);
      expect(status, TripStopStatus.waitingForNetwork);
    });
  });

  group('B-5: reopening the driver app', () {
    DriverSessionAction action({
      required bool isRunning,
      required bool serviceRunning,
      String driverId = _driver,
    }) => driverSessionAction(
      trip: DriverTripState(
        isRunning: isRunning,
        status: isRunning ? 'running' : 'stopped',
        driverId: driverId,
      ),
      driverId: _driver,
      isServiceRunning: serviceRunning,
    );

    test('keeps an active trip that is still being tracked', () {
      expect(
        action(isRunning: true, serviceRunning: true),
        DriverSessionAction.continueTrip,
      );
    });

    test('asks before resuming when tracking has ended', () {
      expect(
        action(isRunning: true, serviceRunning: false),
        DriverSessionAction.askDriver,
      );
    });

    test('stops tracking that has no trip of this driver', () {
      expect(
        action(isRunning: false, serviceRunning: true),
        DriverSessionAction.stopLeftoverTracking,
      );
      expect(
        action(isRunning: true, serviceRunning: true, driverId: 'other'),
        DriverSessionAction.stopLeftoverTracking,
      );
      expect(
        action(isRunning: false, serviceRunning: false),
        DriverSessionAction.none,
      );
    });

    test('only a lost connection keeps the saved sign-in', () {
      expect(AuthService.isOfflineAuthError('network-request-failed'), isTrue);
      expect(AuthService.isOfflineAuthError('user-disabled'), isFalse);
      expect(AuthService.isOfflineAuthError('user-token-expired'), isFalse);
    });
  });

  test('B-8: errors are classified by cause', () {
    expect(deliveryStatusCodeFor(_firestoreError('permission-denied')), 403);
    expect(deliveryStatusCodeFor(StateError('not signed in')), 401);
    expect(deliveryStatusCodeFor(_firestoreError('not-found')), 400);
    expect(deliveryStatusCodeFor(_firestoreError('unavailable')), 503);
    expect(deliveryStatusCodeFor(TimeoutException('slow')), 408);
    expect(deliveryStatusCodeFor(_firestoreError('network-request-failed')), 0);
  });
}

LocationSample _sample() => LocationSample(
  latitude: 11.341,
  longitude: 77.7172,
  capturedAt: DateTime.utc(2026, 12, 26),
);

Map<String, dynamic> _bus({
  bool isActive = true,
  String assignedTo = _driver,
}) => {
  'assignment': {'driverId': assignedTo},
  'tracking': {
    'isActive': isActive,
    'status': isActive ? 'running' : 'stopped',
    'driverId': _driver,
  },
};

FirebaseException _firestoreError(String code) =>
    FirebaseException(plugin: 'cloud_firestore', code: code);

class _SosStore extends Fake implements TrackingStore {
  final Completer<void> response = Completer<void>();
  final Map<String, Map<String, dynamic>> events = {};

  @override
  Future<void> createEmergency(String eventId, Map<String, dynamic> data) {
    events[eventId] = data;
    return response.future;
  }
}

class _WatchStore extends Fake implements TrackingStore {
  final Stream<BusSnapshot> stream;

  _WatchStore(this.stream);

  @override
  Stream<BusSnapshot> watchBus(String busId) => stream;
}
