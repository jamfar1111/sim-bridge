// Tests for the simulated audio test (cue → mic signal → echo):
// tone generation, RMS, stage progression with a fake engine, the
// silent-mic timeout, and engine failures. No native code: the
// platform engine is faked, like the audio session's FakeAudioBridge.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:sim_bridge/src/link/audio_test.dart';

/// Fake platform engine: records calls, plays the cue / echo
/// instantly, and emits the configured mic frames.
class FakeAudioTestEngine implements AudioTestEngine {
  FakeAudioTestEngine({
    this.micFrames = const [],
    this.throwOnCue = false,
    this.closeMic = false,
  });

  final List<List<int>> micFrames;
  final bool throwOnCue;

  /// Closes the mic stream after emitting the frames (ends the
  /// capture early, like a mic that stops delivering).
  final bool closeMic;

  final List<String> calls = [];
  final List<int> echoed = [];
  final _micController = StreamController<List<int>>.broadcast();
  bool _micStarted = false;

  @override
  Future<void> playCue(List<int> pcm, {required int rate}) async {
    calls.add('playCue:${pcm.length}:$rate');
    if (throwOnCue) throw StateError('speaker failed');
  }

  @override
  Stream<List<int>> startMic({required int rate}) {
    calls.add('startMic:$rate');
    _micStarted = true;
    // Emit the frames after the listener attaches.
    scheduleMicrotask(() {
      for (final frame in micFrames) {
        _micController.add(frame);
      }
      if (closeMic) unawaited(_micController.close());
    });
    return _micController.stream;
  }

  @override
  Future<void> stopMic() async {
    calls.add('stopMic');
  }

  @override
  Future<void> playEcho(List<int> pcm, {required int rate}) async {
    calls.add('playEcho:${pcm.length}:$rate');
    echoed.addAll(pcm);
  }

  @override
  Future<void> stop() async {
    calls.add('stop');
    if (_micStarted) unawaited(_micController.close());
  }
}

/// One 20 ms frame of silence at 16 kHz (320 samples).
List<int> silentFrame() => List<int>.filled(640, 0);

/// One 20 ms frame of a loud tone at 16 kHz: a 1000 Hz sine at
/// amplitude 0.5, RMS ≈ 11585 — well above the signal threshold.
List<int> loudFrame() {
  final out = <int>[];
  for (var i = 0; i < 320; i++) {
    final v = (math.sin(2 * math.pi * 1000 * i / 16000) * 0.5 * 32767)
        .round();
    out.add(v & 0xff);
    out.add((v >> 8) & 0xff);
  }
  return out;
}

void main() {
  group('pcmRms', () {
    test('silence is 0, a full-scale sample is 32767', () {
      expect(pcmRms([]), 0);
      expect(pcmRms([0, 0]), 0);
      expect(pcmRms([0xff, 0x7f]), 32767);
      expect(pcmRms([0x00, 0x80]), 32768);
    });

    test('a sine at amplitude 0.5 has RMS ≈ 0.354 * full scale', () {
      expect(pcmRms(loudFrame()), closeTo(11585, 50));
    });
  });

  group('AudioTestTone.cue', () {
    test('1.5 s at 16 kHz is 48000 bytes, bounded amplitude', () {
      final cue = AudioTestTone.cue(rate: 16000, seconds: 1.5);
      expect(cue.length, 48000);
      var peak = 0;
      for (var i = 0; i + 1 < cue.length; i += 2) {
        var s = (cue[i] & 0xff) | ((cue[i + 1] & 0xff) << 8);
        if (s >= 0x8000) s -= 0x10000;
        if (s.abs() > peak) peak = s.abs();
      }
      expect(peak, lessThanOrEqualTo(16384));
      expect(peak, greaterThan(10000));
      expect(pcmRms(cue), greaterThan(5000));
    });
  });

  group('AudioTestLog', () {
    test('caps at 160 entries', () {
      final log = AudioTestLog();
      for (var i = 0; i < 200; i++) {
        log.add('line $i');
      }
      expect(log.entries.length, 160);
      expect(log.entries.last.text, contains('line 199'));
      expect(log.text(), startsWith('SIM-bridge audio test'));
    });
  });

  group('AudioTest.run', () {
    test('passes all three stages with a loud mic', () async {
      final engine = FakeAudioTestEngine(micFrames: [
        silentFrame(),
        silentFrame(),
        loudFrame(),
        loudFrame(),
        loudFrame(),
        ...List.generate(50, (_) => loudFrame()),
      ]);
      final seenStages = <AudioTestStage>[];
      final result = await AudioTest(engine: engine).run(
        onStage: seenStages.add,
      );
      expect(result.passed, isTrue);
      expect(seenStages, [
        AudioTestStage.cuePlayed,
        AudioTestStage.micSignal,
        AudioTestStage.echoPlayed,
      ]);
      expect(result.error, isNull);
      expect(result.stages, [
        AudioTestStage.cuePlayed,
        AudioTestStage.micSignal,
        AudioTestStage.echoPlayed,
      ]);
      expect(result.micPeakRms, greaterThan(500));
      expect(result.micFrames, greaterThan(0));
      expect(engine.calls, contains('playCue:48000:16000'));
      expect(engine.calls.any((c) => c.startsWith('playEcho:')), isTrue);
      expect(engine.echoed, isNotEmpty);
      expect(result.log.text(), contains('CUE_PLAYED'));
      expect(result.log.text(), contains('MIC_SIGNAL'));
      expect(result.log.text(), contains('ECHO_PLAYED'));
    });

    test('silent mic times out after the cue', () async {
      final engine = FakeAudioTestEngine(
        micFrames: List.generate(5, (_) => silentFrame()),
      );
      final result = await AudioTest(
        engine: engine,
        micTimeout: const Duration(milliseconds: 200),
      ).run();
      expect(result.passed, isFalse);
      expect(result.stages, [AudioTestStage.cuePlayed]);
      expect(result.micPeakRms, 0);
      expect(result.error, contains('mic timeout'));
      expect(result.log.text(), contains('mic timeout'));
    });

    test('a failing engine reports the error, stages reached so far',
        () async {
      final engine = FakeAudioTestEngine(throwOnCue: true);
      final result = await AudioTest(engine: engine).run();
      expect(result.passed, isFalse);
      expect(result.stages, isEmpty);
      expect(result.error, contains('speaker failed'));
    });
  });
}
