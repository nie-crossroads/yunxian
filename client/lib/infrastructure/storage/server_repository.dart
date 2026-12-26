import 'dart:convert';
import 'dart:io';

import '../../application/server_ports.dart';
import '../../domain/server.dart';

/// Server metadata in schema version 1. The first entry is the selected server.
/// Device keys live in the DPAPI-backed store and are referenced by `keyRef`.
class JsonServerRepository implements ServerCatalog {
  JsonServerRepository(this.file);

  final File file;

  @override
  Future<List<ServerProfile>> list() async {
    if (!await file.exists()) return const [];
    final text = await file.readAsString();
    if (text.trim().isEmpty) return const [];
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const FormatException('servers.json must be an object');
    }
    final servers = decoded['servers'];
    if (servers is! List) {
      throw const FormatException('servers.json is missing the servers list');
    }
    return [
      for (final entry in servers)
        ServerProfile.fromJson(Map<String, Object?>.from(entry as Map)),
    ];
  }

  Future<void> save(ServerProfile profile) => _mutate((profiles) {
    final index = profiles.indexWhere((item) => item.id == profile.id);
    if (index < 0) {
      profiles.add(profile);
    } else {
      profiles[index] = profile;
    }
  });

  @override
  Future<void> select(String id) => _mutate((profiles) {
    final index = profiles.indexWhere((item) => item.id == id);
    if (index < 0) throw const FormatException('找不到要选择的服务器');
    profiles.insert(0, profiles.removeAt(index));
  });

  Future<void> remove(String id) =>
      _mutate((profiles) => profiles.removeWhere((item) => item.id == id));

  Future<void> _mutate(void Function(List<ServerProfile>) update) async {
    await file.parent.create(recursive: true);
    final lock = await File('${file.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      final profiles = [...await list()];
      update(profiles);
      await _write(profiles);
    } finally {
      await lock.close();
    }
  }

  Future<void> _write(List<ServerProfile> profiles) async {
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'schema': 1,
        'servers': [for (final profile in profiles) profile.toJson()],
      }),
      flush: true,
    );
    await temp.rename(file.path);
  }
}
