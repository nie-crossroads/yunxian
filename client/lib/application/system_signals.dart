import 'package:flutter_riverpod/flutter_riverpod.dart';

/// External conditions that require re-checking the running session.
enum SystemSignalKind { offline, online, networkChanged, resumed }

class SystemSignal {
  const SystemSignal(this.kind, {this.at});
  final SystemSignalKind kind;
  final DateTime? at;
}

/// Injected in main by the Windows monitor; empty in demo/unit tests.
final systemSignalStreamProvider = Provider<Stream<SystemSignal>>(
  (ref) => const Stream<SystemSignal>.empty(),
);
