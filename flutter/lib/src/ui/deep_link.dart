/// Handles `simbridge://…` deep links.
///
/// The Bark push fallback sends these URLs (see `FarWakeNotifier`):
/// tapping a Bark alert opens the bridge app through its URL scheme
/// (registered in `ios/Runner/Info.plist` as `CFBundleURLSchemes` —
/// finding 5: without it the tap cannot open the app at all), and
/// this handler routes the link to the right place:
///
/// - `simbridge://call?cid=…` — opens the call screen when that call
///   is live; otherwise a notice (the call may already be over).
/// - `simbridge://sms?thread=…` — opens that SMS thread.
///
/// Unknown schemes / hosts are ignored. The `app_links` plugin
/// delivers the links; the stream and the initial link are injected
/// so tests can drive this class without the plugin.
library;

import 'dart:async';

import 'package:app_links/app_links.dart';

import '../log/log.dart';
import 'app_model.dart';

class DeepLinkHandler {
  // The parameters only feed private fields (different names), so
  // initializing formals cannot be used here.
  // ignore: prefer_initializing_formals
  DeepLinkHandler(
    this.model, {
    AppLinks? appLinks,
    this._linkStream,
    this._initialLink,
  })  : _appLinks = appLinks ?? AppLinks();

  final AppModel model;
  final AppLinks _appLinks;
  final Stream<Uri>? _linkStream;
  final Future<Uri?> Function()? _initialLink;

  StreamSubscription<Uri>? _sub;

  /// A call id from a deep link that arrived before the call was
  /// live (cold start from a tapped Bark alert: the link is still
  /// coming up, so the live list is empty). Held until the call
  /// appears or the link is up without it (finding U1).
  String? _pendingCallId;

  /// Gives up on [_pendingCallId]: the call ended, or the link
  /// never came up.
  Timer? _pendingTimer;

  bool _listening = false;

  /// How long a pending call id is held before giving up: a
  /// ringing call is gone by then either way.
  static const _pendingCallTimeout = Duration(seconds: 60);

  /// Starts listening: the initial link (cold start from a tap) and
  /// every later link while the app runs. The model listener is
  /// registered first, so a held call id is routed the moment the
  /// call goes live.
  Future<void> start() async {
    if (!_listening) {
      _listening = true;
      model.addListener(_onModelChanged);
    }
    final initial =
        await (_initialLink?.call() ?? _appLinks.getInitialLink());
    if (initial != null) handleUri(initial);
    _sub = (_linkStream ?? _appLinks.uriLinkStream)
        .listen(handleUri, onError: (_) {});
  }

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    if (_listening) {
      _listening = false;
      model.removeListener(_onModelChanged);
    }
    _clearPendingCall();
  }

  /// Routes one `simbridge://…` URI. Unknown schemes / hosts are
  /// ignored.
  void handleUri(Uri uri) {
    AppLogger.i('deeplink', 'received $uri');
    if (uri.scheme != 'simbridge') return;
    switch (uri.host) {
      case 'call':
        final cid = uri.queryParameters['cid'];
        if (cid == null) {
          model.flash('تماس یافت نشد؛ شاید تمام شده باشد.');
        } else if (model.liveCalls.containsKey(cid)) {
          _clearPendingCall();
          model.openCallScreen();
        } else if (model.linkState.isConnected) {
          // The link is up and the call is not in the live list:
          // it is over (or never existed) — say so now.
          model.flash('تماس یافت نشد؛ شاید تمام شده باشد.');
        } else {
          // Cold start from a tapped Bark alert: the link is still
          // coming up, so the call is not in the live list yet.
          // Hold the id and route to the call screen when it
          // appears, instead of dropping the tap (finding U1).
          _holdPendingCall(cid);
        }
      case 'sms':
        final thread =
            int.tryParse(uri.queryParameters['thread'] ?? '');
        if (thread != null) {
          model.openThread(thread);
        } else {
          // An unparseable thread is not silently ignored (finding
          // N11): the user tapped a link that goes nowhere.
          model.flash('پیوند پیامک معتبر نیست.');
        }
    }
  }

  /// Holds a call id until the link delivers the call, then routes
  /// to the call screen. A second tap for the same call keeps
  /// waiting on the original timer.
  void _holdPendingCall(String cid) {
    if (_pendingCallId == cid) return;
    _pendingCallId = cid;
    _pendingTimer?.cancel();
    _pendingTimer = Timer(_pendingCallTimeout, () {
      // The link never delivered the call (it ended, or the link
      // never came up): stop waiting and say so.
      _pendingCallId = null;
      model.flash('تماس یافت نشد؛ شاید تمام شده باشد.');
    });
    AppLogger.i('deeplink', 'holding call $cid until it goes live');
  }

  void _clearPendingCall() {
    _pendingCallId = null;
    _pendingTimer?.cancel();
    _pendingTimer = null;
  }

  /// A model change (live calls, link state) may resolve a held
  /// call id: open the call screen when the call appears, or give
  /// up with a notice once the link is up without it.
  void _onModelChanged() {
    final cid = _pendingCallId;
    if (cid == null) return;
    if (model.liveCalls.containsKey(cid)) {
      _clearPendingCall();
      AppLogger.i('deeplink', 'pending call $cid is live, opening it');
      model.openCallScreen();
    } else if (model.linkState.isConnected) {
      _clearPendingCall();
      model.flash('تماس یافت نشد؛ شاید تمام شده باشد.');
    }
  }
}
