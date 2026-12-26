import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:esec_bus/core/services/notification_service.dart';
import 'package:esec_bus/main.dart' as app;
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/material.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final firebase = await Firebase.initializeApp();
  if (firebase.options.projectId != 'demo-busbuddy') {
    throw StateError('Use the demo Android configuration in the smoke guide.');
  }
  await FirebaseAuth.instance.useAuthEmulator('10.0.2.2', 9099);
  FirebaseFirestore.instance.useFirestoreEmulator('10.0.2.2', 8089);
  await NotificationService.initialize();
  await app.initializeService();
  runApp(const app.BusBuddyApp());
}
