import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../../application/system_signals.dart';

class SystemProbeSample {
  const SystemProbeSample({required this.online, required this.fingerprint});
  final bool online;
  final String fingerprint;
}

typedef SystemProbe = Future<SystemProbeSample> Function();

/// Watches for network changes and resume-from-sleep without polling the
/// network stack aggressively. The clock gap catches a suspended process whose
/// periodic timer resumes late.
class SystemMonitor {
  SystemMonitor({
    SystemProbe? probe,
    this.interval = const Duration(seconds: 3),
    this.resumeGap = const Duration(seconds: 15),
    DateTime Function()? now,
  }) : probe = probe ?? probeSystemNetwork,
       _now = now ?? DateTime.now;

  final SystemProbe probe;
  final Duration interval;
  final Duration resumeGap;
  final DateTime Function() _now;
  final StreamController<SystemSignal> _signals =
      StreamController<SystemSignal>.broadcast();

  Timer? _timer;
  DateTime? _lastTick;
  bool? _online;
  String? _fingerprint;
  bool _checking = false;
  bool _disposed = false;

  Stream<SystemSignal> get signals => _signals.stream;

  void start() {
    if (_timer != null || _disposed) return;
    _lastTick = _now();
    unawaited(check());
    _timer = Timer.periodic(interval, (_) => unawaited(check()));
  }

  /// @visibleForTesting
  Future<void> check() async {
    if (_disposed || _checking) return;
    _checking = true;
    try {
      final now = _now();
      final previous = _lastTick;
      _lastTick = now;
      if (previous != null && now.difference(previous) >= resumeGap) {
        _emit(SystemSignalKind.resumed, now);
      }
      final sample = await probe();
      if (_disposed) return;
      final knownOnline = _online;
      if (knownOnline == null) {
        _online = sample.online;
        _fingerprint = sample.fingerprint;
        if (!sample.online) _emit(SystemSignalKind.offline, now);
        return;
      }
      if (knownOnline != sample.online) {
        _online = sample.online;
        _fingerprint = sample.fingerprint;
        _emit(
          sample.online ? SystemSignalKind.online : SystemSignalKind.offline,
          now,
        );
        return;
      }
      if (sample.online && sample.fingerprint != _fingerprint) {
        _fingerprint = sample.fingerprint;
        _emit(SystemSignalKind.networkChanged, now);
      }
    } catch (_) {
      if (!_disposed && _online == true) {
        _online = false;
        _fingerprint = '';
        _emit(SystemSignalKind.offline, _now());
      }
    } finally {
      _checking = false;
    }
  }

  void _emit(SystemSignalKind kind, DateTime at) {
    if (_disposed || _signals.isClosed) return;
    _signals.add(SystemSignal(kind, at: at));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _timer?.cancel();
    _timer = null;
    unawaited(_signals.close());
  }
}

Future<SystemProbeSample> probeSystemNetwork() async {
  try {
    final interfaces = await NetworkInterface.list(
      includeLoopback: false,
      includeLinkLocal: false,
      type: InternetAddressType.any,
    );
    final entries = <String>[];
    for (final interface in interfaces) {
      final addresses = [
        for (final address in interface.addresses)
          if (!address.isLoopback && !address.isLinkLocal) address.address,
      ]..sort();
      if (addresses.isNotEmpty) {
        entries.add('${interface.name}:${addresses.join(',')}');
      }
    }
    entries.sort();
    if (entries.isEmpty) {
      return const SystemProbeSample(online: false, fingerprint: '');
    }
    final connected = _windowsInternetConnected();
    return SystemProbeSample(
      online: connected && entries.isNotEmpty,
      fingerprint: entries.join('|'),
    );
  } catch (_) {
    return const SystemProbeSample(online: false, fingerprint: '');
  }
}

bool _windowsInternetConnected() {
  if (!Platform.isWindows) return true;
  try {
    final flags = calloc<Uint32>();
    try {
      return _internetGetConnectedState(flags, 0) != 0;
    } finally {
      calloc.free(flags);
    }
  } catch (_) {
    return true;
  }
}

final _winInet = DynamicLibrary.open('wininet.dll');
final _internetGetConnectedState = _winInet
    .lookupFunction<
      Int32 Function(Pointer<Uint32>, Uint32),
      int Function(Pointer<Uint32>, int)
    >('InternetGetConnectedState');
