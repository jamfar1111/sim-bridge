/// Audio channel frames (protocol §4) and G.711 µ-law (bit-exact with the
/// iOS implementation).
///
/// Audio is drop-late: frames more than 60 ms old are discarded before
/// sealing, so counters stay contiguous. `seq` keeps counting for the
/// whole call.
///
/// Opus sample rate is negotiated by the audio route, not by the codec
/// alone (EasyCall comparison, 2026-12-04): 48 kHz over LAN / far
/// transports, 16 kHz over BLE — 48 kHz is 3x the data of 16 kHz, and
/// a weak BLE link drops frames. The rate is announced in `audio.start`
/// (`rate`), so the peer configures its engine from it; see
/// [OpusRates] and `AudioSession._rateFor`.
library;

/// Opus sample rates by audio route.
///
/// - [ble]: 16 kHz, 320 samples / 20 ms frame — the BLE-safe rate.
///   At 32 kbps Opus this is ~80 bytes per frame, inside one BLE
///   write on most phones.
/// - [lan]: 48 kHz, 960 samples / 20 ms frame (EasyCall's
///   `Opus.SAMPLE_RATE` / `FRAME_SAMPLES`) — used when the audio
///   leaves the phone over LAN (UDP) or any non-BLE transport (far
///   mode), where the extra 3x data is affordable.
///
/// The native codecs take the rate as a parameter (Android
/// `OpusCodec(rate)` / `MediaCodecOpus(rate)`, iOS
/// `OpusCoder(rate:)`), so no native change is needed to switch:
/// the rate rides in `audio.start` and in `startCapture`.
abstract final class OpusRates {
  /// Opus over BLE: 16 kHz.
  static const int ble = 16000;

  /// Opus over LAN / far transports: 48 kHz.
  static const int lan = 48000;

  /// PCM samples in one 20 ms frame at [rate].
  static int frameSamples(int rate) => rate ~/ 50;

  /// PCM bytes (16-bit mono) in one 20 ms frame at [rate].
  static int frameBytes(int rate) => frameSamples(rate) * 2;
}

/// Call resume after a short link drop mid-call (EasyCall
/// comparison, 2026-12-04 §2-9: `call_resume` / `call_resumed`,
/// `RelayService.resumeCall` / `RelayController.resumeCall`).
///
/// Flow: the peer restarts (new session on the same pipe) while a
/// call is live. The side holding the call answers with [resumed]
/// carrying `{'audio': '1' | '0'}` — the audio flag says whether
/// the call audio was renegotiated onto the new link. The peer
/// applies it to its active call (no `cid` is carried: the audio
/// session does not know call ids, and there is at most one live
/// call with audio).
///
/// Names are dotted to match this protocol (`call.state`,
/// `audio.start`); EasyCall spells them `call_resume` /
/// `call_resumed`.
abstract final class CallResume {
  /// Request from the peer that restarted: `{'audio': '1' | '0'}` —
  /// whether it wants the audio back. Sent by the client
  /// (LinkClient) after re-establishing; the Hub answers [resumed].
  static const String request = 'call.resume';

  /// Answer from the side holding the call: `{'audio': '1' | '0'}`.
  /// Also sent proactively by the audio session when it restarts
  /// the audio path onto a replacement connection (the peer learns
  /// the call survived even if it never sent [request]).
  static const String resumed = 'call.resumed';

  /// Builds a [request] body: [wantsAudio] is whether the peer
  /// wants the call audio back on the new link.
  static Map<String, dynamic> requestBody({required bool wantsAudio}) =>
      {'audio': wantsAudio ? '1' : '0'};

  /// Builds a [resumed] body: [audio] is whether the audio was
  /// renegotiated onto the new link.
  static Map<String, dynamic> resumedBody({required bool audio}) =>
      {'audio': audio ? '1' : '0'};

  /// Reads the `audio` flag from a [request]/[resumed] body
  /// (`'1'` / `'0'`, or a bool for tolerance). Defaults to false.
  static bool audioFlag(Map<String, dynamic> body) {
    final value = body['audio'];
    if (value is bool) return value;
    return value == '1';
  }
}

/// Audio channel frame: `codec: u8 ‖ seq: u16 ‖ frame bytes`. 20 ms per
/// frame.
class AudioFrame {
  const AudioFrame(this.codec, this.seq, this.payload);

  static const int opus = 1;
  static const int pcmu = 2;

  final int codec;
  final int seq;
  final List<int> payload;

  List<int> encoded() => [
        codec & 0xff,
        (seq >> 8) & 0xff,
        seq & 0xff,
        ...payload,
      ];

  /// Parses a frame; returns `null` on a short buffer or unknown codec.
  static AudioFrame? parse(List<int> bytes) {
    if (bytes.length < 3) return null;
    final codec = bytes[0] & 0xff;
    if (codec != opus && codec != pcmu) return null;
    final seq = ((bytes[1] & 0xff) << 8) | (bytes[2] & 0xff);
    return AudioFrame(codec, seq, bytes.sublist(3));
  }
}

/// G.711 µ-law, bit-exact with the iOS implementation (see
/// `protocol/vectors.json` → `g711`).
abstract final class G711 {
  /// Encodes one 16-bit PCM sample to one µ-law byte (0–255).
  static int encodeSample(int sample) {
    var s = sample;
    final sign = s < 0 ? 0x80 : 0;
    if (s < 0) s = -s;
    if (s > 32635) s = 32635;
    s += 0x84;
    var exp = 7;
    var mask = 0x4000;
    while (exp > 0 && (s & mask) == 0) {
      exp--;
      mask >>= 1;
    }
    final mantissa = (s >> (exp + 3)) & 0x0f;
    return (~(sign | (exp << 4) | mantissa)) & 0xff;
  }

  /// Decodes one µ-law byte (0–255) to a 16-bit PCM sample.
  static int decodeSample(int byte) {
    final u = (~byte) & 0xff;
    final sign = u & 0x80;
    final exp = (u >> 4) & 7;
    final mantissa = u & 0x0f;
    final s = (((mantissa << 3) + 0x84) << exp) - 0x84;
    return sign != 0 ? -s : s;
  }

  static List<int> encode(List<int> pcm) =>
      pcm.map(encodeSample).toList(growable: false);

  static List<int> decode(List<int> ulaw) =>
      ulaw.map(decodeSample).toList(growable: false);
}
