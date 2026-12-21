import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:danawallet/services/electrum_client.dart';
import 'package:flutter_test/flutter_test.dart';

/// t_8e77fb0a regression (frigate→blindbit switch leaks electrum TCP
/// connections): the wallet side must never leave a TCP session behind.
///
/// `ElectrumClient.connect` opens the socket and then performs the
/// `server.version` handshake (the wire contract: FIRST message). When the
/// server rejects the handshake — frigate 1.4.x is documented to answer it
/// with an internal error — connect() used to propagate the exception while
/// the established socket stayed open: the caller sees only the exception
/// and nothing holds the client, so the session leaks. The confirmation
/// monitor's reconnect loop re-runs connect() forever, leaking one socket
/// per attempt against such a server.
void main() {
  test(
      'ElectrumClient.connect closes the TCP session when the handshake fails',
      () async {
    final closed = Completer<void>();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((socket) {
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
        final request = jsonDecode(line) as Map<String, dynamic>;
        final reply = jsonEncode({
          'jsonrpc': '2.0',
          'id': request['id'],
          'error': {'message': 'internal error'},
        });
        socket.writeln(reply);
      }, onDone: () {
        if (!closed.isCompleted) closed.complete();
      }, onError: (Object _) {
        if (!closed.isCompleted) closed.complete();
      });
    });

    // The handshake failure must surface to the caller...
    await expectLater(
      ElectrumClient.connect('127.0.0.1:${server.port}'),
      throwsA(isA<ElectrumServerException>()),
    );

    // ...AND the socket connect() opened must be torn down, not leaked.
    await closed.future.timeout(
      const Duration(seconds: 5),
      onTimeout: () => fail(
          'TCP session still established 5s after the failed handshake — '
          'connect() leaked the socket (t_8e77fb0a)'),
    );
    await server.close();
  });
}
