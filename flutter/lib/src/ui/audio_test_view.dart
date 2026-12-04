/// Simulated audio test screen (EasyCall comparison, 2026-12-04
/// §2-1): checks the call-audio loopback without a SIM card or a
/// real call.
///
/// Plays a test tone from the speaker, listens for it on the
/// microphone, and plays the captured signal back as an echo,
/// reporting the three stages `CUE_PLAYED` / `MIC_SIGNAL` /
/// `ECHO_PLAYED` (EasyCall `AudioTestLog`).
///
/// Standalone: it takes an [AudioTestEngine] (default: the
/// MethodChannel engine) and needs nothing from the app model, so
/// the coordinator can mount it anywhere — the entry point is
/// [AudioTestEntry] (`ui/widgets/audio_test_entry.dart`), meant for
/// the Link tab.
///
/// HONEST LIMIT: the loopback path is UNVERIFIED on real hardware
/// (see `link/audio_test.dart`): whether the speaker output reaches
/// the microphone depends on the phone's routing, volume and echo
/// cancellation. The screen says so, and a pass means "the pipeline
/// ran", not "calls will sound right".
library;

import 'package:material_ui/material_ui.dart';

import '../link/audio_test.dart';

/// One stage row: title, Persian description, live status.
class _StageRow extends StatelessWidget {
  const _StageRow({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.status,
  });

  final IconData icon;
  final String title;
  final String subtitle;

  /// 0 pending, 1 running, 2 done, 3 failed.
  final int status;

  @override
  Widget build(BuildContext context) {
    final color = switch (status) {
      2 => Colors.green,
      3 => Colors.red,
      _ => null,
    };
    final trailing = switch (status) {
      1 => const SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      2 => Icon(Icons.check_circle, color: color),
      3 => Icon(Icons.error, color: color),
      _ => const Icon(Icons.radio_button_unchecked),
    };
    return ListTile(
      leading: Icon(icon, color: color),
      title: Text(title),
      subtitle: Text(subtitle),
      trailing: trailing,
    );
  }
}

class AudioTestView extends StatefulWidget {
  const AudioTestView({super.key, this.engine});

  /// The platform audio path. Defaults to the MethodChannel engine
  /// (`com.simbridge/audio_test`); tests inject a fake.
  final AudioTestEngine? engine;

  @override
  State<AudioTestView> createState() => _AudioTestViewState();
}

class _AudioTestViewState extends State<AudioTestView> {
  bool _running = false;
  AudioTestResult? _result;
  final Set<AudioTestStage> _reached = {};

  AudioTestEngine get _engine =>
      widget.engine ?? MethodChannelAudioTestEngine();

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _result = null;
      _reached.clear();
    });
    final result = await AudioTest(engine: _engine).run(
      onStage: (stage) {
        if (!mounted) return;
        setState(() => _reached.add(stage));
      },
    );
    if (!mounted) return;
    setState(() {
      _running = false;
      _result = result;
    });
  }

  int _stageStatus(AudioTestStage stage) {
    final result = _result;
    if (_reached.contains(stage)) return 2;
    if (result != null) {
      // The run stopped at the first missing stage: it failed there.
      final reached = result.stages.length;
      final index = AudioTestStage.values.indexOf(stage);
      if (index == reached && result.error != null) return 3;
      return 0;
    }
    // Running: only the first unreached stage spins.
    if (_running) {
      final firstPending = AudioTestStage.values
          .firstWhere((s) => !_reached.contains(s));
      if (stage == firstPending) return 1;
    }
    return 0;
  }

  @override
  Widget build(BuildContext context) {
    final result = _result;
    return Scaffold(
      appBar: AppBar(title: const Text('تست صدا')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'مسیر صدای تماس را بدون سیم‌کارت و بدون تماس واقعی بررسی می‌کند: '
            'یک بوق از بلندگو پخش می‌شود، میکروفون آن را می‌شنود و صدای '
            'ضبط‌شده دوباره پخش می‌شود.',
          ),
          const SizedBox(height: 16),
          Card(
            child: Column(
              children: [
                _StageRow(
                  icon: Icons.volume_up,
                  title: 'پخش بوق (CUE_PLAYED)',
                  subtitle: 'بوق تست از بلندگو پخش شد',
                  status: _stageStatus(AudioTestStage.cuePlayed),
                ),
                const Divider(height: 1),
                _StageRow(
                  icon: Icons.mic,
                  title: 'سیگنال میکروفون (MIC_SIGNAL)',
                  subtitle: 'میکروفون صدای غیرسکوت گرفت',
                  status: _stageStatus(AudioTestStage.micSignal),
                ),
                const Divider(height: 1),
                _StageRow(
                  icon: Icons.hearing,
                  title: 'پخش اکو (ECHO_PLAYED)',
                  subtitle: 'صدای ضبط‌شده از میکروفون دوباره پخش شد',
                  status: _stageStatus(AudioTestStage.echoPlayed),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          FilledButton.icon(
            onPressed: _running ? null : _run,
            icon: const Icon(Icons.play_arrow),
            label: Text(_running ? 'در حال تست…' : 'شروع تست'),
          ),
          if (result != null) ...[
            const SizedBox(height: 16),
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      result.passed ? 'تست موفق بود' : 'تست کامل نشد',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'بلندترین صدای میکروفون: '
                      '${result.micPeakRms.toStringAsFixed(0)} '
                      '(از ۳۲۷۶۷) — ${result.micFrames} فریم دریافت شد.',
                    ),
                    if (result.error != null) ...[
                      const SizedBox(height: 8),
                      Text(result.error!),
                    ],
                    const SizedBox(height: 8),
                    const Text(
                      'توجه: این تست روی گوشی واقعی هنوز تأیید نشده است؛ '
                      'رسیدن صدای بلندگو به میکروفون به تنظیمات صدای گوشی '
                      'بستگی دارد.',
                      style: TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            ExpansionTile(
              title: const Text('گزارش کامل'),
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: SelectableText(
                    result.log.text(),
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
