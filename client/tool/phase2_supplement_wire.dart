import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

const labIPv6Gateway = 'fd72:7965:766d::1';
const labIPv6Client = 'fd72:7965:766d::2';
const labIPv6Target = '2001:db8::66:2';
const labUdpPort = 18082;
const dnsSentinelAnswer = '192.0.2.66';

Future<Uint8List> exchangeUdp(String remote, int port, List<int> bytes) async {
  final address = InternetAddress(remote);
  final socket = await RawDatagramSocket.bind(
    address.type == InternetAddressType.IPv6
        ? InternetAddress.anyIPv6
        : InternetAddress.anyIPv4,
    0,
  );
  final response = Completer<Uint8List>();
  final events = socket.listen(
    (event) {
      if (event != RawSocketEvent.read) return;
      final packet = socket.receive();
      if (packet != null &&
          packet.address.address == address.address &&
          packet.port == port &&
          !response.isCompleted) {
        response.complete(packet.data);
      }
    },
    onError: (Object error) {
      if (!response.isCompleted) response.completeError(error);
    },
  );
  try {
    if (socket.send(bytes, address, port) != bytes.length) {
      throw StateError('Could not send UDP to [$remote]:$port');
    }
    return await response.future.timeout(const Duration(seconds: 5));
  } finally {
    socket.close();
    await events.cancel();
  }
}

Future<Uint8List> readDnsFrame(StreamIterator<int> reader) async {
  Future<int> nextByte() async {
    if (!await reader.moveNext().timeout(const Duration(seconds: 5))) {
      throw const FormatException('Incomplete TCP DNS frame');
    }
    return reader.current;
  }

  final length = (await nextByte()) * 256 + await nextByte();
  if (length < 17 || length > 4096) {
    throw const FormatException('Invalid TCP DNS frame size');
  }
  return Uint8List.fromList([
    for (var i = 0; i < length; i++) await nextByte(),
  ]);
}

List<int> dnsFrame(List<int> bytes) => [
  bytes.length >> 8,
  bytes.length & 255,
  ...bytes,
];

Future<Uint8List> exchangeTcpDns(
  String remote,
  List<int> bytes, {
  int port = 53,
}) async {
  final socket = await Socket.connect(
    remote,
    port,
    timeout: const Duration(seconds: 5),
  );
  final reader = StreamIterator<int>(socket.expand((chunk) => chunk));
  try {
    socket.add(dnsFrame(bytes));
    await socket.flush();
    return await readDnsFrame(reader);
  } finally {
    socket.destroy();
    await reader.cancel();
  }
}

Uint8List dnsQuery(String name, int id) => Uint8List.fromList([
  id >> 8,
  id & 255,
  1,
  0,
  0,
  1,
  0,
  0,
  0,
  0,
  0,
  0,
  for (final part in name.split('.')) ...[part.length, ...ascii.encode(part)],
  0,
  0,
  1,
  0,
  1,
]);

({String name, int end}) dnsQuestion(Uint8List packet) {
  if (packet.length < 17 || packet[4] != 0 || packet[5] != 1) {
    throw const FormatException('Expected a single DNS question');
  }
  final labels = <String>[];
  var offset = 12;
  while (offset < packet.length) {
    final size = packet[offset++];
    if (size == 0 && offset + 4 <= packet.length) {
      return (name: labels.join('.').toLowerCase(), end: offset + 4);
    }
    if (size > 63 || offset + size >= packet.length) break;
    labels.add(ascii.decode(packet.sublist(offset, offset + size)));
    offset += size;
  }
  throw const FormatException('Malformed DNS question');
}

Uint8List dnsSentinelResponse(Uint8List query, int end) => Uint8List.fromList([
  query[0],
  query[1],
  129,
  128,
  0,
  1,
  0,
  1,
  0,
  0,
  0,
  0,
  ...query.sublist(12, end),
  192,
  12,
  0,
  1,
  0,
  1,
  0,
  0,
  0,
  0,
  0,
  4,
  ...InternetAddress(dnsSentinelAnswer).rawAddress,
]);

String firstDnsA(Uint8List response, int id) {
  final question = dnsQuestion(response);
  if (response[0] * 256 + response[1] != id ||
      response[2] & 128 == 0 ||
      response[3] & 15 != 0 ||
      response[6] * 256 + response[7] == 0) {
    throw const FormatException('No successful DNS answer for this query');
  }
  var offset = question.end;
  while (offset < response.length) {
    final size = response[offset++];
    if (size == 0) break;
    if (size & 192 == 192) {
      offset++;
      break;
    }
    if (size > 63) throw const FormatException('Malformed DNS answer name');
    offset += size;
  }
  if (offset + 14 > response.length ||
      response[offset] != 0 ||
      response[offset + 1] != 1 ||
      response[offset + 8] != 0 ||
      response[offset + 9] != 4) {
    throw const FormatException('Expected an IPv4 DNS answer');
  }
  return response.sublist(offset + 10, offset + 14).join('.');
}
