import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../domain/server.dart';
import 'components.dart';

abstract interface class MobileProfiles implements Listenable {
  String get devicePublicKey;
  List<Map<String, dynamic>> get profiles;
  String? get selectedId;
  bool get idle;
  Future<void> saveProfile(Map<String, dynamic> data);
  Future<void> selectProfile(String id);
  Future<void> removeProfile(String id);
}

Future<void> showProfileSheet(BuildContext context, MobileProfiles session) =>
    mobileSheet<void>(context, '服务器配置', (sheet) {
      void edit([Map<String, dynamic>? profile]) {
        mobileSheet<void>(
          sheet,
          profile == null ? '添加服务器' : '服务器资料',
          (_) => _ProfileEditor(session: session, profile: profile),
        );
      }

      return ListenableBuilder(
        listenable: session,
        builder: (context, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _DeviceKey(publicKey: session.devicePublicKey),
            const SizedBox(height: 16),
            if (!session.idle) const Note('连接期间仅可查看资料。请先断开，再编辑或切换服务器。'),
            for (final profile in session.profiles) ...[
              MobileRow(
                leading: const Glyph('cloud'),
                title: profile['label'],
                subtitle: profile['endpoint'],
                value: profile['id'] == session.selectedId ? '当前' : null,
                valueColor: MobileColors.of(context).jade,
                onTap: () => edit(profile),
              ),
              const Divider(),
            ],
            if (session.idle && session.devicePublicKey.isNotEmpty)
              SheetAction('添加服务器', edit),
          ],
        ),
      );
    });

class _DeviceKey extends StatefulWidget {
  const _DeviceKey({required this.publicKey});
  final String publicKey;

  @override
  State<_DeviceKey> createState() => _DeviceKeyState();
}

class _DeviceKeyState extends State<_DeviceKey> {
  String? _feedback;

  Future<void> _copy() async {
    try {
      await Clipboard.setData(ClipboardData(text: widget.publicKey));
      if (mounted) setState(() => _feedback = '已复制');
    } on PlatformException {
      if (mounted) setState(() => _feedback = '复制失败，重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 2, 14, 14),
      decoration: BoxDecoration(
        color: c.sub,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '手机公钥',
                  style: TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              if (widget.publicKey.isNotEmpty)
                TextButton(onPressed: _copy, child: Text(_feedback ?? '复制公钥')),
            ],
          ),
          if (widget.publicKey.isEmpty)
            const Note('暂时无法读取手机公钥，请返回后重试。')
          else ...[
            SelectableText(
              widget.publicKey,
              style: TextStyle(
                fontSize: 14,
                fontFamily: 'monospace',
                color: c.jade,
              ),
            ),
            const SizedBox(height: 8),
            const Note(
              '在自己的 WireGuard 服务器上为手机新增一个 Peer，填入此公钥，并分配独立的隧道地址。保留电脑原有的公钥和地址。',
            ),
          ],
        ],
      ),
    );
  }
}

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({required this.session, required this.profile});
  final MobileProfiles session;
  final Map<String, dynamic>? profile;

  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor> {
  static const _defaults = {
    'label': '',
    'endpoint': '',
    'publicKey': '',
    'addresses': '',
    'allowedRoutes': '0.0.0.0/0',
    'dns': '1.1.1.1',
    'probeHost': '1.1.1.1',
    'probePort': '443',
    'mtu': '1420',
    'persistentKeepalive': '25',
  };
  late final _draft = {
    for (final entry in _defaults.entries)
      entry.key: widget.profile?[entry.key]?.toString() ?? entry.value,
  };
  bool _busy = false, _advanced = false, _changed = false;
  String? _error;
  bool get _editable => widget.session.idle && !_busy;

  Future<void> _commit(Future<void> Function() run, String success) async {
    if (!_editable) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await run();
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      Navigator.popUntil(context, (route) => route.isFirst);
      notice(context, success);
    } on FormatException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _remove() async {
    final original = widget.profile!;
    final confirmed = await mobileSheet<bool>(
      context,
      '删除服务器',
      (sheet) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('从手机删除「${original['label']}」的资料？'),
          const SizedBox(height: 8),
          Text(original['endpoint']),
          const SizedBox(height: 8),
          const Note('如需撤销手机授权，请在服务器端另行移除此手机的公钥。'),
          Row(
            spacing: 10,
            children: [
              Expanded(
                child: SheetAction(
                  '取消',
                  () => Navigator.pop(sheet, false),
                  secondary: true,
                ),
              ),
              Expanded(
                child: SheetAction(
                  '确认删除',
                  () => Navigator.pop(sheet, true),
                  danger: true,
                ),
              ),
            ],
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) {
      await _commit(
        () => widget.session.removeProfile(original['id']),
        '已删除服务器资料',
      );
    }
  }

  Map<String, dynamic> _validated() {
    final data = <String, dynamic>{
      if (widget.profile != null) 'id': widget.profile!['id'],
      for (final entry in _draft.entries) entry.key: entry.value.trim(),
    };
    if ((data['label'] as String).isEmpty) {
      throw const FormatException('请填写服务器名称');
    }
    try {
      Endpoint.parse(data['endpoint']);
    } on FormatException {
      throw const FormatException('请填写服务器地址和 UDP 端口，IPv6 地址需用方括号括起');
    }
    final String key = data['publicKey'];
    final bytes = RegExp(r'^[A-Za-z0-9+/]{43}=$').hasMatch(key)
        ? base64.decode(key)
        : null;
    if (bytes == null ||
        base64.encode(bytes) != key ||
        bytes.every((v) => v == 0)) {
      throw const FormatException('请填写有效的 WireGuard 服务器公钥');
    }
    if (key == widget.session.devicePublicKey) {
      throw const FormatException('这里需要服务器公钥，请勿填写手机公钥');
    }
    for (final field in ['addresses', 'allowedRoutes', 'dns']) {
      data[field] = (data[field] as String)
          .split(RegExp('[，,]'))
          .map((part) => part.trim())
          .join(',');
    }
    if (data['addresses'] == '') throw const FormatException('请填写手机隧道地址');
    if (data['allowedRoutes'] == '') {
      throw const FormatException('请填写通过隧道访问的网段');
    }
    if (InternetAddress.tryParse(data['probeHost'])?.type !=
        InternetAddressType.IPv4) {
      throw const FormatException('连接验证地址需填写 IPv4 地址');
    }
    void number(String field, String label, int min, int max) {
      final value = int.tryParse(data[field], radix: 10);
      if (value == null || value < min || value > max) {
        throw FormatException('$label 的范围为 $min–$max');
      }
      data[field] = value;
    }

    number('probePort', '验证端口', 1, 65535);
    number('mtu', 'MTU', 1280, 1500);
    number('persistentKeepalive', '保活间隔', 0, 65535);
    return data;
  }

  Widget _field(
    String name,
    String label, {
    String? hint,
    bool number = false,
  }) => TextFormField(
    key: ValueKey('profile-$name'),
    initialValue: _draft[name],
    onChanged: (text) {
      _draft[name] = text;
      if (!_changed || _error != null) {
        setState(() {
          _changed = true;
          _error = null;
        });
      }
    },
    readOnly: !_editable,
    autocorrect: false,
    enableSuggestions: false,
    enableIMEPersonalizedLearning: false,
    keyboardType: number ? TextInputType.number : TextInputType.text,
    textInputAction: TextInputAction.next,
    maxLength: name == 'label' ? 64 : null,
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      counterText: '',
      floatingLabelBehavior: FloatingLabelBehavior.always,
      contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 14),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final c = MobileColors.of(context);
    final original = widget.profile;
    return ListenableBuilder(
      listenable: widget.session,
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.session.idle)
            const Note('请先断开连接再修改服务器资料。')
          else if (original != null &&
              original['id'] != widget.session.selectedId &&
              !_changed)
            SheetAction(
              '设为当前服务器',
              !_editable
                  ? null
                  : () => _commit(
                      () => widget.session.selectProfile(original['id']),
                      '已切换服务器',
                    ),
            ),
          const SizedBox(height: 8),
          const Note('仅填写本人部署的 WireGuard 服务器资料。请勿粘贴密钥文件或私钥。'),
          const SizedBox(height: 18),
          Column(
            spacing: 18,
            children: [
              _field('label', '服务器名称'),
              _field('endpoint', '服务器地址和 UDP 端口', hint: '域名或 IP:端口'),
              _field('publicKey', '服务器公钥'),
              _field('addresses', '手机隧道地址', hint: 'IPv4 地址/前缀长度'),
              _field('allowedRoutes', '路由网段（AllowedIPs）'),
              _field('dns', 'DNS 地址（可选）'),
            ],
          ),
          const SizedBox(height: 8),
          const Note('多个地址或网段以逗号分隔。默认路由接管全部 IPv4 流量，再按分流规则选择出口。'),
          const SizedBox(height: 18),
          const Text('连接验证', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          const Note('云弦会通过隧道尝试连接此 TCP 端口。验证地址和 DNS 都应在路由范围内。'),
          const SizedBox(height: 16),
          Row(
            spacing: 10,
            children: [
              Expanded(flex: 3, child: _field('probeHost', '验证地址（IPv4）')),
              Expanded(
                flex: 2,
                child: _field('probePort', 'TCP 端口', number: true),
              ),
            ],
          ),
          MobileRow(
            title: '高级设置',
            onTap: () => setState(() => _advanced = !_advanced),
            trailing: Icon(
              _advanced ? Icons.expand_less : Icons.expand_more,
              color: c.soft,
            ),
          ),
          if (_advanced) ...[
            _field('mtu', 'MTU', number: true),
            const SizedBox(height: 18),
            _field('persistentKeepalive', '保活间隔（秒，0 关闭）', number: true),
            const SizedBox(height: 8),
          ],
          if (_error != null)
            Semantics(
              liveRegion: true,
              child: Text(_error!, style: TextStyle(color: c.danger)),
            ),
          if (widget.session.idle) ...[
            SheetAction(
              '保存并选用',
              !_editable
                  ? null
                  : () => _commit(
                      () => widget.session.saveProfile(_validated()),
                      '已保存并选用服务器',
                    ),
            ),
            if (original != null)
              SheetAction(
                '删除服务器',
                _editable ? _remove : null,
                secondary: true,
                danger: true,
              ),
          ],
        ],
      ),
    );
  }
}
