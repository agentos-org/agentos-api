import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class _ConnectionInfo implements HttpConnectionInfo {
  _ConnectionInfo(this.remoteAddress);
  @override
  final InternetAddress remoteAddress;
  @override
  int get remotePort => 1234;
  @override
  int get localPort => 8888;
}

class _Locator extends DefaultServiceLocator {
  _Locator(this.appOpenToolProvider);
  AppOpenToolProvider? appOpenToolProvider;
}

class _Backend implements AppOpenToolBackend {
  AppOpenToolCall? lastCall;
  bool denied = false;
  bool wrongId = false;
  bool rpcError = false;
  bool businessErrorData = false;

  @override
  Future<AppOpenToolBackendResponse> load({
    required Map<String, String> query,
  }) async => AppOpenToolBackendResponse(
    status: 200,
    body: {
      'opentool': '1.1.0',
      'server': {
        'url': 'http://private/',
        'headers': {'secret': 'hidden'},
      },
      'functions': <Object>[],
    },
  );

  @override
  Future<AppOpenToolBackendResponse> call(AppOpenToolCall call) async {
    if (denied) throw const AppOpenToolPermissionDenied();
    lastCall = call;
    return AppOpenToolBackendResponse(
      status: 200,
      body: {
        'jsonrpc': '2.0.0',
        'id': wrongId ? 'different' : call.id,
        if (rpcError)
          'error': {'code': 400, 'message': 'record not found'}
        else if (businessErrorData)
          'result': {
            'ok': false,
            'error': {'code': 400, 'message': 'ordinary data'},
          }
        else
          'result': {'answer': 42},
      },
    );
  }

  @override
  Future<AppOpenToolBackendStream> streamCall(AppOpenToolCall call) async {
    if (denied) throw const AppOpenToolPermissionDenied();
    lastCall = call;
    return AppOpenToolBackendStream(
      response: const AppOpenToolBackendResponse(status: 200),
      events: Stream.fromIterable([
        {
          'event': 'START',
          'data': {'START': call.method},
        },
        {
          'event': 'DATA',
          'data': {
            'jsonrpc': '2.0.0',
            'id': call.id,
            'result': {'answer': 42},
          },
        },
        {
          'event': 'DONE',
          'data': {'DONE': call.method},
        },
      ]),
    );
  }
}

class _Provider implements AppOpenToolProvider {
  _Provider(this.backend, {this.onlyLocal = true, this.onlyInternal = true});
  final _Backend backend;
  final bool onlyLocal;
  final bool onlyInternal;
  bool online = true;
  @override
  bool get loopbackOnly => onlyLocal;

  @override
  bool get internalOnly => onlyInternal;
  @override
  Future<List<Map<String, Object?>>> listTools({required bool all}) async =>
      online
      ? [
          {'id': 'app:com.example.app'},
        ]
      : [];
  @override
  Future<AppOpenToolBackend> resolve(String bundleId) async {
    if (bundleId != 'com.example.app') throw const AppOpenToolNotFound();
    return backend;
  }
}

class _Registrar extends _Provider implements AppOpenToolRegistrar {
  _Registrar() : super(_Backend());
  int? port;
  @override
  Future<void> registerHttp(
    AppKitSubscription subscription,
    AppOpenToolDeclaration declaration, {
    required int port,
    required String callbackKey,
  }) async {
    expect(subscription.bundleId, declaration.bundleId);
    this.port = port;
  }
}

class _Daemon extends OpenToolClient {
  @override
  Future<OpenToolClientResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
  }) async => OpenToolClientResponse(
    statusCode: 200,
    headers: const {'content-type': 'application/json'},
    bodyBytes: utf8.encode(
      jsonEncode(
        path == '/list'
            ? [
                {'id': 'daemon'},
              ]
            : {'from': 'daemon'},
      ),
    ),
  );
}

void main() {
  late AppKitService appKit;
  late String token;
  late _Backend backend;
  late Handler toolkit;

  setUp(() {
    appKit = AppKitService();
    token = appKit
        .registerInternalToolClient(
          AppBundleDto(bundleId: 'com.example.client'),
        )
        .token;
    backend = _Backend();
    toolkit = ToolKitController(
      client: _Daemon(),
      appKitService: appKit,
      serviceLocator: _Locator(_Provider(backend)),
      gatewayPort: 8888,
    ).router.call;
  });

  test('HTTP registration requires the current local subscription and a valid declaration', () async {
    final registrar = _Registrar();
    final handler = AppKitController(
      service: appKit,
      serviceLocator: _Locator(registrar),
    ).router.call;
    const bundle = 'com.example.app';
    final appToken = appKit
        .registerBundle(AppBundleDto(bundleId: bundle))
        .token;
    final payload = {
      'bundleId': bundle,
      'name': 'Example',
      'version': '1.0',
      'port': 51234,
      'callbackKey': 'a' * 64,
      'rpc': {'protocol': 'opentool', 'version': 2, 'discovery': 'runtime'},
    };
    Future<Response> post(
      Object body, {
      bool local = true,
      String? auth,
    }) async => handler(
      Request(
        'POST',
        Uri.parse('http://127.0.0.1/opentool/register'),
        context: {
          'shelf.io.connection_info': _ConnectionInfo(
            InternetAddress(local ? '127.0.0.1' : '192.0.2.1'),
          ),
        },
        headers: {'authorization': 'Bearer ${auth ?? appToken}'},
        body: jsonEncode(body),
      ),
    );
    expect((await post(payload, auth: 'invalid')).statusCode, 401);
    expect((await post(payload)).statusCode, 403);
    final sub = appKit.subscribe(appToken).listen((_) {});
    addTearDown(sub.cancel);
    expect((await post(payload, local: false)).statusCode, 403);
    expect(
      (await post({...payload, 'bundleId': 'com.example.other'})).statusCode,
      400,
    );
    expect((await post({...payload, 'port': 65536})).statusCode, 400);
    expect((await post({...payload, 'callbackKey': 'short'})).statusCode, 400);
    expect((await post({...payload, 'name': 'x' * 65536})).statusCode, 413);
    expect(registrar.port, isNull);
    final response = await post(payload);
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString()), {
      'toolId': 'app:$bundle',
    });
    expect(registrar.port, 51234);
  });

  Future<Response> request(
    String method,
    String path, {
    Object? body,
    bool local = true,
    bool authenticate = true,
    String? bearer,
  }) async => toolkit(
    Request(
      method,
      Uri.parse('http://localhost$path'),
      headers: {
        if (authenticate) 'authorization': 'Bearer ${bearer ?? token}',
        'content-type': 'application/json',
        // Client-controlled forwarding headers must not override socket identity.
        'x-forwarded-for': '127.0.0.1',
      },
      context: {
        'shelf.io.connection_info': _ConnectionInfo(
          local ? InternetAddress.loopbackIPv4 : InternetAddress('192.0.2.1'),
        ),
      },
      body: body == null ? null : jsonEncode(body),
    ),
  );

  test('an unescaped colon in an App tool ID is accepted', () async {
    final response = await request('GET', '/app:com.example.app/load');
    expect(response.statusCode, 200);
  });

  test('another host can allow external App tools explicitly', () async {
    final publicToken = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.other-host-client'))
        .token;
    final handler = ToolKitController(
      client: _Daemon(),
      appKitService: appKit,
      serviceLocator: _Locator(
        _Provider(backend, onlyLocal: false, onlyInternal: false),
      ),
    ).router.call;
    final response = await handler(
      Request(
        'POST',
        Uri.parse('http://localhost/app%3Acom.example.app/call'),
        headers: {
          'authorization': 'Bearer $publicToken',
          'content-type': 'application/json',
        },
        context: {
          'shelf.io.connection_info': _ConnectionInfo(
            InternetAddress('192.0.2.1'),
          ),
        },
        body: jsonEncode({'id': '1', 'name': 'read', 'arguments': {}}),
      ),
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString())['result']['answer'], 42);
  });

  test(
    'public registration cannot impersonate an internal tool caller',
    () async {
      final publicAppKit = AppKitController(service: appKit).router.call;
      final registration = await publicAppKit(
        Request(
          'POST',
          Uri.parse('http://localhost/register'),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({'bundleId': 'com.example.client'}),
        ),
      );
      expect(registration.statusCode, 200);
      final publicToken =
          jsonDecode(await registration.readAsString())['token'] as String;
      expect(publicToken, isNot(token));
      expect(appKit.isInternalToolToken(publicToken), isFalse);
      expect(appKit.isInternalToolToken(token), isTrue);
      expect(token, matches(RegExp(r'^sk-internal-[A-Za-z0-9_-]{43}$')));

      final tools = jsonDecode(
        await (await request(
          'GET',
          '/list',
          bearer: publicToken,
        )).readAsString(),
      ) as List;
      expect(tools.map((item) => item['id']), ['daemon']);
      final body = {'id': '1', 'name': 'read', 'arguments': {}};
      for (final operation in ['load', 'call', 'streamCall']) {
        final method = operation == 'load' ? 'GET' : 'POST';
        final response = await request(
          method,
          '/app%3Acom.example.app/$operation',
          bearer: publicToken,
          body: method == 'GET' ? null : body,
        );
        expect(response.statusCode, 404, reason: operation);
      }
      expect(backend.lastCall, isNull);
      final daemonCall = await request(
        'POST',
        '/daemon/call',
        bearer: publicToken,
        body: body,
      );
      expect(daemonCall.statusCode, 200);
      expect(jsonDecode(await daemonCall.readAsString()), {'from': 'daemon'});
    },
  );

  test(
    'internal-only events are sent only to privileged local subscribers',
    () async {
      final external = appKit
          .registerBundle(AppBundleDto(bundleId: 'com.example.external'))
          .token;
      final internalRemote = appKit
          .registerInternalToolClient(
            AppBundleDto(bundleId: 'com.example.internal-remote'),
          )
          .token;
      final internalLocal = appKit
          .registerInternalToolClient(
            AppBundleDto(bundleId: 'com.example.internal-local'),
          )
          .token;
      AppKitToolEventSubscription filter() =>
          AppKitToolEventSubscription(bundleId: '', all: true);
      final externalEvents = <EventDto>[];
      final remoteEvents = <EventDto>[];
      final internalEvents = <EventDto>[];
      final a = appKit
          .subscribe(external, toolEvents: filter(), localConnection: true)
          .listen(externalEvents.add);
      final b = appKit
          .subscribe(
            internalRemote,
            toolEvents: filter(),
            localConnection: false,
          )
          .listen(remoteEvents.add);
      final c = appKit
          .subscribe(internalLocal, toolEvents: filter(), localConnection: true)
          .listen(internalEvents.add);
      try {
        await Future<void>.delayed(Duration.zero);
        appKit.publishToolLifecycleEvent(
          type: AppEventType.toolkitToolAvailable,
          toolId: 'app:com.example.app',
          status: 'available',
          reason: 'registered',
          tool: const {},
          localOnly: true,
          internalOnly: true,
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          externalEvents.where((event) => event.event == 'appEvent'),
          isEmpty,
        );
        expect(
          remoteEvents.where((event) => event.event == 'appEvent'),
          isEmpty,
        );
        expect(
          internalEvents.where((event) => event.event == 'appEvent'),
          hasLength(1),
        );
        appKit.publishToolLifecycleEvent(
          type: AppEventType.toolkitToolAvailable,
          toolId: 'daemon',
          status: 'available',
          reason: 'ready',
          tool: const {},
        );
        await Future<void>.delayed(Duration.zero);
        expect(
          externalEvents.where((event) => event.data.contains('daemon')),
          hasLength(1),
        );
        expect(
          remoteEvents.where((event) => event.data.contains('daemon')),
          hasLength(1),
        );
      } finally {
        await a.cancel();
        await b.cancel();
        await c.cancel();
      }
    },
  );

  test(
    'availability monitor hides local App events from remote subscribers',
    () async {
      final provider = _Provider(backend);
      final monitor = OpenToolAvailabilityService(
        serviceLocator: _Locator(provider),
        appKitService: appKit,
        gatewayFactory: () async => null,
        checkInterval: Duration.zero,
      );
      final remoteToken = appKit
          .registerBundle(AppBundleDto(bundleId: 'com.example.remote-probe'))
          .token;
      final received = <EventDto>[];
      final subscription = appKit
          .subscribe(
            remoteToken,
            toolEvents: AppKitToolEventSubscription(bundleId: '', all: true),
            localConnection: false,
          )
          .listen(received.add);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final leaked = received.where(
        (event) => event.data.contains('app:com.example.app'),
      );
      expect(leaked, isEmpty);
      final externalToken = appKit
          .registerBundle(AppBundleDto(bundleId: 'com.example.external-probe'))
          .token;
      final externalEvents = <EventDto>[];
      final externalSubscription = appKit
          .subscribe(
            externalToken,
            toolEvents: AppKitToolEventSubscription(bundleId: '', all: true),
            localConnection: true,
          )
          .listen(externalEvents.add);
      final localToken = appKit
          .registerInternalToolClient(
            AppBundleDto(bundleId: 'com.example.local-probe'),
          )
          .token;
      final localEvents = <EventDto>[];
      final localSubscription = appKit
          .subscribe(
            localToken,
            toolEvents: AppKitToolEventSubscription(bundleId: '', all: true),
            localConnection: true,
          )
          .listen(localEvents.add);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        localEvents.where(
          (event) => event.data.contains('app:com.example.app'),
        ),
        isNotEmpty,
      );
      expect(
        received.where((event) => event.data.contains('app:com.example.app')),
        isEmpty,
      );
      expect(
        externalEvents.where(
          (event) => event.data.contains('app:com.example.app'),
        ),
        isEmpty,
      );
      provider.online = false;
      await monitor.checkNow();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(
        localEvents.where(
          (event) => event.data.contains('app:com.example.app'),
        ),
        hasLength(2),
      );
      expect(
        externalEvents.where(
          (event) => event.data.contains('app:com.example.app'),
        ),
        isEmpty,
      );
      await externalSubscription.cancel();
      await localSubscription.cancel();
      await subscription.cancel();
      await monitor.dispose();
    },
  );

  test(
    'availability monitor allows remote events for nonlocal providers',
    () async {
      final monitor = OpenToolAvailabilityService(
        serviceLocator: _Locator(
          _Provider(backend, onlyLocal: false, onlyInternal: false),
        ),
        appKitService: appKit,
        gatewayFactory: () async => null,
        checkInterval: Duration.zero,
      );
      final token = appKit
          .registerBundle(AppBundleDto(bundleId: 'com.example.remote-open'))
          .token;
      final events = <EventDto>[];
      final subscription = appKit
          .subscribe(
            token,
            toolEvents: AppKitToolEventSubscription(bundleId: '', all: true),
            localConnection: false,
          )
          .listen(events.add);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        events.where((event) => event.data.contains('app:com.example.app')),
        isNotEmpty,
      );
      await subscription.cancel();
      await monitor.dispose();
    },
  );

  test(
    'gateway translates load, calls and streams using the API contract',
    () async {
      final list = jsonDecode(
        await (await request('GET', '/list')).readAsString(),
      ) as List;
      expect(list.map((item) => item['id']), ['daemon', 'app:com.example.app']);
      final loaded = jsonDecode(
        await (await request(
          'GET',
          '/app%3Acom.example.app/load',
        )).readAsString(),
      );
      expect(loaded['server'], {
        'url': 'http://127.0.0.1:8888/toolkit/app%3Acom.example.app',
      });
      final body = {
        'id': '1',
        'name': 'read',
        'arguments': {'x': 2},
      };
      final called = await request(
        'POST',
        '/app%3Acom.example.app/call?lang=zh',
        body: body,
      );
      expect(jsonDecode(await called.readAsString()), {
        'id': '1',
        'result': {'answer': 42},
      });
      expect(backend.lastCall!.toJsonRpc(), {
        'jsonrpc': '2.0.0',
        'id': '1',
        'method': 'read',
        'params': {'x': 2},
      });
      expect(backend.lastCall!.query, {'lang': 'zh'});
      final stream = await request(
        'POST',
        '/app%3Acom.example.app/streamCall',
        body: body,
      );
      final events = await stream.readAsString();
      expect(events, contains('event: START'));
      expect(events, contains('event: DATA\ndata: {"answer":42}'));
      expect(events, contains('event: DONE'));
      expect(
        (await request('POST', '/daemon/call', body: body)).statusCode,
        200,
      );
    },
  );

  test(
    'remote callers cannot list or invoke loopback-only app tools',
    () async {
      final remote = jsonDecode(
        await (await request('GET', '/list', local: false)).readAsString(),
      ) as List;
      expect(remote.map((item) => item['id']), ['daemon']);
      expect(
        (await request(
          'GET',
          '/app%3Acom.example.app/load',
          local: false,
        )).statusCode,
        403,
      );
      expect(
        (await request(
          'GET',
          '/app%3Acom.example.app/load',
          authenticate: false,
        )).statusCode,
        401,
      );
    },
  );

  test(
    'RPC errors retain an explicit failure flag while business data does not',
    () async {
      final body = {'id': '1', 'name': 'read', 'arguments': {}};
      backend.rpcError = true;
      final failure = jsonDecode(
        await (await request(
          'POST',
          '/app%3Acom.example.app/call',
          body: body,
        )).readAsString(),
      )['result'];
      expect(failure['is_error'], isTrue);
      expect(failure['error']['message'], 'record not found');

      backend.rpcError = false;
      backend.businessErrorData = true;
      final data = jsonDecode(
        await (await request(
          'POST',
          '/app%3Acom.example.app/call',
          body: body,
        )).readAsString(),
      )['result'];
      expect(data['ok'], isFalse);
      expect(data.containsKey('is_error'), isFalse);
    },
  );

  test(
    'permission denial and mismatched backend response are rejected',
    () async {
      final body = {'id': '1', 'name': 'read', 'arguments': {}};
      backend.denied = true;
      final denied = await request(
        'POST',
        '/app%3Acom.example.app/call',
        body: body,
      );
      expect(
        jsonDecode(await denied.readAsString())['result']['error']['code'],
        -32003,
      );
      expect(
        await (await request(
          'POST',
          '/app%3Acom.example.app/streamCall',
          body: body,
        )).readAsString(),
        contains('"code":-32003'),
      );
      backend.denied = false;
      backend.wrongId = true;
      expect(
        (await request(
          'POST',
          '/app%3Acom.example.app/call',
          body: body,
        )).statusCode,
        502,
      );
    },
  );

  test('local-only lifecycle events exclude remote subscriptions', () async {
    final localToken = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.local'))
        .token;
    final remoteToken = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.remote'))
        .token;
    AppKitToolEventSubscription filter() =>
        AppKitToolEventSubscription(bundleId: '', all: true);
    final local = appKit
        .subscribe(localToken, toolEvents: filter(), localConnection: true)
        .asBroadcastStream();
    final remote = appKit
        .subscribe(remoteToken, toolEvents: filter(), localConnection: false)
        .asBroadcastStream();
    final localEvents = <EventDto>[];
    final remoteEvents = <EventDto>[];
    final a = local.listen(localEvents.add);
    final b = remote.listen(remoteEvents.add);
    await Future<void>.delayed(Duration.zero);
    appKit.publishToolLifecycleEvent(
      type: AppEventType.toolkitToolAvailable,
      toolId: 'app:com.example.app',
      status: 'available',
      reason: 'registered',
      tool: const {},
      localOnly: true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      localEvents.where((event) => event.event == 'appEvent'),
      hasLength(1),
    );
    expect(remoteEvents.where((event) => event.event == 'appEvent'), isEmpty);
    await a.cancel();
    await b.cancel();
  });

  test('AppKit event subscriptions use the actual connection origin', () async {
    final localToken = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.local'))
        .token;
    final remoteToken = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.remote'))
        .token;
    final handler = AppKitController(service: appKit).router.call;
    Future<Response> subscribe(String bearer, InternetAddress address) async =>
        handler(
          Request(
            'GET',
            Uri.parse('http://localhost/subscribe?toolEvents=all'),
            headers: {
              'authorization': 'Bearer $bearer',
              'x-forwarded-for': '127.0.0.1',
            },
            context: {'shelf.io.connection_info': _ConnectionInfo(address)},
          ),
        );
    final local = await subscribe(localToken, InternetAddress.loopbackIPv4);
    final remote = await subscribe(remoteToken, InternetAddress('192.0.2.1'));
    final localMessages = StringBuffer();
    final remoteMessages = StringBuffer();
    final localStream = local
        .read()
        .transform(utf8.decoder)
        .listen(localMessages.write);
    final remoteStream = remote
        .read()
        .transform(utf8.decoder)
        .listen(remoteMessages.write);
    try {
      await Future<void>.delayed(Duration.zero);
      appKit.publishToolLifecycleEvent(
        type: AppEventType.toolkitToolAvailable,
        toolId: 'app:com.example.app',
        status: 'available',
        reason: 'registered',
        tool: const {},
        localOnly: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(localMessages.toString(), contains('app:com.example.app'));
      expect(remoteMessages.toString(), isNot(contains('app:com.example.app')));
      appKit.publishToolLifecycleEvent(
        type: AppEventType.toolkitToolAvailable,
        toolId: 'daemon',
        status: 'available',
        reason: 'ready',
        tool: const {},
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(remoteMessages.toString(), contains('daemon'));
    } finally {
      await localStream.cancel();
      await remoteStream.cancel();
    }
  });
}
