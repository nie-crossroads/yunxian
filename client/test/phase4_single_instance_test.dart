import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:yunxian/infrastructure/platform/single_instance.dart';

void main() {
  test('同一数据目录只允许一个实例持有锁，释放后可以重新获取', () {
    final dir = Directory.systemTemp.createTempSync('yunxian-instance-');
    addTearDown(() {
      try {
        if (dir.existsSync()) dir.deleteSync(recursive: true);
      } on FileSystemException {
        // Windows may keep the lock file handle briefly.
      }
    });
    final file = File('${dir.path}/instance.lock');
    final first = SingleInstanceLock(file);
    final second = SingleInstanceLock(file);
    expect(first.tryAcquire(), isTrue);
    expect(first.held, isTrue);
    expect(second.tryAcquire(), isFalse);
    expect(second.held, isFalse);

    first.release();
    expect(first.held, isFalse);
    expect(second.tryAcquire(), isTrue);
    second.release();

    // Re-acquiring the same instance is idempotent.
    final third = SingleInstanceLock(file);
    expect(third.tryAcquire(), isTrue);
    expect(third.tryAcquire(), isTrue);
    third.release();
  });
}
