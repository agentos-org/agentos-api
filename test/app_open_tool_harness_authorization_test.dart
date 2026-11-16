import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:http/http.dart' as http;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

class _Locator extends DefaultServiceLocator {
  _Locator(this.daemonPort, this.appOpenToolProvider);
  final int daemonPort;
  AppOpenToolProvider? appOpenToolProvider;

  @override
  Future<int?> getServicePort(String serviceKey, {String? modelId}) async =>
      serviceKey == ApiConfig.serviceOpentool ? daemonPort : null;
}

class _Provider implements AppOpenToolProvider {
  @override
  bool get loopbackOnly => true;
  @override
  bool get internalOnly => true;
  @override
  Future<List<Map<String, Object?>>> listTools({required bool all}) async => [
    {'id': 'app:com.example.app', 'status': 'running'},
  ];
  @override
  Future<AppOpenToolBackend> resolve(String bundleId) async {
    if (bundleId != 'com.example.app') throw const AppOpenToolNotFound();
    return _Backend();
  }
}

class _Backend implements AppOpenToolBackend {
  @override
  Future<AppOpenToolBackendResponse> load({
    required Map<String, String> query,
  }) async => const AppOpenToolBackendResponse(
    status: 200,
    body: {
      'opentool': '1.1.0',
      'info': {'title': 'Example', 'version': '1'},
      'functions': <Object>[],
    },
  );
  @override
  Future<AppOpenToolBackendResponse> call(AppOpenToolCall call) async =>
      AppOpenToolBackendResponse(
        status: 200,
        body: {
          'jsonrpc': '2.0.0',
          'id': call.id,
          'result': {'ok': true},
        },
      );
  @override
  Future<AppOpenToolBackendStream> streamCall(AppOpenToolCall call) async =>
      AppOpenToolBackendStream(
        response: const AppOpenToolBackendResponse(status: 200),
        events: Stream.fromIterable([
          {
            'event': 'DATA',
            'data': {
              'jsonrpc': '2.0.0',
              'id': call.id,
              'result': {'value': 7},
            },
          },
          {
            'event': 'DONE',
            'data': {'DONE': call.method},
          },
        ]),
      );
}

void main() {
  test('Gateway issues a private Harness token and keeps App tools off public AppKit tokens', () async {
    final daemon = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final daemonAuthorizations = <String?>[];
    final daemonSubscription = daemon.listen((request) async {
      daemonAuthorizations.add(request.headers.value('authorization'));
      request.response.headers.set('content-type', 'application/json');
      if (request.uri.path == '/opentool-daemon/tools/list') {
        request.response.write(
          jsonEncode([
            {'id': 'daemon-tool'},
          ]),
        );
      } else {
        request.response.write(
          jsonEncode({
            'id': 'daemon-call',
            'result': {'ok': true},
          }),
        );
      }
      await request.response.close();
    });
    late String internalToken;
    late AppKitService appKit;
    final handler = createGatewayHandler(
      serviceLocator: _Locator(daemon.port, _Provider()),
      kernelFuture: Future<KernelService?>.value(null),
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
      harnessKitClient: HarnessKitClient(
        baseUri: Uri.parse('http://127.0.0.1:1'),
        internalBearerToken: 'sidecar-test-token',
      ),
      onHarnessKitReady: (value) => internalToken = value,
      onAppKitReady: (value) => appKit = value,
      enableLogging: false,
    );
    final gateway = await shelf_io.serve(
      handler,
      InternetAddress.loopbackIPv4,
      0,
    );
    final client = http.Client();
    final origin = 'http://127.0.0.1:${gateway.port}';
    Map<String, String> auth(String token) => {
      'authorization': 'Bearer $token',
      'content-type': 'application/json',
    };
    try {
      final registration = await client.post(
        Uri.parse('$origin/appkit/register'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'bundleId': defaultHarnessKitBundleId}),
      );
      expect(registration.statusCode, 200);
      final externalToken =
          (jsonDecode(registration.body) as Map)['token'] as String;
      expect(externalToken, isNot(internalToken));
      final publicList = await client.get(
        Uri.parse('$origin/toolkit/list'),
        headers: auth(externalToken),
      );
      expect(publicList.statusCode, 200);
      expect((jsonDecode(publicList.body) as List).map((tool) => tool['id']), [
        'daemon-tool',
      ]);
      final internalList = await client.get(
        Uri.parse('$origin/toolkit/list'),
        headers: auth(internalToken),
      );
      expect(
        (jsonDecode(internalList.body) as List).map((tool) => tool['id']),
        ['daemon-tool', 'app:com.example.app'],
      );
      final appId = Uri.encodeComponent('app:com.example.app');
      expect(
        (await client.get(
          Uri.parse('$origin/toolkit/$appId/load'),
          headers: auth(externalToken),
        )).statusCode,
        404,
      );
      expect(
        (await client.get(
          Uri.parse('$origin/toolkit/$appId/load'),
          headers: auth(internalToken),
        )).statusCode,
        200,
      );
      final body = jsonEncode({
        'id': '1',
        'name': 'read',
        'arguments': <String, Object?>{},
      });
      for (final operation in ['call', 'streamCall']) {
        final forbidden = await client.post(
          Uri.parse('$origin/toolkit/$appId/$operation'),
          headers: auth(externalToken),
          body: body,
        );
        expect(forbidden.statusCode, 404, reason: operation);
        final allowed = await client.post(
          Uri.parse('$origin/toolkit/$appId/$operation'),
          headers: auth(internalToken),
          body: body,
        );
        expect(allowed.statusCode, 200, reason: operation);
        if (operation == 'call') {
          expect(jsonDecode(allowed.body)['result']['ok'], isTrue);
        } else {
          expect(allowed.body, contains('event: DATA\ndata: {"value":7}'));
          expect(allowed.body, contains('event: DONE'));
        }
      }
      expect(
        (await client.post(
          Uri.parse('$origin/toolkit/daemon-tool/call'),
          headers: auth(externalToken),
          body: body,
        )).statusCode,
        200,
      );
      expect(daemonAuthorizations, isNot(contains('Bearer $internalToken')));
      expect(daemonAuthorizations, contains('Bearer $externalToken'));
      expect(daemonAuthorizations, contains(isNull));

      final observerRegistration = await client.post(
        Uri.parse('$origin/appkit/register'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'bundleId': 'com.example.observer'}),
      );
      final observerToken =
          (jsonDecode(observerRegistration.body) as Map)['token'] as String;
      Future<http.StreamedResponse> subscribe(String bearer) {
        final request = http.Request(
          'GET',
          Uri.parse('$origin/appkit/subscribe?toolEvents=all'),
        );
        request.headers.addAll(auth(bearer));
        return client.send(request);
      }

      final observerResponse = await subscribe(observerToken);
      final internalResponse = await subscribe(internalToken);
      expect(observerResponse.statusCode, 200);
      expect(internalResponse.statusCode, 200);
      final observerEvents = StringBuffer();
      final internalEvents = StringBuffer();
      final observerSubscription = observerResponse.stream
          .transform(utf8.decoder)
          .listen(observerEvents.write);
      final internalSubscription = internalResponse.stream
          .transform(utf8.decoder)
          .listen(internalEvents.write);
      try {
        await Future<void>.delayed(const Duration(milliseconds: 30));
        appKit.publishToolLifecycleEvent(
          type: AppEventType.toolkitToolAvailable,
          toolId: 'app:com.example.app',
          status: 'available',
          reason: 'functionsChanged',
          tool: const {},
          localOnly: true,
          internalOnly: true,
        );
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(internalEvents.toString(), contains('functionsChanged'));
        expect(
          observerEvents.toString(),
          isNot(contains('app:com.example.app')),
        );
      } finally {
        await observerSubscription.cancel();
        await internalSubscription.cancel();
      }
    } finally {
      client.close();
      await gateway.close(force: true);
      await daemonSubscription.cancel();
      await daemon.close(force: true);
    }
  });
}
