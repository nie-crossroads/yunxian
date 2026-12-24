import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../application/session_controller.dart';
import '../../infrastructure/windows/windows_network_engine.dart';
import '../../widgets/controls.dart';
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
  final ValueChanged<int> onRetentionChanged;
  final ValueChanged<bool>? onAutoReconnectSaved;

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  bool _autoStart = false;

  @override
  Widget build(BuildContext context) {
    final state = ref.watch(sessionProvider);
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
        ControlRow(
          label: '深色模式',
          description: '切换窗口和插画的明暗',
          control: LabeledSwitch('深色模式', widget.dark, widget.onThemeChanged),
        ),
        ControlRow(
          label: '开机时启动',
          description: widget.demo ? '登录 Windows 后启动并最小化到托盘' : '系统启动集成暂未开放',
          control: LabeledSwitch(
            '开机时启动',
            _autoStart,
            widget.demo ? (value) => setState(() => _autoStart = value) : null,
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
          control: Picker<int>(
            label: '统计保留时间',
            options: const {30: '30 天', 90: '90 天', 0: '不保留'},
            value: widget.retention,
            onChanged: widget.onRetentionChanged,
          ),
        ),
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
}
