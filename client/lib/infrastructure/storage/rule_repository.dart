import 'dart:io';

import '../../domain/rules.dart';

/// Persists the rule set with schema migration and a last-good backup.
/// A corrupt main file falls back to the `.bak` copy instead of losing the
/// user's last verified rules.
class JsonRuleRepository {
  JsonRuleRepository(this.file);

  final File file;
  File get _backup => File('${file.path}.bak');
  File get _corrupt => File('${file.path}.corrupt');

  Future<PolicyRuleSet> load() async {
    if (!await file.exists()) {
      return await _backup.exists() ? _read(_backup) : const PolicyRuleSet();
    }
    try {
      return await _read(file);
    } on FormatException {
      // Preserve the unreadable file for diagnostics and try the backup.
      try {
        await file.copy(_corrupt.path);
      } catch (_) {}
      if (await _backup.exists()) {
        try {
          return await _read(_backup);
        } on FormatException {
          // Both copies are unreadable.
        }
      }
      throw const FormatException('规则文件无法读取，已保留上一份备份。请修复或重置规则。');
    }
  }

  Future<PolicyRuleSet> _read(File source) async {
    final text = await source.readAsString();
    try {
      return PolicyRuleSet.decode(text);
    } on TypeError {
      throw const FormatException('规则文件字段格式无效');
    }
  }

  Future<void> save(PolicyRuleSet set, {bool reset = false}) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(set.encode(), flush: true);
    if (reset) {
      if (await _backup.exists()) await _backup.delete();
    } else if (await file.exists()) {
      try {
        await _read(file);
        await file.copy(_backup.path);
      } on FormatException {
        // Keep the last readable backup when replacing a damaged primary.
      }
    }
    await temp.rename(file.path);
    if (reset && await _corrupt.exists()) await _corrupt.delete();
  }
}
