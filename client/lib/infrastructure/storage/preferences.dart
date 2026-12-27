import 'dart:convert';
import 'dart:io';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

/// The native client passes the same application support directory resolver
/// as shared_preferences_windows. An isolated run never calls that resolver.
Future<SharedPreferences> openPreferences({
  String? dataOverride,
  Future<String?> Function()? windowsSupportDirectory,
}) async {
  if (dataOverride != null || windowsSupportDirectory != null) {
    final directory = dataOverride ?? await windowsSupportDirectory!();
    if (directory == null || directory.trim().isEmpty) {
      throw const FormatException('应用数据目录不可用');
    }
    SharedPreferencesStorePlatform.instance = _FilePreferences(
      File('$directory${Platform.pathSeparator}shared_preferences.json'),
    );
  }
  final preferences = await SharedPreferences.getInstance();
  final retention = preferences.get('retentionDays');
  // A bad retention value must not default to 30 and purge an existing
  // 90-day ledger, or start storing usage for a user who opted out.
  if (retention != null &&
      (retention is! int || !const {0, 30, 90}.contains(retention))) {
    throw const FormatException('统计保留时间无效');
  }
  return preferences;
}

/// Same JSON layout and prefix as shared_preferences_windows. The desktop
/// runner already holds instance.lock for this directory. Synchronous updates
/// keep overlapping small writes in order, as in the Windows plugin.
class _FilePreferences extends SharedPreferencesStorePlatform {
  _FilePreferences(this.file);
  final File file;

  Map<String, Object> _read() {
    final String text;
    try {
      text = file.readAsStringSync();
    } on PathNotFoundException {
      return {};
    }
    final decoded = jsonDecode(text);
    if (decoded is! Map<String, dynamic> || decoded.containsValue(null)) {
      throw const FormatException('偏好文件格式无效');
    }
    return Map<String, Object>.from(decoded);
  }

  @override
  Future<Map<String, Object>> getAll() async =>
      _read()..removeWhere((key, _) => !key.startsWith('flutter.'));

  Future<bool> _update(void Function(Map<String, Object>) change) async {
    final values = _read();
    change(values);
    file.parent.createSync(recursive: true);
    final temp = File('${file.path}.$pid.tmp');
    temp.createSync(exclusive: true);
    try {
      temp.writeAsStringSync(jsonEncode(values), flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
    return true;
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      _update((values) => values[key] = value);

  @override
  Future<bool> remove(String key) => _update((values) => values.remove(key));

  @override
  Future<bool> clear() => _update(
    (values) => values.removeWhere((key, _) => key.startsWith('flutter.')),
  );
}
