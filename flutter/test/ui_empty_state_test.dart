// Widget tests for the dedicated empty states (EasyCall parity,
// review 2026-12-04 §3-6): the EmptyState widget itself, and the
// empty / no-search-results states of the Recents, Contacts and
// Messages tabs. All against a real (empty) model — no phone.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/ui/ui.dart';

Future<void> pumpApp(WidgetTester tester, AppModel model) async {
  await tester.pumpWidget(SimBridgeApp(model: model));
  await tester.pump();
}

Future<void> goToTab(WidgetTester tester, String label) async {
  await tester.tap(find.text(label));
  await tester.pump();
}

void main() {
  group('EmptyState', () {
    testWidgets('renders icon, title and subtitle',
        (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: EmptyState(
              icon: Icons.message_outlined,
              title: 'پیامی نیست',
              subtitle: 'پیامک‌ها اینجا می‌آیند.',
            ),
          ),
        ),
      );
      expect(find.text('پیامی نیست'), findsOneWidget);
      expect(find.text('پیامک‌ها اینجا می‌آیند.'), findsOneWidget);
      expect(find.byIcon(Icons.message_outlined), findsOneWidget);
    });

    testWidgets('action button fires its callback',
        (WidgetTester tester) async {
      var pressed = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EmptyState(
              icon: Icons.refresh,
              title: 'خالی است',
              actionLabel: 'تلاش دوباره',
              onAction: () => pressed = true,
            ),
          ),
        ),
      );
      await tester.tap(find.text('تلاش دوباره'));
      expect(pressed, isTrue);
    });
  });

  group('tab empty states', () {
    testWidgets('recents shows its empty state',
        (WidgetTester tester) async {
      await pumpApp(tester, AppModel.real());
      expect(find.text('هنوز تماسی نیست'), findsOneWidget);
      expect(find.byIcon(Icons.call_outlined), findsOneWidget);
    });

    testWidgets('contacts shows empty, then no-results on search',
        (WidgetTester tester) async {
      await pumpApp(tester, AppModel.real());
      await goToTab(tester, 'مخاطبین');
      expect(find.text('مخاطبی نیست'), findsOneWidget);
      expect(find.byIcon(Icons.contacts_outlined), findsOneWidget);

      await tester.enterText(
          find.byKey(const ValueKey('contacts-search')), 'بی‌نام');
      await tester.pump();
      expect(find.text('نتیجه‌ای پیدا نشد'), findsOneWidget);
      expect(find.byIcon(Icons.search_off), findsOneWidget);
      expect(find.textContaining('بی‌نام'), findsWidgets);
    });

    testWidgets('messages shows its empty state',
        (WidgetTester tester) async {
      await pumpApp(tester, AppModel.real());
      await goToTab(tester, 'پیام‌ها');
      expect(find.text('پیامی نیست'), findsOneWidget);
      expect(find.byIcon(Icons.message_outlined), findsOneWidget);
    });
  });
}
