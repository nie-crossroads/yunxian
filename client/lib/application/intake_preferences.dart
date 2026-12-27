import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../domain/session.dart';
import 'extra_preferences.dart';

final intakePreferencesProvider = Provider<IntakePreferences>(
  (ref) => IntakePreferences(
    ref.watch(preferencesUnavailableProvider)
        ? null
        : ref.watch(preferencesProvider),
  ),
);

class IntakePreferences {
  IntakePreferences(this._preferences);

  final SharedPreferences? _preferences;
  Future<void> _pending = Future.value();

  SessionState initialState({
    required bool autoReconnect,
    required bool loginAutoConnect,
  }) {
    final prefs = _preferences;
    final savedMode = prefs?.get('mode');
    final mode = RouteMode.values.where((m) => m.name == savedMode).firstOrNull;
    return SessionState(
      autoReconnect: autoReconnect,
      tun: !loginAutoConnect && prefs?.get('tun') == true,
      proxy: loginAutoConnect || prefs?.get('proxy') != false,
      lanPreference: prefs?.get('lanPreference') != false,
      mode: loginAutoConnect ? RouteMode.rule : mode ?? RouteMode.rule,
    );
  }

  /// Only write explicit user choices. Login overrides and the forced LAN
  /// setting in direct mode must not replace the saved manual preferences.
  void save({bool? tun, bool? proxy, RouteMode? mode, bool? lan}) {
    final prefs = _preferences;
    if (prefs == null) return;
    _pending = _pending.then((_) async {
      try {
        final results = await Future.wait([
          if (tun != null) prefs.setBool('tun', tun),
          if (proxy != null) prefs.setBool('proxy', proxy),
          if (mode != null) prefs.setString('mode', mode.name),
          if (lan != null) prefs.setBool('lanPreference', lan),
        ]);
        if (!results.contains(false)) return;
      } catch (_) {
        // Do not log the preferences path or contents.
      }
      debugPrint('云弦接入偏好写入失败');
    });
  }

  Future<void> flush() => _pending;
}
