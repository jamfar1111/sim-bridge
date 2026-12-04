/// Entry point for the simulated audio test, to mount in the Link
/// tab (the coordinator's hook — this file only defines the widget,
/// it does not edit any existing view).
///
/// A card that opens [AudioTestView]: the test tone → microphone →
/// echo check that needs no SIM card and no real call.
library;

import 'package:material_ui/material_ui.dart';

import '../../link/audio_test.dart';
import '../audio_test_view.dart';

class AudioTestEntry extends StatelessWidget {
  const AudioTestEntry({super.key, this.engine});

  /// The platform audio path for the test screen. Defaults to the
  /// MethodChannel engine; tests inject a fake.
  final AudioTestEngine? engine;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        leading: const Icon(Icons.hearing),
        title: const Text('تست صدا'),
        subtitle: const Text(
          'بررسی مسیر صدا بدون سیم‌کارت: بوق، میکروفون، اکو',
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () {
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => AudioTestView(engine: engine),
            ),
          );
        },
      ),
    );
  }
}
