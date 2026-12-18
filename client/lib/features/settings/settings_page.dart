import 'package:material_ui/material_ui.dart';

import '../../widgets/controls.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.demo,
    required this.dark,
    required this.onThemeChanged,
    required this.retention,
    required this.onRetentionChanged,
  });

  final bool demo;
  final bool dark;
  final ValueChanged<bool> onThemeChanged;
  final int retention;
  final ValueChanged<int> onRetentionChanged;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  bool _autoStart = false;
  bool _autoReconnect = true;

  @override
  Widget build(BuildContext context) => Column(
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
        description: widget.demo ? '意外中断后重试，手动断开时停止' : '等待本机网络引擎接入',
        control: LabeledSwitch(
          '自动重连',
          _autoReconnect,
          widget.demo
              ? (value) => setState(() => _autoReconnect = value)
              : null,
        ),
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
      ControlRow(
        label: '服务器',
        description: widget.demo ? null : '等云端联调开放后，登记本人部署的 Oracle 服务器。',
        divider: false,
        control: Detail(widget.demo ? '东京 · 演示数据' : '未配置'),
      ),
    ],
  );
}
