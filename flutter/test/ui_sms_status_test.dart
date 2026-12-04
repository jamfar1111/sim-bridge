// Widget tests for the SMS send-status display (EasyCall parity,
// review 2026-12-04 §2-4): status labels from the `box` field and
// the retry button on failed sends. The resend path is the model's
// `sendSms` — the same call the send box uses.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/protocol/protocol.dart';
import 'package:sim_bridge/src/ui/ui.dart';

Sms sms(int id, int box) => Sms(
      id: id,
      thread: 1,
      addr: '+989121234567',
      body: 'تست ناموفق',
      date: DateTime.now().millisecondsSinceEpoch,
      box: box,
      read: true,
    );

Future<void> pumpDemo(WidgetTester tester, AppModel model) async {
  await tester.pumpWidget(SimBridgeApp(model: model));
  await tester.pump();
}

Future<void> goToTab(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pump();
}

Future<void> openThread1(WidgetTester tester) async {
  await goToTab(tester, 'پیام‌ها');
  await tester.tap(find.byKey(const ValueKey('conversation-1')));
  await tester.pumpAndSettle();
}

void main() {
  // The send/retry paths read the default-SIM preference; use the
  // memory store so no test touches real shared preferences.
  setUp(() {
    DefaultSimPreference.debugStore = MemoryDefaultSimStore();
  });

  group('smsSendStatusLabel', () {
    test('maps every box value', () {
      expect(smsSendStatusLabel(sms(1, 1)), isNull); // inbox: no status
      expect(smsSendStatusLabel(sms(2, 2)), 'ارسال شد');
      expect(smsSendStatusLabel(sms(3, 3)), 'پیش‌نویس');
      expect(smsSendStatusLabel(sms(4, 4)), 'در حال ارسال…');
      expect(smsSendStatusLabel(sms(5, 5)), 'ارسال نشد');
      expect(smsSendStatusLabel(sms(6, 6)), 'در صف ارسال');
      expect(smsSendStatusLabel(sms(7, 99)), isNull);
    });
  });

  group('thread bubbles', () {
    testWidgets('sent bubbles show "ارسال شد", inbox bubbles show none',
        (WidgetTester tester) async {
      final model = AppModel.demo();
      await pumpDemo(tester, model);
      await openThread1(tester);
      // Demo thread 1 has three sent messages and two inbox ones.
      expect(find.text('ارسال شد'), findsNWidgets(3));
    });

    testWidgets('failed bubble shows status and retries the send',
        (WidgetTester tester) async {
      final model = AppModel.demo();
      model.applySmsBatch([sms(99, 5)], more: false);
      await pumpDemo(tester, model);
      await openThread1(tester);

      expect(find.text('ارسال نشد'), findsOneWidget);
      expect(find.byKey(const ValueKey('sms-retry-99')), findsOneWidget);
      expect(find.text('تست ناموفق'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('sms-retry-99')));
      await tester.pumpAndSettle();

      // The retry re-sends the same text: a new sent bubble appears
      // next to the failed one (the failed row stays until the next
      // sync reports it gone).
      expect(find.text('تست ناموفق'), findsNWidgets(2));
      expect(find.text('ارسال شد'), findsNWidgets(4));
      await tester.pump(const Duration(seconds: 3)); // drain timers
    });
  });
}
