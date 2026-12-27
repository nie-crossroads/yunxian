import 'dart:io';

/// Owns one pair of loopback TCP listeners while a kernel config is written.
/// Release immediately before launching Mihomo, and again in the caller's
/// finally block in case preparation was interrupted.
class LoopbackPorts {
  LoopbackPorts([this._allocate]);

  final Future<int> Function()? _allocate;
  final List<ServerSocket> _listeners = [];
  bool _reserved = false;
  Set<int> _previous = const {};

  // A latency probe can be followed immediately by a regular session. Avoid
  // reusing that kernel's ports even though the two owners are independent.
  static Set<int> _lastSystemPair = const {};

  Future<({int mixed, int controller})> reserve({
    void Function()? check,
  }) async {
    if (_reserved) throw StateError('回环端口尚未释放');
    _reserved = true;
    final ports = <int>{};
    final allocate = _allocate;
    try {
      for (var attempt = 0; attempt < 8; attempt++) {
        check?.call();
        final int port;
        if (allocate == null) {
          final socket = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          _listeners.add(socket);
          port = socket.port;
        } else {
          port = await allocate();
        }
        check?.call();
        if (port < 1 ||
            port > 65535 ||
            _previous.contains(port) ||
            (allocate == null && _lastSystemPair.contains(port))) {
          continue;
        }
        ports.add(port);
        if (ports.length == 2) {
          _previous = ports;
          if (allocate == null) _lastSystemPair = ports;
          return (mixed: ports.first, controller: ports.last);
        }
      }
      throw const SocketException('No distinct loopback ports available');
    } catch (_) {
      await release();
      rethrow;
    }
  }

  Future<void> release() async {
    if (!_reserved) return;
    try {
      await Future.wait(_listeners.map((socket) => socket.close()));
    } finally {
      _listeners.clear();
      _reserved = false;
    }
  }
}
