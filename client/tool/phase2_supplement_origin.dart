// Test fixture for the isolated Hyper-V origin VM only.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'phase2_lab_origin.dart';
import 'phase2_supplement_wire.dart';

Future<void> main() async {
  final assigned = {
    for (final nic in await NetworkInterface.list())
      for (final ip in nic.addresses) ip.address,
  };
  if (![
    labGateway,
    labOther,
    labIPv6Gateway,
    labIPv6Target,
  ].every(assigned.contains)) {
    stderr.writeln(
      'Run Setup-Phase2-Extra-Origin.cmd before starting this fixture.',
    );
    exitCode = 2;
    return;
  }
  final observed = <String, int>{};
  List<int>? answer(Uint8List query) {
    final question = dnsQuestion(query);
    if (!question.name.endsWith('.example')) return null;
    observed.update(question.name, (count) => count + 1, ifAbsent: () => 1);
    return dnsSentinelResponse(query, question.end);
  }

  for (final ip in [labOther, labIPv6Target]) {
    final http = await HttpServer.bind(ip, labPort);
    http.listen((request) => serveLabRequest(request, 'DIRECT'));
    final udp = await RawDatagramSocket.bind(ip, labUdpPort);
    udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final packet = udp.receive();
      if (packet != null) {
        udp.send(
          [...ascii.encode('DIRECT|'), ...packet.data],
          packet.address,
          packet.port,
        );
      }
    });
  }
  final sentinel = await RawDatagramSocket.bind(labOther, 53);
  sentinel.listen((event) {
    if (event != RawSocketEvent.read) return;
    final packet = sentinel.receive();
    if (packet == null) return;
    try {
      final reply = answer(packet.data);
      if (reply != null) sentinel.send(reply, packet.address, packet.port);
    } on FormatException {
      // The fixture answers only the lab's well-formed test queries.
    }
  });
  final tcpSentinel = await ServerSocket.bind(labOther, 53);
  tcpSentinel.listen((socket) async {
    final reader = StreamIterator<int>(socket.expand((chunk) => chunk));
    try {
      final reply = answer(await readDnsFrame(reader));
      if (reply != null) socket.add(dnsFrame(reply));
      await socket.flush();
    } on Object {
      // Other packets are outside the scope of the fixture.
    } finally {
      socket.destroy();
      await reader.cancel();
    }
  });
  final observer = await HttpServer.bind(labGateway, labPort);
  observer.listen((request) async {
    final segments = request.uri.pathSegments;
    if (segments.length != 2 || segments.first != 'dns-count') {
      request.response.statusCode = HttpStatus.notFound;
    } else {
      request.response.write(observed[segments.last.toLowerCase()] ?? 0);
    }
    await request.response.close();
  });
  stdout.writeln(
    'LAB_SUPPLEMENT_READY tcp=$labPort udp=$labUdpPort dns-udp-tcp=53',
  );
}
