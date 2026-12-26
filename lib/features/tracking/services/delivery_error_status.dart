import 'dart:async';

import 'package:firebase_core/firebase_core.dart';

/// Maps a failed tracking write to the status codes understood by the delivery
/// module, so that a rejected write is not mistaken for a lost connection.
int deliveryStatusCodeFor(Object error) {
  if (error is TimeoutException) return 408;
  // Raised when the signed-in account is not the driver being tracked.
  if (error is StateError) return 401;
  if (error is! FirebaseException) return 0;

  return switch (error.code) {
    'network-request-failed' => 0,
    'unauthenticated' ||
    'user-disabled' ||
    'user-not-found' ||
    'user-token-expired' ||
    'invalid-user-token' => 401,
    'permission-denied' => 403,
    'invalid-argument' || 'failed-precondition' || 'not-found' => 400,
    'deadline-exceeded' => 408,
    'resource-exhausted' => 429,
    _ => 503,
  };
}
