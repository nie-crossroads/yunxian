import 'dart:convert';
import 'dart:io';

import '../../application/server_ports.dart';
import '../../domain/server.dart';
import '../security/device_key_store.dart';

enum ServerRemoval { keyRetained, keyRemoved, keyCleanupFailed }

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

  /// Only remove a key after committing the catalog without its last user.
  /// Keep the catalog lock through cleanup so a concurrent edit cannot claim
  /// the key in between. Test fixtures can remove just their temporary profile.
  Future<ServerRemoval> remove(
    String id, {
    List<ServerProfile>? expectedProfiles,
    FileDeviceKeyStore? keyStore,
  }) => _withLock((profiles) async {
    if (expectedProfiles != null &&
        jsonEncode(profiles) != jsonEncode(expectedProfiles)) {
      throw StateError('服务器列表已更改，已取消删除。请重启云弦后核对。');
    }
    final matches = profiles.where((profile) => profile.id == id);
    if (matches.length != 1) {
      throw StateError('服务器资料缺失或标识重复，已取消删除。请核对本机资料。');
    }
    final removed = matches.single;
    profiles.remove(removed);
    await _write(profiles);
    final ref = removed.keyRef.toLowerCase();
    if (keyStore == null ||
        profiles.any((profile) => profile.keyRef.toLowerCase() == ref)) {
      return ServerRemoval.keyRetained;
    }
    try {
      await keyStore.revoke(removed.keyRef);
      return ServerRemoval.keyRemoved;
    } on KeyStoreException {
      // Revocation may have already wiped the file. Never restore a profile
      // that could now point to an unusable key.
      return ServerRemoval.keyCleanupFailed;
    }
  });

  Future<void> _mutate(void Function(List<ServerProfile>) update) =>
      _withLock((profiles) async {
        update(profiles);
        await _write(profiles);
      });

  Future<T> _withLock<T>(Future<T> Function(List<ServerProfile>) action) async {
    await file.parent.create(recursive: true);
    final lock = await File('${file.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      return await action([...await list()]);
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
