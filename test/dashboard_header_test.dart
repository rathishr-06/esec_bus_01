import 'package:esec_bus/app/theme/app_theme.dart';
import 'package:esec_bus/shared/widgets/app_page_header.dart';
import 'package:esec_bus/shared/widgets/status_badge.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('dashboard header wraps badges at large text sizes', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.lightTheme,
        home: Scaffold(
          body: SingleChildScrollView(
            child: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 300,
                child: MediaQuery(
                  data: const MediaQueryData(textScaler: TextScaler.linear(2)),
                  child: const AppPageHeader(
                    title: 'Live Tracking',
                    subtitle: 'Your assigned bus is prioritized at the top.',
                    icon: Icons.location_on,
                    trailing: [
                      StatusBadge(text: 'Assigned route', color: Colors.white),
                      StatusBadge(text: 'Trip active', color: Colors.white),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(
      tester.getTopLeft(find.text('Trip active')).dy,
      greaterThan(tester.getTopLeft(find.text('Assigned route')).dy),
    );
  });
}
