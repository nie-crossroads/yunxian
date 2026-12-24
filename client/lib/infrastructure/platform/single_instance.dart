import 'dart:io';

/// Keeps a per-user-data lock for the lifetime of the process so a second
/// launch cannot create a duplicate window/tray. The native runner also uses a
/// named mutex and focuses the existing window before Dart starts.
class SingleInstanceLock {
  SingleInstanceLock(this.file);

  final File file;
  RandomAccessFile? _handle;

  bool get held => _handle != null;

  bool tryAcquire() {
    if (_handle != null) return true;
    file.parent.createSync(recursive: true);
    RandomAccessFile? handle;
    try {
      handle = file.openSync(mode: FileMode.append);
      handle.lockSync(FileLock.exclusive);
      _handle = handle;
      return true;
    } on FileSystemException catch (error) {
      handle?.closeSync();
      // ERROR_LOCK_VIOLATION (33) / ERROR_SHARING_VIOLATION (32) on Windows.
      final code = error.osError?.errorCode;
      if (code == 33 || code == 32) return false;
      rethrow;
    }
  }

  void release() {
    final handle = _handle;
    _handle = null;
    try {
      handle?.unlockSync();
    } catch (_) {}
    try {
      handle?.closeSync();
    } catch (_) {}
  }
}
