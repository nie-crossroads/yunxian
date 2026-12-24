import 'dart:io';

import '../../domain/rules.dart';

/// Lists candidate Windows applications for the rule editor: currently running
/// process names plus a shallow scan of common install locations. Only names
/// and executable basenames are returned; nothing is persisted here.
class InstalledApps {
  const InstalledApps();

  Future<List<String>> list({int limit = 80}) async {
    final names = <String>{};
    if (!Platform.isWindows) return const [];
    try {
      final result = await Process.run('tasklist', const [
        '/fo',
        'csv',
        '/nh',
      ]).timeout(const Duration(seconds: 4));
      final output = '${result.stdout}';
      for (final line in output.split(RegExp(r'\r?\n'))) {
        final match = RegExp(r'^"([^"]+)"').firstMatch(line.trim());
        if (match == null) continue;
        final name = _normalize(match.group(1)!);
        if (name != null && !_noise.contains(name)) names.add(name);
        if (names.length >= limit) return _sorted(names);
      }
    } catch (_) {
      // Fall through to the directory scan.
    }
    final env = Platform.environment;
    final roots = <String>[
      if (env['ProgramFiles'] case final value?) value,
      if (env['ProgramFiles(x86)'] case final value?) value,
      if (env['LOCALAPPDATA'] case final value?) '$value\\Programs',
    ];
    for (final root in roots) {
      if (names.length >= limit) break;
      await _scan(Directory(root), names, depth: 0, limit: limit);
    }
    return _sorted(names);
  }

  Future<void> _scan(
    Directory dir,
    Set<String> names, {
    required int depth,
    required int limit,
  }) async {
    if (depth > 2 || names.length >= limit) return;
    if (!await dir.exists()) return;
    try {
      await for (final entity in dir.list(followLinks: false)) {
        if (names.length >= limit) return;
        if (entity is Directory) {
          if (depth < 2) {
            await _scan(entity, names, depth: depth + 1, limit: limit);
          }
        } else if (entity is File &&
            entity.path.toLowerCase().endsWith('.exe')) {
          final base = entity.path.split(RegExp(r'[\\/]')).last;
          final name = _normalize(base);
          if (name == null || _noise.contains(name)) continue;
          if (name.contains('unins') ||
              name.contains('setup') ||
              name.contains('update') ||
              name.contains('crash') ||
              name.contains('service')) {
            continue;
          }
          names.add(name);
        }
      }
    } on FileSystemException {
      // Access-denied folders are skipped.
    }
  }

  static const _noise = {
    'svchost.exe',
    'conhost.exe',
    'dllhost.exe',
    'runtimebroker.exe',
    'taskhostw.exe',
    'searchhost.exe',
    'shellexperiencehost.exe',
    'startmenuexperiencehost.exe',
    'textinputhost.exe',
    'systemsettings.exe',
  };

  String? _normalize(String input) {
    final value = input.trim().toLowerCase();
    if (!value.endsWith('.exe') && !value.endsWith('.com')) return null;
    return normalizeProcessName(value);
  }

  List<String> _sorted(Set<String> names) => names.toList()..sort();
}
