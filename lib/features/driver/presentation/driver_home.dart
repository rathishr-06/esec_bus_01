import 'dart:async';

import 'package:esec_bus/features/authentication/presentation/login.dart';
import 'package:flutter/material.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:geolocator/geolocator.dart';
import 'package:esec_bus/core/services/auth_service.dart';
import 'package:esec_bus/features/tracking/services/driver_tracking_service.dart';
import 'package:esec_bus/features/tracking/services/emergency_sos_service.dart';
import 'package:esec_bus/features/tracking/services/trip_lifecycle.dart';
import 'package:esec_bus/features/tracking/services/trip_start_validator.dart';
import 'package:esec_bus/core/services/session.dart';
import 'package:esec_bus/smartsync/models/location_sample.dart';
import 'package:esec_bus/shared/widgets/app_metric_tile.dart';
import 'package:esec_bus/shared/widgets/app_page_header.dart';
import 'package:esec_bus/shared/widgets/app_surface.dart';
import 'package:esec_bus/shared/widgets/status_badge.dart';

class DriverHome extends StatefulWidget {
  const DriverHome({super.key});

  @override
  State<DriverHome> createState() => _DriverHomeState();
}

class _DriverHomeState extends State<DriverHome> {
  bool _isLoadingAssignment = true;
  bool _isTripActionLoading = false;
  bool _isSendingSos = false;
  bool _isLoggingOut = false;

  /// The trip is active on the server but this phone is not sending GPS.
  bool _isTrackingInterrupted = false;
  int _undeliveredSosCount = 0;
  StreamSubscription<DriverTripState>? _tripStateSub;

  DriverBusAssignment? _assignedBus;
  DriverTripState _tripState = const DriverTripState(
    isRunning: false,
    status: "stopped",
  );
  String? _assignmentError;

  bool get isTripStarted => _tripState.isRunning;
  bool get _isTripControlledByAnotherDriver =>
      _tripState.isRunning &&
      _tripState.driverId != null &&
      _tripState.driverId != Session.userId;

  @override
  void initState() {
    super.initState();
    _loadAssignedBus();
  }

  Future<void> _loadAssignedBus() async {
    final driverId = Session.userId;
    if (driverId == null) {
      setState(() {
        _assignmentError = "Driver session not found";
        _isLoadingAssignment = false;
      });
      return;
    }

    try {
      setState(() {
        _assignmentError = null;
        _isLoadingAssignment = true;
      });

      final assignment = await DriverTrackingService.getAssignedBus(driverId);

      if (!mounted) return;

      if (assignment == null) {
        setState(() {
          _assignmentError = "No bus assigned to this driver";
          _isLoadingAssignment = false;
        });
        return;
      }

      final trip = DriverTripState.fromMap(assignment.bus.tracking);
      final action = driverSessionAction(
        trip: trip,
        driverId: driverId,
        isServiceRunning: await FlutterBackgroundService().isRunning(),
      );
      if (action == DriverSessionAction.stopLeftoverTracking) {
        await _stopBackgroundTracking();
      }

      if (!mounted) return;

      setState(() {
        _assignedBus = assignment;
        _tripState = trip;
        _isTrackingInterrupted = action == DriverSessionAction.askDriver;
        _isLoadingAssignment = false;
      });

      _listenTripState(assignment.busId);

      if (action == DriverSessionAction.continueTrip) {
        // Android may have restarted the service without its trip details.
        // Repeating the command is harmless when tracking is already running.
        final isTracking = await _restartBackgroundTracking(assignment.busId);
        if (mounted) setState(() => _isTrackingInterrupted = !isTracking);
      } else if (action == DriverSessionAction.askDriver) {
        await _askToResumeTrip();
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _assignmentError = "Unable to load assigned bus";
        _isLoadingAssignment = false;
      });
    }
  }

  void _listenTripState(String busId) {
    _tripStateSub?.cancel();
    _tripStateSub = DriverTrackingService.watchTripState(busId).listen((state) {
      if (!mounted) return;

      setState(() {
        _tripState = state;
        if (!state.isRunning) _isTrackingInterrupted = false;
      });
    });
  }

  Future<void> _askToResumeTrip() async {
    final resume = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text("Trip still active"),
        content: const Text(
          "Your last trip was not stopped, but this phone is no longer sending GPS. Resume it only if you are still driving this trip.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("End trip"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("Resume trip"),
          ),
        ],
      ),
    );
    if (!mounted || resume == null) return;
    await (resume ? _resumeTracking() : _stopTrip());
  }

  Future<void> _resumeTracking() async {
    final busId = _assignedBus?.busId;
    if (busId == null) return;

    setState(() => _isTripActionLoading = true);
    try {
      final isTracking =
          await _ensureLocationPermission() &&
          await _restartBackgroundTracking(busId);
      if (!mounted) return;
      setState(() => _isTrackingInterrupted = !isTracking);
      _showMessage(
        isTracking
            ? "Live GPS resumed"
            : "Live GPS is still off. Check location settings and try again.",
      );
    } catch (error) {
      if (mounted) _showMessage("Unable to resume live GPS: $error");
    } finally {
      if (mounted) setState(() => _isTripActionLoading = false);
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  Future<bool> _ensureLocationPermission() async {
    bool serviceEnabled = await Geolocator.isLocationServiceEnabled();
    if (!serviceEnabled) {
      if (!mounted) return false;
      final shouldOpenSettings = await _showGpsRequiredDialog();
      if (shouldOpenSettings == true) {
        await Geolocator.openLocationSettings();
      }
      return false;
    }

    LocationPermission permission = await Geolocator.checkPermission();
    if (permission == LocationPermission.denied) {
      permission = await Geolocator.requestPermission();
    }

    if (permission == LocationPermission.denied ||
        permission == LocationPermission.deniedForever) {
      if (!mounted) return false;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Location permission denied")),
      );
      return false;
    }

    return true;
  }

  Future<bool> _sendCurrentLocation(
    Position position, {
    bool markTripStarted = false,
  }) async {
    final busId = _assignedBus?.busId;
    final driverId = Session.userId;

    if (busId == null || driverId == null) {
      throw StateError("Driver bus assignment is missing");
    }

    final result = await DriverTrackingService.updateLiveLocation(
      busId: busId,
      driverId: driverId,
      latitude: position.latitude,
      longitude: position.longitude,
      speedMetersPerSecond: position.speed,
      headingDegrees: position.heading,
      accuracyMeters: position.accuracy,
      capturedAt: position.timestamp,
      markTripStarted: markTripStarted,
    );

    debugPrint(
      "GPS Updated for $busId: ${position.latitude}, ${position.longitude}",
    );
    return result.wroteLiveLocation;
  }

  Future<void> _startTrip() async {
    final assignedBus = _assignedBus;
    if (assignedBus == null) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text("No assigned bus found")));
      return;
    }

    setState(() => _isTripActionLoading = true);

    try {
      final hasPermission = await _ensureLocationPermission();
      if (!hasPermission) return;

      final isBusActive = await DriverTrackingService.isAssignedBusActive(
        assignedBus.busId,
      );
      if (!isBusActive) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text("Assigned bus is inactive")),
        );
        return;
      }

      final position = await Geolocator.getCurrentPosition(
        desiredAccuracy: LocationAccuracy.high,
      );
      final validation = TripStartValidator().validate(
        bus: assignedBus.bus,
        driverId: Session.userId ?? '',
        currentLocation: LocationSample(
          latitude: position.latitude,
          longitude: position.longitude,
          accuracyMeters: position.accuracy,
          capturedAt: position.timestamp,
        ),
      );
      if (!validation.canStart) {
        if (!mounted) return;
        _showTripStartValidationMessage(validation);
        return;
      }

      final locationWritten = await _sendCurrentLocation(
        position,
        markTripStarted: true,
      );
      if (!locationWritten) {
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              "Trip could not be activated. Check your network and try again.",
            ),
          ),
        );
        return;
      }
      final backgroundTrackingStarted = await _startBackgroundTracking(
        assignedBus.busId,
      );
      if (!backgroundTrackingStarted) {
        await _endTrip(assignedBus.busId, Session.userId ?? '');
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text(
              'Live GPS service did not start. Please try starting the trip again.',
            ),
          ),
        );
        return;
      }

      if (!mounted) return;

      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(_tripStartedMessage(validation))));
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text("Unable to start trip: $e")));
    } finally {
      if (mounted) setState(() => _isTripActionLoading = false);
    }
  }

  void _showTripStartValidationMessage(TripStartValidationResult validation) {
    final message = switch (validation.status) {
      TripStartValidationStatus.assignmentMismatch => "Your driver assignment does not match this bus. Contact the transport administrator.",
      TripStartValidationStatus.missingStartPoint =>
        "The assigned route's first stop has no GPS coordinates.",
      TripStartValidationStatus.invalidCurrentLocation =>
        "Unable to verify your current GPS location. Please try again.",
      TripStartValidationStatus.outsideStartRadius =>
        "Distance to ${validation.startStopName ?? 'the first stop'}: "
            "${_formatDistance(validation.distanceToStartMeters)}.",
      TripStartValidationStatus.eligible => "Trip is ready to start.",
    };
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }

  String _tripStartedMessage(TripStartValidationResult validation) {
    return switch (validation.status) {
      TripStartValidationStatus.outsideStartRadius =>
        "Trip Started - Live GPS Enabled. "
            "${validation.startStopName ?? 'First stop'} is "
            "${_formatDistance(validation.distanceToStartMeters)} away.",
      TripStartValidationStatus.missingStartPoint => "Trip Started - Live GPS Enabled. First-stop distance is not configured.",
      _ => "Trip Started - Live GPS Enabled",
    };
  }

  String _formatDistance(double? distanceMeters) {
    if (distanceMeters == null) return "unknown";
    if (distanceMeters < 1000) return "${distanceMeters.ceil()} m";
    return "${(distanceMeters / 1000).toStringAsFixed(2)} km";
  }

  Future<bool?> _showGpsRequiredDialog() {
    return showDialog<bool>(
      context: context,
      builder: (context) {
        return AlertDialog(
          title: const Text("Turn on GPS"),
          content: const Text(
            "Live bus tracking needs your phone GPS to be turned on before starting the trip.",
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text("Cancel"),
            ),
            ElevatedButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text("Turn On GPS"),
            ),
          ],
        );
      },
    );
  }

  Future<void> _stopTrip() async {
    if (_isTripControlledByAnotherDriver) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Trip is active from another driver")),
      );
      return;
    }

    setState(() => _isTripActionLoading = true);

    try {
      final busId = _assignedBus?.busId;
      final driverId = Session.userId;
      if (busId == null || driverId == null) return;

      final status = await _endTrip(busId, driverId);
      if (!mounted) return;

      _showMessage(
        status == TripStopStatus.confirmed ? "Trip Stopped" : "Live GPS is off. The trip will show as stopped once this phone is back online.",
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text("Unable to stop trip: $e")));
    } finally {
      if (mounted) setState(() => _isTripActionLoading = false);
    }
  }

  Future<TripStopStatus> _endTrip(String busId, String driverId) {
    return stopTripSafely(
      stopLocalTracking: _stopBackgroundTracking,
      recordStop: () =>
          DriverTrackingService.stopTrip(busId: busId, driverId: driverId),
    );
  }

  Future<void> _sendSos() async {
    final busId = _assignedBus?.busId;
    final driverId = Session.userId;
    if (busId == null || driverId == null) return;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text("Send emergency SOS?"),
        content: const Text(
          "Your location and assigned bus will be sent to the administrators.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("Cancel"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("Send SOS"),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;

    setState(() => _isSendingSos = true);
    try {
      final location = await resolveSosLocation(
        current: () async => _sampleFrom(
          await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.high,
          ),
        ),
        lastKnown: () async =>
            _sampleFrom(await Geolocator.getLastKnownPosition()),
      );
      final receipt = await EmergencySosService().send(
        busId: busId,
        driverId: driverId,
        location: location,
      );
      if (receipt.status == SosStatus.waitingForNetwork) {
        _undeliveredSosCount++;
        unawaited(_reportLateSos(receipt));
      }
      if (!mounted) return;

      if (receipt.status == SosStatus.accepted) {
        await _showSosDialog(
          title: "SOS recorded",
          message:
              "Your SOS${location == null ? " (without a location)" : ""} is now in the administrator alerts. Nobody has confirmed seeing it yet, so also call the transport office or emergency services if you need help now.",
        );
      } else {
        await _showSosDialog(
          title: "SOS not delivered yet",
          message: "There is no connection, so nobody has been alerted. The SOS will be sent when this phone is back online. Call the transport office or emergency services now.",
        );
      }
    } catch (error) {
      debugPrint('SOS failed: $error');
      if (!mounted) return;
      await _showSosDialog(
        title: "SOS was not sent",
        message: "Nobody has been alerted. Call the transport office or emergency services now, then try again.",
      );
    } finally {
      if (mounted) setState(() => _isSendingSos = false);
    }
  }

  Future<void> _reportLateSos(SosReceipt receipt) async {
    String message;
    try {
      await receipt.accepted;
      message = "Your SOS has now reached the administrator alerts.";
    } catch (error) {
      debugPrint('Delayed SOS failed: $error');
      message = "Your SOS could not be sent. Call the transport office.";
    }
    _undeliveredSosCount--;
    if (mounted) _showMessage(message);
  }

  Future<void> _showSosDialog({
    required String title,
    required String message,
  }) {
    return showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(context),
            child: const Text("OK"),
          ),
        ],
      ),
    );
  }

  LocationSample? _sampleFrom(Position? position) {
    if (position == null) return null;
    return LocationSample(
      latitude: position.latitude,
      longitude: position.longitude,
      accuracyMeters: position.accuracy,
      capturedAt: position.timestamp,
    );
  }

  Future<bool> _startBackgroundTracking(String busId) async {
    final driverId = Session.userId;
    if (driverId == null) return false;

    final service = FlutterBackgroundService();
    final commandReady = Completer<void>();
    final started = Completer<bool>();
    final failed = Completer<String>();

    late final StreamSubscription<Map<String, dynamic>?> readySub;
    late final StreamSubscription<Map<String, dynamic>?> startedSub;
    late final StreamSubscription<Map<String, dynamic>?> errorSub;

    readySub = service.on('trackingReady').listen((event) {
      if (!commandReady.isCompleted) commandReady.complete();
    });
    startedSub = service.on('trackingStarted').listen((event) {
      if (_backgroundEventMatches(event, busId, driverId) &&
          !started.isCompleted) {
        started.complete(true);
      }
    });
    errorSub = service.on('trackingError').listen((event) {
      if (_backgroundEventMatches(event, busId, driverId) &&
          !failed.isCompleted) {
        final message = event?['message'];
        failed.complete(
          message is String && message.isNotEmpty
              ? message
              : 'Live GPS service reported an unknown error.',
        );
      }
    });

    try {
      final isRunning = await service.isRunning();
      if (!isRunning) {
        final startedService = await service.startService();
        if (!startedService) {
          throw StateError('Unable to start the live GPS service.');
        }
        await commandReady.future.timeout(const Duration(seconds: 10));
      }

      // The background isolate has registered its command listener before it
      // sends trackingReady. This prevents the first command from being lost.
      service.invoke('startTracking', {'busId': busId, 'driverId': driverId});

      final acknowledged = await Future.any<bool>([
        started.future,
        failed.future.then<bool>((message) => throw StateError(message)),
      ]).timeout(const Duration(seconds: 15));
      return acknowledged;
    } catch (error) {
      debugPrint('Unable to start background tracking: $error');
      return false;
    } finally {
      await readySub.cancel();
      await startedSub.cancel();
      await errorSub.cancel();
    }
  }

  /// Shuts the service down after a failure. It remembers setup errors, so a
  /// later attempt has to begin with a new one.
  Future<bool> _restartBackgroundTracking(String busId) async {
    final isTracking = await _startBackgroundTracking(busId);
    if (!isTracking) await _stopBackgroundTracking();
    return isTracking;
  }

  bool _backgroundEventMatches(
    Map<String, dynamic>? event,
    String busId,
    String driverId,
  ) {
    return event?['busId'] == busId && event?['driverId'] == driverId;
  }

  Future<void> _stopBackgroundTracking() async {
    FlutterBackgroundService().invoke("stopTracking");
  }

  Future<void> _logout() async {
    final driverId = Session.userId;
    final busId = _assignedBus?.busId;
    setState(() => _isLoggingOut = true);

    try {
      var isStopConfirmed = true;
      if (busId != null &&
          driverId != null &&
          _tripState.isRunningFor(driverId)) {
        try {
          isStopConfirmed =
              await _endTrip(busId, driverId) == TripStopStatus.confirmed;
        } catch (error) {
          debugPrint('Unable to record the end of the trip: $error');
          isStopConfirmed = false;
        }
      } else if (await FlutterBackgroundService().isRunning()) {
        // The trip may be unknown here, but GPS must never outlive the login.
        await _stopBackgroundTracking();
      }

      if (!mounted) return;
      final hasUndeliveredSos = _undeliveredSosCount > 0;
      if ((!isStopConfirmed || hasUndeliveredSos) &&
          !await _confirmOfflineLogout(hasUndeliveredSos: hasUndeliveredSos)) {
        return;
      }

      await AuthService.logout();
      if (!mounted) return;

      Navigator.pushAndRemoveUntil(
        context,
        MaterialPageRoute(builder: (_) => const LoginPage()),
        (route) => false,
      );
    } finally {
      if (mounted) setState(() => _isLoggingOut = false);
    }
  }

  /// Firestore keeps unsent changes per account, so signing out holds them
  /// back until the same driver signs in again.
  Future<bool> _confirmOfflineLogout({required bool hasUndeliveredSos}) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(
          hasUndeliveredSos
              ? "SOS not delivered yet"
              : "Trip end not confirmed",
        ),
        content: Text(
          hasUndeliveredSos
              ? "If you log out now, your SOS will not be sent until you sign in again on this phone."
              : "Live GPS is off, but the server has not confirmed the end of your trip. If you log out now, it may show as active until you sign in again.",
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text("Log out anyway"),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text("Stay signed in"),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  @override
  void dispose() {
    _tripStateSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!Session.isDriver) {
      return const Scaffold(
        body: Center(
          child: Text("Unauthorized Access", style: TextStyle(fontSize: 16)),
        ),
      );
    }

    if (_isLoadingAssignment) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    if (_assignmentError != null) {
      return Scaffold(
        appBar: AppBar(
          title: const Text(
            "Driver Dashboard",
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          actions: [
            IconButton(
              icon: const Icon(Icons.logout),
              onPressed: _isLoggingOut ? null : _logout,
            ),
          ],
        ),
        body: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.directions_bus, size: 48, color: Colors.grey),
                const SizedBox(height: 12),
                Text(
                  _assignmentError!,
                  textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 16),
                ),
                const SizedBox(height: 20),
                ElevatedButton.icon(
                  onPressed: _loadAssignedBus,
                  icon: const Icon(Icons.refresh),
                  label: const Text("Retry"),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final bus = _assignedBus;
    final busNo = bus?.busNo ?? "Bus";
    final routeName = bus?.routeName ?? "-";
    final routeNo = bus?.routeNo ?? "";

    return Scaffold(
      appBar: AppBar(
        title: const Text("Driver Dashboard"),
        actions: [
          IconButton(
            icon: const Icon(Icons.logout),
            onPressed: _isLoggingOut ? null : _logout,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        children: [
          AppPageHeader(
            title: "Trip Control",
            subtitle: "Start live GPS only when your assigned bus is ready.",
            icon: Icons.route_outlined,
            trailing: [
              StatusBadge(
                text: _tripStatusText(),
                color: isTripStarted ? Colors.white : Colors.white70,
              ),
            ],
          ),
          const SizedBox(height: 16),
          AppSurface(
            child: Row(
              children: [
                Container(
                  height: 54,
                  width: 54,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary
                        .withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Icon(
                    Icons.directions_bus_filled_outlined,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        busNo,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        "$routeNo - $routeName",
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: AppMetricTile(
                  label: "Trip",
                  value: _tripStatusText(),
                  icon: isTripStarted
                      ? Icons.play_circle_outline
                      : Icons.pause_circle_outline,
                  color: isTripStarted ? Colors.green : Colors.red,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: AppMetricTile(
                  label: "GPS",
                  value: !isTripStarted
                      ? "Idle"
                      : _isTrackingInterrupted
                      ? "Interrupted"
                      : "Active",
                  icon: Icons.gps_fixed_outlined,
                  color: Theme.of(context).colorScheme.secondary,
                ),
              ),
            ],
          ),
          const SizedBox(height: 16),
          AppSurface(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      isTripStarted ? Icons.radio_button_checked : Icons.circle,
                      color: isTripStarted ? Colors.green : Colors.red,
                      size: 18,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        isTripStarted && _isTrackingInterrupted
                            ? "This trip is active, but this phone is not sending GPS."
                            : isTripStarted
                            ? "Live GPS is being sent for your assigned bus."
                            : "Trip is stopped. Start only when the bus begins moving.",
                        style: Theme.of(context).textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                if (isTripStarted && _isTrackingInterrupted) ...[
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _isTripActionLoading ? null : _resumeTracking,
                      icon: const Icon(Icons.gps_fixed),
                      label: const Text("Resume live GPS"),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                SizedBox(
                  width: double.infinity,
                  height: 58,
                  child: ElevatedButton(
                    onPressed: _isTripActionLoading
                        ? null
                        : _isTripControlledByAnotherDriver
                        ? null
                        : isTripStarted
                        ? _stopTrip
                        : _startTrip,
                    style: ElevatedButton.styleFrom(
                      backgroundColor: isTripStarted
                          ? Colors.red
                          : Colors.green,
                      foregroundColor: Colors.white,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(18),
                      ),
                    ),
                    child: _isTripActionLoading
                        ? const SizedBox(
                            width: 22,
                            height: 22,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : Text(
                            isTripStarted ? "Stop Trip" : "Start Trip",
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: _isSendingSos ? null : _sendSos,
                    icon: const Icon(Icons.sos_rounded),
                    label: Text(
                      _isSendingSos ? "Sending SOS..." : "Emergency SOS",
                    ),
                    style: OutlinedButton.styleFrom(
                      foregroundColor: Colors.red,
                      side: const BorderSide(color: Colors.red),
                    ),
                  ),
                ),
                const SizedBox(height: 14),
                Text(
                  _isTripControlledByAnotherDriver
                      ? "This trip is controlled by another driver account."
                      : "Students assigned to this bus will see live updates after the trip starts.",
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String _tripStatusText() {
    if (_isTripControlledByAnotherDriver) return "Running by another driver";
    if (_tripState.status == "running") return "Running";
    if (_tripState.status == "stopped") return "Stopped";
    return "Not Started";
  }
}
