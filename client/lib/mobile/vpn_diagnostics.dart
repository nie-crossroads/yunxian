import 'package:material_ui/material_ui.dart';

import '../domain/session.dart';
import 'components.dart';
import 'vpn_session.dart';

Future<void> showVpnDiagnostics(BuildContext context, VpnSession session) =>
    mobileSheet<void>(context, '网络诊断', (_) => _Diagnostics(session));

class _Diagnostics extends StatefulWidget {
  const _Diagnostics(this.session);
  final VpnSession session;

  @override
  State<_Diagnostics> createState() => _DiagnosticsState();
}

class _DiagnosticsState extends State<_Diagnostics> {
  late final AppLifecycleListener _lifecycle;
  late Future<Map<String, dynamic>> _checks;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: _refresh);
    _checks = widget.session.diagnose();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  void _refresh() {
    final next = widget.session.diagnose();
    setState(() {
      _checks = next;
    });
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, dynamic>>(
    future: _checks,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: CircularProgressIndicator()),
        );
      }
      if (!snapshot.hasData) {
        return Column(
          children: [
            const Note('无法读取本机网络状态，请稍后再试。'),
            SheetAction('重新检查', _refresh),
          ],
        );
      }
      return ListenableBuilder(
        listenable: widget.session,
        builder: (context, _) => _report(context, snapshot.requireData),
      );
    },
  );

  Widget _report(BuildContext context, Map<String, dynamic> checks) {
    final c = MobileColors.of(context);
    final session = widget.session;
    final usesServer = !session.direct;
    final usesRules = session.rules.mode == RouteMode.rule;
    final path = switch (checks['path']) {
      'vpn' => '云弦 VPN',
      'otherVpn' => '其他 VPN',
      'wifi' => 'Wi-Fi',
      'cellular' => '移动网络',
      'ethernet' => '有线网络',
      'none' => '无网络',
      _ => '其他网络',
    };
    final ready = session.ready && (!usesServer || session.profile != null);
    final problem = switch (checks) {
      {'engine': false} => '无法加载网络内核，请检查安装包。',
      {'data': false} when usesRules => '区域数据不可读，请检查安装包。',
      {'captive': true} => '请先完成当前网络的网页登录。',
      {'path': 'none'} => '请先连接 Wi-Fi 或移动网络。',
      _ when session.recovering => session.recoveryNote,
      _ when session.otherVpn => session.vpnHint,
      _ when session.error != null => session.error,
      _ when !ready => '请在设置中检查服务器配置。',
      _ when session.connected && checks['vpnInterface'] != true =>
        '未检测到云弦的 VPN 接口，请重新检查。',
      _ => null,
    };
    final note =
        problem ??
        (session.connected ? '本机已接入，以下为当前会话的检查结果。' : '当前未连接。请在概览点按电源以验证连接。');
    Widget reading(String title, String value, {bool? ok}) => MobileRow(
      title: title,
      value: value,
      valueColor: ok == null
          ? null
          : ok
          ? c.jade
          : c.danger,
      arrow: false,
      minHeight: 43,
    );
    final latency = session.checkLatency ?? session.latencyMs;
    final at = session.checkedAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.all(15),
          decoration: BoxDecoration(
            color: c.sub,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Row(
            children: [
              Glyph('pulse', color: problem == null ? c.jade : c.danger),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  note,
                  style: const TextStyle(fontSize: 14, height: 1.45),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        reading('默认网络', checks['captive'] == true ? '需要登录' : path),
        reading('系统 DNS 配置', checks['dns'] == true ? '已配置' : '未检测到'),
        reading(
          '网络内核',
          checks['engine'] == true ? '已加载' : '加载失败',
          ok: checks['engine'] == true,
        ),
        reading(
          '区域数据',
          !usesRules
              ? '当前模式不使用'
              : checks['data'] == true
              ? '可读取'
              : '读取失败',
          ok: usesRules ? checks['data'] == true : null,
        ),
        const Divider(),
        reading('本机 VPN 接口', checks['vpnInterface'] == true ? '已建立' : '未建立'),
        reading(
          '服务器配置',
          !usesServer
              ? '直连模式'
              : ready
              ? '已选择'
              : '待检查',
        ),
        if (usesServer)
          reading(
            '最近隧道验证',
            at == null || latency == null
                ? '暂无记录'
                : '${at.toString().split(' ').last.split('.').first} · $latency ms',
          ),
        const Divider(),
        MobileRow(
          leading: const Glyph('shield'),
          title: '系统 VPN 设置',
          value: session.otherVpn
              ? '其他 VPN'
              : session.authorized
              ? '已授权'
              : '待确认',
          onTap: session.vpnSettings,
        ),
        MobileRow(
          leading: const Glyph('bell'),
          title: '连接通知',
          value: session.notificationLabel,
          subtitle: session.notificationHint,
          onTap: session.notificationSettings,
        ),
        const Note('只检查本机状态，不发起联网请求。DNS 配置和历史验证结果无法保证当前出口可用。'),
        SheetAction('重新检查', _refresh),
      ],
    );
  }
}
