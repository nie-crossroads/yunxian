// Run only on the origin VM on the private acceptance switch.
import 'dart:io';

const labGateway = '192.0.2.1';
const labClient = '192.0.2.2';
const labChina = '223.5.5.5';
const labOther = '198.51.100.2';
const labPort = 8080;
const labPayloadBytes = 32768;

Future<void> serveLabRequest(HttpRequest request, String marker) async {
  final response = request.response;
  if (!request.uri.path.startsWith('/lab/')) {
    response.statusCode = HttpStatus.notFound;
    await response.close();
    return;
  }
  try {
    response.headers.contentType = ContentType.text;
    response.bufferOutput = false;
    response.write('$marker|${request.uri.path}|${'x' * labPayloadBytes}\n');
    await response.flush();
    final hold = request.uri.queryParameters['hold'] == '1' ? 12 : 3;
    await Future<void>.delayed(Duration(seconds: hold));
    response.writeln('END|${request.uri.path}');
    await response.close();
  } on IOException {
    // Data-plane probes close the response once its first block is verified.
  }
}

Future<void> main() async {
  final addresses = [
    for (final interface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    ))
      ...interface.addresses.map((address) => address.address),
  ];
  if (![labGateway, labChina, labOther].every(addresses.contains)) {
    stderr.writeln(
      'Configure the three lab IPv4 addresses before starting the origin.',
    );
    exitCode = 2;
    return;
  }
  for (final ip in [labChina, labOther]) {
    final server = await HttpServer.bind(ip, labPort);
    server.listen((request) => serveLabRequest(request, 'DIRECT'));
  }
  stdout.writeln('LAB_ORIGIN_READY $labChina:$labPort $labOther:$labPort');
}
