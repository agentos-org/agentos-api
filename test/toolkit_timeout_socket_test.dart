import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class _Locator extends DefaultServiceLocator {
  AppOpenToolProvider? get appOpenToolProvider => _Provider();
}

class _Provider implements AppOpenToolProvider {
  @override
  bool get loopbackOnly => false;

  @override
  bool get internalOnly => false;

  @override
  Future<List<Map<String, Object?>>> listTools({required bool all}) async => [
    {'id': 'app:com.example.app'},
  ];

  @override
  Future<AppOpenToolBackend> resolve(String bundleId) async =>
      throw const AppOpenToolNotFound();
}

class _SocketDaemon {
  _SocketDaemon(this.server, {required this.sendPartialBody});

  final ServerSocket server;
  final bool sendPartialBody;
  final started = Completer<void>();
  final disconnected = Completer<void>();
  final concurrentStarted = Completer<void>();
  final releaseConcurrent = Completer<void>();
  final sockets = <Socket>{};

  static Future<_SocketDaemon> start({required bool sendPartialBody}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final daemon = _SocketDaemon(server, sendPartialBody: sendPartialBody);
    server.listen(daemon._accept);
    return daemon;
  }

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}');

  void _accept(Socket socket) {
    sockets.add(socket);
    final request = StringBuffer();
    var handled = false;
    var hanging = false;

    void closed() {
      sockets.remove(socket);
      if (hanging && !disconnected.isCompleted) disconnected.complete();
      socket.destroy();
    }

    socket.listen(
      (bytes) {
        if (handled) return;
        request.write(utf8.decode(bytes, allowMalformed: true));
        final headers = request.toString();
        if (!headers.contains('\r\n\r\n')) return;
        handled = true;
        if (headers.startsWith('GET /list ')) {
          hanging = true;
          if (sendPartialBody) {
            socket.write(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: application/json\r\n'
              'Content-Length: 100\r\n\r\n[',
            );
          }
          started.complete();
        } else if (headers.startsWith('GET /concurrent ')) {
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            'Connection: close\r\n\r\n[',
          );
          concurrentStarted.complete();
          unawaited(() async {
            try {
              await releaseConcurrent.future;
              socket.write(']');
              await socket.flush();
              await socket.close();
            } on Object {
              // The test reports a prematurely closed concurrent request.
            }
          }());
        } else {
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: 2\r\n'
            'Connection: close\r\n\r\n[]',
          );
          unawaited(socket.flush().then((_) => socket.close()));
        }
      },
      onDone: closed,
      onError: (Object _) => closed(),
      cancelOnError: true,
    );
  }

  Future<void> close() async {
    if (!releaseConcurrent.isCompleted) releaseConcurrent.complete();
    for (final socket in sockets.toList()) {
      socket.destroy();
    }
    await server.close();
  }
}

Future<Response> _list(OpenToolClient client) {
  final appKit = AppKitService();
  final token = appKit
      .registerBundle(AppBundleDto(bundleId: 'com.example.client'))
      .token;
  return ToolKitController(
    client: client,
    appKitService: appKit,
    serviceLocator: _Locator(),
  ).router.call(
    Request(
      'GET',
      Uri.parse('http://localhost/list'),
      headers: {'authorization': 'Bearer $token'},
    ),
  );
}

void main() {
  for (final partial in [false, true]) {
    for (final injectClient in [false, true]) {
      test(
        'daemon list timeout closes its socket ${partial ? 'during the response body' : 'before response headers'} with ${injectClient ? 'an injected' : 'the default'} client',
        () async {
          final daemon = await _SocketDaemon.start(sendPartialBody: partial);
          final shared = injectClient ? HttpClient() : null;
          final client = OpenToolClient(
            baseUri: daemon.uri,
            httpClient: shared,
          );
          try {
            final pending = _list(client);
            await daemon.started.future.timeout(const Duration(seconds: 3));

            // A timed-out request must not close the client's other requests.
            final concurrent = client.send(method: 'GET', path: '/concurrent');
            final concurrentCompleted = expectLater(concurrent, completes);
            await daemon.concurrentStarted.future.timeout(
              const Duration(seconds: 2),
            );

            final result = await pending.timeout(const Duration(seconds: 4));
            expect(jsonDecode(await result.readAsString()), [
              {'id': 'app:com.example.app'},
            ]);
            await daemon.disconnected.future.timeout(
              const Duration(seconds: 1),
            );
            daemon.releaseConcurrent.complete();
            await concurrentCompleted;
            final concurrentResponse = await concurrent;
            expect(concurrentResponse.statusCode, 200);
            expect(utf8.decode(concurrentResponse.bodyBytes!), '[]');

            final after = await client
                .send(method: 'GET', path: '/healthy')
                .timeout(const Duration(seconds: 2));
            expect(after.statusCode, 200);
          } finally {
            shared?.close(force: true);
            await daemon.close();
          }
        },
      );
    }
  }
}
