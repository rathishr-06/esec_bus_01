import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:esec_bus/features/tracking/services/smartsync_driver_tracking_service.dart';
import 'package:esec_bus/features/tracking/services/tracking_store.dart';
import 'package:esec_bus/smartsync/services/runtime_battery_reader.dart';
import 'package:esec_bus/smartsync/smartsync.dart';
import 'package:esec_bus/smartsync/storage/shared_preferences_offline_queue.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _busId = 'BUS_01';
const _driverId = 'driver-under-test';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeTrackingStore store;
  late int batteryLevel;
  late DateTime clock;

  void configure() {
    final config = SmartSyncConfig(
      // A zero interval keeps these tests about delivery, not scheduling.
      syncIntervals: {
        for (final quality in NetworkQuality.values) quality: Duration.zero,
      },
      movementThresholdMeters: 20,
      maxRetryCount: 3,
      maxOfflineQueueSize: 5,
      geofenceRadiusMeters: 100,
      predictionWindow: const Duration(seconds: 30),
      batteryThresholds: SmartSyncConfig.defaults().batteryThresholds,
      emergencyPriorityEnabled: true,
      transportType: TransportType.collegeBus,
    );
    SmartSyncDriverTrackingService.configureDependencies(
      SmartSyncRuntimeDependencies(
        store: store,
        credentialLoader: () async => (uid: _driverId, token: 'test-token'),
        config: config,
        networkMonitor: RuntimeNetworkMonitor(
          probe: (_, _, _) async {
            if (!store.online) throw Exception('offline');
          },
        ),
        syncPlanner: AdaptiveSynchronizationModule(config: config),
        packetOptimizer: const PacketOptimizationModule(),
        movementModule: MotionIntelligenceModule.fromConfig(config),
        deliveryModule: const ReliableDeliveryModule(
          policy: RetryPolicy(
            maxRetryCount: 3,
            retryDelays: [Duration(milliseconds: 1)],
            maxDelay: Duration(milliseconds: 1),
            queueOfflineAfterMaxRetries: true,
          ),
        ),
        offlineQueue: SharedPreferencesOfflineQueue.fromConfig(config),
        powerModule: PowerOptimizationModule.fromConfig(config),
        healthMonitor: const HealthMonitorModule(),
        transportModule: MultiTransportModule(),
        decisionEngine: CentralDecisionEngine(
          rules: DecisionEngineRules.defaults(config: config),
        ),
        predictionModule: PredictiveTrackingModule.fromConfig(config),
        routeModule: const RouteAwarenessModule(),
        geofenceModule: SmartGeofenceModule.fromConfig(config),
        analytics: SmartSyncAnalyticsModule(),
        batteryReader: RuntimeBatteryReader(
          loader: () async => BatteryReading(
            levelPercent: batteryLevel,
            isCharging: false,
            measuredAt: DateTime.now(),
          ),
        ),
      ),
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    store = _FakeTrackingStore();
    batteryLevel = 90;
    // Samples older than 30 seconds are rejected as stale before delivery, so
    // every test must stay inside that window.
    clock = DateTime.now().subtract(const Duration(seconds: 28));
    configure();
  });

  /// Each sample is 3 seconds and roughly 110 metres after the previous one.
  Future<SmartSyncLocationSyncResult> drive() {
    clock = clock.add(const Duration(seconds: 3));
    store.latitude += 0.001;
    return SmartSyncDriverTrackingService.syncDriverLocation(
      busId: _busId,
      driverId: _driverId,
      latitude: store.latitude,
      longitude: 77.7172,
      speedMetersPerSecond: 12,
      accuracyMeters: 5,
      capturedAt: clock,
    );
  }

  test('B-2: tracking resumes after a delivery uses up its retries', () async {
    store.failWith('unavailable');
    final failed = await drive();
    expect(failed.wroteLiveLocation, isFalse);
    expect(failed.queuedOffline, isTrue);

    store.recover();
    final next = await drive();
    expect(next.wroteLiveLocation, isTrue);
  });

  test(
    'B-2: a full offline queue does not block sending when online',
    () async {
      store.goOffline();
      for (var i = 0; i < 6; i++) {
        await drive().timeout(const Duration(seconds: 2));
      }

      await store.goOnline();
      expect((await drive()).wroteLiveLocation, isTrue);
    },
  );

  test('B-8: a permission error is reported once, not retried', () async {
    store.failWith('permission-denied');
    final result = await drive();
    expect(store.locationAttempts, 1);
    expect(result.queuedOffline, isFalse);
    expect(result.decision.action, SyncAction.drop);

    store.recover();
    expect((await drive()).wroteLiveLocation, isTrue);
  });

  test('B-7: reconnecting never moves the bus back to an old point', () async {
    await drive();
    store.goOffline();
    await drive().timeout(const Duration(seconds: 2));
    await drive().timeout(const Duration(seconds: 2));
    await store.goOnline();
    await drive();

    expect(store.liveCapturedAt, clock);
    expect(
      store.deliveredTimes,
      orderedEquals([...store.deliveredTimes]..sort()),
    );
  });

  test('B-7: a slow retry cannot overwrite a newer location', () async {
    store.failNextLocation('unavailable');
    final older = drive();
    await store.firstFailure.future;
    await drive();
    await older;

    expect(store.liveCapturedAt, clock);
  });

  test('B-6: a location is still sent below 10% battery', () async {
    batteryLevel = 5;
    expect((await drive()).wroteLiveLocation, isTrue);
  });

  test('a bus that parks while offline is placed after reconnecting', () async {
    await drive();
    store.goOffline();
    await drive().timeout(const Duration(seconds: 2));
    await store.goOnline();
    await SmartSyncDriverTrackingService.publishServiceHeartbeat(
      busId: _busId,
      driverId: _driverId,
    );

    expect(store.liveCapturedAt, clock);
  });

  test('stopping a trip cancels a retry that is still waiting', () async {
    store.failNextLocation('unavailable');
    final sending = drive();
    await store.firstFailure.future;
    await SmartSyncDriverTrackingService.stopTrip(
      busId: _busId,
      driverId: _driverId,
    );

    expect((await sending).wroteLiveLocation, isFalse);
    expect(store.liveCapturedAt, isNull);
  });
}

/// Behaves like the Firestore SDK: while offline, writes are kept in order and
/// their futures stay pending until the phone reconnects.
class _FakeTrackingStore implements TrackingStore {
  double latitude = 11.341;
  bool online = true;
  int locationAttempts = 0;
  DateTime? liveCapturedAt;
  final List<DateTime> deliveredTimes = [];
  Completer<void> firstFailure = Completer<void>();
  Completer<void> _connection = Completer<void>()..complete();
  String? _errorCode;
  String? _nextLocationError;

  void failWith(String code) => _errorCode = code;
  void failNextLocation(String code) => _nextLocationError = code;
  void recover() => _errorCode = null;

  void goOffline() {
    online = false;
    _connection = Completer<void>();
  }

  Future<void> goOnline() async {
    online = true;
    _connection.complete();
    await pumpEventQueue();
  }

  @override
  Future<void> updateBus(String busId, Map<String, dynamic> changes) async {
    await _connection.future;
    final capturedAt = changes['tracking.currentPoint.capturedAt'];
    if (capturedAt is Timestamp) locationAttempts++;
    final code =
        _errorCode ?? (capturedAt is Timestamp ? _nextLocationError : null);
    if (code != null) {
      _nextLocationError = null;
      if (!firstFailure.isCompleted) firstFailure.complete();
      throw FirebaseException(plugin: 'cloud_firestore', code: code);
    }
    if (capturedAt is Timestamp) {
      liveCapturedAt = capturedAt.toDate();
      deliveredTimes.add(capturedAt.toDate());
    }
  }

  @override
  Future<Map<String, dynamic>?> readBus(String busId) async => const {};

  @override
  Stream<BusSnapshot> watchBus(String busId) => const Stream.empty();

  @override
  Future<void> createEmergency(String id, Map<String, dynamic> data) =>
      _connection.future;

  @override
  Future<void> mergeRuntime(String id, Map<String, dynamic> data) =>
      _connection.future;
}
