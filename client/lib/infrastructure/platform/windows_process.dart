import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// Verifies that a PID recorded in the recovery journal still belongs to our
/// kernel before terminating it. A recycled PID of another program is never
/// touched.
abstract interface class ProcessInspector {
  Future<ProcessOwnership> ownership(int pid, String expectedPath);
  Future<bool> terminate(int pid, String expectedPath);
}

enum ProcessOwnership { missing, foreign, owned, unknown }

class WindowsProcessInspector implements ProcessInspector {
  const WindowsProcessInspector();

  static const int _processQueryLimitedInformation = 0x1000;
  static const int _processTerminate = 0x0001;
  static const int _synchronize = 0x00100000;
  static const int _errorInvalidParameter = 87;

  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');
  static final _openProcess = _kernel32
      .lookupFunction<
        IntPtr Function(
          Uint32 desiredAccess,
          Int32 inheritHandle,
          Uint32 processId,
        ),
        int Function(int, int, int)
      >('OpenProcess');
  static final _closeHandle = _kernel32
      .lookupFunction<Int32 Function(IntPtr handle), int Function(int)>(
        'CloseHandle',
      );
  static final _queryFullProcessImageNameW = _kernel32
      .lookupFunction<
        Int32 Function(
          IntPtr handle,
          Uint32 flags,
          Pointer<Utf16> buffer,
          Pointer<Uint32> size,
        ),
        int Function(int, int, Pointer<Utf16>, Pointer<Uint32>)
      >('QueryFullProcessImageNameW');
  static final _terminateProcess = _kernel32
      .lookupFunction<
        Int32 Function(IntPtr handle, Uint32 code),
        int Function(int, int)
      >('TerminateProcess');
  static final _lastError = _kernel32
      .lookupFunction<Uint32 Function(), int Function()>('GetLastError');
  static final _waitForSingleObject = _kernel32
      .lookupFunction<Uint32 Function(IntPtr, Uint32), int Function(int, int)>(
        'WaitForSingleObject',
      );

  String? _imagePath(int handle) {
    final buffer = calloc<Uint16>(32768);
    final size = calloc<Uint32>()..value = 32768;
    try {
      final ok = _queryFullProcessImageNameW(
        handle,
        0,
        buffer.cast<Utf16>(),
        size,
      );
      if (ok == 0) return null;
      return buffer.cast<Utf16>().toDartString(length: size.value);
    } finally {
      calloc.free(buffer);
      calloc.free(size);
    }
  }

  @override
  Future<ProcessOwnership> ownership(int pid, String expectedPath) async {
    if (pid <= 0) return ProcessOwnership.missing;
    final handle = _openProcess(
      _processQueryLimitedInformation | _synchronize,
      0,
      pid,
    );
    if (handle == 0) {
      return _lastError() == _errorInvalidParameter
          ? ProcessOwnership.missing
          : ProcessOwnership.unknown;
    }
    try {
      if (_waitForSingleObject(handle, 0) == 0) return ProcessOwnership.missing;
      final actual = _imagePath(handle);
      if (actual == null) return ProcessOwnership.unknown;
      return _normalize(actual) == _normalize(expectedPath)
          ? ProcessOwnership.owned
          : ProcessOwnership.foreign;
    } finally {
      _closeHandle(handle);
    }
  }

  Future<bool> belongsTo(int pid, String expectedPath) async =>
      await ownership(pid, expectedPath) == ProcessOwnership.owned;

  @override
  Future<bool> terminate(int pid, String expectedPath) async {
    if (pid <= 0) return false;
    final handle = _openProcess(
      _processTerminate | _processQueryLimitedInformation | _synchronize,
      0,
      pid,
    );
    if (handle == 0) return false;
    try {
      final actual = _imagePath(handle);
      if (actual == null || _normalize(actual) != _normalize(expectedPath)) {
        return false;
      }
      if (_terminateProcess(handle, 1) == 0) {
        return _waitForSingleObject(handle, 0) == 0;
      }
      final clock = Stopwatch()..start();
      while (clock.elapsed < const Duration(seconds: 5)) {
        final state = _waitForSingleObject(handle, 0);
        if (state == 0) return true;
        if (state != 258) return false; // WAIT_TIMEOUT
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return false;
    } finally {
      _closeHandle(handle);
    }
  }

  static String _normalize(String path) {
    final absolute = File(path.replaceAll('/', '\\')).absolute.path;
    final normal = Uri.file(absolute, windows: true).normalizePath();
    return normal.toFilePath(windows: true).toLowerCase();
  }
}
