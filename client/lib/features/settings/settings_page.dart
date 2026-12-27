import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/extra_preferences.dart';
import '../../application/session_controller.dart';
import '../../application/usage_controller.dart';
import '../../infrastructure/mihomo/geo_updater.dart';
import '../../infrastructure/platform/auto_start.dart';
import '../../infrastructure/windows/windows_network_engine.dart';
import '../../widgets/controls.dart';
import '../usage/quota_widgets.dart';
import 'network_dialog.dart';
import 'server_settings_page.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({
    super.key,
    required this.demo,
    required this.dark,
    required this.onThemeChanged,
    required this.retention,
    required this.onRetentionChanged,
    this.onAutoReconnectSaved,
  });

  final bool demo;
  final bool dark;
  final ValueChanged<bool> onThemeChanged;
  final int retention;
  final Future<bool> Function(int) onRetentionChanged;
  final ValueChanged<bool>? onAutoReconnectSaved;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _autoStart = false;
  bool _savingConnect = false;
  bool _savingRetention = false;

  Future<void> _setAutoConnect(bool enabled) async {
    setState(() => _savingConnect = true);
    final saved = await ref
        .read(extrasProvider.notifier)
        .setAutoConnect(enabled);
    if (!mounted) return;
    setState(() => _savingConnect = false);
    if (!saved) _notice('无法保存开机自动连接设置，请检查本机设置权限。');
    if (saved && !enabled) {
      ref.read(sessionProvider.notifier).cancelPendingLogin();
    }
  }

  @override
  void initState() {
    super.initState();
    if (!widget.demo) {
      try {
        _autoStart =
            ref.read(autoStartRegistrationProvider)?.isEnabled ?? false;
      } catch (error) {
        debugPrint('云弦读取开机启动状态失败：$error');
      }
    }
  }

  void _toggleAutoStart(bool value) {
    if (widget.demo) {
      setState(() => _autoStart = value);
      return;
    }
    final registration = ref.read(autoStartRegistrationProvider);
    if (registration == null) {
      _notice('当前环境无法写入开机启动项。');
      return;
    }
    try {
      final ok = registration.setEnabled(value);
      if (!ok) throw StateError('开机启动项写入后未生效');
      if (!value) ref.read(sessionProvider.notifier).cancelPendingLogin();
      if (mounted) setState(() => _autoStart = value);
    } catch (error) {
      debugPrint('云弦更新开机启动项失败：$error');
      if (!mounted) return;
      _notice('无法更新开机启动设置，请检查当前用户注册表权限。');
    }
  }

  void _notice(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sessionProvider);
    final paused = ref.watch(preferencesUnavailableProvider);
    final autoConnect = ref.watch(extrasProvider).autoConnect;
    final networkEngine = ref.watch(networkEngineProvider);
    final engine = state.engine;
    final recovery = state.recovery;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const Text(
          '设置',
          style: TextStyle(fontSize: 25, fontWeight: FontWeight.w700),
        ),
        const SizedBox(height: 12),
        if (widget.demo) const Detail('开机启动和自动重连仅用于交互演示。'),
        if (paused)
          const Detail(
            '无法读取偏好，已暂停保存偏好、登录自动连接和历史统计读写。'
            '请从托盘退出云弦，检查 shared_preferences.json 的权限、文件内容和统计保留时间，修复后再打开。',
          ),
        ControlRow(
          label: '深色模式',
          description: '切换窗口和插画的明暗',
          control: LabeledSwitch('深色模式', widget.dark, widget.onThemeChanged),
        ),
        ControlRow(
          label: '开机时启动',
          description: widget.demo
              ? '登录 Windows 后启动并最小化到托盘'
              : (ref.read(autoStartRegistrationProvider) == null
                    ? '当前环境无法写入开机启动项'
                    : autoConnect
                    ? '登录 Windows 后启动并最小化到托盘'
                    : '登录 Windows 后启动并最小化到托盘，不自动连接'),
          control: LabeledSwitch(
            '开机时启动',
            _autoStart,
            widget.demo || ref.read(autoStartRegistrationProvider) != null
                ? _toggleAutoStart
                : null,
          ),
        ),
        if (!widget.demo)
          ControlRow(
            label: '开机自动连接',
            description: _autoStart
                ? '仅登录自启时使用系统代理和默认分流，手动打开不连接'
                : '开启“开机时启动”后生效',
            control: LabeledSwitch(
              '开机自动连接',
              autoConnect,
              !paused && !_savingConnect && (_autoStart || autoConnect)
                  ? _setAutoConnect
                  : null,
            ),
          ),
        ControlRow(
          label: '自动重连',
          description: widget.demo
              ? '意外中断后重试，手动断开时停止'
              : '意外中断后按递增间隔重试，手动断开立即停止',
          control: LabeledSwitch('自动重连', state.autoReconnect, (value) {
            ref.read(sessionProvider.notifier).setAutoReconnect(value);
            widget.onAutoReconnectSaved?.call(value);
          }),
        ),
        ControlRow(
          label: '统计保留时间',
          description: widget.demo ? null : '缩短保留期前会先说明将被清除的历史；不保留时仍显示实时流量',
          control: paused
              ? const Detail('已暂停')
              : Picker<int>(
                  label: '统计保留时间',
                  options: const {30: '30 天', 90: '90 天', 0: '不保留'},
                  value: widget.retention,
                  onChanged: _savingRetention ? null : _changeRetention,
                ),
        ),
        if (!widget.demo && !paused) const QuotaSetting(),
        if (!widget.demo)
          ControlRow(
            label: '本机引擎',
            description: engine == null
                ? '未注入本机网络引擎'
                : engine.detail ?? engine.engineName,
            control: Detail(
              engine == null
                  ? '引擎未接入'
                  : engine.ready
                  ? (engine.coreVersion ?? '已就绪')
                  : '不可用',
            ),
          ),
        if (!widget.demo) ...[
          ControlRow(
            label: '外网 IP',
            description: state.running
                ? '查看当前分流下访问 Cloudflare 的 IP 和国家或地区'
                : '通过本机直连 Cloudflare 查询 IP 和国家或地区',
            control: TextButton(
              onPressed: () => showNetworkChecks(context, full: false),
              child: const Text('检测外网 IP'),
            ),
          ),
          ControlRow(
            label: '网络诊断',
            description: '检查内核、区域数据、系统 DNS、代理入口和服务器，并查询外网 IP',
            control: TextButton(
              onPressed: () => showNetworkChecks(context, full: true),
              child: const Text('一键诊断'),
            ),
          ),
          ControlRow(
            label: '运行日志',
            description: '在本机记录自启、连接、切网、诊断和额度提醒事件',
            control: TextButton(
              onPressed: () => showEventLog(context, ref),
              child: const Text('查看日志'),
            ),
          ),
        ],
        if (!widget.demo && recovery != null && recovery.hadJournal)
          ControlRow(
            label: '系统设置恢复',
            description: recovery.summary,
            control: recovery.hasPending
                ? TextButton(
                    onPressed: () =>
                        ref.read(sessionProvider.notifier).retryRecovery(),
                    child: const Text('重试恢复'),
                  )
                : const Detail('已处理'),
          ),
        if (!widget.demo && networkEngine is WindowsNetworkEngine)
          ControlRow(
            label: '区域数据',
            description: '校验失败或更新中断时保留上一版已验证的数据，并明确提示当前可用版本',
            control: TextButton(
              onPressed: () => _openGeoDialog(networkEngine),
              child: const Text('更新区域数据'),
            ),
          ),
        ControlRow(
          label: '服务器',
          description: widget.demo
              ? null
              : (engine?.serverLabel ?? '登记本人部署的 WireGuard 服务器'),
          divider: false,
          control: !widget.demo && networkEngine is WindowsNetworkEngine
              ? TextButton(
                  onPressed: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => ServerSettingsPage(engine: networkEngine),
                    ),
                  ),
                  child: const Text('服务器配置'),
                )
              : Detail(widget.demo ? '东京 · 演示数据' : '未配置'),
        ),
      ],
    );
  }

  Future<void> _changeRetention(int value) async {
    if (value == widget.retention || _savingRetention) return;
    final shortening =
        value == 0 || (widget.retention > 0 && value < widget.retention);
    if (!widget.demo && shortening && !await _confirmRetention(value)) return;
    if (!mounted) return;
    setState(() => _savingRetention = true);
    final saved = await widget.onRetentionChanged(value);
    if (!mounted) return;
    setState(() => _savingRetention = false);
    if (!saved) {
      _notice('无法保存统计保留时间，未更改历史。请检查偏好文件和写入权限。');
    }
  }

  Future<bool> _confirmRetention(int value) async {
    final usage = ref.read(usageProvider.notifier);
    await usage.ready;
    if (!mounted) return false;
    final removed = usage.previewRetentionChange(value);
    final detail = value == 0
        ? (removed.isEmpty
              ? '设为“不保留”后，历史统计不会写入本机；当前没有已保存的历史。实时流量仍可使用。'
              : '设为“不保留”将清除本机全部 ${removed.length} 天历史汇总与按应用统计（${removed.first} 至 ${removed.last}），清除后重启不会恢复。实时流量仍可使用。')
        : (removed.isEmpty
              ? '缩短到 $value 天后，本机没有早于该范围的历史需要清除。'
              : '缩短到 $value 天将清除 ${removed.length} 天历史（${removed.first} 至 ${removed.last}），更早的日汇总与按应用统计会被删除且无法恢复。');
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('调整统计保留时间'),
        content: Text(detail),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('确认调整'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<void> _openGeoDialog(WindowsNetworkEngine engine) async {
    final updated = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _GeoUpdateDialog(engine: engine),
    );
    if (updated == true && mounted) {
      await ref.read(sessionProvider.notifier).refreshDiagnostics();
    }
  }
}

class _GeoUpdateDialog extends StatefulWidget {
  const _GeoUpdateDialog({required this.engine});
  final WindowsNetworkEngine engine;

  @override
  State<_GeoUpdateDialog> createState() => _GeoUpdateDialogState();
}

class _GeoUpdateDialogState extends State<_GeoUpdateDialog> {
  final _source = TextEditingController();
  late final GeoDataUpdater _updater;
  String? _message;
  bool _failed = false;
  bool _busy = false;
  String? _changedVersion;

  @override
  void initState() {
    super.initState();
    _updater = GeoDataUpdater(widget.engine.paths);
  }

  @override
  void dispose() {
    _source.dispose();
    super.dispose();
  }

  String get _currentVersion {
    final active = _updater.activeMeta();
    if (active != null) return active.version;
    return widget.engine.locator.loadManifest()?.snapshotDate ?? '内置固定版本';
  }

  Future<void> _run(Future<GeoUpdateResult> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    final result = await action();
    if (!mounted) return;
    setState(() {
      _busy = false;
      _failed = !result.ok;
      _message = result.message;
      if (result.ok) _changedVersion = result.version;
    });
  }

  Future<void> _update() async {
    final raw = _source.text.trim();
    if (raw.isEmpty) {
      setState(() {
        _failed = true;
        _message = '请输入包含 geosite.dat 和 country.mmdb 的本地目录或下载地址。';
      });
      return;
    }
    if (raw.startsWith('http://') || raw.startsWith('https://')) {
      final uri = Uri.tryParse(raw);
      if (uri == null) {
        setState(() {
          _failed = true;
          _message = '更新地址格式无效。';
        });
        return;
      }
      await _run(() => _updater.updateFromUrl(uri));
      return;
    }
    final dir = Directory(raw.replaceAll(RegExp(r'^"|"$'), ''));
    final exists = await dir.exists();
    if (!mounted) return;
    if (!exists) {
      setState(() {
        _failed = true;
        _message = '找不到目录：${dir.path}';
      });
      return;
    }
    await _run(() => _updater.updateFromDirectory(dir));
  }

  @override
  Widget build(BuildContext context) {
    final hasPrevious =
        widget.engine.paths.geoPreviousDir.existsSync() ||
        widget.engine.paths.geoCurrentDir.existsSync();
    return AlertDialog(
      title: const Text('更新区域数据'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('已安装版本：$_currentVersion'),
              const SizedBox(height: 8),
              const Detail(
                '更新包需包含 geosite.dat 与 country.mmdb。Mihomo 校验通过后保存，下一次启动内核时加载。',
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('geo-source-field'),
                controller: _source,
                decoration: const InputDecoration(
                  labelText: '本地目录或更新地址',
                  hintText: r'例如 D:\geodata 或 https://example.com/geodata',
                ),
              ),
              if (_message != null) ...[
                const SizedBox(height: 12),
                Text(
                  _message!,
                  style: TextStyle(
                    color: _failed
                        ? Colors.red.shade600
                        : Theme.of(context).colorScheme.primary,
                    fontSize: 13,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy || !hasPrevious
              ? null
              : () => _run(() => _updater.rollback()),
          child: const Text('回退上一版'),
        ),
        TextButton(
          onPressed: _busy
              ? null
              : () => Navigator.of(context).pop(_changedVersion != null),
          child: const Text('关闭'),
        ),
        FilledButton(
          onPressed: _busy ? null : _update,
          child: Text(_busy ? '正在更新…' : '立即更新'),
        ),
      ],
    );
  }
}
