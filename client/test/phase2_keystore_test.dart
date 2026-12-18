import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/infrastructure/security/device_key_store.dart';
import 'package:yunxian/infrastructure/security/dpapi.dart';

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
