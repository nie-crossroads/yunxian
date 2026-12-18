import '../../domain/engine.dart';
import 'recovery_journal.dart';
import 'windows_registry.dart';

const String internetSettingsKey =
    r'Software\Microsoft\Windows\CurrentVersion\Internet Settings';

/// Default bypass list. Loopback hostnames never make sense to send through a
/// local proxy and Windows would bypass them anyway.
const String defaultProxyBypass = '<local>;127.0.0.1;localhost';

class ProxyConflict implements Exception {
  const ProxyConflict(this.message);
  final String message;
  @override
  String toString() => 'ProxyConflict($message)';
}

class ProxyObservation {
  const ProxyObservation({
    this.enable,
    this.server,
    this.override,
    this.autoConfigUrl,
  });
  final RegistryValue? enable;
  final RegistryValue? server;
  final RegistryValue? override;
  final RegistryValue? autoConfigUrl;

  bool get hasEnabledProxy => enable?.value == 1;
  bool get hasAutoConfig =>
      autoConfigUrl?.value is String &&
      (autoConfigUrl!.value as String).trim().isNotEmpty;
  String get serverText =>
      server?.value is String ? server!.value as String : '';
}

/// Snapshots, applies and restores the per-user WinINet proxy values. Each
/// value is owned and revoked independently; a value changed by someone else
/// during the session is never overwritten on restore.
class SystemProxyAdapter {
  SystemProxyAdapter(this.registry, {this.subKey = internetSettingsKey});

  final RegistryStore registry;
  final String subKey;

  ProxyObservation observe() => ProxyObservation(
    enable: registry.read(subKey, 'ProxyEnable'),
    server: registry.read(subKey, 'ProxyServer'),
    override: registry.read(subKey, 'ProxyOverride'),
    autoConfigUrl: registry.read(subKey, 'AutoConfigUrl'),
  );

  /// Throws [ProxyConflict] before any system value is modified.
  void ensureNoConflict() {
    final observation = observe();
    if (observation.hasEnabledProxy) {
      final current = observation.serverText;
      throw ProxyConflict(
        current.isEmpty
            ? '检测到已启用的系统代理。请先在 Windows 设置中关闭它再连接。'
            : '检测到已启用的系统代理（$current）。请先在 Windows 设置中关闭它再连接。',
      );
    }
    if (observation.hasAutoConfig) {
      throw const ProxyConflict('检测到自动代理脚本设置。请先移除自动配置再连接，云弦不会覆盖它。');
    }
  }

  /// Builds the pending ownership entries for this session. No write happens.
  List<JournalItem> buildItems({
    required int port,
    String bypass = defaultProxyBypass,
  }) {
    final observation = observe();
    return [
      JournalItem(
        kind: RecoveryItemKind.proxyEnable,
        valueName: 'ProxyEnable',
        original: observation.enable,
        written: const RegistryValue.dword(1),
      ),
      JournalItem(
        kind: RecoveryItemKind.proxyServer,
        valueName: 'ProxyServer',
        original: observation.server,
        written: RegistryValue.string('127.0.0.1:$port'),
      ),
      JournalItem(
        kind: RecoveryItemKind.proxyOverride,
        valueName: 'ProxyOverride',
        original: observation.override,
        written: RegistryValue.string(bypass),
      ),
    ];
  }

  /// Writes every owned item. The caller must have saved [record] to its
  /// journal before invoking this.
  void apply(RecoveryRecord record) {
    final key = record.subKey ?? subKey;
    for (final item in record.items) {
      registry.write(key, item.valueName, item.written);
    }
    registry.notifyProxyChanged();
  }

  /// Restores owned items one by one, persisting progress after each item.
  /// Already-restored items are skipped, so repeated calls are idempotent.
  Future<RecoveryReport> restore(
    RecoveryJournal journal,
    RecoveryRecord record,
  ) async {
    final key = record.subKey ?? subKey;
    for (final item in record.items) {
      if (!item.state.unresolved) continue;
      final current = registry.read(key, item.valueName);
      if (current == item.written) {
        try {
          final original = item.original;
          if (original == null) {
            registry.delete(key, item.valueName);
          } else {
            registry.write(key, item.valueName, original);
          }
          item.state = RecoveryItemState.restored;
          item.detail = null;
        } on RegistryException catch (error) {
          item.state = RecoveryItemState.failed;
          item.detail = '无法写回原值（系统错误 ${error.win32Error}）';
        }
      } else if (current == item.original) {
        // The value never reached our written value or was already put back.
        item.state = RecoveryItemState.restored;
        item.detail = null;
      } else {
        item.state = RecoveryItemState.externalChanged;
        item.detail = '检测到会话期间被其他程序修改，已保留新值';
      }
      await journal.save(record);
    }
    try {
      registry.notifyProxyChanged();
    } catch (_) {}
    return reportFor(record);
  }

  /// Whether all owned values currently equal what we wrote. Used by startup
  /// recovery to detect that a crashed kernel's proxy is still active.
  bool stillOwned(RecoveryRecord record) {
    final key = record.subKey ?? subKey;
    for (final item in record.items) {
      if (!item.state.unresolved) continue;
      if (registry.read(key, item.valueName) != item.written) return false;
    }
    return true;
  }

  RecoveryReport reportFor(RecoveryRecord record) {
    final pending = record.items.any((item) => item.state.unresolved);
    return RecoveryReport(
      items: [for (final item in record.items) item.toReport()],
      time: DateTime.now(),
      hadJournal: true,
      message: pending ? '部分系统设置未能恢复，请重试。' : null,
    );
  }
}
