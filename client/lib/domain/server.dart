/// Public connection metadata for a user-owned WireGuard server.
/// Secret key material is never stored here; [keyRef] points into KeyStore.
class ServerProfile {
  const ServerProfile({
    required this.id,
    required this.label,
    required this.endpoint,
    required this.publicKey,
    required this.deviceId,
    required this.keyRef,
    required this.addresses,
    this.allowedRoutes = const ['0.0.0.0/0', '::/0'],
    this.dns = const [],
    this.country,
    this.healthCheckUrl,
    this.mtu = 1420,
    this.persistentKeepalive = 15,
  });

  final String id;
  final String label;
  final String endpoint;
  final String publicKey;
  final String deviceId;
  final String keyRef;
  final List<String> addresses;
  final List<String> allowedRoutes;
  final List<String> dns;
  final String? country;

  /// URL that must answer through the server exit before the session is
  /// reported as connected. Kept in profile metadata so a controlled endpoint
  /// can be used without a cloud account.
  final String? healthCheckUrl;
  final int mtu;
  final int persistentKeepalive;

  Endpoint get parsedEndpoint => Endpoint.parse(endpoint);

  factory ServerProfile.fromJson(Map<String, Object?> json) {
    T require<T>(String key) {
      final value = json[key];
      if (value is! T) {
        throw FormatException('server profile field "$key" is invalid');
      }
      return value;
    }

    List<String> strings(String key, {List<String>? fallback}) {
      final value = json[key];
      if (value == null && fallback != null) return fallback;
      if (value is! List) {
        throw FormatException('server profile field "$key" must be a list');
      }
      return [for (final item in value) item.toString()];
    }

    return ServerProfile(
      id: require<String>('id'),
      label: require<String>('label'),
      endpoint: require<String>('endpoint'),
      publicKey: require<String>('publicKey'),
      deviceId: require<String>('deviceId'),
      keyRef: require<String>('keyRef'),
      addresses: strings('addresses'),
      allowedRoutes: strings(
        'allowedRoutes',
        fallback: const ['0.0.0.0/0', '::/0'],
      ),
      dns: strings('dns', fallback: const []),
      country: json['country'] as String?,
      healthCheckUrl: json['healthCheckUrl'] as String?,
      mtu: (json['mtu'] as num?)?.toInt() ?? 1420,
      persistentKeepalive: (json['persistentKeepalive'] as num?)?.toInt() ?? 15,
    );
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'endpoint': endpoint,
    'publicKey': publicKey,
    'deviceId': deviceId,
    'keyRef': keyRef,
    'addresses': addresses,
    'allowedRoutes': allowedRoutes,
    'dns': dns,
    if (country != null) 'country': country,
    if (healthCheckUrl != null) 'healthCheckUrl': healthCheckUrl,
    'mtu': mtu,
    'persistentKeepalive': persistentKeepalive,
  };
}

class Endpoint {
  const Endpoint(this.host, this.port);
  final String host;
  final int port;

  static Endpoint parse(String value) {
    final text = value.trim();
    if (text.startsWith('[')) {
      final close = text.indexOf(']');
      if (close < 0 || close + 1 >= text.length || text[close + 1] != ':') {
        throw const FormatException('invalid IPv6 endpoint');
      }
      final host = text.substring(1, close);
      final port = int.tryParse(text.substring(close + 2));
      if (host.isEmpty || port == null || port < 1 || port > 65535) {
        throw const FormatException('invalid IPv6 endpoint');
      }
      return Endpoint(host, port);
    }
    final split = text.lastIndexOf(':');
    if (split <= 0 || text.indexOf(':') != split) {
      throw const FormatException('endpoint must be host:port');
    }
    final host = text.substring(0, split);
    final port = int.tryParse(text.substring(split + 1));
    if (port == null || port < 1 || port > 65535) {
      throw const FormatException('invalid endpoint port');
    }
    return Endpoint(host, port);
  }

  @override
  String toString() => host.contains(':') ? '[$host]:$port' : '$host:$port';
}
