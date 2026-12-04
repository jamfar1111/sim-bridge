// Widget tests for the default-SIM picker (EasyCall parity,
// review 2026-12-04 §2-8): it appears only with more than one SIM,
// and the choice persists. The picker lives on the Link tab.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/ui/ui.dart';

const twoSims = {
  'sims': [
    {'sub': 1, 'name': 'سیم ۱', 'slot': 0},
    {'sub': 2, 'name': 'سیم ۲', 'slot': 1},
  ],
  'defaultSub': 1,
  'battery': 80,
  'charging': false,
};

const oneSim = {
  'sims': [
    {'sub': 1, 'name': 'سیم ۱', 'slot': 0},
  ],
  'defaultSub': 1,
  'battery': 80,
  'charging': false,
};

AppModel pairedModel(Map<String, dynamic> status) {
  final model = AppModel.real();
  model.isPaired = true;
  model.peerName = 'Android';
  model.applyStatus(status);
  return model;
}

/// Drags the Link tab's list up until [target] is built (the tab's
/// ListView builds lazily, so below-fold cards are not in the tree
/// until scrolled into view).
Future<void> scrollDownTo(WidgetTester tester, Finder target) async {
  for (var i = 0; i < 10; i++) {
    if (target.evaluate().isNotEmpty) return;
    await tester.dragFrom(const Offset(400, 300), const Offset(0, -500));
    await tester.pumpAndSettle();
  }
  fail('never scrolled $target into view');
}

Future<void> pumpLink(WidgetTester tester, AppModel model) async {
  await tester.pumpWidget(SimBridgeApp(model: model));
  await tester.pump();
  await tester.tap(find.text('اتصال'));
  await tester.pump();
  // The picker loads its saved value asynchronously.
  await tester.pump(const Duration(milliseconds: 100));
}

void main() {
  setUp(() {
    // The preference's backing store is swapped for memory: the
    // real shared-preferences platform is not registered in tests.
    DefaultSimPreference.debugStore = MemoryDefaultSimStore();
  });

  test('DefaultSimPreference round-trips through storage', () async {
    expect(await DefaultSimPreference.load(), isNull);
    await DefaultSimPreference.save(2);
    expect(await DefaultSimPreference.load(), 2);
    await DefaultSimPreference.save(null);
    expect(await DefaultSimPreference.load(), isNull);
  });

  group('default SIM picker', () {
    testWidgets('shows with two SIMs', (WidgetTester tester) async {
      await pumpLink(tester, pairedModel(twoSims));
      await scrollDownTo(
          tester, find.byKey(const ValueKey('default-sim-picker')));
      await tester.pumpAndSettle();
      expect(find.text('سیم پیش‌فرض'), findsOneWidget);
      expect(find.byKey(const ValueKey('default-sim-picker')),
          findsOneWidget);
    });

    testWidgets('hidden with one SIM', (WidgetTester tester) async {
      await pumpLink(tester, pairedModel(oneSim));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('default-sim-picker')),
          findsNothing);
      expect(find.text('سیم پیش‌فرض'), findsNothing);
    });

    testWidgets('picking a SIM persists it', (WidgetTester tester) async {
      final model = pairedModel(twoSims);
      await pumpLink(tester, model);
      await scrollDownTo(
          tester, find.byKey(const ValueKey('default-sim-picker')));
      await tester.pumpAndSettle();
      // Fully reveal the picker before tapping it: a half-visible
      // dropdown misses the tap and its menu never opens.
      await tester.ensureVisible(
          find.byKey(const ValueKey('default-sim-picker')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('default-sim-picker')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('سیم ۲').last);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));

      expect(await DefaultSimPreference.load(), 2);
      expect(model.notice, 'سیم پیش‌فرض ذخیره شد');
      await tester.pump(const Duration(seconds: 3)); // drain notice timer
    });

    testWidgets('Link tab offers the devices screen',
        (WidgetTester tester) async {
      final model = pairedModel(oneSim);
      await pumpLink(tester, model);
      await scrollDownTo(
          tester, find.byKey(const ValueKey('paired-devices')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('paired-devices')));
      await tester.pumpAndSettle();
      expect(find.text('دستگاه‌های جفت‌شده'), findsWidgets);
      expect(find.text('Android'), findsOneWidget);
    });
  });
}
