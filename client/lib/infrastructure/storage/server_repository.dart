import 'dart:convert';
import 'dart:io';

import '../../domain/server.dart';

/// Non-secret server metadata store used before phase 3 adds the registration
/// UI. Files are user-managed JSON with schema version 1; device keys live in
/// the DPAPI-backed key store and are referenced only by `keyRef`.
class JsonServerRepository {
  JsonServerRepository(this.file);

  final File file;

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

  Future<void> save(ServerProfile profile) async {
    final profiles = await list();
    final next = [
      for (final existing in profiles)
        if (existing.id != profile.id) existing,
      profile,
    ];
    await _write(next);
  }

  Future<void> remove(String id) async {
    final profiles = await list();
    await _write([
      for (final profile in profiles)
        if (profile.id != id) profile,
    ]);
  }

  Future<void> _write(List<ServerProfile> profiles) async {
    await file.parent.create(recursive: true);
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(
      const JsonEncoder.withIndent('  ').convert({
        'schema': 1,
        'servers': [for (final profile in profiles) profile.toJson()],
      }),
      flush: true,
    );
    if (await file.exists()) await file.delete();
    await temp.rename(file.path);
  }
}
