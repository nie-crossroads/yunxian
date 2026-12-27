import 'package:material_ui/material_ui.dart';

import 'components.dart';
import 'demo_session.dart';

Widget detail(String label, String value) =>
    MobileRow(title: label, value: value, arrow: false, minHeight: 54);

void _finish(BuildContext context, [String? text]) {
  Navigator.popUntil(context, (route) => route.isFirst);
  if (text != null) notice(context, text);
}

void pressPower(BuildContext context, DemoSession session) {
  if (!session.idle) {
    session.stop();
  } else if (!session.direct && session.server == null) {
    showServers(context, session);
  } else if (!session.authorized) {
    _permission(context, session, connect: true);
  } else {
    session.connect();
  }
}

void showServers(BuildContext context, DemoSession session) {
  mobileSheet<void>(
    context,
    '服务器配置',
    (context) => ListenableBuilder(
      listenable: session,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Note('此处使用示例服务器。断开后可更换或添加服务器。'),
          const SizedBox(height: 10),
          for (final item in session.servers) ...[
            MobileRow(
              leading: const ServerIcon(),
              title: item.name,
              subtitle: '${item.country} · ${item.delay} ms',
              value: item == session.server ? '当前' : null,
              valueColor: MobileColors.of(context).jade,
              onTap: () => _serverInfo(context, session, item),
            ),
            const Divider(),
          ],
          if (session.idle)
            SheetAction(
              '添加示例服务器',
              () => mobileSheet<void>(
                context,
                '添加示例服务器',
                (_) => _AddServer(session: session),
              ),
            )
          else
            SheetAction('断开后切换', session.stop, secondary: true),
        ],
      ),
    ),
  );
}

class ServerIcon extends StatelessWidget {
  const ServerIcon({super.key, this.direct = false});
  final bool direct;
  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context).width < 354 ? 36.0 : 42.0;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: MobileColors.of(context).wash,
        borderRadius: BorderRadius.circular(size / 3),
      ),
      alignment: Alignment.center,
      child: Glyph(direct ? 'globe' : 'cloud', size: 25),
    );
  }
}

void _serverInfo(BuildContext context, DemoSession session, DemoServer item) {
  mobileSheet<void>(
    context,
    item.name,
    (context) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        detail('服务器地址', item.ip),
        detail('地区', item.country),
        detail('隧道协议', 'WireGuard'),
        detail('设备', 'Android · 独立授权'),
        detail('模拟延迟', '${item.delay} ms'),
        if (session.idle) ...[
          if (item != session.server)
            SheetAction('设为当前服务器', () {
              session.choose(item);
              _finish(context, '已切换到 ${item.name}');
            }),
          SheetAction(
            '移除示例服务器',
            () {
              mobileSheet<void>(
                context,
                '移除服务器',
                (context) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('从演示列表移除“${item.name}”？'),
                    Row(
                      spacing: 11,
                      children: [
                        Expanded(
                          child: SheetAction(
                            '取消',
                            () => Navigator.pop(context),
                            secondary: true,
                          ),
                        ),
                        Expanded(
                          child: SheetAction('移除', () {
                            session.remove(item);
                            _finish(context, '已移除示例服务器');
                          }, danger: true),
                        ),
                      ],
                    ),
                  ],
                ),
              );
            },
            secondary: true,
            danger: true,
          ),
        ] else
          const Note('断开后可调整服务器资料。'),
      ],
    ),
  );
}

class _AddServer extends StatefulWidget {
  const _AddServer({required this.session});
  final DemoSession session;
  @override
  State<_AddServer> createState() => _AddServerState();
}

class _AddServerState extends State<_AddServer> {
  final _name = TextEditingController(text: '墨尔本 · 个人服务器');
  bool _invalid = false;

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    final name = _name.text.trim();
    if (name.isEmpty || widget.session.servers.any((s) => s.name == name)) {
      setState(() => _invalid = true);
      return;
    }
    widget.session.add(name);
    _finish(context, '已选用新服务器');
  }

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      const Note('只需填写演示名称，地址由原型分配。请勿填写真实密钥或服务器资料。'),
      const SizedBox(height: 18),
      TextField(
        controller: _name,
        maxLength: 18,
        decoration: InputDecoration(
          labelText: '服务器名称',
          errorText: _invalid ? '请填写不同的服务器名称' : null,
        ),
        textInputAction: TextInputAction.done,
        onSubmitted: (_) => _save(),
      ),
      SheetAction('添加并选用', _save),
    ],
  );
}

void showAuthorization(BuildContext context, DemoSession session) {
  mobileSheet<void>(
    context,
    'VPN 授权',
    (context) => Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const Note('这里模拟 Android 的 VPN 授权流程，实际网络设置不会改变。'),
        detail('当前授权', session.authorized ? '已允许' : '未允许'),
        detail('设备', 'Android 手机'),
        if (session.authorized)
          SheetAction(session.idle ? '模拟撤销授权' : '断开并模拟撤销授权', () {
            session.authorize(false);
            _finish(context, '已撤销模拟授权');
          }, secondary: true)
        else
          SheetAction(
            '模拟请求授权',
            () => _permission(context, session, connect: false),
          ),
      ],
    ),
  );
}

void _permission(
  BuildContext context,
  DemoSession session, {
  required bool connect,
}) {
  mobileSheet<void>(
    context,
    'VPN 连接请求',
    (context) => Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        const Text('允许云弦在此设备上建立 VPN 连接吗？'),
        const Note('离线模拟 · 不会申请系统权限或传输数据。'),
        Row(
          spacing: 11,
          children: [
            Expanded(
              child: SheetAction('拒绝', () {
                session.authorize(false);
                _finish(context, '已拒绝，保持未连接');
              }, secondary: true),
            ),
            Expanded(
              child: SheetAction('允许', () {
                session.authorize(true);
                if (connect) session.connect();
                _finish(context, '已允许模拟连接');
              }),
            ),
          ],
        ),
      ],
    ),
  );
}

void showNotificationPreview(BuildContext context, DemoSession session) {
  mobileSheet<void>(
    context,
    '通知栏预览',
    (context) => ListenableBuilder(
      listenable: Listenable.merge([session, session.seconds]),
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 13,
        children: [
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: MobileColors.of(context).sub,
              borderRadius: BorderRadius.circular(16),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 10,
              children: [
                const Row(spacing: 10, children: [Brand(), Note('现在')]),
                Text(
                  session.connected && !session.direct
                      ? '已连接 · ${session.server!.name}'
                      : session.status,
                ),
                if (session.connected) ...[
                  Note('本次流量 ${session.volume}'),
                  TextButton(
                    onPressed: () {
                      session.stop();
                      _finish(context);
                    },
                    child: const Text('断开连接'),
                  ),
                ],
              ],
            ),
          ),
          const Note('连接时可从通知栏回到应用或断开连接。此处仅作预览。'),
        ],
      ),
    ),
  );
}
