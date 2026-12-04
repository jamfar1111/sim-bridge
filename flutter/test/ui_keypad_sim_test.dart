// Widget tests for the keypad dialing on the default SIM
// (EasyCall parity, review 2026-12-04 §2-8): the keypad reads the
// saved default SIM and dials on it; with no saved SIM the dial
// carries no `sub` (the phone's own default).
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/ui/ui.dart';

Future<void> pumpKeypad(WidgetTester tester, AppModel model) async {
  await tester.pumpWidget(SimBridgeApp(model: model));
  await tester.pump();
  await tester.tap(find.text('شماره‌گیر'));
  await tester.pump();
}

Future<void> dialNumber(WidgetTester tester, String number) async {
  for (final d in number.split('')) {
    await tester.tap(find.byKey(ValueKey('key-$d')));
    await tester.pump();
  }
  await tester.tap(find.byKey(const ValueKey('keypad-call')));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() {
    DefaultSimPreference.debugStore = MemoryDefaultSimStore();
  });

  group('keypad default SIM', () {
    testWidgets('dials on the saved default SIM',
        (WidgetTester tester) async {
      await DefaultSimPreference.save(2);
      final model = AppModel.demo();
      await pumpKeypad(tester, model);
      await dialNumber(tester, '9121234567');
      expect(model.callScreen, isNotNull);
      expect(model.callScreen!.num, '9121234567');
      expect(model.callScreen!.sub, 2);
      expect(find.byKey(const ValueKey('keypad-display')), findsOneWidget);
      await tester.pump(const Duration(seconds: 3)); // drain timers
    });

    testWidgets('no saved SIM dials with no sub',
        (WidgetTester tester) async {
      final model = AppModel.demo();
      await pumpKeypad(tester, model);
      await dialNumber(tester, '9121234567');
      expect(model.callScreen, isNotNull);
      expect(model.callScreen!.sub, isNull);
      await tester.pump(const Duration(seconds: 3)); // drain timers
    });
  });

  group('Link tab audio test entry', () {
    testWidgets('Link tab shows the audio test card',
        (WidgetTester tester) async {
      final model = AppModel.demo();
      await tester.pumpWidget(SimBridgeApp(model: model));
      await tester.pump();
      await tester.tap(find.text('اتصال'));
      await tester.pump();
      // The entry sits below the log card: scroll it into view.
      for (var i = 0; i < 10; i++) {
        if (find.text('تست صدا').evaluate().isNotEmpty) break;
        await tester.dragFrom(
            const Offset(400, 300), const Offset(0, -500));
        await tester.pumpAndSettle();
      }
      expect(find.text('تست صدا'), findsOneWidget);
      await tester.tap(find.text('تست صدا'));
      await tester.pumpAndSettle();
      // The entry opens the test screen.
      expect(find.text('پخش بوق (CUE_PLAYED)'), findsOneWidget);
    });
  });
}
