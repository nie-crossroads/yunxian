import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'profile_sheets.dart';
import 'vpn_session.dart';

class VpnSettingsPage extends StatelessWidget {
  const VpnSettingsPage({
    super.key,
    required this.session,
    required this.onTheme,
  });
  final VpnSession session;
  final VoidCallback onTheme;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Section('连接与设备', [
          _serverRow(context, session),
          MobileRow(
            leading: const Glyph('shield'),
            title: 'VPN 授权',
            value: session.authorizationLabel,
            valueColor: c.jade,
            enabled: session.authorized || session.idle,
            onTap: session.authorized ? session.vpnSettings : session.authorize,
          ),
          MobileRow(
            leading: const Glyph('bell'),
            title: '连接通知',
            value: session.notifications ? '已开启' : '未开启',
            onTap: session.notificationSettings,
          ),
        ]),
        _Section('外观与网络', [
          MobileRow(
            leading: const Glyph('moon'),
            title: '深色模式',
            trailing: MobileSwitch(c.dark),
            onTap: onTheme,
          ),
          MobileRow(
            leading: const Glyph('globe'),
            title: '外网 IP',
            subtitle: '手动查询时会访问 api.ipify.org',
            onTap: () => mobileSheet<void>(
              context,
              '外网 IP',
              (_) => ListenableBuilder(
                listenable: session,
                builder: (context, _) {
                  final routes = session.profile?['allowedRoutes'] as String?;
                  if (!session.connected ||
                      routes?.split(',').contains('0.0.0.0/0') != true) {
                    return const Note('请先连接包含 IPv4 默认路由 0.0.0.0/0 的服务器。');
                  }
                  return _IpQuery(
                    key: ValueKey(session.selectedId),
                    session: session,
                  );
                },
              ),
            ),
          ),
        ]),
        _Section('本机信息', [
          MobileRow(
            leading: const Glyph('pulse'),
            title: '隧道状态',
            subtitle: session.error,
            value: session.status,
            valueColor: session.connected ? c.jade : null,
            arrow: false,
          ),
          const MobileRow(
            leading: Glyph('settings'),
            title: '应用版本',
            value: '云弦 Android 0.7.2',
            arrow: false,
          ),
        ]),
      ],
    );
  }
}

class _IpQuery extends StatefulWidget {
  const _IpQuery({super.key, required this.session});
  final VpnSession session;

  @override
  State<_IpQuery> createState() => _IpQueryState();
}

class _IpQueryState extends State<_IpQuery> {
  bool _busy = false;
  String? _result;

  Future<void> _query() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _result = null;
    });
    try {
      _result = await widget.session.publicIp();
    } on FormatException catch (error) {
      _result = error.message;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const Note('点击查询后，云弦会通过当前隧道访问 api.ipify.org。该服务会看到你的出口 IPv4 地址。'),
      if (_result case final result?) ...[
        const SizedBox(height: 12),
        SelectableText(result, style: const TextStyle(fontSize: 18)),
      ],
      SheetAction(_busy ? '正在查询…' : '查询外网 IP', _busy ? null : _query),
    ],
  );
}

class VpnTrafficPage extends StatelessWidget {
  const VpnTrafficPage({super.key, required this.session});
  final VpnSession session;

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final seconds = session.seconds.value;
    final elapsed = [
      seconds ~/ 3600,
      seconds ~/ 60 % 60,
      seconds % 60,
    ].map((n) => n.toString().padLeft(2, '0')).join(':');
    final handshake = session.handshake?.toLocal();
    final latency = session.latencyMs;
    Widget total(String title, int bytes, Color color) => Expanded(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 4,
        children: [
          Note(title),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(
              vpnBytes(bytes),
              style: TextStyle(
                color: color,
                fontWeight: FontWeight.w600,
                fontSize: 24,
              ),
            ),
          ),
        ],
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Section('本次流量', [
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 14),
            child: Row(
              spacing: 16,
              children: [
                total('累计下载', session.rx, c.jade),
                total('累计上传', session.tx, c.blue),
              ],
            ),
          ),
          MobileRow(
            leading: const Glyph('chart'),
            title: '流量合计',
            value: session.volume,
            arrow: false,
          ),
        ]),
        _Section('WireGuard 隧道', [
          MobileRow(
            leading: const Glyph('cloud'),
            title: session.profile?['label'] ?? '未选择服务器',
            value: session.status,
            arrow: false,
          ),
          MobileRow(
            leading: const Glyph('clock'),
            title: '连接时长',
            value: elapsed,
            arrow: false,
          ),
          MobileRow(
            leading: const Glyph('shield'),
            title: '最近握手',
            value: handshake == null
                ? '暂无'
                : handshake.toString().split('.').first,
            arrow: false,
          ),
          MobileRow(
            leading: const Glyph('pulse'),
            title: '连接验证耗时',
            value: latency == null ? '暂无' : '$latency ms',
            arrow: false,
          ),
        ]),
        const Note('流量来自本次 WireGuard 连接，包含隧道验证流量。断开后清零，不保留历史。'),
      ],
    );
  }
}

class VpnRoutesPage extends StatelessWidget {
  const VpnRoutesPage({super.key, required this.session});
  final VpnSession session;

  @override
  Widget build(BuildContext context) {
    final profile = session.profile;
    Widget addresses(String title, String values) => _Section(title, [
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: values.isEmpty
            ? const Note('未设置')
            : SelectableText(
                values.replaceAll(',', '\n'),
                style: const TextStyle(
                  fontSize: 15.5,
                  height: 1.6,
                  fontFamily: 'monospace',
                ),
              ),
      ),
    ]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Section(session.connected ? '隧道已生效' : session.status, [
          _serverRow(context, session),
        ]),
        if (profile != null) ...[
          addresses('隧道路由 · AllowedIPs', profile['allowedRoutes']),
          addresses('手机隧道地址', profile['addresses']),
          addresses('DNS 服务器', profile['dns']),
        ],
        const Note(
          '连接后，目标 IP 落在 AllowedIPs 网段内的流量会通过 WireGuard 隧道。当前未启用按域名或应用分流。',
        ),
      ],
    );
  }
}

Widget _serverRow(BuildContext context, VpnSession session) => MobileRow(
  leading: const Glyph('cloud'),
  title: '服务器配置',
  subtitle: '查看和复制手机公钥',
  value: session.profile?['label'] ?? '未添加',
  onTap: () => showProfileSheet(context, session),
);

class _Section extends StatelessWidget {
  const _Section(this.title, this.items);
  final String title;
  final List<Widget> items;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: 2, bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          title,
          style: TextStyle(
            color: MobileColors.of(context).jade,
            fontSize: 13.3,
            fontWeight: FontWeight.w600,
            letterSpacing: .5,
          ),
        ),
        const SizedBox(height: 4),
        for (final (index, item) in items.indexed) ...[
          if (index > 0) const Divider(),
          item,
        ],
      ],
    ),
  );
}
