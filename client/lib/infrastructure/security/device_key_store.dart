import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import 'dpapi.dart';

class KeyStoreException implements Exception {
  const KeyStoreException(this.message);
  final String message;
  @override
  String toString() => 'KeyStoreException($message)';
}

class DeviceKey {
  const DeviceKey({required this.keyRef, required this.publicKey});
  final String keyRef;

  /// Base64 of the 32-byte X25519 public key to register on the server.
  final String publicKey;
}

abstract interface class KeyProtector {
  Uint8List protect(Uint8List data, {required Uint8List entropy});
  Uint8List unprotect(Uint8List data, {required Uint8List entropy});
}

class DpapiKeyProtector implements KeyProtector {
  const DpapiKeyProtector();

  @override
  Uint8List protect(Uint8List data, {required Uint8List entropy}) =>
      Dpapi.protect(data, entropy: entropy);

  @override
  Uint8List unprotect(Uint8List data, {required Uint8List entropy}) =>
      Dpapi.unprotect(data, entropy: entropy);
}

/// File-backed device key store. Each private key is generated from a secure
/// RNG, protected with DPAPI before touching disk, and only referenced by an
/// opaque [keyRef]. Plain key bytes never appear in files, logs or configs.
class FileDeviceKeyStore {
  FileDeviceKeyStore({
    required this.directory,
    KeyProtector? protector,
    Random? random,
  }) : _protector = protector ?? const DpapiKeyProtector(),
       _random = random ?? Random.secure();

  final Directory directory;
  final KeyProtector _protector;
  final Random _random;

  static final Uint8List _entropy = Uint8List.fromList(
    utf8.encode('yunxian.device-key.v1'),
  );
  static const List<int> _magic = [0x59, 0x58, 0x4b, 0x31]; // YXK1
  static final X25519 _x25519 = X25519();

  File _file(String keyRef) {
    if (!RegExp(r'^[A-Za-z0-9._-]+$').hasMatch(keyRef)) {
      throw const KeyStoreException('无效的密钥引用');
    }
    return File('${directory.path}${Platform.pathSeparator}$keyRef.key');
  }

  Future<DeviceKey> create(String deviceId) async {
    await directory.create(recursive: true);
    final raw = Uint8List.fromList(
      List<int>.generate(32, (_) => _random.nextInt(256)),
    );
    // Clamp exactly like X25519 / WireGuard does.
    raw[0] &= 248;
    raw[31] &= 127;
    raw[31] |= 64;
    final pair = await _x25519.newKeyPairFromSeed(raw);
    final publicKey = await pair.extractPublicKey();
    final keyRef =
        'device-${deviceId.replaceAll(RegExp(r'[^A-Za-z0-9]'), '_')}-${_hex(List<int>.generate(6, (_) => _random.nextInt(256)))}';
    final ciphertext = _protector.protect(raw, entropy: _entropy);
    final file = _file(keyRef);
    final temp = File('${file.path}.tmp');
    await temp.writeAsBytes([..._magic, ...ciphertext], flush: true);
    await temp.rename(file.path);
    raw.fillRange(0, raw.length, 0);
    return DeviceKey(keyRef: keyRef, publicKey: base64.encode(publicKey.bytes));
  }

  Future<Uint8List> resolve(String keyRef) async {
    final file = _file(keyRef);
    if (!await file.exists()) {
      throw const KeyStoreException('未找到该设备的密钥，请重新授权该设备');
    }
    final bytes = await file.readAsBytes();
    if (bytes.length <= _magic.length + 16) {
      throw const KeyStoreException('设备密钥文件损坏');
    }
    for (var i = 0; i < _magic.length; i++) {
      if (bytes[i] != _magic[i]) {
        throw const KeyStoreException('设备密钥文件格式不受支持');
      }
    }
    try {
      return _protector.unprotect(
        Uint8List.sublistView(bytes, _magic.length),
        entropy: _entropy,
      );
    } on DpapiException {
      throw const KeyStoreException('无法用当前 Windows 用户解密设备密钥');
    }
  }

  Future<String> readPublicKey(String keyRef) async {
    final raw = await resolve(keyRef);
    try {
      final pair = await _x25519.newKeyPairFromSeed(raw);
      final publicKey = await pair.extractPublicKey();
      return base64.encode(publicKey.bytes);
    } finally {
      raw.fillRange(0, raw.length, 0);
    }
  }

  Future<void> revoke(String keyRef) async {
    final file = _file(keyRef);
    try {
      final type = await FileSystemEntity.type(file.path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type != FileSystemEntityType.file) {
        throw const KeyStoreException('设备密钥路径异常，未执行清理');
      }
      await file.writeAsBytes(List<int>.filled(64, 0), flush: true);
      await file.delete();
    } on FileSystemException {
      throw const KeyStoreException('无法撤销设备密钥');
    }
  }

  static String _hex(List<int> bytes) =>
      bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
}
