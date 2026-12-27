import 'dart:async';
import 'dart:convert';
import 'dart:io';

class ControlApiException implements Exception {
  const ControlApiException(this.statusCode, this.message);
  final int statusCode;
  final String message;
  @override
  String toString() => 'ControlApiException($statusCode, $message)';
}

/// Typed access to the loopback-only Mihomo REST API. Every request carries the
/// per-run bearer secret; the controller is bound to 127.0.0.1 by the config.
class ControlClient {
  ControlClient({
    required this.port,
    required this.secret,
    this.timeout = const Duration(seconds: 3),
  }) : _client = HttpClient()
         ..connectionTimeout = timeout
         ..idleTimeout = const Duration(seconds: 5);

  final int port;
  final String secret;
  final Duration timeout;
  final HttpClient _client;

  Uri _uri(String path, [Map<String, String>? query]) => Uri(
    scheme: 'http',
    host: '127.0.0.1',
    port: port,
    path: path,
    queryParameters: query,
  );

  Future<Map<String, dynamic>> _request(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    Duration? responseTimeout,
  }) async {
    final request = await _client
        .openUrl(method, _uri(path, query))
        .timeout(timeout);
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $secret');
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(
      responseTimeout ?? timeout,
      onTimeout: () {
        final error = TimeoutException('Mihomo control response timed out');
        request.abort(error);
        throw error;
      },
    );
    final text = await utf8.decoder.bind(response).join().timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ControlApiException(response.statusCode, text.trim());
    }
    if (text.trim().isEmpty) return const {};
    final decoded = jsonDecode(text);
    if (decoded is Map<String, dynamic>) return decoded;
    return {'value': decoded};
  }

  Future<Map<String, dynamic>> version() => _request('GET', '/version');

  Future<Map<String, dynamic>> configs() => _request('GET', '/configs');

  Future<Map<String, dynamic>> proxies() => _request('GET', '/proxies');

  Future<void> selectMember(String group, String member) async {
    await _request('PUT', '/proxies/$group', body: {'name': member});
  }

  Future<String?> selectedMember(String group) async {
    final result = await _request('GET', '/proxies/$group');
    return result['now'] as String?;
  }

  Future<Map<String, dynamic>> rules() => _request('GET', '/rules');

  Future<Map<String, dynamic>> connections() => _request('GET', '/connections');

  Future<void> patchConfigs(Map<String, Object?> patch) async {
    await _request('PATCH', '/configs', body: patch);
  }

  Future<void> reloadConfig(String path) async {
    await _request(
      'PUT',
      '/configs',
      query: {'force': 'true'},
      body: {'path': path},
    );
  }

  /// Runs Mihomo's own latency probe through the named proxy. Returns the
  /// measured delay in milliseconds; throws [ControlApiException] on failure.
  Future<int> proxyDelay(
    String name, {
    required Uri url,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final encoded = Uri.encodeComponent(name);
    final json = await _request(
      'GET',
      '/proxies/$encoded/delay',
      query: {
        'url': url.toString(),
        'timeout': timeout.inMilliseconds.toString(),
      },
      responseTimeout: timeout + const Duration(seconds: 2),
    );
    final delay = json['delay'];
    if (delay is num && delay >= 0) return delay.toInt();
    throw ControlApiException(0, 'missing delay in response');
  }

  void close() => _client.close(force: true);
}
