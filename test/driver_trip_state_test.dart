import 'package:esec_bus/features/tracking/services/driver_tracking_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('DriverTripState.isRunningFor', () {
    test('is true for the driver running the trip', () {
      final state = DriverTripState.fromMap({
        'isActive': true,
        'status': 'running',
        'driverId': 'DRV_BUS_01',
      });

      expect(state.isRunningFor('DRV_BUS_01'), isTrue);
    });

    test('is false for a trip run by another driver', () {
      final state = DriverTripState.fromMap({
        'isActive': true,
        'status': 'running',
        'driverId': 'DRV_BUS_02',
      });

      expect(state.isRunningFor('DRV_BUS_01'), isFalse);
    });

    test('is false for a stopped trip', () {
      final state = DriverTripState.fromMap({
        'isActive': false,
        'status': 'stopped',
        'driverId': 'DRV_BUS_01',
      });

      expect(state.isRunningFor('DRV_BUS_01'), isFalse);
    });
  });
}
