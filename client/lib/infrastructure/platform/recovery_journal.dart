import 'dart:convert';
import 'dart:io';

import '../../domain/engine.dart';
import 'windows_registry.dart';

/// One registry value owned by a session, with its original and written value.
class JournalItem {
  JournalItem({
    required this.kind,
    required this.valueName,
    required this.original,
    required this.written,
    this.state = RecoveryItemState.pending,
    this.detail,
  });

  final RecoveryItemKind kind;
  final String valueName;

  /// Null means the value did not exist before the session.
  final RegistryValue? original;
  final RegistryValue written;
  RecoveryItemState state;
  String? detail;

  Map<String, Object?> toJson() => {
    'kind': kind.id,
    'valueName': valueName,
    'original': original?.toJson(),
    'written': written.toJson(),
    'state': state.id,
    if (detail != null) 'detail': detail,
  };

  factory JournalItem.fromJson(Map<String, Object?> json) {
    final original = json['original'];
    return JournalItem(
      kind: RecoveryItemKind.parse(json['kind'] as String? ?? ''),
      valueName: json['valueName'] as String? ?? '',
      original: original == null
          ? null
          : RegistryValue.fromJson(Map<String, Object?>.from(original as Map)),
      written: RegistryValue.fromJson(
        Map<String, Object?>.from(json['written'] as Map),
      ),
      state: RecoveryItemState.parse(json['state'] as String?),
      detail: json['detail'] as String?,
    );
  }

  RecoveryItemReport toReport() =>
      RecoveryItemReport(kind: kind, state: state, detail: detail);
}

class CoreOwnership {
  const CoreOwnership({required this.pid, required this.path, this.home});
  final int pid;
  final String path;
  final String? home;

  Map<String, Object?> toJson() => {
    'pid': pid,
    'path': path,
    if (home != null) 'home': home,
  };

  factory CoreOwnership.fromJson(Map<String, Object?> json) => CoreOwnership(
    pid: (json['pid'] as num).toInt(),
    path: json['path'] as String,
    home: json['home'] as String?,
  );
}

/// Durable recovery record kept apart from business preferences and backups.
/// It contains registry values written by us and the PID/path of the kernel we
/// started; it never contains device keys or API credentials.
class RecoveryRecord {
  RecoveryRecord({
    required this.sessionId,
    required this.createdAt,
    this.state = 'active',
    this.core,
    this.runtimeFiles = const [],
    this.items = const [],
    this.subKey,
    this.mixedPort,
    this.tunRequested = false,
    this.tunActive = false,
  });

  final int sessionId;
  final DateTime createdAt;
  String state;
  CoreOwnership? core;
  List<String> runtimeFiles;
  List<JournalItem> items;
  String? subKey;
  int? mixedPort;
  bool tunRequested;
  bool tunActive;

  Map<String, Object?> toJson() => {
    'schema': 1,
    'sessionId': sessionId,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'state': state,
    if (core != null) 'core': core!.toJson(),
    'runtimeFiles': runtimeFiles,
    'items': [for (final item in items) item.toJson()],
    if (subKey != null) 'subKey': subKey,
    if (mixedPort != null) 'mixedPort': mixedPort,
    'tunRequested': tunRequested,
    'tunActive': tunActive,
  };

  factory RecoveryRecord.fromJson(Map<String, Object?> json) => RecoveryRecord(
    sessionId: (json['sessionId'] as num?)?.toInt() ?? 0,
    createdAt:
        DateTime.tryParse(json['createdAt'] as String? ?? '') ??
        DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    state: json['state'] as String? ?? 'active',
    core: json['core'] == null
        ? null
        : CoreOwnership.fromJson(
            Map<String, Object?>.from(json['core'] as Map),
          ),
    runtimeFiles: [
      for (final path in json['runtimeFiles'] as List? ?? const [])
        path.toString(),
    ],
    items: [
      for (final item in json['items'] as List? ?? const [])
        JournalItem.fromJson(Map<String, Object?>.from(item as Map)),
    ],
    subKey: json['subKey'] as String?,
    mixedPort: (json['mixedPort'] as num?)?.toInt(),
    tunRequested: json['tunRequested'] as bool? ?? false,
    tunActive: json['tunActive'] as bool? ?? false,
  );
}

/// Crash-safe JSON journal. Writes go to a temporary file first and replace the
/// previous generation; a `.bak` copy covers a crash between the two renames.
class RecoveryJournal {
  RecoveryJournal(this.file);

  final File file;
  RecoveryRecord? _current;

  RecoveryRecord? get current => _current;
  bool get hasRecord => _current != null;

  Future<RecoveryRecord?> load() async {
    RecoveryRecord? loaded;
    try {
      loaded = await _read(file);
    } on FileSystemException {
      // A missing or damaged primary generation can still have a valid backup.
      loaded = await _read(_backup);
      if (loaded == null) rethrow;
    }
    loaded ??= await _read(_backup);
    _current = loaded;
    return loaded;
  }

  File get _backup => File('${file.path}.bak');

  Future<RecoveryRecord?> _read(File source) async {
    final String text;
    try {
      text = await source.readAsString();
    } on FileSystemException catch (error) {
      final code = error.osError?.errorCode;
      if (code == 2 || code == 3) return null;
      rethrow;
    }
    try {
      final json = Map<String, Object?>.from(jsonDecode(text) as Map);
      if (json['schema'] != 1) throw const FormatException('Unknown schema');
      return RecoveryRecord.fromJson(json);
    } catch (_) {
      throw FileSystemException('Invalid recovery journal', source.path);
    }
  }

  Future<void> save(RecoveryRecord record) async {
    _current = record;
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert(record.toJson()),
      flush: true,
    );
    if (await file.exists()) {
      try {
        await file.copy('${_backup.path}.new');
        await File('${_backup.path}.new').rename(_backup.path);
      } catch (_) {
        // Windows can refuse replacing the backup while another reader holds
        // it; the primary file is still valid until the rename below.
      }
    }
    await temp.rename(file.path);
  }

  Future<void> clear() async {
    // Keep the primary record available if a sidecar cannot be removed.
    for (final target in [
      File('${file.path}.tmp'),
      File('${_backup.path}.new'),
      _backup,
      file,
    ]) {
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await target.delete();
      }
    }
    _current = null;
  }
}
