import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'package:esec_bus/features/tracking/services/tracking_store.dart';
import 'package:esec_bus/smartsync/models/location_sample.dart';

enum SosStatus {
  /// The server has stored the SOS.
  accepted,

  /// The SOS is stored on this phone only. Firestore sends it when the phone
  /// reconnects, so nobody has been alerted yet.
  waitingForNetwork,
}

class SosReceipt {
  final String eventId;
  final SosStatus status;

  /// Completes when the server stores the SOS, or fails if it is rejected.
  final Future<void> accepted;

  const SosReceipt({
    required this.eventId,
    required this.status,
    required this.accepted,
  });
}

/// Raises an SOS independently of location syncing. An SOS is never queued,
/// delayed or dropped by the tracking engine, and needs neither an active trip
/// nor a GPS fix.
class EmergencySosService {
  final TrackingStore _store;
  final String? Function() _signedInUserId;
  final DateTime Function() _now;
  final Duration confirmationTimeout;

  EmergencySosService({
    TrackingStore store = const FirestoreTrackingStore(),
    String? Function()? signedInUserId,
    DateTime Function()? now,
    this.confirmationTimeout = const Duration(seconds: 10),
  }) : _store = store,
       _signedInUserId =
           signedInUserId ?? (() => FirebaseAuth.instance.currentUser?.uid),
       _now = now ?? DateTime.now;

  /// Throws when the SOS was rejected and will not be sent.
  Future<SosReceipt> send({
    required String busId,
    required String driverId,
    LocationSample? location,
  }) async {
    if (_signedInUserId() != driverId) {
      throw StateError('Authenticated driver identity is required');
    }

    final triggeredAt = _now();
    final eventId = 'sos-$busId-${triggeredAt.microsecondsSinceEpoch}';
    final accepted = _store.createEmergency(eventId, {
      'eventId': eventId,
      'busId': busId,
      'driverId': driverId,
      'type': 'sos',
      'priority': 'critical',
      'status': 'active',
      'acknowledged': false,
      'cleared': false,
      if (location != null)
        'location': {
          'latitude': location.latitude,
          'longitude': location.longitude,
          'capturedAt': Timestamp.fromDate(location.capturedAt),
        },
      // createdAt is set on arrival, which can be long after the button press.
      'triggeredAt': Timestamp.fromDate(triggeredAt),
      'createdAt': FieldValue.serverTimestamp(),
      'updatedAt': FieldValue.serverTimestamp(),
    });

    var status = SosStatus.accepted;
    try {
      await accepted.timeout(confirmationTimeout);
    } on TimeoutException {
      status = SosStatus.waitingForNetwork;
    }
    return SosReceipt(eventId: eventId, status: status, accepted: accepted);
  }
}

/// Finds the best location available in a few seconds. Returns null rather
/// than holding up an SOS when there is no GPS fix.
Future<LocationSample?> resolveSosLocation({
  required Future<LocationSample?> Function() current,
  required Future<LocationSample?> Function() lastKnown,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final attempts = [
    (current, timeout),
    (lastKnown, const Duration(seconds: 2)),
  ];
  for (final (load, limit) in attempts) {
    try {
      final sample = await load().timeout(limit);
      if (sample != null && sample.hasValidCoordinates) return sample;
    } on Object {
      // Try the next source; an SOS without a location is still sent.
    }
  }
  return null;
}
