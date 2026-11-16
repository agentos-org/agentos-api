import 'dart:async';
import 'dart:convert';

import 'package:agentos_api/agentos_api.dart';
import 'package:shelf/shelf.dart';
import 'package:test/test.dart';

class _Locator extends DefaultServiceLocator {
  _Locator(this.appOpenToolProvider);
  AppOpenToolProvider? appOpenToolProvider;
}

class _Provider implements AppOpenToolProvider {
  _Provider({this.fail = false, this.tools = const []});
  final bool fail;
  final List<Map<String, Object?>> tools;

  @override
  bool get loopbackOnly => false;

  @override
  bool get internalOnly => false;

  @override
  Future<List<Map<String, Object?>>> listTools({required bool all}) async {
    if (fail) throw StateError('unavailable');
    return tools;
  }

  @override
  Future<AppOpenToolBackend> resolve(String bundleId) async =>
      throw const AppOpenToolNotFound();
}

class _Daemon extends OpenToolClient {
  _Daemon(this.status, this.body);
  final int status;
  final Object body;

  @override
  Future<OpenToolClientResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
  }) async => OpenToolClientResponse(
    statusCode: status,
    headers: const {'content-type': 'application/json'},
    bodyBytes: utf8.encode(jsonEncode(this.body)),
  );
}

class _HangingDaemon extends _Daemon {
  _HangingDaemon() : super(200, const []);

  @override
  Future<OpenToolClientResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
  }) => Completer<OpenToolClientResponse>().future;
}

class _HangingProvider extends _Provider {
  @override
  Future<List<Map<String, Object?>>> listTools({required bool all}) =>
      Completer<List<Map<String, Object?>>>().future;
}

void main() {
  Future<Response> list(_Daemon daemon, AppOpenToolProvider? provider) {
    final appKit = AppKitService();
    final token = appKit
        .registerBundle(AppBundleDto(bundleId: 'com.example.client'))
        .token;
    final controller = ToolKitController(
      client: daemon,
      appKitService: appKit,
      serviceLocator: _Locator(provider),
    );
    return controller.router.call(
      Request(
        'GET',
        Uri.parse('http://localhost/list'),
        headers: {'authorization': 'Bearer $token'},
      ),
    );
  }

  test(
    'empty healthy app source clears stale tools when daemon is down',
    () async {
      final response = await list(_Daemon(503, {'error': 'down'}), _Provider());
      expect(response.statusCode, 200);
      expect(jsonDecode(await response.readAsString()), isEmpty);
    },
  );

  test('a healthy daemon is preserved when the app source fails', () async {
    final response = await list(
      _Daemon(200, [
        {'id': 'daemon'},
      ]),
      _Provider(fail: true),
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString()), [
      {'id': 'daemon'},
    ]);
  });

  test('a hanging App source cannot block daemon tools', () async {
    final response = await list(
      _Daemon(200, [
        {'id': 'daemon'},
      ]),
      _HangingProvider(),
    ).timeout(const Duration(seconds: 4));
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString()), [
      {'id': 'daemon'},
    ]);
  });

  test('app tools remain visible when the daemon fails', () async {
    final response = await list(
      _Daemon(503, {'error': 'down'}),
      _Provider(
        tools: [
          {'id': 'app:com.example.app'},
        ],
      ),
    );
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString()), [
      {'id': 'app:com.example.app'},
    ]);
  });

  test('a hanging daemon cannot block the available App source', () async {
    final response = await list(
      _HangingDaemon(),
      _Provider(
        tools: [
          {'id': 'app:com.example.app'},
        ],
      ),
    ).timeout(const Duration(seconds: 4));
    expect(response.statusCode, 200);
    expect(jsonDecode(await response.readAsString()), [
      {'id': 'app:com.example.app'},
    ]);
  });

  test('both sources failing returns a readable daemon error', () async {
    final response = await list(
      _Daemon(503, {'error': 'down'}),
      _Provider(fail: true),
    );
    expect(response.statusCode, 503);
    expect(jsonDecode(await response.readAsString()), {'error': 'down'});
  });

  test('the legacy no-provider path preserves the daemon response', () async {
    final response = await list(_Daemon(503, {'error': 'down'}), null);
    expect(response.statusCode, 503);
    expect(jsonDecode(await response.readAsString()), {'error': 'down'});
  });
}
