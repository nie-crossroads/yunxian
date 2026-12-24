import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../application/session_controller.dart';
import '../../domain/server.dart';
import '../../infrastructure/windows/windows_network_engine.dart';
import '../../widgets/controls.dart';

class ServerSettingsPage extends ConsumerStatefulWidget {
  const ServerSettingsPage({super.key, required this.engine});

  final WindowsNetworkEngine engine;

  @override
  ConsumerState<ServerSettingsPage> createState() => _ServerSettingsPageState();
}

class _ServerSettingsPageState extends ConsumerState<ServerSettingsPage> {
  late Future<List<ServerProfile>> _profiles = widget.engine.servers.list();
  bool _busy = false;

  Future<void> _edit([ServerProfile? current]) async {
    final draft = await showDialog<ServerProfile>(
      context: context,
      builder: (_) => _ServerEditor(current: current),
    );
    if (!mounted || draft == null) return;
    ServerProfile saved = draft;
    final success = await _change(() async {
      final keyStore = widget.engine.keyStore;
      final repository = widget.engine.servers;
      if (current != null) {
        await repository.save(draft);
        return;
      }
      final device = await keyStore.create(draft.deviceId);
      try {
        saved = ServerProfile.fromJson({
          ...draft.toJson(),
          'id': device.keyRef,
          'keyRef': device.keyRef,
        });
        await repository.save(saved);
      } catch (_) {
        await keyStore.revoke(device.keyRef);
        rethrow;
      }
    });
    if (success && current == null && mounted) await _showDeviceKey(saved);
  }

  Future<bool> _change(Future<void> Function() change) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      await ref.read(sessionProvider.notifier).configureServers(change);
      if (mounted) {
        setState(() {
          _profiles = widget.engine.servers.list();
        });
      }
      return true;
    } catch (error) {
      if (mounted) {
        _notice(error is StateError ? error.message : '无法保存服务器资料，请检查本机数据目录。');
      }
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showDeviceKey(ServerProfile profile) async {
    try {
      final key = await widget.engine.keyStore.readPublicKey(profile.keyRef);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('设备公钥'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('将下面的 peer 加入服务器 WireGuard 配置，并在服务端重新加载。'),
                const SizedBox(height: 12),
                SelectableText(
                  '[Peer]\nPublicKey = $key\nAllowedIPs = ${_peerAddresses(profile.addresses)}',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: key));
                if (mounted) _notice('设备公钥已复制');
              },
              child: const Text('复制公钥'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
          ],
        ),
      );
    } catch (_) {
      if (mounted) _notice('当前 Windows 用户无法读取该设备公钥。');
    }
  }

  void _notice(String message) =>
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(message)));

  @override
  Widget build(BuildContext context) {
    ref.watch(sessionProvider);
    final editable =
        !_busy && ref.read(sessionProvider.notifier).canConfigureServers;
    return Scaffold(
      appBar: AppBar(title: const Text('服务器配置')),
      body: FutureBuilder<List<ServerProfile>>(
        future: _profiles,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return const Center(child: Text('无法读取已保存的服务器资料。'));
          }
          final profiles = snapshot.data;
          if (profiles == null) {
            return const Center(child: CircularProgressIndicator());
          }
          return ListView(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 24),
            children: [
              Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton(
                    onPressed: editable ? () => _edit() : null,
                    child: const Text('添加服务器'),
                  ),
                  if (!editable && !_busy) const Detail('断开连接后可修改或切换服务器。'),
                ],
              ),
              if (profiles.isEmpty)
                const Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Text('添加本人部署的 WireGuard 服务器。'),
                ),
              for (final (index, profile) in profiles.indexed)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        profile.label,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                      Detail(
                        [
                          profile.endpoint,
                          if (profile.country case final country?) country,
                          if (index == 0) '当前服务器',
                        ].join(' · '),
                      ),
                      Wrap(
                        spacing: 6,
                        children: [
                          if (index != 0)
                            TextButton(
                              onPressed: editable
                                  ? () => _change(
                                      () => widget.engine.servers.select(
                                        profile.id,
                                      ),
                                    )
                                  : null,
                              child: const Text('设为当前'),
                            ),
                          TextButton(
                            onPressed: editable ? () => _edit(profile) : null,
                            child: const Text('编辑'),
                          ),
                          TextButton(
                            onPressed: () => _showDeviceKey(profile),
                            child: const Text('设备公钥'),
                          ),
                        ],
                      ),
                      const Divider(),
                    ],
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

String _peerAddresses(List<String> addresses) => addresses
    .map((value) {
      final address = value.split('/').first;
      return '$address/${address.contains(':') ? 128 : 32}';
    })
    .join(', ');

class _ServerEditor extends StatefulWidget {
  const _ServerEditor({this.current});
  final ServerProfile? current;

  @override
  State<_ServerEditor> createState() => _ServerEditorState();
}

class _ServerEditorState extends State<_ServerEditor> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.current?.label);
  late final _endpoint = TextEditingController(text: widget.current?.endpoint);
  late final _country = TextEditingController(text: widget.current?.country);
  late final _serverKey = TextEditingController(
    text: widget.current?.publicKey,
  );
  late final _addresses = TextEditingController(
    text: widget.current?.addresses.join(', '),
  );

  @override
  void dispose() {
    for (final controller in [
      _name,
      _endpoint,
      _country,
      _serverKey,
      _addresses,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  void _save() {
    if (!_form.currentState!.validate()) return;
    final existing = widget.current;
    final addresses = _splitAddresses(_addresses.text);
    Navigator.pop(
      context,
      ServerProfile(
        id: existing?.id ?? '',
        label: _name.text.trim(),
        endpoint: _endpoint.text.trim(),
        publicKey: _serverKey.text.trim(),
        deviceId: existing?.deviceId ?? 'windows',
        keyRef: existing?.keyRef ?? '',
        country: _country.text.trim().isEmpty ? null : _country.text.trim(),
        addresses: addresses,
        allowedRoutes: _allowedRoutes(addresses, existing),
        dns: existing?.dns ?? const [],
        healthCheckUrl: existing?.healthCheckUrl,
        mtu: existing?.mtu ?? 1420,
        persistentKeepalive: existing?.persistentKeepalive ?? 15,
      ),
    );
  }

  List<String> _allowedRoutes(List<String> addresses, ServerProfile? existing) {
    final families = addresses.map((value) => value.contains(':')).toSet();
    final previousFamilies = (existing?.addresses ?? const <String>[])
        .map((value) => value.contains(':'))
        .toSet();
    final previousRoutes = existing?.allowedRoutes ?? const <String>[];
    if (families.length == previousFamilies.length &&
        families.containsAll(previousFamilies)) {
      return previousRoutes;
    }
    return [
      for (final route in previousRoutes)
        if (families.contains(route.contains(':'))) route,
      for (final ipv6 in families.difference(previousFamilies))
        if (!previousRoutes.any((route) => route.contains(':') == ipv6))
          ipv6 ? '::/0' : '0.0.0.0/0',
    ];
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.current == null ? '添加服务器' : '编辑服务器'),
    content: SizedBox(
      width: 420,
      child: SingleChildScrollView(
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _field(
                _name,
                '名称',
                validator: (value) => value.trim().isEmpty ? '请输入名称' : null,
              ),
              _field(
                _endpoint,
                '服务器地址和 UDP 端口',
                hint: 'vpn.example.com:51820',
                validator: _validateEndpoint,
              ),
              _field(_country, '国家或地区（可选）'),
              _field(
                _serverKey,
                '服务器 WireGuard 公钥',
                validator: _validatePublicKey,
              ),
              _field(
                _addresses,
                '设备隧道地址（IPv4 / IPv6）',
                hint: '10.88.77.2/32, fd00::2/128',
                validator: _validateAddresses,
              ),
            ],
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _save, child: const Text('保存')),
    ],
  );

  Widget _field(
    TextEditingController controller,
    String label, {
    String? hint,
    String? Function(String)? validator,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 10),
    child: TextFormField(
      controller: controller,
      decoration: InputDecoration(labelText: label, hintText: hint),
      validator: validator == null ? null : (value) => validator(value ?? ''),
    ),
  );
}

String? _validateEndpoint(String value) {
  try {
    final endpoint = Endpoint.parse(value);
    final host = endpoint.host;
    if (InternetAddress.tryParse(host) != null ||
        RegExp(
          r'^[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]*[a-zA-Z0-9])?)*\.?$',
        ).hasMatch(host)) {
      return null;
    }
  } on FormatException {
    // Display the same field-level guidance for all invalid endpoint forms.
  }
  return '请输入域名或 IP 加端口。IPv6 地址请用方括号。';
}

String? _validatePublicKey(String value) {
  final key = value.trim();
  return RegExp(r'^[A-Za-z0-9+/]{43}=$').hasMatch(key) &&
          base64.decode(key).any((byte) => byte != 0)
      ? null
      : '请输入有效的 WireGuard 公钥';
}

List<String> _splitAddresses(String value) => value
    .trim()
    .split(RegExp(r'[,，\s]+'))
    .where((part) => part.isNotEmpty)
    .toList();

String? _validateAddresses(String value) {
  final families = <InternetAddressType>{};
  final addresses = _splitAddresses(value);
  if (addresses.isEmpty) return '请输入服务器分配的设备隧道地址';
  for (final value in addresses) {
    final parts = value.split('/');
    final address = InternetAddress.tryParse(parts.first);
    final prefix = parts.length == 2 ? int.tryParse(parts.last) : null;
    if (address == null ||
        prefix == null ||
        prefix < 0 ||
        prefix > (address.type == InternetAddressType.IPv4 ? 32 : 128)) {
      return '请输入带前缀的地址，例如 10.88.77.2/32';
    }
    if (!families.add(address.type)) return '每种地址类型只填写一个地址';
  }
  return null;
}
