/// The user's default SIM for outgoing calls and SMS (EasyCall
/// parity, review 2026-12-04 §2-8): the `sub` the dial/SMS methods
/// take, persisted in shared preferences (not a secret). `null`
/// means "the phone's own default SIM". Read by the dial call sites
/// (keypad, Contacts tab; Recents passes the original call's SIM
/// instead) and by the SMS path through [AppModel.sendSms].
///
/// Lives in its own file (not `link_view.dart`, where the picker
/// card lives) so the keypad and contacts views can read it without
/// an import cycle.
library;

import 'package:shared_preferences/shared_preferences.dart';

/// Storage for the default-SIM choice, so tests can use memory
/// instead of shared preferences (same pattern as
/// [WebrtcSettingsStore]).
abstract class DefaultSimStore {
  Future<int?> read();

  Future<void> write(int? sub);
}

/// Production store: shared preferences (not a secret).
class SharedPrefsDefaultSimStore implements DefaultSimStore {
  SharedPrefsDefaultSimStore({SharedPreferencesAsync? prefs})
      : _prefs = prefs ?? SharedPreferencesAsync();

  static const String key = 'sim_bridge_default_sub';

  final SharedPreferencesAsync _prefs;

  @override
  Future<int?> read() => _prefs.getInt(key);

  @override
  Future<void> write(int? sub) async {
    if (sub == null) {
      await _prefs.remove(key);
    } else {
      await _prefs.setInt(key, sub);
    }
  }
}

/// In-memory store (tests).
class MemoryDefaultSimStore implements DefaultSimStore {
  int? _sub;

  @override
  Future<int?> read() async => _sub;

  @override
  Future<void> write(int? sub) async {
    _sub = sub;
  }
}

/// The user's default SIM for outgoing calls and SMS.
abstract final class DefaultSimPreference {
  static DefaultSimStore _store = SharedPrefsDefaultSimStore();

  /// Tests only: swap the backing store (memory instead of prefs).
  static set debugStore(DefaultSimStore store) {
    _store = store;
  }

  static Future<int?> load() => _store.read();

  static Future<void> save(int? sub) => _store.write(sub);
}
