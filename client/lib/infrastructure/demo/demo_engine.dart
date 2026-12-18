import 'dart:async';

import '../../application/engine.dart';
import '../../domain/engine.dart';
import '../../domain/session.dart';

enum DemoOutcome { success, timeout, failure }

class DemoEngine extends NetworkEngine {
  DemoEngine({this.outcome = DemoOutcome.success});

  final DemoOutcome outcome;
  Timer? _timer;
  Completer<void>? _pending;
  int? _sessionId;

  @override
  Future<void> activate(SessionPlan plan) {
    _cancel();
    _sessionId = plan.sessionId;
    if (plan.mode == RouteMode.direct) {
      // Direct mode never needs the server, so switching to it settles at once.
      return Future<void>.value();
    }
    final result = Completer<void>();
    _pending = result;
    final delay = outcome == DemoOutcome.timeout ? 3 : 1;
    _timer = Timer(Duration(seconds: delay), () {
      _pending = null;
      _timer = null;
      if (outcome == DemoOutcome.success) {
        result.complete();
      } else {
        result.completeError(
          EngineFailure(
            outcome == DemoOutcome.timeout
                ? '验证个人服务器超时，请重试。'
                : '个人服务器暂不可用，请重试。',
          ),
        );
      }
    });
    return result.future;
  }

  void _cancel() {
    _timer?.cancel();
    _timer = null;
    _pending?.completeError(const EngineFailure('连接已取消'));
    _pending = null;
  }

  @override
  Future<RecoveryReport?> stop(int sessionId) async {
    if (_sessionId == sessionId) _cancel();
    return null;
  }
}
