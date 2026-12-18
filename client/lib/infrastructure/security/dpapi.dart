import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

class DpapiException implements Exception {
  const DpapiException(this.operation, this.win32Error);
  final String operation;
  final int win32Error;
  @override
  String toString() => 'DpapiException($operation, win32=$win32Error)';
}

final class _DataBlob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

/// Minimal wrapper around CryptProtectData / CryptUnprotectData. The default
/// DPAPI scope is the current Windows user; no machine-wide key is used.
class Dpapi {
  static final DynamicLibrary _crypt32 = DynamicLibrary.open('crypt32.dll');
  static final DynamicLibrary _kernel32 = DynamicLibrary.open('kernel32.dll');

  static final _protect = _crypt32
      .lookupFunction<
        Int32 Function(
          Pointer<_DataBlob> pDataIn,
          Pointer<Utf16> szDataDescr,
          Pointer<_DataBlob> pOptionalEntropy,
          Pointer<Void> pvReserved,
          Pointer<Void> pPromptStruct,
          Uint32 dwFlags,
          Pointer<_DataBlob> pDataOut,
        ),
        int Function(
          Pointer<_DataBlob>,
          Pointer<Utf16>,
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<Void>,
          int,
          Pointer<_DataBlob>,
        )
      >('CryptProtectData');
  static final _unprotect = _crypt32
      .lookupFunction<
        Int32 Function(
          Pointer<_DataBlob> pDataIn,
          Pointer<Pointer<Utf16>> ppszDataDescr,
          Pointer<_DataBlob> pOptionalEntropy,
          Pointer<Void> pvReserved,
          Pointer<Void> pPromptStruct,
          Uint32 dwFlags,
          Pointer<_DataBlob> pDataOut,
        ),
        int Function(
          Pointer<_DataBlob>,
          Pointer<Pointer<Utf16>>,
          Pointer<_DataBlob>,
          Pointer<Void>,
          Pointer<Void>,
          int,
          Pointer<_DataBlob>,
        )
      >('CryptUnprotectData');
  static final _localFree = _kernel32
      .lookupFunction<
        Pointer<Void> Function(Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>)
      >('LocalFree');
  static final _getLastError = _kernel32
      .lookupFunction<Uint32 Function(), int Function()>('GetLastError');

  static const int _uiForbidden = 0x1;

  static Uint8List protect(Uint8List data, {Uint8List? entropy}) {
    final input = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    final inputBlob = calloc<_DataBlob>();
    final outputBlob = calloc<_DataBlob>();
    Pointer<_DataBlob> entropyBlob = nullptr;
    Pointer<Uint8> entropyBuffer = nullptr;
    try {
      input.asTypedList(data.length).setAll(0, data);
      inputBlob.ref.cbData = data.length;
      inputBlob.ref.pbData = input;
      if (entropy != null && entropy.isNotEmpty) {
        entropyBuffer = calloc<Uint8>(entropy.length);
        entropyBuffer.asTypedList(entropy.length).setAll(0, entropy);
        entropyBlob = calloc<_DataBlob>();
        entropyBlob.ref.cbData = entropy.length;
        entropyBlob.ref.pbData = entropyBuffer;
      }
      final ok = _protect(
        inputBlob,
        nullptr,
        entropyBlob,
        nullptr,
        nullptr,
        _uiForbidden,
        outputBlob,
      );
      if (ok == 0) {
        throw DpapiException('protect', _getLastError());
      }
      final length = outputBlob.ref.cbData;
      final result = Uint8List.fromList(
        outputBlob.ref.pbData.asTypedList(length),
      );
      _localFree(outputBlob.ref.pbData.cast<Void>());
      return result;
    } finally {
      calloc.free(input);
      calloc.free(inputBlob);
      calloc.free(outputBlob);
      if (entropyBlob != nullptr) calloc.free(entropyBlob);
      if (entropyBuffer != nullptr) calloc.free(entropyBuffer);
    }
  }

  static Uint8List unprotect(Uint8List data, {Uint8List? entropy}) {
    final input = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    final inputBlob = calloc<_DataBlob>();
    final outputBlob = calloc<_DataBlob>();
    Pointer<_DataBlob> entropyBlob = nullptr;
    Pointer<Uint8> entropyBuffer = nullptr;
    try {
      input.asTypedList(data.length).setAll(0, data);
      inputBlob.ref.cbData = data.length;
      inputBlob.ref.pbData = input;
      if (entropy != null && entropy.isNotEmpty) {
        entropyBuffer = calloc<Uint8>(entropy.length);
        entropyBuffer.asTypedList(entropy.length).setAll(0, entropy);
        entropyBlob = calloc<_DataBlob>();
        entropyBlob.ref.cbData = entropy.length;
        entropyBlob.ref.pbData = entropyBuffer;
      }
      final ok = _unprotect(
        inputBlob,
        nullptr,
        entropyBlob,
        nullptr,
        nullptr,
        _uiForbidden,
        outputBlob,
      );
      if (ok == 0) {
        throw DpapiException('unprotect', _getLastError());
      }
      final length = outputBlob.ref.cbData;
      final result = Uint8List.fromList(
        outputBlob.ref.pbData.asTypedList(length),
      );
      _localFree(outputBlob.ref.pbData.cast<Void>());
      return result;
    } finally {
      calloc.free(input);
      calloc.free(inputBlob);
      calloc.free(outputBlob);
      if (entropyBlob != nullptr) calloc.free(entropyBlob);
      if (entropyBuffer != nullptr) calloc.free(entropyBuffer);
    }
  }
}
