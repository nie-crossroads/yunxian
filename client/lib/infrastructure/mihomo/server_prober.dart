import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../../application/server_ports.dart';
import '../../domain/server.dart';
import '../security/device_key_store.dart';
import 'control_client.dart';
import 'core_locator.dart';
import 'mihomo_config.dart';
import 'mihomo_process.dart';

const String _defaultHealthCheckUrl = 'https://cp.cloudflare.com/generate_204';

typedef ProbeClientFactory = ControlClient Function(int port, String secret);

/// Counts at most [maxBytes], including when the final chunk spans the limit.
Future<int> readLimitedBytes(
  Stream<List<int>> source, {
  required int maxBytes,
  required Duration maxDuration,
}) async {
  final done = Completer<int>();
  Timer? timer;
  var bytes = 0;
  var stopped = false;

  void finish() {
    if (!done.isCompleted) done.complete(bytes);
  }

  void stop() {
    stopped = true;
    finish();
  }

  timer = Timer(maxDuration, stop);
  late final StreamSubscription<List<int>> subscription;
  subscription = source.listen(
    (chunk) {
      if (stopped) return;
      bytes += min(chunk.length, maxBytes - bytes);
      if (bytes >= maxBytes) stop();
    },
    onError: (Object error, StackTrace stack) {
      if (!done.isCompleted) done.completeError(error, stack);
    },
    onDone: finish,
    cancelOnError: true,
  );
  try {
    return await done.future;
  } finally {
    timer.cancel();
    await subscription.cancel();
  }
}

/// Starts a temporary loopback-only Mihomo instance to probe user-owned
/// servers. The rendered config contains device keys, is written under the
/// runtime directory, and is deleted as soon as the kernel has loaded it.
class MihomoServerProber implements ServerProber {
  MihomoServerProber({
    required this.paths,
    CoreLocator? locator,
    CoreProcessLauncher? launcher,
    FileDeviceKeyStore? keyStore,
    ProbeClientFactory? clientFactory,
    Future<int> Function()? portAllocator,
    this.startupTimeout = const Duration(seconds: 12),
    this.speedTestUrl = defaultSpeedTestUrl,
  }) : locator = locator ?? CoreLocator(paths),
       launcher = launcher ?? IoCoreProcessLauncher(),
       keyStore = keyStore ?? FileDeviceKeyStore(directory: paths.keysDir),
       _clientFactory =
           clientFactory ??
           ((port, secret) => ControlClient(port: port, secret: secret)),
       _portAllocator = portAllocator ?? _ephemeralLoopbackPort;

  final AppPaths paths;
  final CoreLocator locator;
  final CoreProcessLauncher launcher;
  final FileDeviceKeyStore keyStore;
  final ProbeClientFactory _clientFactory;
  final Future<int> Function() _portAllocator;
  final Duration startupTimeout;
  final String speedTestUrl;

  Future<void> _tail = Future<void>.value();
  bool _closed = false;
  CoreProcessHandle? _activeProcess;

  @override
  Future<void> shutdown() {
    _closed = true;
    _activeProcess?.kill();
    return _tail;
  }

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      try {
        if (_closed) throw StateError('探测已停止');
        completer.complete(await action());
      } catch (error, stack) {
        completer.completeError(error, stack);
      } finally {
        _activeProcess = null;
      }
    });
    return completer.future;
  }

  static Future<int> _ephemeralLoopbackPort() async {
    final socket = await ServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      shared: false,
    );
    final port = socket.port;
    await socket.close();
    return port;
  }

  static String _randomToken(int bytes) {
    final random = Random.secure();
    final data = List<int>.generate(bytes, (_) => random.nextInt(256));
    return base64Url.encode(data).replaceAll('=', '');
  }

  Future<String> _prepareVersion() async {
    final verification = await locator.prepareHome();
    final manifest = verification.manifest;
    if (!verification.ok || manifest == null) {
      throw StateError(verification.detail);
    }
    return manifest.version;
  }

  Uri _healthUri(ServerProfile profile) {
    final url = Uri.parse(profile.healthCheckUrl ?? _defaultHealthCheckUrl);
    if ((url.scheme != 'http' && url.scheme != 'https') || url.host.isEmpty) {
      throw const FormatException('invalid health check URL');
    }
    return url;
  }

  @override
  Future<List<ServerProbeResult>> probeLatency(
    List<ServerProfile> profiles, {
    Duration timeout = const Duration(seconds: 6),
  }) {
    return _serialized(() async {
      if (profiles.isEmpty) return const <ServerProbeResult>[];
      final String version;
      try {
        version = await _prepareVersion();
      } catch (error) {
        final detail = error is StateError
            ? error.message.toString()
            : '本机内核不可用';
        return [
          for (final profile in profiles)
            ServerProbeResult.unreachable(profile.id, detail),
        ];
      }
      final entries = <ProbeProxyEntry>[];
      final results = <String, ServerProbeResult>{};
      for (var index = 0; index < profiles.length; index++) {
        final profile = profiles[index];
        try {
          profile.parsedEndpoint;
          _healthUri(profile);
          final raw = await keyStore.resolve(profile.keyRef);
          entries.add(
            ProbeProxyEntry(
              name: 'YX-PROBE-${index + 1}',
              server: profile,
              privateKeyBase64: base64.encode(raw),
            ),
          );
        } on KeyStoreException catch (error) {
          results[profile.id] = ServerProbeResult.unreachable(
            profile.id,
            error.message,
          );
        } on FormatException {
          results[profile.id] = ServerProbeResult.unreachable(
            profile.id,
            '服务器配置无效',
          );
        } catch (_) {
          results[profile.id] = ServerProbeResult.unreachable(
            profile.id,
            '无法读取设备密钥',
          );
        }
      }
      if (entries.isNotEmpty) {
        _ProbeKernel? kernel;
        try {
          final ports = await _allocatePorts();
          final secret = _randomToken(24);
          final runtime = File(
            '${paths.runtimeDir.path}${Platform.pathSeparator}'
            'probe-${_randomToken(6)}.yaml',
          );
          kernel = await _startKernel(
            version: version,
            entries: entries,
            mixedPort: ports.mixed,
            controllerPort: ports.controller,
            secret: secret,
            runtime: runtime,
          );
          for (final entry in entries) {
            if (_closed) break;
            try {
              final latency = await kernel.control.proxyDelay(
                entry.name,
                url: _healthUri(entry.server),
                timeout: timeout,
              );
              results[entry.server.id] = ServerProbeResult(
                serverId: entry.server.id,
                reachable: true,
                latencyMs: latency,
              );
            } on ControlApiException catch (error) {
              final timedOut =
                  error.statusCode == 408 ||
                  error.statusCode == 504 ||
                  error.message.toLowerCase().contains('timeout');
              results[entry.server.id] = ServerProbeResult.unreachable(
                entry.server.id,
                timedOut ? '延迟测试超时' : '出口不可用',
              );
            } on TimeoutException {
              results[entry.server.id] = ServerProbeResult.unreachable(
                entry.server.id,
                '延迟测试超时',
              );
            } catch (_) {
              results[entry.server.id] = ServerProbeResult.unreachable(
                entry.server.id,
                '出口不可用',
              );
            }
          }
        } catch (_) {
          for (final entry in entries) {
            results.putIfAbsent(
              entry.server.id,
              () =>
                  ServerProbeResult.unreachable(entry.server.id, '本机测试内核启动失败'),
            );
          }
        } finally {
          await kernel?.stop();
        }
      }
      return [
        for (final profile in profiles)
          results[profile.id] ??
              ServerProbeResult.unreachable(profile.id, '未完成测试'),
      ];
    });
  }

  @override
  Future<SpeedTestResult> speedTest(
    ServerProfile profile, {
    int maxBytes = defaultSpeedTestMaxBytes,
    Duration maxDuration = defaultSpeedTestMaxDuration,
  }) {
    return _serialized(() async {
      final String version;
      try {
        version = await _prepareVersion();
      } catch (error) {
        return SpeedTestResult.failure(
          profile.id,
          error is StateError ? error.message.toString() : '本机内核不可用',
        );
      }
      final ProbeProxyEntry entry;
      try {
        profile.parsedEndpoint;
        _healthUri(profile);
        final raw = await keyStore.resolve(profile.keyRef);
        entry = ProbeProxyEntry(
          name: 'YX-SPEED-1',
          server: profile,
          privateKeyBase64: base64.encode(raw),
        );
      } on KeyStoreException catch (error) {
        return SpeedTestResult.failure(profile.id, error.message);
      } catch (_) {
        return SpeedTestResult.failure(profile.id, '服务器配置或设备密钥无效');
      }
      _ProbeKernel? kernel;
      HttpClient? client;
      try {
        final ports = await _allocatePorts();
        final secret = _randomToken(24);
        final runtime = File(
          '${paths.runtimeDir.path}${Platform.pathSeparator}'
          'probe-${_randomToken(6)}.yaml',
        );
        kernel = await _startKernel(
          version: version,
          entries: [entry],
          mixedPort: ports.mixed,
          controllerPort: ports.controller,
          secret: secret,
          runtime: runtime,
        );
        client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 5)
          ..findProxy = (_) => 'PROXY 127.0.0.1:${ports.mixed}';
        final stopwatch = Stopwatch()..start();
        Duration remaining() {
          final left = maxDuration - stopwatch.elapsed;
          if (left <= Duration.zero) throw TimeoutException('测速超时');
          return left;
        }

        final url = Uri.parse(speedTestUrl);
        final target = speedTestUrl == defaultSpeedTestUrl
            ? url.replace(queryParameters: {'bytes': '$maxBytes'})
            : url;
        final request = await client.getUrl(target).timeout(remaining());
        request.followRedirects = false;
        request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${maxBytes - 1}');
        final response = await request.close().timeout(remaining());
        if (response.statusCode < 200 || response.statusCode >= 300) {
          return SpeedTestResult.failure(
            profile.id,
            '测速地址返回 ${response.statusCode}',
          );
        }
        final bytes = await readLimitedBytes(
          response,
          maxBytes: maxBytes,
          maxDuration: remaining(),
        );
        stopwatch.stop();
        if (bytes <= 0) {
          return SpeedTestResult.failure(profile.id, '未收到测速数据');
        }
        return SpeedTestResult(
          serverId: profile.id,
          ok: true,
          bytes: bytes,
          duration: stopwatch.elapsed,
        );
      } catch (_) {
        return SpeedTestResult.failure(profile.id, '测速失败，请检查服务器可用性和网络');
      } finally {
        client?.close(force: true);
        await kernel?.stop();
      }
    });
  }

  Future<({int mixed, int controller})> _allocatePorts() async {
    final mixed = await _portAllocator();
    var controller = await _portAllocator();
    while (controller == mixed) {
      controller = await _portAllocator();
    }
    return (mixed: mixed, controller: controller);
  }

  Future<_ProbeKernel> _startKernel({
    required String version,
    required List<ProbeProxyEntry> entries,
    required int mixedPort,
    required int controllerPort,
    required String secret,
    required File runtime,
  }) async {
    await paths.runtimeDir.create(recursive: true);
    final config = buildProbeConfig(
      entries: entries,
      mixedPort: mixedPort,
      controllerPort: controllerPort,
      controllerSecret: secret,
    );
    CoreProcessHandle? handle;
    ControlClient? control;
    var exited = false;
    try {
      if (_closed) throw StateError('探测已停止');
      await runtime.writeAsString(config, flush: true);
      handle = await launcher.start(
        executable: locator.binary.path,
        arguments: ['-d', paths.homeDir.path, '-f', runtime.path],
        workingDirectory: paths.homeDir.path,
      );
      _activeProcess = handle;
      final process = handle;
      unawaited(process.exitCode.then((_) => exited = true));
      process.output.listen((_) {});
      control = _clientFactory(controllerPort, secret);
      final client = control;
      final deadline = DateTime.now().add(startupTimeout);
      while (true) {
        if (_closed || exited) throw StateError('测试内核启动失败');
        try {
          final info = await client.version();
          if ('${info['version'] ?? ''}'.contains(version)) {
            final configs = await client.configs();
            if ((configs['mixed-port'] as num?)?.toInt() == mixedPort) {
              break;
            }
          }
        } catch (_) {}
        if (DateTime.now().isAfter(deadline)) {
          throw TimeoutException('测试内核启动超时');
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      await _deleteQuietly(runtime);
      return _ProbeKernel(handle: process, control: client);
    } catch (_) {
      control?.close();
      if (handle != null) {
        try {
          handle.kill();
          await handle.exitCode.timeout(const Duration(seconds: 3));
        } catch (_) {}
      }
      await _deleteQuietly(runtime);
      rethrow;
    }
  }

  static Future<void> _deleteQuietly(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // Best-effort cleanup of the short-lived probe config.
    }
  }
}

class _ProbeKernel {
  _ProbeKernel({required this.handle, required this.control});
  final CoreProcessHandle handle;
  final ControlClient control;

  Future<void> stop() async {
    control.close();
    try {
      handle.kill();
      await handle.exitCode.timeout(const Duration(seconds: 4));
    } catch (_) {
      // The probe process may already have exited.
    }
  }
}
