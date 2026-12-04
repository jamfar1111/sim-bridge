// Widget tests for the simulated audio test screen and its Link-tab
// entry: the entry opens the screen, and the screen runs the test
// to all three stages with a fake engine.
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/ui/audio_test_view.dart';
import 'package:sim_bridge/src/ui/widgets/audio_test_entry.dart';

import 'audio_test_controller_test.dart'
    show FakeAudioTestEngine, loudFrame, silentFrame;

void main() {
  testWidgets('AudioTestEntry opens AudioTestView', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: AudioTestEntry())),
    );
    expect(find.text('تست صدا'), findsOneWidget);
    await tester.tap(find.text('تست صدا'));
    await tester.pumpAndSettle();
    expect(find.text('پخش بوق (CUE_PLAYED)'), findsOneWidget);
    expect(find.text('سیگنال میکروفون (MIC_SIGNAL)'), findsOneWidget);
    expect(find.text('پخش اکو (ECHO_PLAYED)'), findsOneWidget);
  });

  testWidgets('AudioTestView runs to all three stages', (tester) async {
    final engine = FakeAudioTestEngine(micFrames: [
      silentFrame(),
      silentFrame(),
      loudFrame(),
      loudFrame(),
      loudFrame(),
      ...List.generate(50, (_) => loudFrame()),
    ]);
    await tester.pumpWidget(
      MaterialApp(home: AudioTestView(engine: engine)),
    );
    // runAsync: the fake engine emits mic frames from a microtask,
    // which the widget test's fake async never flushes into the
    // broadcast stream — run the tap + wait in the real async zone.
    await tester.runAsync(() async {
      await tester.tap(find.text('شروع تست'));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pump();
    expect(find.text('تست موفق بود'), findsOneWidget);
    expect(find.byIcon(Icons.check_circle), findsNWidgets(3));
  });

  testWidgets('AudioTestView reports a silent mic as incomplete',
      (tester) async {
    final engine = FakeAudioTestEngine(
      micFrames: List.generate(5, (_) => silentFrame()),
      closeMic: true,
    );
    await tester.pumpWidget(
      MaterialApp(home: AudioTestView(engine: engine)),
    );
    await tester.runAsync(() async {
      await tester.tap(find.text('شروع تست'));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pump();
    expect(find.text('تست کامل نشد'), findsOneWidget);
  });
}
