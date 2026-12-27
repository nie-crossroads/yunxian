import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'connection_sheets.dart';
import 'demo_session.dart';
import 'traffic.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.session,
    required this.traffic,
    required this.onTheme,
  });
  final DemoSession session;
  final MobileTraffic traffic;
  final VoidCallback onTheme;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    Widget row(
      String icon,
      String title,
      VoidCallback onTap, {
      String? value,
      bool? toggle,
    }) => MobileRow(
      title: title,
      leading: Glyph(icon),
      minHeight: 50,
      onTap: onTap,
      value: value,
      trailing: toggle == null ? null : MobileSwitch(toggle),
    );
    Widget group(String name, List<Widget> rows, {bool first = false}) =>
        Padding(
          padding: EdgeInsets.fromLTRB(
            pagePadding(context),
            first ? 2 : 10,
            pagePadding(context),
            10,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                name,
                style: TextStyle(
                  color: c.jade,
                  fontSize: 13.3,
                  fontWeight: FontWeight.w600,
                  letterSpacing: .5,
                ),
              ),
              const SizedBox(height: 4),
              for (final (index, item) in rows.indexed) ...[
                if (index > 0) const Divider(),
                item,
              ],
            ],
          ),
        );
    return Column(
      children: [
        group('连接与设备', [
          row(
            'cloud',
            '服务器配置',
            () => showServers(context, session),
            value: session.server?.name ?? '未添加',
          ),
          row(
            'shield',
            'VPN 授权',
            () => showAuthorization(context, session),
            value: session.authorized ? '已授权' : '未授权',
          ),
          row(
            'reload',
            '自动重连',
            session.toggleAutoReconnect,
            toggle: session.autoReconnect,
          ),
          row(
            'bell',
            '连接通知',
            () => showNotificationPreview(context, session),
            value: '预览',
          ),
        ], first: true),
        Divider(height: 4, thickness: 4, color: c.sub),
        group('外观与统计', [
          row('moon', '深色模式', onTheme, toggle: c.dark),
          row(
            'clock',
            '统计保留时间',
            () => showPeriod(context, traffic),
            value: traffic.period == 0 ? '不保留' : '${traffic.period} 天',
          ),
          row(
            'quota',
            '流量额度提醒',
            () => showQuota(context, traffic),
            value: traffic.period == 0
                ? '已暂停'
                : traffic.quota == 0
                ? '关闭'
                : '${traffic.quota} GB / 月',
          ),
          row('trash', '清除历史统计', () => showClearHistory(context, traffic)),
        ]),
        Divider(height: 4, thickness: 4, color: c.sub),
        group('网络工具', [
          row('globe', '外网 IP', () => _ip(context)),
          row('pulse', '网络诊断', () => _diagnosis(context)),
          row('log', '运行日志', () => _logs(context)),
        ]),
      ],
    );
  }

  void _toolSheet(BuildContext context, String title, WidgetBuilder builder) {
    mobileSheet<void>(
      context,
      title,
      (context) => ListenableBuilder(
        listenable: session,
        builder: (context, _) => builder(context),
      ),
    );
  }

  void _ip(BuildContext context) {
    _toolSheet(context, '外网 IP', (context) {
      final remote = session.connected && !session.direct
          ? session.server
          : null;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: MobileColors.of(context).sub,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                const Note('示例 IPv4 地址'),
                Text(
                  remote?.ip ?? '192.0.2.35',
                  style: const TextStyle(
                    fontSize: 23,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                Text(remote?.country ?? '本地网络'),
              ],
            ),
          ),
          detail('访问路径', remote != null ? '个人服务器' : '直接连接'),
          const Note('仅展示示例地址，未向外部网站发起请求。'),
        ],
      );
    });
  }

  void _diagnosis(BuildContext context) {
    _toolSheet(
      context,
      '网络诊断',
      (context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Note('以下为模拟诊断结果，不会发起实际网络请求。'),
          detail('网络内核', '可用'),
          detail('区域数据', '已加载'),
          detail('系统 DNS', '正常'),
          detail('VPN 授权', session.authorized ? '已允许' : '未允许'),
          detail(
            '服务器出口',
            !session.connected
                ? '未连接'
                : session.direct
                ? '未使用'
                : '${session.server!.delay} ms',
          ),
          MobileRow(
            title: '外网 IP',
            leading: const Glyph('globe'),
            value: '查看示例',
            onTap: () => _ip(context),
          ),
        ],
      ),
    );
  }

  void _logs(BuildContext context) {
    _toolSheet(
      context,
      '运行日志',
      (context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Note('本次演示的最近操作，重启应用后清空。'),
          for (final (index, log) in session.logs.indexed)
            detail(
              index == 0 ? '最近' : (index + 1).toString().padLeft(2, '0'),
              log,
            ),
        ],
      ),
    );
  }
}
