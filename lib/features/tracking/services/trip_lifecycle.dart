import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';

import 'package:esec_bus/features/tracking/services/driver_tracking_service.dart';
import 'package:esec_bus/features/tracking/services/tracking_store.dart';
import 'package:esec_bus/shared/models/bus_record.dart';

enum TripStopStatus {
  confirmed,

  /// GPS is off, but the server has not confirmed the stop yet.
  waitingForNetwork,
}

/// Turns off GPS on this phone first, then records the stop on the server.
/// Losing the connection must never keep the driver's location running.
Future<TripStopStatus> stopTripSafely({
  required Future<void> Function() stopLocalTracking,
  required Future<void> Function() recordStop,
  Duration confirmationTimeout = const Duration(seconds: 8),
}) async {
  await stopLocalTracking();
  try {
    await recordStop().timeout(confirmationTimeout);
    return TripStopStatus.confirmed;
  } on TimeoutException {
    return TripStopStatus.waitingForNetwork;
  }
}

enum DriverSessionAction {
  /// No trip is running for this driver.
  none,

  /// GPS is still running although this driver has no active trip.
  stopLeftoverTracking,

  /// The app was reopened while its trip was being tracked.
  continueTrip,

  /// The trip is still active but tracking on this phone has ended, for
  /// example after a restart. The driver decides what happens next.
  askDriver,
}

DriverSessionAction driverSessionAction({
  required DriverTripState trip,
  required String driverId,
  required bool isServiceRunning,
}) {
  if (trip.isRunningFor(driverId)) {
    return isServiceRunning
        ? DriverSessionAction.continueTrip
        : DriverSessionAction.askDriver;
  }
  return isServiceRunning
      ? DriverSessionAction.stopLeftoverTracking
      : DriverSessionAction.none;
}

/// Whether [driverId] may still send locations for this bus.
bool isTripActiveFor(Map<String, dynamic>? busData, String driverId) {
  if (busData == null) return false;
  final bus = BusRecord(id: '', data: busData);
  return bus.assignedDriverId == driverId &&
      DriverTripState.fromMap(bus.tracking).isRunningFor(driverId);
}

/// Emits once when the server ends the trip: an administrator stopped it, the
/// bus was reassigned or deleted, or the driver was signed out.
///
/// Cached data is ignored because it can predate the start of the trip.
Stream<void> watchTripEndedRemotely({
  required TrackingStore store,
  required String busId,
  required String driverId,
}) {
  // A controller is used instead of async*, because cancelling an async*
  // stream waits for its next event, which may never come while offline.
  late final StreamController<void> ended;
  StreamSubscription<BusSnapshot>? busSub;

  void end() {
    if (ended.isClosed) return;
    ended.add(null);
    unawaited(busSub?.cancel());
    unawaited(ended.close());
  }

  ended = StreamController<void>(
    onListen: () {
      busSub = store
          .watchBus(busId)
          .listen(
            (snapshot) {
              if (!snapshot.isFromCache &&
                  !isTripActiveFor(snapshot.data, driverId)) {
                end();
              }
            },
            onError: (Object error, StackTrace stackTrace) {
              final isSignedOut =
                  error is FirebaseException &&
                  (error.code == 'permission-denied' ||
                      error.code == 'unauthenticated');
              if (isSignedOut) {
                end();
              } else if (!ended.isClosed) {
                ended.addError(error, stackTrace);
              }
            },
          );
    },
    onCancel: () => busSub?.cancel(),
  );
  return ended.stream;
}
