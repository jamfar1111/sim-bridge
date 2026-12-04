// Widget tests for the paired-devices screen (EasyCall parity,
// review 2026-12-04 §2-5): list rendering from the KeyStore list
// API, per-device forget with confirmation, and the empty state.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/protocol/crypto.dart';
import 'package:sim_bridge/src/ui/devices_view.dart';

PairedDeviceDisplay device(
  String name,
  String fingerprint, {
  DateTime? pairedAt,
  DateTime? lastSeenAt,
}) =>
    PairedDeviceDisplay(
      name: name,
      kind: 'iphone',
      keyFingerprint: fingerprint,
      pairedAt: pairedAt,
      lastSeenAt: lastSeenAt,
    );

Future<void> pumpDevices(
  WidgetTester tester,
  List<PairedDeviceDisplay> devices,
  ValueChanged<PairedDeviceDisplay> onForget,
) async {
  await tester.pumpWidget(
    MaterialApp(
      home: DevicesView(devices: devices, onForget: onForget),
    ),
  );
  await tester.pump();
}

void main() {
  group('PairedDeviceDisplay.fromCentral', () {
    test('takes name/kind and a short key fingerprint', () {
      final central = PairedCentral(
        List<int>.generate(65, (i) => i),
        name: 'آیفون فرهاد',
        kind: 'iphone',
      );
      final display = PairedDeviceDisplay.fromCentral(central);
      expect(display.name, 'آیفون فرهاد');
      expect(display.kindLabelFa, 'آیفون');
      expect(display.keyFingerprint, '00010203');
      // No dates were passed, so none are recorded.
      expect(display.pairedAt, isNull);
      expect(display.lastSeenAt, isNull);
    });

    test('carries paired date and last seen when the store has them', () {
      final central = PairedCentral(
        List<int>.generate(65, (i) => i),
        name: 'آیفون فرهاد',
        kind: 'iphone',
        pairedAt: DateTime(2026, 11, 30),
        lastSeen: DateTime(2026, 12, 4),
      );
      final display = PairedDeviceDisplay.fromCentral(central);
      expect(display.pairedAt, DateTime(2026, 11, 30));
      expect(display.lastSeenAt, DateTime(2026, 12, 4));
    });

    test('unknown kinds fall back to a generic label', () {
      const display =
          PairedDeviceDisplay(name: 'X', kind: 'watch');
      expect(display.kindLabelFa, 'دستگاه');
    });
  });

  group('DevicesView', () {
    testWidgets('lists devices with kind, key id and dates',
        (WidgetTester tester) async {
      await pumpDevices(
        tester,
        [
          device(
            'آیفون فرهاد',
            'a1b2c3d4',
            pairedAt: DateTime(2026, 11, 30),
            lastSeenAt: DateTime(2026, 12, 4),
          ),
          device('آیفون سارا', 'e5f6a7b8'),
        ],
        (_) {},
      );
      expect(find.text('آیفون فرهاد'), findsOneWidget);
      expect(find.text('آیفون سارا'), findsOneWidget);
      expect(
        find.text(
          'آیفون · کلید: a1b2c3d4 · جفت‌شده: 2026/11/30 · آخرین اتصال: 2026/12/4',
        ),
        findsOneWidget,
      );
      expect(find.text('آیفون · کلید: e5f6a7b8'), findsOneWidget);
      // The stale "dates are not stored" footnote is gone.
      expect(
        find.text('تاریخ جفت‌سازی و آخرین اتصال دستگاه‌ها هنوز ذخیره نمی‌شود.'),
        findsNothing,
      );
    });

    testWidgets('forget asks first, then calls onForget for that device',
        (WidgetTester tester) async {
      PairedDeviceDisplay? forgotten;
      await pumpDevices(
        tester,
        [device('آیفون فرهاد', 'a1b2c3d4'), device('آیفون سارا', 'e5f6a7b8')],
        (d) => forgotten = d,
      );

      await tester.tap(find.byKey(const ValueKey('device-forget-e5f6a7b8')));
      await tester.pumpAndSettle();
      expect(find.text('فراموش کردن دستگاه؟'), findsOneWidget);
      expect(forgotten, isNull);

      await tester.tap(find.byKey(const ValueKey('device-forget-confirm')));
      await tester.pump();
      expect(forgotten?.name, 'آیفون سارا');
    });

    testWidgets('cancelling forget calls nothing',
        (WidgetTester tester) async {
      var called = false;
      await pumpDevices(
        tester,
        [device('آیفون فرهاد', 'a1b2c3d4')],
        (_) => called = true,
      );
      await tester.tap(find.byKey(const ValueKey('device-forget-a1b2c3d4')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('لغو'));
      await tester.pump();
      expect(called, isFalse);
    });

    testWidgets('empty list shows the empty state',
        (WidgetTester tester) async {
      await pumpDevices(tester, [], (_) {});
      expect(find.text('دستگاهی جفت نشده است'), findsOneWidget);
      expect(find.byIcon(Icons.phonelink_off), findsOneWidget);
    });
  });
}
