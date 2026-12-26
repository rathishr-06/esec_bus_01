import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'package:esec_bus/core/firebase/firestore_schema.dart';

class BusSnapshot {
  /// Null when the bus document does not exist.
  final Map<String, dynamic>? data;
  final bool isFromCache;

  const BusSnapshot({required this.data, required this.isFromCache});
}

/// Firestore operations used while a trip is running. Keeping them behind one
/// interface lets delivery failures be reproduced in unit tests.
///
/// Firestore stores every write on the device first. The returned futures
/// complete only when the server accepts the write, so they stay pending while
/// the phone is offline.
abstract class TrackingStore {
  Future<Map<String, dynamic>?> readBus(String busId);

  Stream<BusSnapshot> watchBus(String busId);

  Future<void> updateBus(String busId, Map<String, dynamic> changes);

  Future<void> createEmergency(String eventId, Map<String, dynamic> data);

  Future<void> mergeRuntime(String busId, Map<String, dynamic> data);
}

class FirestoreTrackingStore implements TrackingStore {
  const FirestoreTrackingStore();

  FirebaseFirestore get _firestore => FirebaseFirestore.instance;

  DocumentReference<Map<String, dynamic>> _bus(String busId) =>
      _firestore.collection(FirestoreCollections.buses).doc(busId);

  @override
  Future<Map<String, dynamic>?> readBus(String busId) async =>
      (await _bus(busId).get()).data();

  @override
  Stream<BusSnapshot> watchBus(String busId) => _bus(busId).snapshots().map(
    (snapshot) => BusSnapshot(
      data: snapshot.data(),
      isFromCache: snapshot.metadata.isFromCache,
    ),
  );

  @override
  Future<void> updateBus(String busId, Map<String, dynamic> changes) =>
      _bus(busId).update(changes);

  @override
  Future<void> createEmergency(String eventId, Map<String, dynamic> data) =>
      _firestore
          .collection(FirestoreCollections.emergencies)
          .doc(eventId)
          .set(data);

  @override
  Future<void> mergeRuntime(String busId, Map<String, dynamic> data) =>
      _firestore
          .collection(FirestoreCollections.smartSyncRuntime)
          .doc(busId)
          .set(data, SetOptions(merge: true));
}

typedef DriverCredential = ({String uid, String token});

/// Returns the signed-in driver, or null when nobody is signed in.
typedef DriverCredentialLoader = Future<DriverCredential?> Function();

Future<DriverCredential?> loadFirebaseDriverCredential() async {
  final user = FirebaseAuth.instance.currentUser;
  final token = await user?.getIdToken();
  if (user == null || token == null) return null;
  return (uid: user.uid, token: token);
}
