import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../application/server_coordinator.dart';
import '../../application/server_ports.dart';
import '../../application/session_controller.dart';
import '../../domain/server.dart';
import '../../domain/server_selection.dart';
import '../../infrastructure/storage/server_repository.dart';
import '../../infrastructure/windows/windows_network_engine.dart';
import '../../widgets/controls.dart';

class ServerSettingsPage extends ConsumerStatefulWidget {
  const ServerSettingsPage({super.key, required this.engine});

  final WindowsNetworkEngine engine;

  @override
  ConsumerState<ServerSettingsPage> createState() => _ServerSettingsPageState();
}

class _ServerSettingsPageState extends ConsumerState<ServerSettingsPage> {
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    Future<void>.microtask(() {
      if (!mounted) return;
      unawaited(ref.read(serverCoordinatorProvider.notifier).ensureLoaded());
    });
  }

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

  Future<void> _delete(ServerProfile profile) async {
    final pool = ref.read(serverCoordinatorProvider);
    final remaining = pool.profiles.where((item) => item.id != profile.id);
    final shared = remaining.any(
      (item) => item.keyRef.toLowerCase() == profile.keyRef.toLowerCase(),
    );
    final next = remaining.firstOrNull;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('删除服务器'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Text(
              [
                '从本机删除「${profile.label}」的资料？\n${profile.endpoint}',
                shared ? '其他服务器仍在使用这把设备密钥，云弦会保留它。' : '这台服务器的本机设备密钥也会删除。',
                if (next == null)
                  '这是最后一台服务器。删除后需重新添加服务器才能使用默认或全局模式。'
                else if (pool.selectedId != next.id)
                  '删除后将选中「${next.label}」。',
                '已导出的备份不受影响。如需撤销设备授权，请在服务器端移除对应的 WireGuard 公钥。',
              ].join('\n\n'),
            ),
          ),
        ),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          TextButton(
            style: TextButton.styleFrom(
              foregroundColor: Theme.of(dialog).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('确认删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    late final ServerRemoval result;
    final success = await _change(() async {
      result = await widget.engine.servers.remove(
        profile.id,
        expectedProfiles: pool.profiles,
        keyStore: widget.engine.keyStore,
      );
    });
    if (!mounted || !success) return;
    _notice(switch (result) {
      ServerRemoval.keyRetained => '已删除服务器资料，保留了共享的设备密钥。',
      ServerRemoval.keyRemoved => '已删除本机服务器资料和设备密钥。',
      ServerRemoval.keyCleanupFailed => '服务器资料已删除，但设备密钥未能清理。请检查本机数据目录权限。',
    });
  }

  Future<bool> _change(Future<void> Function() change) async {
    if (_busy) return false;
    setState(() => _busy = true);
    try {
      await ref.read(sessionProvider.notifier).configureServers(change);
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

  Future<void> _probeAll() async {
    await ref.read(serverCoordinatorProvider.notifier).probeAll();
    _reportMessage();
  }

  Future<void> _probeOne(String serverId) async {
    await ref.read(serverCoordinatorProvider.notifier).probeOne(serverId);
    _reportMessage();
  }

  Future<void> _speedTest(String serverId) async {
    await ref.read(serverCoordinatorProvider.notifier).runSpeedTest(serverId);
    _reportMessage();
  }

  void _reportMessage() {
    if (!mounted) return;
    final message = ref.read(serverCoordinatorProvider).message;
    if (message != null) _notice(message);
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
    final pool = ref.watch(serverCoordinatorProvider);
    final coordinator = ref.read(serverCoordinatorProvider.notifier);
    final editable =
        !_busy && ref.read(sessionProvider.notifier).canConfigureServers;
    final canTest = editable;
    final profiles = pool.profiles;
    return Scaffold(
      appBar: AppBar(title: const Text('服务器配置')),
      body: !pool.loaded && profiles.isEmpty
          ? const Center(child: CircularProgressIndicator())
          : ListView(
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
                    if (pool.multiServer)
                      OutlinedButton(
                        onPressed: canTest ? _probeAll : null,
                        child: Text(pool.probing ? '正在测试延迟…' : '测试全部延迟'),
                      ),
                    if (!editable && !_busy && !pool.busy)
                      const Detail('断开连接后可修改、删除、切换或测试服务器。'),
                  ],
                ),
                if (pool.multiServer) ...[
                  const SizedBox(height: 14),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          '服务器选择',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                      const SizedBox(width: 16),
                      Picker<ServerSelectionMode>(
                        label: '服务器选择方式',
                        options: {
                          for (final mode in ServerSelectionMode.values)
                            mode: mode.label,
                        },
                        value: pool.mode,
                        onChanged: editable ? coordinator.setMode : null,
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Detail(pool.mode.description),
                ] else if (profiles.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  const Detail('单机显示可用性与延迟，失联后按自动重连设置处理。添加第二台服务器后可选择切换方式。'),
                ],
                if (profiles.isNotEmpty)
                  Detail(
                    [
                      '连接后每轮检查间隔 30 秒，当前出口连续两次检查失败视为失联。直连时暂停检查。',
                      if (pool.multiServer &&
                          pool.mode != ServerSelectionMode.manual)
                        '在线切换主要影响新连接。',
                    ].join(),
                  ),
                if (pool.message != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(
                      pool.message!,
                      style: TextStyle(
                        color: Colors.red.shade600,
                        fontSize: 13,
                      ),
                    ),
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
                            if (pool.selectedProfile?.id == profile.id) '当前服务器',
                            if (index == 0 &&
                                pool.multiServer &&
                                pool.mode != ServerSelectionMode.manual)
                              '首选服务器',
                          ].join(' · '),
                        ),
                        const SizedBox(height: 4),
                        Detail(
                          _healthText(
                            pool.healthFor(profile.id),
                            pool.probing &&
                                (pool.probingServerId == null ||
                                    pool.probingServerId == profile.id),
                          ),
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
                            TextButton(
                              onPressed: canTest
                                  ? () => _probeOne(profile.id)
                                  : null,
                              child: const Text('测试延迟'),
                            ),
                            TextButton(
                              onPressed: canTest
                                  ? () => _speedTest(profile.id)
                                  : null,
                              child: Text(
                                pool.speedTesting &&
                                        pool.speedTestingServerId == profile.id
                                    ? '测速中…'
                                    : '限量测速',
                              ),
                            ),
                            TextButton(
                              style: TextButton.styleFrom(
                                foregroundColor: Theme.of(context)
                                    .colorScheme
                                    .error,
                              ),
                              onPressed: editable
                                  ? () => _delete(profile)
                                  : null,
                              child: const Text('删除'),
                            ),
                          ],
                        ),
                        if (pool.speedTest case final result?
                            when result.serverId == profile.id)
                          Padding(
                            padding: const EdgeInsets.only(top: 4, bottom: 4),
                            child: Detail(_speedText(result), size: 13),
                          ),
                        const Divider(),
                      ],
                    ),
                  ),
              ],
            ),
    );
  }
}

String _healthText(ServerHealth? health, bool probing) {
  final checked = health?.probedAt?.toLocal().toString().split('.').first;
  return [
    if (probing)
      '正在测试延迟…'
    else if (health == null)
      '尚未测试延迟'
    else if (!health.reachable) ...[
      '不可用',
      if (health.detail?.isNotEmpty == true) health.detail!,
    ] else ...[
      '可用',
      if (health.latencyMs case final latency?) '延迟 $latency ms',
    ],
    if (checked != null) '最近检查 $checked',
  ].join(' · ');
}

String _speedText(SpeedTestResult result) {
  if (!result.ok) return '限量测速失败：${result.detail ?? '未知原因'}';
  final megabytes = result.bytes / (1024 * 1024);
  final seconds = result.duration.inMilliseconds / 1000;
  final megabytesPerSecond = result.bytesPerSecond / (1024 * 1024);
  return '限量测速：${megabytesPerSecond.toStringAsFixed(2)} MB/s'
      '（读取 ${megabytes.toStringAsFixed(2)} MB，用时 ${seconds.toStringAsFixed(1)} 秒；'
      '上限 ${defaultSpeedTestMaxBytes ~/ (1024 * 1024)} MB / 5 秒）';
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
