import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Thrown when a registry operation fails. [win32Error] is the raw Win32 code.
class RegistryException implements Exception {
  const RegistryException(this.operation, this.win32Error);
  final String operation;
  final int win32Error;

  @override
  String toString() => 'RegistryException($operation, win32=$win32Error)';
}

/// A serializable registry value. Only the types used by the Internet Settings
/// proxy keys are interpreted; unknown types are preserved as raw bytes.
class RegistryValue {
  const RegistryValue(this.type, this.value);

  const RegistryValue.dword(int value) : this(4, value);
  const RegistryValue.string(String value) : this(1, value);

  final int type;

  /// int for REG_DWORD, String for REG_SZ/REG_EXPAND_SZ, [Uint8List] otherwise.
  final Object value;

  static const int regSz = 1;
  static const int regExpandSz = 2;
  static const int regBinary = 3;
  static const int regDword = 4;

  Map<String, Object?> toJson() => {
    'type': type,
    'value': value is Uint8List
        ? {'base64': _base64(value as Uint8List)}
        : value,
  };

  factory RegistryValue.fromJson(Map<String, Object?> json) {
    final type = json['type'] as int;
    final raw = json['value'];
    if (type == regDword) return RegistryValue(type, raw as int);
    if (type == regSz || type == regExpandSz) {
      return RegistryValue(type, raw as String);
    }
    if (raw is Map && raw['base64'] is String) {
      return RegistryValue(type, _unbase64(raw['base64'] as String));
    }
    return RegistryValue(type, raw as String);
  }

  static String _base64(Uint8List bytes) {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    final out = StringBuffer();
    for (var i = 0; i < bytes.length; i += 3) {
      final a = bytes[i];
      final b = i + 1 < bytes.length ? bytes[i + 1] : 0;
      final c = i + 2 < bytes.length ? bytes[i + 2] : 0;
      out.write(alphabet[a >> 2]);
      out.write(alphabet[((a & 3) << 4) | (b >> 4)]);
      out.write(
        i + 1 < bytes.length ? alphabet[((b & 15) << 2) | (c >> 6)] : '=',
      );
      out.write(i + 2 < bytes.length ? alphabet[c & 63] : '=');
    }
    return out.toString();
  }

  static Uint8List _unbase64(String text) {
    const alphabet =
        'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
    final bytes = <int>[];
    var buffer = 0;
    var bits = 0;
    for (final rune in text.codeUnits) {
      if (rune == 61) break;
      final value = alphabet.indexOf(String.fromCharCode(rune));
      if (value < 0) continue;
      buffer = (buffer << 6) | value;
      bits += 6;
      if (bits >= 8) {
        bits -= 8;
        bytes.add((buffer >> bits) & 0xff);
      }
    }
    return Uint8List.fromList(bytes);
  }

  @override
  bool operator ==(Object other) {
    if (other is! RegistryValue || other.type != type) return false;
    if (value is Uint8List && other.value is Uint8List) {
      final a = value as Uint8List;
      final b = other.value as Uint8List;
      if (a.length != b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (a[i] != b[i]) return false;
      }
      return true;
    }
    return value == other.value;
  }

  @override
  int get hashCode => Object.hash(
    type,
    value is Uint8List ? Object.hashAll(value as Uint8List) : value,
  );

  @override
  String toString() => switch (type) {
    regDword => 'REG_DWORD($value)',
    regSz => 'REG_SZ($value)',
    regExpandSz => 'REG_EXPAND_SZ($value)',
    _ => 'REG($type)',
  };
}

abstract interface class RegistryStore {
  RegistryValue? read(String subKey, String name);
  void write(String subKey, String name, RegistryValue value);
  void delete(String subKey, String name);
  void ensureKey(String subKey);
  void deleteTree(String subKey);
  void notifyProxyChanged();
}

/// Registry calls needed by the Windows system-proxy adapter. Tests inject an
/// in-memory implementation of [RegistryStore].
class WindowsRegistryStore implements RegistryStore {
  WindowsRegistryStore({this.rootKey = hkeyCurrentUser});

  static const int hkeyCurrentUser = 0x80000001;
  static const int _keyQueryValue = 0x0001;
  static const int _keySetValue = 0x0002;
  static const int _errorFileNotFound = 2;
  static const int _internetOptionRefresh = 37;
  static const int _internetOptionSettingsChanged = 39;

  final int rootKey;

  late final _advapi32 = DynamicLibrary.open('advapi32.dll');
  late final _wininet = DynamicLibrary.open('wininet.dll');

  late final _regOpenKeyExW = _advapi32
      .lookupFunction<
        Int32 Function(
          IntPtr hKey,
          Pointer<Utf16> lpSubKey,
          Uint32 ulOptions,
          Uint32 samDesired,
          Pointer<IntPtr> phkResult,
        ),
        int Function(int, Pointer<Utf16>, int, int, Pointer<IntPtr>)
      >('RegOpenKeyExW');
  late final _regCreateKeyExW = _advapi32
      .lookupFunction<
        Int32 Function(
          IntPtr hKey,
          Pointer<Utf16> lpSubKey,
          Uint32 reserved,
          Pointer<Utf16> lpClass,
          Uint32 options,
          Uint32 samDesired,
          Pointer<Void> lpSecurityAttributes,
          Pointer<IntPtr> phkResult,
          Pointer<Uint32> lpdwDisposition,
        ),
        int Function(
          int,
          Pointer<Utf16>,
          int,
          Pointer<Utf16>,
          int,
          int,
          Pointer<Void>,
          Pointer<IntPtr>,
          Pointer<Uint32>,
        )
      >('RegCreateKeyExW');
  late final _regCloseKey = _advapi32
      .lookupFunction<Int32 Function(IntPtr), int Function(int)>('RegCloseKey');
  late final _regQueryValueExW = _advapi32
      .lookupFunction<
        Int32 Function(
          IntPtr hKey,
          Pointer<Utf16> lpValueName,
          Pointer<Uint32> lpReserved,
          Pointer<Uint32> lpType,
          Pointer<Uint8> lpData,
          Pointer<Uint32> lpcbData,
        ),
        int Function(
          int,
          Pointer<Utf16>,
          Pointer<Uint32>,
          Pointer<Uint32>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        )
      >('RegQueryValueExW');
  late final _regSetValueExW = _advapi32
      .lookupFunction<
        Int32 Function(
          IntPtr hKey,
          Pointer<Utf16> lpValueName,
          Uint32 reserved,
          Uint32 dwType,
          Pointer<Uint8> lpData,
          Uint32 cbData,
        ),
        int Function(int, Pointer<Utf16>, int, int, Pointer<Uint8>, int)
      >('RegSetValueExW');
  late final _regDeleteValueW = _advapi32
      .lookupFunction<
        Int32 Function(IntPtr hKey, Pointer<Utf16> lpValueName),
        int Function(int, Pointer<Utf16>)
      >('RegDeleteValueW');
  late final _regDeleteTreeW = _advapi32
      .lookupFunction<
        Int32 Function(IntPtr hKey, Pointer<Utf16> lpSubKey),
        int Function(int, Pointer<Utf16>)
      >('RegDeleteTreeW');
  late final _internetSetOptionW = _wininet
      .lookupFunction<
        Int32 Function(
          IntPtr hInternet,
          Uint32 dwOption,
          Pointer<Void> lpBuffer,
          Uint32 dwBufferLength,
        ),
        int Function(int, int, Pointer<Void>, int)
      >('InternetSetOptionW');

  int? _open(String subKey, int access) {
    final keyPtr = subKey.toNativeUtf16();
    final handlePtr = calloc<IntPtr>();
    try {
      final status = _regOpenKeyExW(rootKey, keyPtr, 0, access, handlePtr);
      if (status == _errorFileNotFound) return null;
      if (status != 0) throw RegistryException('open', status);
      return handlePtr.value;
    } finally {
      calloc.free(keyPtr);
      calloc.free(handlePtr);
    }
  }

  void _close(int handle) => _regCloseKey(handle);

  @override
  RegistryValue? read(String subKey, String name) {
    final handle = _open(subKey, _keyQueryValue);
    if (handle == null) return null;
    final namePtr = name.toNativeUtf16();
    final typePtr = calloc<Uint32>();
    final sizePtr = calloc<Uint32>();
    Pointer<Uint8> dataPtr = nullptr;
    try {
      var status = _regQueryValueExW(
        handle,
        namePtr,
        nullptr,
        typePtr,
        nullptr,
        sizePtr,
      );
      if (status == _errorFileNotFound) return null;
      if (status != 0) throw RegistryException('query-size', status);
      final size = sizePtr.value;
      dataPtr = calloc<Uint8>(size == 0 ? 1 : size);
      final actual = calloc<Uint32>()..value = size;
      try {
        status = _regQueryValueExW(
          handle,
          namePtr,
          nullptr,
          typePtr,
          dataPtr,
          actual,
        );
        if (status != 0) throw RegistryException('query', status);
        final type = typePtr.value;
        final count = actual.value;
        if (type == RegistryValue.regDword) {
          if (count < 4) throw const RegistryException('query-dword', 0);
          return RegistryValue(type, dataPtr.cast<Uint32>().value);
        }
        if (type == RegistryValue.regSz || type == RegistryValue.regExpandSz) {
          final units = count ~/ 2;
          final codes = <int>[];
          final words = dataPtr.cast<Uint16>();
          for (var i = 0; i < units; i++) {
            final unit = words[i];
            if (unit == 0) break;
            codes.add(unit);
          }
          return RegistryValue(type, String.fromCharCodes(codes));
        }
        return RegistryValue(
          type,
          Uint8List.fromList(dataPtr.asTypedList(count)),
        );
      } finally {
        calloc.free(actual);
      }
    } finally {
      if (dataPtr != nullptr) calloc.free(dataPtr);
      calloc.free(typePtr);
      calloc.free(sizePtr);
      calloc.free(namePtr);
      _close(handle);
    }
  }

  @override
  void write(String subKey, String name, RegistryValue value) {
    final handle = _open(subKey, _keySetValue);
    if (handle == null) {
      throw const RegistryException('open-write', _errorFileNotFound);
    }
    final namePtr = name.toNativeUtf16();
    Pointer<Uint8> dataPtr = nullptr;
    try {
      var length = 0;
      if (value.type == RegistryValue.regDword) {
        final dword = calloc<Uint32>()..value = value.value as int;
        dataPtr = dword.cast<Uint8>();
        length = 4;
      } else if (value.type == RegistryValue.regSz ||
          value.type == RegistryValue.regExpandSz) {
        final text = value.value as String;
        final units = calloc<Uint16>(text.length + 1);
        for (var i = 0; i < text.length; i++) {
          units[i] = text.codeUnitAt(i);
        }
        units[text.length] = 0;
        dataPtr = units.cast<Uint8>();
        length = (text.length + 1) * 2;
      } else if (value.value is Uint8List) {
        final bytes = value.value as Uint8List;
        final buffer = calloc<Uint8>(bytes.isEmpty ? 1 : bytes.length);
        buffer.asTypedList(bytes.length).setAll(0, bytes);
        dataPtr = buffer;
        length = bytes.length;
      } else {
        throw ArgumentError('unsupported registry value ${value.type}');
      }
      final status = _regSetValueExW(
        handle,
        namePtr,
        0,
        value.type,
        dataPtr,
        length,
      );
      if (status != 0) throw RegistryException('set', status);
    } finally {
      if (dataPtr != nullptr) calloc.free(dataPtr);
      calloc.free(namePtr);
      _close(handle);
    }
  }

  @override
  void delete(String subKey, String name) {
    final handle = _open(subKey, _keySetValue);
    if (handle == null) return;
    final namePtr = name.toNativeUtf16();
    try {
      final status = _regDeleteValueW(handle, namePtr);
      if (status != 0 && status != _errorFileNotFound) {
        throw RegistryException('delete', status);
      }
    } finally {
      calloc.free(namePtr);
      _close(handle);
    }
  }

  @override
  void ensureKey(String subKey) {
    final keyPtr = subKey.toNativeUtf16();
    final handlePtr = calloc<IntPtr>();
    final disposition = calloc<Uint32>();
    try {
      final status = _regCreateKeyExW(
        rootKey,
        keyPtr,
        0,
        nullptr,
        0,
        _keyQueryValue | _keySetValue,
        nullptr,
        handlePtr,
        disposition,
      );
      if (status != 0) throw RegistryException('create', status);
      _close(handlePtr.value);
    } finally {
      calloc.free(keyPtr);
      calloc.free(handlePtr);
      calloc.free(disposition);
    }
  }

  @override
  void deleteTree(String subKey) {
    final keyPtr = subKey.toNativeUtf16();
    try {
      final status = _regDeleteTreeW(rootKey, keyPtr);
      if (status != 0 && status != _errorFileNotFound) {
        throw RegistryException('delete-tree', status);
      }
    } finally {
      calloc.free(keyPtr);
    }
  }

  @override
  void notifyProxyChanged() {
    _internetSetOptionW(0, _internetOptionSettingsChanged, nullptr, 0);
    _internetSetOptionW(0, _internetOptionRefresh, nullptr, 0);
  }
}
