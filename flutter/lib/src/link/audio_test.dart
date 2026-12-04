/// Simulated audio test (EasyCall comparison, 2026-12-04 §2-1):
/// checks the call-audio loopback without a SIM card or a real call.
///
/// EasyCall's `AudioTestLog` reports three stages, mirrored here:
/// [AudioTestStage.cuePlayed] (the test tone was consumed by the
/// speaker), [AudioTestStage.micSignal] (the microphone captured a
/// non-silent signal) and [AudioTestStage.echoPlayed] (the captured
/// microphone signal was played back). The result also carries the
/// mic peak level and a timestamped log, like EasyCall's log text.
///
/// How it runs: [AudioTest] generates a sine-sweep cue in Dart,
/// plays it through [AudioTestEngine], captures the microphone,
/// and plays the captured signal back as the echo. The engine is a
/// thin MethodChannel wrapper ([MethodChannelAudioTestEngine],
/// `com.simbridge/audio_test`); the native side is implemented in
/// `android/.../AudioTest.kt` (AudioTrack / AudioRecord) and
/// `ios/Runner/AudioTest.swift` (AVAudioEngine), and fails cleanly
/// with an error instead of hanging when it cannot run.
///
/// HONEST LIMIT: the loopback path is UNVERIFIED on real hardware.
/// Whether the speaker output reaches the microphone depends on
/// speaker/mic routing, volume and echo cancellation on the actual
/// phone — no test on this VM can prove it. Treat a pass as
/// "the pipeline ran", not "calls will sound right". A real-phone
/// run is still required before trusting the result.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';

/// The three stages of the simulated audio test, in order.
enum AudioTestStage {
  /// The test tone was consumed by the speaker.
  cuePlayed,

  /// The microphone captured a non-silent signal.
  micSignal,

  /// The captured microphone signal was played back.
  echoPlayed,
}

/// One timestamped log line (EasyCall `AudioTestLog.add`).
class AudioTestLogEntry {
  const AudioTestLogEntry(this.at, this.text);

  final DateTime at;
  final String text;

  @override
  String toString() =>
      '+${at.millisecondsSinceEpoch} $text';
}

/// Timestamped log of a test run, capped at 160 lines like EasyCall's.
class AudioTestLog {
  AudioTestLog({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final List<AudioTestLogEntry> _entries = [];
  DateTime? _startedAt;

  /// Elapsed milliseconds since the first entry.
  int elapsedMs() {
    final start = _startedAt;
    if (start == null) return 0;
    return _now().difference(start).inMilliseconds;
  }

  void add(String text) {
    final now = _now();
    _startedAt ??= now;
    if (_entries.length >= 160) _entries.removeAt(0);
    _entries.add(AudioTestLogEntry(now, '+${elapsedMs()} ms  $text'));
  }

  List<AudioTestLogEntry> get entries => List.unmodifiable(_entries);

  String text([String title = 'SIM-bridge audio test']) =>
      ([title, ..._entries.map((e) => e.text)]).join('\n');
}

/// The platform audio path for the test: tone playback + mic capture.
///
/// Implemented by [MethodChannelAudioTestEngine] over
/// `com.simbridge/audio_test`; faked in tests. All PCM is 16-bit
/// little-endian mono at the given [rate].
abstract class AudioTestEngine {
  /// Plays the cue tone; completes when the speaker consumed it.
  Future<void> playCue(List<int> pcm, {required int rate});

  /// Starts microphone capture; emits 20 ms PCM frames.
  Stream<List<int>> startMic({required int rate});

  /// Stops microphone capture.
  Future<void> stopMic();

  /// Plays the captured microphone signal back (the echo).
  /// Completes when the speaker consumed it.
  Future<void> playEcho(List<int> pcm, {required int rate});

  /// Stops everything (playback + capture).
  Future<void> stop();
}

/// [AudioTestEngine] over the `com.simbridge/audio_test` method +
/// event channels.
///
/// Methods: `playCue {pcm, rate}`, `startMic {rate}`,
/// `stopMic`, `playEcho {pcm, rate}`, `stop`. Mic frames arrive on
/// the event channel as raw PCM bytes. Implemented natively on
/// Android (`AudioTest.kt`) and iOS (`AudioTest.swift`); on a build
/// without the plugin every call throws [MissingPluginException]
/// and [AudioTest.run] reports it as a failed run instead of
/// hanging.
class MethodChannelAudioTestEngine implements AudioTestEngine {
  MethodChannelAudioTestEngine({
    MethodChannel? methodChannel,
    EventChannel? eventChannel,
  })  : _methods = methodChannel ??
            const MethodChannel('com.simbridge/audio_test'),
        _events = eventChannel ??
            const EventChannel('com.simbridge/audio_test/events');

  final MethodChannel _methods;
  final EventChannel _events;

  @override
  Future<void> playCue(List<int> pcm, {required int rate}) =>
      _methods.invokeMethod<void>(
          'playCue', {'pcm': Uint8List.fromList(pcm), 'rate': rate});

  @override
  Stream<List<int>> startMic({required int rate}) {
    unawaited(_methods.invokeMethod<void>('startMic', {'rate': rate}));
    return _events.receiveBroadcastStream().map(
          (e) => e is Uint8List ? e.toList() : List<int>.from(e as List),
        );
  }

  @override
  Future<void> stopMic() => _methods.invokeMethod<void>('stopMic');

  @override
  Future<void> playEcho(List<int> pcm, {required int rate}) =>
      _methods.invokeMethod<void>(
          'playEcho', {'pcm': Uint8List.fromList(pcm), 'rate': rate});

  @override
  Future<void> stop() => _methods.invokeMethod<void>('stop');
}

/// The result of one simulated audio test run.
class AudioTestResult {
  const AudioTestResult({
    required this.stages,
    required this.micPeakRms,
    required this.micFrames,
    required this.log,
    this.error,
  });

  /// Stages reached, in order (a subset of [AudioTestStage.values]
  /// when the run failed halfway).
  final List<AudioTestStage> stages;

  /// Loudest microphone frame (RMS, 0–32767), 0 when no mic signal.
  final double micPeakRms;

  /// Microphone frames received.
  final int micFrames;

  /// The run's log.
  final AudioTestLog log;

  /// Why the run stopped early (`null` when all stages passed).
  final String? error;

  bool get passed =>
      error == null && stages.length == AudioTestStage.values.length;

  bool reached(AudioTestStage stage) => stages.contains(stage);
}

/// RMS (0–32767) of 16-bit little-endian mono PCM bytes.
double pcmRms(List<int> pcmBytes) {
  if (pcmBytes.length < 2) return 0;
  var sum = 0.0;
  var n = 0;
  for (var i = 0; i + 1 < pcmBytes.length; i += 2) {
    var s = (pcmBytes[i] & 0xff) | ((pcmBytes[i + 1] & 0xff) << 8);
    if (s >= 0x8000) s -= 0x10000;
    sum += s * s;
    n++;
  }
  if (n == 0) return 0;
  return math.sqrt(sum / n);
}

/// The cue tone: a sine sweep, generated in Dart so the test needs
/// no audio asset.
abstract final class AudioTestTone {
  /// 880 → 1320 Hz sweep, [seconds] long, amplitude 0.5, 16-bit
  /// little-endian mono at [rate]. Returns PCM bytes.
  static List<int> cue({int rate = 16000, double seconds = 1.5}) {
    final samples = (rate * seconds).round();
    final out = <int>[];
    for (var i = 0; i < samples; i++) {
      final t = i / rate;
      final f = 880 + (1320 - 880) * (i / samples);
      final v = (math.sin(2 * math.pi * f * t) * 0.5 * 32767).round();
      out.add(v & 0xff);
      out.add((v >> 8) & 0xff);
    }
    return out;
  }
}

/// Runs the simulated audio test: cue → mic signal → echo.
///
/// All thresholds are in RMS units (0–32767): below [silenceRms] is
/// silence, above [signalRms] for [signalFrames] consecutive frames
/// is a signal. The mic waits at most [micTimeout] for a signal;
/// the echo plays back up to [echoSeconds] of the captured signal.
class AudioTest {
  AudioTest({
    required this.engine,
    this.rate = 16000,
    this.silenceRms = 100,
    this.signalRms = 500,
    this.signalFrames = 3,
    this.micTimeout = const Duration(seconds: 10),
    this.echoSeconds = 1.0,
  });

  final AudioTestEngine engine;

  /// Sample rate for cue, mic and echo (16 kHz: the BLE Opus rate;
  /// the test does not need 48 kHz).
  final int rate;

  final double silenceRms;
  final double signalRms;
  final int signalFrames;
  final Duration micTimeout;
  final double echoSeconds;

  /// Runs the test. Never throws: a failure is reported in the
  /// result ([AudioTestResult.error]) with the stages reached so far.
  /// [onStage] fires as each stage is reached, so a UI can show
  /// live progress instead of only the final result.
  Future<AudioTestResult> run(
      {void Function(AudioTestStage stage)? onStage}) async {
    final log = AudioTestLog();
    final stages = <AudioTestStage>[];
    var micPeakRms = 0.0;
    var micFrames = 0;
    String? error;
    log.add('audio test started (rate $rate)');
    try {
      final cue = AudioTestTone.cue(rate: rate);
      await engine.playCue(cue, rate: rate);
      stages.add(AudioTestStage.cuePlayed);
      onStage?.call(AudioTestStage.cuePlayed);
      log.add('CUE_PLAYED: test tone consumed by the speaker');

      final captured = <int>[];
      // 20 ms frames of echo to capture: one frame is
      // `rate ~/ 50` samples, 2 bytes each.
      final frameBytes = (rate ~/ 50) * 2;
      final echoFrames = (echoSeconds * 50).round();
      // A subscription + deadline timer, not `await for`: a mic
      // stream that goes quiet (no frames at all) must still end
      // the wait at [micTimeout], and a stream of endless silence
      // must not wait forever either.
      final micDone = Completer<void>();
      var loudRun = 0;
      var signalSeen = false;
      final micSub = engine.startMic(rate: rate).listen(
        (frame) {
          micFrames++;
          final rms = pcmRms(frame);
          if (rms > micPeakRms) micPeakRms = rms;
          if (rms >= signalRms) {
            loudRun++;
            if (loudRun >= signalFrames && !signalSeen) {
              signalSeen = true;
              stages.add(AudioTestStage.micSignal);
              onStage?.call(AudioTestStage.micSignal);
              log.add(
                  'MIC_SIGNAL: microphone captured a non-silent signal '
                  '(peak RMS ${micPeakRms.toStringAsFixed(0)})');
            }
          } else if (rms < silenceRms) {
            loudRun = 0;
          }
          if (signalSeen) captured.addAll(frame);
          if (signalSeen && captured.length >= echoFrames * frameBytes) {
            if (!micDone.isCompleted) micDone.complete();
          }
        },
        onError: (_) {
          if (!micDone.isCompleted) micDone.complete();
        },
        onDone: () {
          if (!micDone.isCompleted) micDone.complete();
        },
        cancelOnError: false,
      );
      final micTimer = Timer(micTimeout, () {
        if (!micDone.isCompleted) micDone.complete();
      });
      await micDone.future;
      micTimer.cancel();
      await micSub.cancel();
      await engine.stopMic().catchError((_) {});
      if (!signalSeen) {
        error = 'mic timeout: no non-silent signal in '
            '${micTimeout.inSeconds} s';
        log.add(error);
        return AudioTestResult(
          stages: stages,
          micPeakRms: micPeakRms,
          micFrames: micFrames,
          log: log,
          error: error,
        );
      }
      await engine.playEcho(captured, rate: rate);
      stages.add(AudioTestStage.echoPlayed);
      onStage?.call(AudioTestStage.echoPlayed);
      log.add('ECHO_PLAYED: returned microphone signal consumed '
          'by the speaker');
    } catch (e) {
      error = 'audio test failed: $e';
      log.add(error);
    } finally {
      await engine.stop().catchError((_) {});
    }
    log.add(error == null ? 'audio test passed' : 'audio test failed');
    return AudioTestResult(
      stages: stages,
      micPeakRms: micPeakRms,
      micFrames: micFrames,
      log: log,
      error: error,
    );
  }
}
