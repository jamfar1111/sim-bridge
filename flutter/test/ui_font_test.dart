// Tests for the bundled Vazirmatn font (EasyCall parity, review
// 2026-12-04 §3-5): the font asset resolves, and the app theme
// actually uses it as the font family.
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:sim_bridge/src/ui/ui.dart';

void main() {
  test('Vazirmatn variable font asset resolves', () async {
    final loader = FontLoader('Vazirmatn')
      ..addFont(rootBundle.load('fonts/Vazirmatn[wght].ttf'));
    await loader.load();
  });

  testWidgets('app theme uses Vazirmatn as the font family',
      (WidgetTester tester) async {
    await tester.pumpWidget(SimBridgeApp(model: AppModel.demo()));
    final app =
        tester.widget<MaterialApp>(find.byType(MaterialApp));
    // ThemeData has no fontFamily getter — the family is baked into
    // the text themes by the constructor.
    expect(app.theme?.textTheme.bodyMedium?.fontFamily, 'Vazirmatn');
  });
}
