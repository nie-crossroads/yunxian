import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'profile_sheets.dart';
import 'traffic.dart';
import 'vpn_diagnostics.dart';
import 'vpn_usage.dart';
import 'vpn_rules.dart';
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
            subtitle: session.vpnHint,
            value: session.authorizationLabel,
            valueColor: session.authorized ? c.jade : null,
            enabled: !session.busy && (session.authorized || session.idle),
            onTap: session.authorized || session.otherVpn
                ? session.vpnSettings
                : session.authorize,
          ),
          MobileRow(
            leading: const Glyph('bell'),
            title: '连接通知',
            value: session.notificationLabel,
            subtitle: session.notificationHint,
            valueColor: session.notifications ? c.jade : null,
            enabled: session.idle || session.connected || session.recovering,
            onTap: session.notificationSettings,
          ),
          MobileRow(
            leading: const Glyph('reload'),
            title: '自动重连',
            subtitle: session.recovering ? '关闭后将停止本次重连' : '意外断网后恢复，手动断开后不重连',
            trailing: MobileSwitch(session.autoReconnect),
            enabled: !session.busy && !session.savingReconnect,
            onTap: () async {
              try {
                await session.toggleReconnect();
              } on FormatException catch (e) {
                if (context.mounted) notice(context, e.message);
              }
            },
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
            leading: const Glyph('pulse'),
            title: '网络诊断',
            subtitle: '检查本机网络、权限和隧道状态',
            enabled:
                !session.busy &&
                (session.idle || session.connected || session.recovering),
            onTap: () => showVpnDiagnostics(context, session),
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
                  if (!session.connected) {
                    return const Note('请先连接 VPN，再查询云弦当前使用的出口。');
                  }
                  if (!session.direct &&
                      routes?.split(',').contains('0.0.0.0/0') != true) {
                    return const Note('请先连接包含 IPv4 默认路由 0.0.0.0/0 的服务器。');
                  }
                  return _IpQuery(
                    key: ValueKey((session.selectedId, session.rules.version)),
                    session: session,
                  );
                },
              ),
            ),
          ),
        ]),
        _Section('流量与隐私', [UsagePanel(usage: session.usage, settings: true)]),
        _Section('本机信息', [
          MobileRow(
            leading: const Glyph('pulse'),
            title: 'VPN 状态',
            subtitle: session.error ?? session.recoveryNote,
            value: session.status,
            valueColor: session.connected ? c.jade : null,
            arrow: false,
          ),
          const MobileRow(
            leading: Glyph('settings'),
            title: '应用版本',
            value: '云弦 Android 0.7.6',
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
      Note(
        '当前为${widget.session.rules.mode.label}模式。点击查询后，云弦会按当前策略访问 api.ipify.org。该服务会看到云弦自身的出口 IPv4 地址。',
      ),
      const Note('其他应用和网站可能使用不同的出口。'),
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
    final checked = session.checkedAt;
    final probe = session.checkLatency;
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
        UsagePanel(usage: session.usage),
        const SizedBox(height: 24),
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
        _Section('本次连接', [
          MobileRow(
            leading: Glyph(session.direct ? 'globe' : 'cloud'),
            title: session.direct
                ? '直连模式'
                : session.profile?['label'] ??
                      (session.ready ? '未选择服务器' : 'WireGuard'),
            value: session.status,
            arrow: false,
          ),
          MobileRow(
            leading: const Glyph('clock'),
            title: '连接时长',
            value: elapsed,
            arrow: false,
          ),
          if (session.connected || session.recovering) ...[
            MobileRow(
              leading: const Glyph('signal'),
              title: '当前网络',
              subtitle: session.recoveryNote,
              value: session.networkLabel,
              arrow: false,
            ),
            MobileRow(
              leading: const Glyph('reload'),
              title: '本次恢复',
              value: session.recovering && session.attempt > 0
                  ? '第 ${session.attempt} 次尝试'
                  : '${session.recoveries} 次',
              arrow: false,
            ),
            if (checked != null)
              MobileRow(
                leading: const Glyph('pulse'),
                title: session.direct ? '最近网络检查' : '最近隧道验证',
                subtitle: session.checkLabel,
                value: [
                  checked.toString().split(' ').last.split('.').first,
                  if (probe != null) '$probe ms',
                ].join(' · '),
                arrow: false,
              ),
          ],
          if (!session.direct) ...[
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
          ],
        ]),
        const Note('仅统计云弦接管的应用数据，含直连，不含协议头和系统排除的应用。断开只清零本次流量。历史保留时间可在设置中调整。'),
      ],
    );
  }
}

class VpnRoutesPage extends StatelessWidget {
  const VpnRoutesPage({super.key, required this.session});
  final VpnSession session;

  // Keep the same order as the counters supplied by the Android data plane.
  static const _reasons = [
    '其他目标 · 个人服务器',
    '局域网 · 直连',
    '应用 · 直连',
    '应用 · 个人服务器',
    '域名 · 直连',
    '域名 · 个人服务器',
    '中国大陆域名 · 直连',
    '中国大陆 IP · 直连',
    '全局模式',
    '直连模式',
    '共享 IP 冲突 · 个人服务器',
  ];

  @override
  Widget build(BuildContext context) {
    final profile = session.profile;
    final hits = [
      for (final (index, count) in session.hits.indexed)
        if (count > 0 && index < _reasons.length)
          MobileRow(
            title: _reasons[index],
            value: '$count 次',
            arrow: false,
            minHeight: 48,
          ),
    ];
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
        VpnRulesPage(host: session, disabledNote: session.ruleNotice),
        const SizedBox(height: 12),
        const Note(
          '域名识别依赖系统明文 DNS 查询。使用加密 DNS 或读取缓存时，可能只能按 IP 分流。共享 IP 的域名规则冲突时走个人服务器。',
        ),
        const SizedBox(height: 18),
        if ((session.connected || session.recovering) && hits.isNotEmpty)
          _Section('本次规则命中 · 连接数', hits),
        _Section(session.direct ? '服务器资料 · 直连模式下不使用' : 'WireGuard 服务器资料', [
          _serverRow(context, session),
        ]),
        if (profile != null) ...[
          addresses('隧道路由 · AllowedIPs', profile['allowedRoutes']),
          addresses('手机隧道地址', profile['addresses']),
          addresses('DNS 服务器', profile['dns']),
          if (!session.direct)
            const Note('使用此服务器时，云弦只接管 AllowedIPs 范围内的流量，再按分流规则选择出口。'),
        ],
      ],
    );
  }
}

Widget _serverRow(BuildContext context, VpnSession session) => MobileRow(
  leading: const Glyph('cloud'),
  title: '服务器配置',
  subtitle: session.ready
      ? '查看和复制手机公钥'
      : session.busy
      ? '正在读取服务器资料'
      : '点按重新读取资料',
  value: session.ready ? (session.profile?['label'] ?? '未添加') : null,
  enabled: !session.busy,
  onTap: session.ready
      ? () => showProfileSheet(context, session)
      : session.retryCatalog,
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
