import 'dart:async';
import 'dart:convert';
import 'dart:io';

class PublicIp {
  const PublicIp(this.address, this.countryCode);

  final String address;
  final String? countryCode;

  String get location =>
      const {
        'AU': '澳大利亚',
        'JP': '日本',
        'SG': '新加坡',
        'US': '美国',
        'CA': '加拿大',
        'CN': '中国',
        'HK': '中国香港',
        'TW': '中国台湾',
        'MO': '中国澳门',
        'KR': '韩国',
        'DE': '德国',
        'GB': '英国',
        'FR': '法国',
        'NL': '荷兰',
        'IN': '印度',
        'NZ': '新西兰',
        'BR': '巴西',
        'ID': '印度尼西亚',
        'MY': '马来西亚',
      }[countryCode] ??
      countryCode ??
      '地区未知';

  static PublicIp parse(String trace) {
    final fields = <String, String>{};
    for (final line in const LineSplitter().convert(trace)) {
      final split = line.indexOf('=');
      if (split > 0) {
        fields[line.substring(0, split)] = line.substring(split + 1).trim();
      }
    }
    final ip = InternetAddress.tryParse(fields['ip'] ?? '');
    if (ip == null ||
        ip.isLoopback ||
        ip.isLinkLocal ||
        ip.isMulticast ||
        ip.address.contains('%') ||
        ip.address == '::' ||
        ip.address == '0.0.0.0') {
      throw const FormatException('无法识别外网地址');
    }
    final raw = ip.rawAddress;
    final privateV4 =
        raw.length == 4 &&
        (raw[0] == 0 ||
            raw[0] == 10 ||
            (raw[0] == 172 && raw[1] >= 16 && raw[1] <= 31) ||
            (raw[0] == 192 && raw[1] == 168) ||
            (raw[0] == 100 && raw[1] >= 64 && raw[1] <= 127) ||
            raw[0] >= 240);
    if (privateV4 || (raw.length == 16 && (raw[0] & 0xfe) == 0xfc)) {
      throw const FormatException('查询返回了内网地址');
    }
    final loc = fields['loc'] ?? '';
    return PublicIp(
      ip.address,
      RegExp(r'^[A-Z]{2}$').hasMatch(loc) ? loc : null,
    );
  }
}

/// No redirects, system proxy inheritance, response logging or direct fallback.
class PublicIpClient {
  static final _endpoint = Uri.https('www.cloudflare.com', '/cdn-cgi/trace');

  Future<bool> resolveDns() async =>
      (await InternetAddress.lookup(_endpoint.host)
              .timeout(const Duration(seconds: 5)))
          .isNotEmpty;

  Future<PublicIp> lookup(int? mixedPort) async {
    final client = HttpClient()
      ..findProxy = (_) =>
          mixedPort == null ? 'DIRECT' : 'PROXY 127.0.0.1:$mixedPort';
    Future<PublicIp> requestIp() async {
      final request = await client.getUrl(_endpoint);
      request.followRedirects = false;
      request.headers.set(HttpHeaders.cacheControlHeader, 'no-cache');
      final response = await request.close();
      if (response.statusCode != 200) throw const HttpException('查询失败');
      final buffer = <int>[];
      await for (final chunk in response) {
        if (buffer.length + chunk.length > 8192) {
          throw const FormatException('响应过长');
        }
        buffer.addAll(chunk);
      }
      return PublicIp.parse(utf8.decode(buffer));
    }

    try {
      return await requestIp().timeout(const Duration(seconds: 10));
    } finally {
      client.close(force: true);
    }
  }
}
