import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:http/http.dart' as http;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

/// A request observed by the fake upstream.
class _Recorded {
  _Recorded({
    required this.method,
    required this.uri,
    required this.headers,
    required this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String body;

  Map<String, dynamic> get json => jsonDecode(body) as Map<String, dynamic>;
}

typedef _Responder = Future<void> Function(HttpResponse response);

/// Starts a fake upstream that records every request and answers with
/// [respond].
Future<HttpServer> _startUpstream(
  List<_Recorded> sink,
  _Responder respond,
) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((request) async {
    final body = await utf8.decoder.bind(request).join();
    final headers = <String, String>{};
    request.headers.forEach((name, values) {
      headers[name.toLowerCase()] = values.join(',');
    });
    sink.add(
      _Recorded(
        method: request.method,
        uri: request.uri,
        headers: headers,
        body: body,
      ),
    );
    await respond(request.response);
    await request.response.close();
  });
  return server;
}

Future<void> _jsonOk(HttpResponse response, [Object? body]) async {
  response.statusCode = 200;
  response.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
  response.write(jsonEncode(body ?? <String, dynamic>{'ok': true}));
}

class _Locator implements AgentOSServiceLocator {
  _Locator({required this.models, this.chatPort});

  final List<LlmModelInfo> models;
  final int? chatPort;

  @override
  String get liteagentBaseUrl => 'http://127.0.0.1:9527/api/v1';

  @override
  Future<List<AppInfo>> getAppInfoList() async => const [];

  @override
  Future<List<LlmModelInfo>> getLlmModelList() async => models;

  @override
  Future<int?> getServicePort(String serviceKey, {String? modelId}) async {
    if (serviceKey == ApiConfig.serviceLlmChat) return chatPort;
    return null;
  }

  @override
  Stream<ServiceStatusEvent> get serviceStatusStream => const Stream.empty();
}

LlmModelInfo _model({
  required String id,
  required String name,
  String? baseUrl,
  String? apiKey,
}) {
  return LlmModelInfo(
    id: id,
    name: name,
    alias: name,
    description: 'test model',
    parameters: baseUrl == null ? 'local' : 'remote',
    paramsB: 0,
    quantization: 'none',
    sizeGB: 0,
    minRAMGB: 0,
    downloadUrl: '',
    tags: const ['chat'],
    repoId: baseUrl == null ? 'local' : 'remote',
    type: 'text',
    contextWindowSize: 128000,
    baseUrl: baseUrl,
    apiKey: apiKey,
    isCustom: baseUrl != null,
  );
}

ModelClient _client(_Locator locator) => ModelClient(
  serviceLocator: locator,
  kernelFuture: Future<KernelService?>.value(null),
);

Future<ModelClientResponse> _send(
  ModelClient client, {
  required String path,
  required Map<String, dynamic> body,
  Map<String, String>? headers,
  Map<String, String>? query,
  bool stream = false,
}) {
  return client.send(
    task: ModelTask.chat,
    method: 'POST',
    path: path,
    headers: <String, String>{'content-type': 'application/json', ...?headers},
    queryParameters: query,
    body: utf8.encode(jsonEncode(body)),
    streamResponse: stream,
  );
}

Future<String> _readBody(ModelClientResponse response) async {
  if (response.bodyStream != null) {
    final bytes = <int>[];
    await for (final chunk in response.bodyStream!) {
      bytes.addAll(chunk);
    }
    return utf8.decode(bytes);
  }
  return utf8.decode(response.bodyBytes ?? const <int>[]);
}

Map<String, dynamic> _decodeJson(String body) =>
    jsonDecode(body) as Map<String, dynamic>;

const String _contextErrorText =
    'the request exceeds the available context size (n_prompt_tokens=9000, '
    'n_ctx=4096)';

void main() {
  late List<_Recorded> recorded;
  setUp(() => recorded = <_Recorded>[]);

  String upstreamUrl(HttpServer server, [String path = '']) =>
      'http://${server.address.host}:${server.port}$path';

  group('remote upstream (unknown host)', () {
    test(
      'Messages: gateway credentials, anthropic headers, model rewrite',
      () async {
        final upstream = await _startUpstream(recorded, _jsonOk);
        addTearDown(() => upstream.close(force: true));
        final client = _client(
          _Locator(
            models: [
              _model(
                id: 'remote-claude',
                name: 'claude-x',
                baseUrl: upstreamUrl(upstream),
                apiKey: 'sk-gateway',
              ),
            ],
          ),
        );

        final response = await _send(
          client,
          path: '/v1/messages',
          query: const {'beta': 'true'},
          headers: const {
            'x-api-key': 'placeholder',
            'authorization': 'Bearer client-token',
            'anthropic-beta': 'tools-2024-04-04',
          },
          body: {
            'model': 'remote-claude',
            'max_tokens': 16,
            'messages': [
              {'role': 'user', 'content': 'hi'},
            ],
          },
        );

        expect(response.statusCode, 200);
        final upstreamRequest = recorded.single;
        expect(upstreamRequest.uri.path, '/v1/messages');
        expect(upstreamRequest.uri.queryParameters, {'beta': 'true'});
        expect(upstreamRequest.headers['authorization'], 'Bearer sk-gateway');
        expect(upstreamRequest.headers['x-api-key'], 'sk-gateway');
        expect(upstreamRequest.headers['anthropic-version'], '2023-06-01');
        expect(upstreamRequest.headers['anthropic-beta'], 'tools-2024-04-04');
        expect(upstreamRequest.json['model'], 'claude-x');
      },
    );

    test('Messages: keeps the client anthropic-version', () async {
      final upstream = await _startUpstream(recorded, _jsonOk);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'remote-claude',
              name: 'claude-x',
              baseUrl: upstreamUrl(upstream),
              apiKey: 'sk-gateway',
            ),
          ],
        ),
      );

      await _send(
        client,
        path: '/v1/messages',
        headers: const {'anthropic-version': '2024-10-22'},
        body: {'model': 'remote-claude'},
      );

      expect(recorded.single.headers['anthropic-version'], '2024-10-22');
    });

    test(
      'Responses: bearer only, client API-key headers never forwarded',
      () async {
        final upstream = await _startUpstream(recorded, _jsonOk);
        addTearDown(() => upstream.close(force: true));
        final client = _client(
          _Locator(
            models: [
              _model(
                id: 'remote-gpt',
                name: 'gpt-5',
                baseUrl: upstreamUrl(upstream),
                apiKey: 'sk-gateway',
              ),
            ],
          ),
        );

        await _send(
          client,
          path: '/v1/responses',
          headers: const {
            'x-api-key': 'placeholder',
            'api-key': 'placeholder',
            'authorization': 'Bearer client-token',
          },
          body: {'model': 'remote-gpt', 'input': 'hi'},
        );

        final upstreamRequest = recorded.single;
        expect(upstreamRequest.uri.path, '/v1/responses');
        expect(upstreamRequest.headers['authorization'], 'Bearer sk-gateway');
        expect(upstreamRequest.headers.containsKey('x-api-key'), isFalse);
        expect(upstreamRequest.headers.containsKey('api-key'), isFalse);
        expect(
          upstreamRequest.headers.containsKey('anthropic-version'),
          isFalse,
        );
        expect(upstreamRequest.json['model'], 'gpt-5');
      },
    );

    test('Chat Completions keeps its existing behavior', () async {
      final upstream = await _startUpstream(recorded, _jsonOk);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'remote-gpt',
              name: 'gpt-5',
              baseUrl: upstreamUrl(upstream, '/v1/chat/completions'),
              apiKey: 'sk-gateway',
            ),
          ],
        ),
      );

      await _send(
        client,
        path: '/v1/chat/completions',
        headers: const {
          'authorization': 'Bearer client-token',
          'X-AgentOS-Staged-Progress': 'private-attempt-nonce',
        },
        body: {'model': 'remote-gpt', 'messages': []},
      );

      final upstreamRequest = recorded.single;
      expect(upstreamRequest.uri.path, '/v1/chat/completions');
      expect(
        upstreamRequest.headers.containsKey('x-agentos-staged-progress'),
        isFalse,
      );
      expect(upstreamRequest.headers['authorization'], 'Bearer sk-gateway');
      expect(upstreamRequest.headers.containsKey('x-api-key'), isFalse);
      expect(upstreamRequest.headers.containsKey('anthropic-version'), isFalse);
    });

    final baseVariants =
        <String, (String basePath, String requestPath, String expected)>{
          'bare host, Messages': ('', '/v1/messages', '/v1/messages'),
          'versioned base, Messages': ('/v1', '/v1/messages', '/v1/messages'),
          'chat completions base, Messages': (
            '/v1/chat/completions',
            '/v1/messages',
            '/v1/messages',
          ),
          'chat completions base, Responses': (
            '/v1/chat/completions',
            '/v1/responses',
            '/v1/responses',
          ),
          'versioned base, count_tokens': (
            '/v1',
            '/v1/messages/count_tokens',
            '/v1/messages/count_tokens',
          ),
          'custom prefix, Responses': (
            '/openai/v1',
            '/v1/responses',
            '/openai/v1/responses',
          ),
          'versioned base, Responses sub-resource': (
            '/v1',
            '/v1/responses/resp_1/cancel',
            '/v1/responses/resp_1/cancel',
          ),
        };
    baseVariants.forEach((name, spec) {
      test('base URL handling: $name', () async {
        final upstream = await _startUpstream(recorded, _jsonOk);
        addTearDown(() => upstream.close(force: true));
        final client = _client(
          _Locator(
            models: [
              _model(
                id: 'remote-m',
                name: 'm',
                baseUrl: upstreamUrl(upstream, spec.$1),
                apiKey: 'k',
              ),
            ],
          ),
        );

        await _send(client, path: spec.$2, body: {'model': 'remote-m'});

        expect(recorded.single.uri.path, spec.$3);
      });
    });

    test(
      'Chat Completions compatibility shims do not touch other protocols',
      () async {
        final upstream = await _startUpstream(recorded, _jsonOk);
        addTearDown(() => upstream.close(force: true));
        final client = _client(
          _Locator(
            models: [
              _model(
                id: 'remote-ds',
                name: 'deepseek-v4-pro',
                baseUrl: upstreamUrl(upstream),
                apiKey: 'k',
              ),
            ],
          ),
        );
        final body = {
          'model': 'remote-ds',
          'messages': [
            {
              'role': 'assistant',
              'content': null,
              'tool_calls': [
                {'id': '1'},
              ],
            },
          ],
        };

        await _send(client, path: '/v1/chat/completions', body: body);
        await _send(client, path: '/v1/messages', body: body);

        final chatMessage =
            (recorded[0].json['messages'] as List).single
                as Map<String, dynamic>;
        expect(chatMessage['reasoning_content'], '');
        expect(chatMessage['content'], '');

        final messagesMessage =
            (recorded[1].json['messages'] as List).single
                as Map<String, dynamic>;
        expect(messagesMessage.containsKey('reasoning_content'), isFalse);
        expect(messagesMessage['content'], isNull);
      },
    );
  });

  group('local upstream', () {
    test('Messages is passed through untouched', () async {
      final upstream = await _startUpstream(recorded, _jsonOk);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          chatPort: upstream.port,
          models: [_model(id: 'local-llama', name: 'llama')],
        ),
      );
      final body = {
        'model': 'local-llama',
        'max_tokens': 8,
        'messages': [
          {'role': 'user', 'content': 'hi'},
        ],
      };

      final response = await _send(
        client,
        path: '/v1/messages',
        headers: const {'x-api-key': 'abc', 'anthropic-version': '2023-06-01'},
        body: body,
      );

      expect(response.statusCode, 200);
      final upstreamRequest = recorded.single;
      expect(upstreamRequest.uri.path, '/v1/messages');
      expect(upstreamRequest.json, body);
      expect(upstreamRequest.headers['x-api-key'], 'abc');
      expect(upstreamRequest.headers.containsKey('authorization'), isFalse);
    });

    test('Responses is passed through untouched', () async {
      final upstream = await _startUpstream(recorded, _jsonOk);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          chatPort: upstream.port,
          models: [_model(id: 'local-llama', name: 'llama')],
        ),
      );
      final body = {'model': 'local-llama', 'input': 'hi'};

      await _send(client, path: '/v1/responses', body: body);

      expect(recorded.single.uri.path, '/v1/responses');
      expect(recorded.single.json, body);
    });
  });

  group('streaming', () {
    const anthropicStream =
        'event: message_start\n'
        'data: {"type":"message_start","message":{"id":"msg_1","usage":{"input_tokens":3,"output_tokens":1}}}\n\n'
        'event: content_block_delta\n'
        'data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hi"}}\n\n'
        'event: message_delta\n'
        'data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":2}}\n\n'
        'event: message_stop\n'
        'data: {"type":"message_stop"}\n\n';
    const responsesStream =
        'event: response.created\n'
        'data: {"type":"response.created","response":{"id":"resp_1"}}\n\n'
        'event: response.output_text.delta\n'
        'data: {"type":"response.output_text.delta","delta":"Hi"}\n\n'
        'event: response.completed\n'
        'data: {"type":"response.completed","response":{"usage":{"output_tokens":2}}}\n\n';

    Future<HttpServer> sseUpstream(String payload) {
      return _startUpstream(recorded, (response) async {
        response.statusCode = 200;
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          'text/event-stream',
        );
        // Emit in two chunks, splitting inside an event.
        final cut = payload.length ~/ 2;
        response.write(payload.substring(0, cut));
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        response.write(payload.substring(cut));
      });
    }

    test('Anthropic Messages SSE is relayed byte for byte', () async {
      final upstream = await sseUpstream(anthropicStream);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'remote-claude',
              name: 'claude-x',
              baseUrl: upstreamUrl(upstream),
              apiKey: 'k',
            ),
          ],
        ),
      );

      final response = await _send(
        client,
        path: '/v1/messages',
        stream: true,
        body: {'model': 'remote-claude', 'stream': true},
      );

      expect(response.statusCode, 200);
      expect(response.headers['content-type'], contains('text/event-stream'));
      expect(await _readBody(response), anthropicStream);
    });

    test('OpenAI Responses SSE is relayed byte for byte', () async {
      final upstream = await sseUpstream(responsesStream);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          chatPort: upstream.port,
          models: [_model(id: 'local-llama', name: 'llama')],
        ),
      );

      final response = await _send(
        client,
        path: '/v1/responses',
        stream: true,
        body: {'model': 'local-llama', 'stream': true},
      );

      expect(await _readBody(response), responsesStream);
    });
  });

  group('upstream errors', () {
    Future<HttpServer> errorUpstream(Object body) {
      return _startUpstream(recorded, (response) async {
        response.statusCode = 400;
        response.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
        response.write(jsonEncode(body));
      });
    }

    final anthropicError = <String, dynamic>{
      'type': 'error',
      'error': {'type': 'invalid_request_error', 'message': _contextErrorText},
    };
    final openAiError = <String, dynamic>{
      'error': {'type': 'invalid_request_error', 'message': _contextErrorText},
    };

    test('Messages errors are forwarded verbatim', () async {
      final upstream = await errorUpstream(anthropicError);
      addTearDown(() => upstream.close(force: true));
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'remote-claude',
              name: 'claude-x',
              baseUrl: upstreamUrl(upstream),
              apiKey: 'k',
            ),
          ],
        ),
      );

      for (final stream in [false, true]) {
        final response = await _send(
          client,
          path: '/v1/messages',
          stream: stream,
          body: {'model': 'remote-claude', 'stream': stream},
        );
        expect(response.statusCode, 400);
        expect(_decodeJson(await _readBody(response)), anthropicError);
      }
    });

    test(
      'Chat Completions and Responses keep the context-length rewrite',
      () async {
        final upstream = await errorUpstream(openAiError);
        addTearDown(() => upstream.close(force: true));
        final client = _client(
          _Locator(
            models: [
              _model(
                id: 'remote-gpt',
                name: 'gpt-5',
                baseUrl: upstreamUrl(upstream),
                apiKey: 'k',
              ),
            ],
          ),
        );

        for (final path in ['/v1/chat/completions', '/v1/responses']) {
          final response = await _send(
            client,
            path: path,
            body: {'model': 'remote-gpt'},
          );
          final error =
              _decodeJson(await _readBody(response))['error']
                  as Map<String, dynamic>;
          expect(error['code'], 'context_length_exceeded', reason: path);
        }
      },
    );
  });

  group('gateway generated errors', () {
    test('503 follows the native shape of each protocol', () async {
      final client = _client(
        _Locator(
          models: [_model(id: 'local-llama', name: 'llama')],
        ),
      );

      final messages = await _send(
        client,
        path: '/v1/messages',
        body: {'model': 'local-llama'},
      );
      expect(messages.statusCode, 503);
      final messagesBody = _decodeJson(await _readBody(messages));
      expect(messagesBody['type'], 'error');
      expect((messagesBody['error'] as Map)['type'], 'api_error');
      expect(
        (messagesBody['error'] as Map)['message'],
        contains('local-llama'),
      );
      expect(messagesBody.containsKey('service'), isFalse);

      final responses = await _send(
        client,
        path: '/v1/responses',
        body: {'model': 'local-llama'},
      );
      final responsesError =
          _decodeJson(await _readBody(responses))['error']
              as Map<String, dynamic>;
      expect(responsesError['code'], 'service_unavailable');
      expect(responsesError['type'], 'server_error');

      final chat = await _send(
        client,
        path: '/v1/chat/completions',
        body: {'model': 'local-llama'},
      );
      final chatBody = _decodeJson(await _readBody(chat));
      expect((chatBody['error'] as Map)['code'], 'service_unavailable');
      expect(chatBody['service'], isNotNull);
    });

    test('502 on connection failure follows the protocol shape', () async {
      final closed = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final closedPort = closed.port;
      await closed.close(force: true);
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'remote-claude',
              name: 'claude-x',
              baseUrl: 'http://127.0.0.1:$closedPort',
              apiKey: 'k',
            ),
          ],
        ),
      );

      final messages = await _send(
        client,
        path: '/v1/messages',
        body: {'model': 'remote-claude'},
      );
      expect(messages.statusCode, 502);
      final messagesBody = _decodeJson(await _readBody(messages));
      expect(messagesBody['type'], 'error');
      expect((messagesBody['error'] as Map)['type'], 'api_error');

      final chat = await _send(
        client,
        path: '/v1/chat/completions',
        body: {'model': 'remote-claude'},
      );
      final chatBody = _decodeJson(await _readBody(chat));
      expect((chatBody['error'] as Map)['code'], 'backend_unavailable');
      expect(chatBody['message'], isNotNull);
      expect(chatBody['service'], isNotNull);
    });

    test('official hosts without the protocol are rejected locally', () async {
      final client = _client(
        _Locator(
          models: [
            _model(
              id: 'openai-gpt',
              name: 'gpt-5',
              baseUrl: 'https://api.openai.com/v1',
              apiKey: 'k',
            ),
            _model(
              id: 'anthropic-claude',
              name: 'claude-x',
              baseUrl: 'https://api.anthropic.com/v1',
              apiKey: 'k',
            ),
          ],
        ),
      );

      final messages = await _send(
        client,
        path: '/v1/messages',
        body: {'model': 'openai-gpt'},
      );
      expect(messages.statusCode, 400);
      final messagesBody = _decodeJson(await _readBody(messages));
      expect(messagesBody['type'], 'error');
      expect((messagesBody['error'] as Map)['type'], 'invalid_request_error');
      expect((messagesBody['error'] as Map)['message'], contains('OpenAI'));

      final responses = await _send(
        client,
        path: '/v1/responses',
        body: {'model': 'anthropic-claude'},
      );
      expect(responses.statusCode, 400);
      final responsesError =
          _decodeJson(await _readBody(responses))['error']
              as Map<String, dynamic>;
      expect(responsesError['code'], 'unsupported_protocol');
      expect(responsesError['message'], contains('Anthropic'));
    });
  });

  group('gateway routes', () {
    late HttpServer gateway;
    late HttpServer upstream;

    setUp(() async {
      upstream = await _startUpstream(recorded, _jsonOk);
      final handler = createGatewayHandler(
        serviceLocator: _Locator(
          models: [
            _model(
              id: 'remote-claude',
              name: 'claude-x',
              baseUrl: upstreamUrl(upstream),
              apiKey: 'sk-gateway',
            ),
          ],
        ),
        kernelFuture: Future<KernelService?>.value(null),
        liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
        enableLogging: false,
      );
      gateway = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
    });

    tearDown(() async {
      await gateway.close(force: true);
      await upstream.close(force: true);
    });

    String gatewayUrl(String path) =>
        'http://${gateway.address.host}:${gateway.port}$path';

    test('/modelkit/chat/v1/messages reaches the upstream with gateway credentials', () async {
      final response = await http.post(
        Uri.parse(gatewayUrl('/modelkit/chat/v1/messages')),
        headers: {
          'content-type': 'application/json',
          'x-api-key': 'placeholder',
          'anthropic-version': '2023-06-01',
        },
        body: jsonEncode({'model': 'remote-claude', 'max_tokens': 8}),
      );

      expect(response.statusCode, 200);
      final upstreamRequest = recorded.single;
      expect(upstreamRequest.uri.path, '/v1/messages');
      expect(upstreamRequest.headers['x-api-key'], 'sk-gateway');
      expect(upstreamRequest.headers['authorization'], 'Bearer sk-gateway');
      expect(upstreamRequest.json['model'], 'claude-x');
    });

    test('/modelkit/chat/v1/responses reaches the upstream', () async {
      final response = await http.post(
        Uri.parse(gatewayUrl('/modelkit/chat/v1/responses')),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'model': 'remote-claude', 'input': 'hi'}),
      );

      expect(response.statusCode, 200);
      expect(recorded.single.uri.path, '/v1/responses');
    });

    test('CORS preflight allows Anthropic SDK headers', () async {
      final request = http.Request(
        'OPTIONS',
        Uri.parse(gatewayUrl('/modelkit/chat/v1/messages')),
      );
      final response = await http.Response.fromStream(await request.send());

      expect(response.statusCode, 200);
      final allowed = response.headers['access-control-allow-headers'] ?? '';
      expect(allowed, contains('x-api-key'));
      expect(allowed, contains('anthropic-version'));
      expect(allowed, contains('anthropic-beta'));
    });
  });
}
