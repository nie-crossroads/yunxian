import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/domain/server.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/security/dpapi.dart';
import 'package:yunxian/infrastructure/storage/server_repository.dart';

void main() {
  group('DPAPI', () {
    test('当前用户范围加解密往返，错误熵无法解密', () {
      final secret = Uint8List.fromList(
        utf8.encode('yunxian-test-secret-0123456789'),
      );
      final entropy = Uint8List.fromList(utf8.encode('entropy-v1'));
      final cipher = Dpapi.protect(secret, entropy: entropy);
      expect(cipher.length, greaterThan(secret.length));
      expect(cipher, isNot(equals(secret)));
      expect(Dpapi.unprotect(cipher, entropy: entropy), secret);
      expect(
        () => Dpapi.unprotect(
          cipher,
          entropy: Uint8List.fromList(utf8.encode('other')),
        ),
        throwsA(isA<DpapiException>()),
      );
      expect(
        () => Dpapi.unprotect(
          Uint8List.fromList(cipher.sublist(0, cipher.length - 1)),
          entropy: entropy,
        ),
        throwsA(isA<DpapiException>()),
      );
    });
  });

  group('设备密钥库', () {
    late Directory temp;
    late FileDeviceKeyStore store;

    setUp(() {
      temp = Directory.systemTemp.createTempSync('yunxian-keys-');
      store = FileDeviceKeyStore(directory: Directory('${temp.path}/keys'));
    });

    tearDown(() {
      if (temp.existsSync()) temp.deleteSync(recursive: true);
    });

    test('生成、解密与撤销，磁盘文件不是明文私钥', () async {
      final key = await store.create('device-01');
      expect(key.keyRef, startsWith('device-device_01-'));
      final publicBytes = base64.decode(key.publicKey);
      expect(publicBytes, hasLength(32));
      expect(await store.readPublicKey(key.keyRef), key.publicKey);
      final raw = await store.resolve(key.keyRef);
      expect(raw, hasLength(32));
      final file = File('${temp.path}/keys/${key.keyRef}.key');
      expect(file.existsSync(), isTrue);
      final onDisk = file.readAsBytesSync();
      expect(onDisk.sublist(0, 4), [0x59, 0x58, 0x4b, 0x31]);
      // Raw private key bytes must not appear verbatim on disk.
      var foundRaw = false;
      for (var i = 0; i + raw.length <= onDisk.length; i++) {
        var same = true;
        for (var j = 0; j < raw.length; j++) {
          if (onDisk[i + j] != raw[j]) {
            same = false;
            break;
          }
        }
        if (same) {
          foundRaw = true;
          break;
        }
      }
      expect(foundRaw, isFalse);
      expect(
        utf8.decode(onDisk, allowMalformed: true),
        isNot(contains(base64.encode(raw))),
      );
      final second = await store.create('device-01');
      expect(second.keyRef, isNot(key.keyRef));
      expect(await store.resolve(second.keyRef), isNot(raw));

      await store.revoke(key.keyRef);
      expect(file.existsSync(), isFalse);
      expect(
        () => store.resolve(key.keyRef),
        throwsA(isA<KeyStoreException>()),
      );
    });

    test('旧服务器资料可编辑，手动切换跨重启保留，设备身份不变', () async {
      final key = await store.create('windows');
      final file = File('${temp.path}/servers.json');
      final repository = JsonServerRepository(file);
      final legacy = ServerProfile(
        id: 'existing',
        label: 'AWS',
        endpoint: '192.0.2.1:51820',
        publicKey: key.publicKey,
        deviceId: 'windows',
        keyRef: key.keyRef,
        addresses: const ['10.88.77.2/32'],
      );
      await repository.save(legacy);
      final alternate = ServerProfile.fromJson({
        ...legacy.toJson(),
        'id': 'alternate',
        'endpoint': '[2001:db8::1]:51820',
      });
      await repository.save(alternate);
      expect((await repository.list()).first.id, 'existing');
      await repository.select('alternate');
      await repository.save(
        ServerProfile.fromJson({
          ...legacy.toJson(),
          'label': 'AWS Sydney',
          'country': '澳大利亚',
        }),
      );
      final reloaded = await JsonServerRepository(file).list();
      expect(reloaded.map((profile) => profile.id), ['alternate', 'existing']);
      expect(reloaded.last.country, '澳大利亚');
      expect(reloaded.last.keyRef, key.keyRef);
      expect(await store.readPublicKey(reloaded.last.keyRef), key.publicKey);
    });

    test('篡改、错误格式与非法引用会被拒绝', () async {
      final key = await store.create('device-02');
      final file = File('${temp.path}/keys/${key.keyRef}.key');
      final bytes = file.readAsBytesSync();
      final tampered = Uint8List.fromList(bytes);
      tampered[tampered.length - 1] ^= 0xff;
      file.writeAsBytesSync(tampered);
      expect(
        () => store.resolve(key.keyRef),
        throwsA(isA<KeyStoreException>()),
      );

      file.writeAsBytesSync([
        0x00,
        0x01,
        0x02,
        0x03,
        ...List<int>.filled(80, 1),
      ]);
      expect(
        () => store.resolve(key.keyRef),
        throwsA(isA<KeyStoreException>()),
      );
      expect(
        () => store.resolve('../escape'),
        throwsA(isA<KeyStoreException>()),
      );
      expect(() => store.resolve('bad/ref'), throwsA(isA<KeyStoreException>()));
    });
  });
}
