import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:http/http.dart' as http;
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:test/test.dart';

class _Models extends DefaultServiceLocator {
  final models = <LlmModelInfo>[];
  @override
  Future<List<LlmModelInfo>> getLlmModelList() async => models;
}

void main() {
  for (final isApp in [false, true]) {
    group(
      isApp ? 'App registration' : 'manual registration',
      () => relayTests(isApp),
    );
  }
}

void relayTests(bool isApp) {
  late HttpServer upstream, gateway;
  late Directory jobs;
  late _Models locator;
  late Uri root;
  late List<({Uri uri, String method, HttpHeaders headers, List<int> bytes})>
  seen;
  late Object Function(HttpRequest request) reply;

  setUp(() async {
    seen = [];
    locator = _Models();
    jobs = await Directory.systemTemp.createTemp();
    upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    reply = (_) => {'ok': true};
    upstream.listen((r) async {
      final bytes = await r.expand((chunk) => chunk).toList();
      seen.add((
        uri: r.uri,
        method: r.method,
        headers: r.headers,
        bytes: bytes,
      ));
      r.response.headers.contentType = ContentType.json;
      final result = reply(r);
      if (result is List<int>) {
        r.response.add(result);
      } else if (result is String) {
        r.response.write(result);
      } else {
        r.response.write(jsonEncode(result));
      }
      await r.response.close();
    });
    final controller = ModelKitController(
      kernelFuture: Future.value(null),
      modelJobDirectory: jobs.path,
      client: ModelClient(
        serviceLocator: locator,
        kernelFuture: Future.value(null),
      ),
    );
    final router = Router()..mount('/modelkit/', controller.router.call);
    gateway = await shelf_io.serve(
      router.call,
      InternetAddress.loopbackIPv4,
      0,
    );
    root = Uri.parse('http://127.0.0.1:${gateway.port}');
  });

  tearDown(() async {
    await gateway.close(force: true);
    await upstream.close(force: true);
    await jobs.delete(recursive: true);
  });

  LlmModelInfo register(
    CustomModelEndpoint endpoint,
    String provider, {
    String? key = 'stored-key',
    String? name,
    String prefix = '',
    List<String>? modelEndpoints,
  }) {
    final m = LlmModelInfo(
      id: 'id-${endpoint.name}',
      name: name ?? 'upstream-${endpoint.name}',
      alias: 'alias-${endpoint.name}',
      task: endpoint.task,
      type: endpoint.task,
      modelEndpoints: modelEndpoints ?? [endpoint.path],
      provider: provider,
      isCustom: !isApp,
      isAppModel: isApp,
      baseUrl: 'http://127.0.0.1:${upstream.port}$prefix',
      apiKey: key,
      description: '',
      parameters: '',
      paramsB: 0,
      quantization: '',
      sizeGB: 0,
      minRAMGB: 0,
      downloadUrl: '',
      tags: [],
      repoId: '',
    );
    locator.models.add(m);
    return m;
  }

  Future<http.Response> post(String path, Map<String, dynamic> data) =>
      http.post(
        root.resolve(path),
        headers: {
          'content-type': 'application/json',
          'authorization': 'Bearer caller-key',
          'x-api-key': 'caller-key',
          'x-agentos-staged-progress':
              'attempt-aaaaaaaaaaaaaaaaaaaaaa stream-bbbbbbbbbbbbbbbbbbbbbb',
        },
        body: jsonEncode(data),
      );
  Map<String, dynamic> json(http.Response r) =>
      jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;

  for (final (provider, name, top, nested) in [
    ('openai_compatible', 'qwen3.6-35b-a3b', true, true),
    ('openai_compatible', 'Qwen/Qwen3-VL-8B', true, true),
    ('openai_compatible', 'other', false, false),
    ('openai', 'qwen3.6-35b-a3b', false, false),
    ('qwen', 'qwen3.6-35b-a3b', true, false),
  ]) {
    test(
      '$provider $name maps vision opt-out at the upstream socket',
      () async {
        final model = register(CustomModelEndpoint.chat, provider, name: name);
        reply = (_) => {
          'id': 'fixture',
          'object': 'chat.completion',
          'created': 1,
          'model': name,
          'choices': [
            {
              'index': 0,
              'finish_reason': 'length',
              'message': {
                'role': 'assistant',
                'content': '',
                'reasoning_content': 'x' * 8154,
              },
            },
          ],
          'usage': {
            'prompt_tokens': 766,
            'completion_tokens': 2048,
            'total_tokens': 2814,
          },
        };
        final response = await post(CustomModelEndpoint.chat.gatewayPath, {
          'model': model.id,
          'messages': [
            {
              'role': 'user',
              'content': [
                {'type': 'text', 'text': 'Inspect the fixture'},
                {
                  'type': 'image_url',
                  'image_url': {'url': 'data:image/png;base64,AAAA'},
                },
              ],
            },
          ],
          'enable_thinking': false,
          'reasoning_effort': 'none',
          'max_completion_tokens': 16000,
          if (nested) 'chat_template_kwargs': {'preserve': 1},
        });
        expect(response.statusCode, 200);
        final request = jsonDecode(utf8.decode(seen.single.bytes)) as Map;
        expect(request['model'], name);
        expect(request['max_completion_tokens'], 16000);
        expect(request['enable_thinking'], top ? false : null);
        expect(
          request['chat_template_kwargs'],
          nested ? {'preserve': 1, 'enable_thinking': false} : null,
        );
        expect(request['reasoning_effort'], provider == 'qwen' ? null : 'none');
        expect(json(response)['choices'][0]['finish_reason'], 'length');
        expect(json(response)['usage']['completion_tokens'], 2048);
      },
    );
  }

  test(
    'compatible Qwen rejects conflicting template controls without sending',
    () async {
      final model = register(
        CustomModelEndpoint.chat,
        'openai_compatible',
        name: 'qwen3.5-9b',
      );
      final response = await post(CustomModelEndpoint.chat.gatewayPath, {
        'model': model.id,
        'messages': [
          {'role': 'user', 'content': 'test'},
        ],
        'enable_thinking': false,
        'chat_template_kwargs': {'enable_thinking': true},
      });
      expect(response.statusCode, 400);
      expect(seen, isEmpty);
    },
  );

  for (final (finish, size, error) in [
    ('length', 32000, 'truncated'),
    ('stop', 32000, null),
    ('stop', 1024 * 1024 + 1, 'buffer_limit'),
  ]) {
    test(
      'DeepSeek preserves the request budget and distinguishes $finish / $error for split DSML',
      () async {
        final model = register(
          CustomModelEndpoint.chat,
          'deepseek',
          name: 'deepseek-v4-flash',
        );
        reply = (request) {
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          String frame(String content, [String? reason]) =>
              'data: ${jsonEncode({
                'id': 'test',
                'object': 'chat.completion.chunk',
                'model': model.name,
                'created': 1,
                'choices': [
                  {
                    'index': 0,
                    'delta': {'content': content},
                    'finish_reason': reason,
                  },
                ],
              })}\n\n';
          return [
            frame('<｜DSML｜tool_calls><｜DSML｜invoke name="save">'),
            frame('<｜DSML｜parameter name="value" string="true">'),
            frame('x' * size),
            if (finish == 'stop')
              frame('</｜DSML｜parameter></｜DSML｜invoke></｜DSML｜tool_calls>'),
            frame('', finish),
            'data: {"choices":[],"usage":{"prompt_tokens":18337,"completion_tokens":16000,"total_tokens":34337}}\n\n',
            'data: [DONE]\n\n',
          ].join();
        };
        final response = await post(CustomModelEndpoint.chat.gatewayPath, {
          'model': model.id,
          'max_completion_tokens': 16000,
          'stream': true,
          'messages': [
            {'role': 'user', 'content': 'Save the value.'},
          ],
          'tools': [
            {
              'type': 'function',
              'function': {
                'name': 'save',
                'parameters': {'type': 'object'},
              },
            },
          ],
        });
        final wire = jsonDecode(utf8.decode(seen.single.bytes));
        expect(wire['model'], model.name);
        expect(wire['max_tokens'], 16000);
        expect(wire.containsKey('max_completion_tokens'), isFalse);
        expect(response.statusCode, 200);
        final body = utf8.decode(response.bodyBytes);
        expect(body, contains('"completion_tokens":16000'));
        expect(body, isNot(contains('｜DSML｜')));
        if (error != null) {
          // On failure only length survives. A normal stop must not
          // advertise the invalid tool stream as a successful answer.
          if (finish == 'length') {
            expect(body, contains('"finish_reason":"length"'));
          } else {
            expect(body, isNot(contains('"finish_reason":"stop"')));
            expect(body, isNot(contains('"finish_reason":"length"')));
          }
          expect(body, contains('deepseek_dsml_format_error: $error'));
          expect(body, isNot(contains('"tool_calls"')));
          expect(body, isNot(contains('x' * 30)));
        } else {
          expect(body, contains('"finish_reason":"tool_calls"'));
          expect(body, contains('"name":"save"'));
          expect(body, isNot(contains('upstream_format_error')));
        }
      },
    );
  }

  for (final stream in [false, true]) {
    test('DeepSeek relays a DSML format error with stream=$stream', () async {
      final model = register(CustomModelEndpoint.chat, 'deepseek');
      const content = '<｜DSML｜tool_calls></｜DSML｜tool_calls>';
      reply = (request) {
        final completion = {
          'id': 'test',
          'object': stream ? 'chat.completion.chunk' : 'chat.completion',
          'model': model.name,
          'created': 1,
          'choices': [
            {
              'index': 0,
              (stream ? 'delta' : 'message'): {
                'role': 'assistant',
                'content': content,
              },
              'finish_reason': 'stop',
            },
          ],
        };
        if (!stream) return completion;
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        return 'data: ${jsonEncode(completion)}\n\ndata: [DONE]\n\n';
      };
      final result = await post(CustomModelEndpoint.chat.gatewayPath, {
        'model': model.id,
        'messages': [
          {'role': 'user', 'content': 'test'},
        ],
        'tools': [
          {
            'type': 'function',
            'function': {
              'name': 'save',
              'parameters': {'type': 'object'},
            },
          },
        ],
        'stream': stream,
      });
      final body = utf8.decode(result.bodyBytes);
      expect(seen.single.headers.value('x-agentos-staged-progress'), isNull);
      expect(body, isNot(contains('stream-bbbbbbbbbbbbbbbbbbbbbb')));
      expect(result.statusCode, stream ? 200 : 502);
      expect(body, contains('deepseek_dsml_format_error'));
      expect(body, isNot(contains('｜DSML｜')));
      expect(body, isNot(contains('"tool_calls"')));
    });
  }

  for (final (endpoint, vendor, expected) in [
    (
      CustomModelEndpoint.chat,
      'qwen',
      '/proxy/compatible-mode/v1/chat/completions',
    ),
    (
      CustomModelEndpoint.responses,
      'qwen',
      '/proxy/compatible-mode/v1/responses',
    ),
    (CustomModelEndpoint.messages, 'kimi', '/proxy/anthropic/v1/messages'),
    (CustomModelEndpoint.messages, 'anthropic', '/proxy/v1/messages'),
    (
      CustomModelEndpoint.chat,
      'openai_compatible',
      '/proxy/v1/chat/completions',
    ),
    (CustomModelEndpoint.decisions, 'openai', '/proxy/v1/decisions'),
    (CustomModelEndpoint.systemone, 'jev', '/proxy/v1/systemone'),
    (CustomModelEndpoint.embeddings, 'openai', '/proxy/v1/embeddings'),
  ]) {
    test(
      '${endpoint.name} via $vendor uses the registered model, host, path and auth',
      () async {
        final m = register(endpoint, vendor, prefix: '/proxy/v1');
        final result = await post(endpoint.gatewayPath, {
          'model': m.id,
          'base_url': 'http://untrusted.invalid',
          'channel': 'bogus',
          'endpoint': '/wrong',
          if (endpoint == CustomModelEndpoint.responses) 'input': 'hello',
          if (endpoint.task == 'chat' &&
              endpoint != CustomModelEndpoint.responses)
            'messages': [
              {
                'role': endpoint == CustomModelEndpoint.chat
                    ? 'developer'
                    : 'user',
                'content': 'hello',
              },
            ],
          if (endpoint == CustomModelEndpoint.messages) 'max_tokens': 20,
        });
        expect(result.statusCode, 200, reason: result.body);
        final call = seen.single;
        expect(call.headers.value('x-agentos-staged-progress'), isNull);
        expect(call.method, 'POST');
        expect(call.uri.path, expected);
        final sent = jsonDecode(utf8.decode(call.bytes));
        expect(sent['model'], m.name);
        expect(sent.containsKey('base_url'), isFalse);
        if (vendor == 'qwen' && endpoint == CustomModelEndpoint.chat) {
          expect(sent['messages'][0]['role'], 'system');
        }
        if (vendor == 'anthropic') {
          expect(call.headers.value('x-api-key'), 'stored-key');
          expect(call.headers.value('authorization'), isNull);
          expect(call.headers.value('anthropic-version'), '2023-06-01');
        } else {
          expect(call.headers.value('authorization'), 'Bearer stored-key');
          expect(call.headers.value('x-api-key'), isNull);
        }
      },
    );
  }

  test(
    'versioned Doubao roots and MiMo keys follow the selected adapter',
    () async {
      final r = register(
        CustomModelEndpoint.responses,
        'doubao',
        prefix: '/proxy/api/v3',
      );
      final m = register(
        CustomModelEndpoint.messages,
        'doubao',
        prefix: '/proxy/api/v3',
      );
      final c = register(CustomModelEndpoint.chat, 'mimo', prefix: '/proxy/v2');
      expect(
        (await post(CustomModelEndpoint.responses.gatewayPath, {
          'model': r.id,
          'input': 'hello',
        })).statusCode,
        200,
      );
      expect(seen.last.uri.path, '/proxy/api/v3/responses');
      expect(
        (await post(CustomModelEndpoint.messages.gatewayPath, {
          'model': m.id,
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
          'max_tokens': 10,
        })).statusCode,
        200,
      );
      expect(seen.last.uri.path, '/proxy/api/compatible/v1/messages');
      expect(
        (await post(CustomModelEndpoint.chat.gatewayPath, {
          'model': c.id,
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
        })).statusCode,
        200,
      );
      expect(seen.last.uri.path, '/proxy/v2/chat/completions');
      expect(seen.last.headers.value('api-key'), 'stored-key');
      expect(seen.last.headers.value('authorization'), isNull);
    },
  );

  test('one model binding routes Chat and Responses by request path', () async {
    const chat = CustomModelEndpoint.chat;
    const responses = CustomModelEndpoint.responses;
    final m = register(
      chat,
      'openai_compatible',
      modelEndpoints: [chat.path, responses.path],
    );
    for (final endpoint in [chat, responses]) {
      final result = await post(endpoint.gatewayPath, {
        'model': m.id,
        if (endpoint == chat)
          'messages': [
            {'role': 'user', 'content': 'hi'},
          ],
        if (endpoint == responses) 'input': 'hi',
      });
      expect(result.statusCode, 200, reason: result.body);
      expect(seen.last.uri.path, endpoint.path);
      expect(jsonDecode(utf8.decode(seen.last.bytes))['model'], m.name);
    }
  });

  test('model catalog publishes stable ids and declared protocols', () async {
    final m = register(CustomModelEndpoint.responses, 'openai');
    final external = await http.get(root.resolve('/modelkit/models'));
    expect(
      (jsonDecode(external.body) as List).single['modelEndpoints'],
      m.modelEndpoints,
    );
    final chat = json(
      await http.get(root.resolve('/modelkit/chat/v1/models')),
    )['data'].single;
    expect(chat['id'], m.id);
    expect(chat['meta']['modelEndpoints'], m.modelEndpoints);
    expect(chat['aliases'], contains(m.name));
  });

  test(
    'mismatched endpoints return native errors before any upstream request',
    () async {
      final m = register(CustomModelEndpoint.responses, 'openai');
      for (final path in [
        '/modelkit/chat',
        '/modelkit/chat/v1/messages',
        '/modelkit/chat/v1/unknown',
        '/modelkit/asr',
        '/modelkit/api/v1/videos',
      ]) {
        final r = await post(path, {'model': m.id});
        expect(r.statusCode, 400, reason: r.body);
        expect(
          json(r)['error']['message'],
          contains('/modelkit/chat/v1/responses'),
        );
        if (path.endsWith('messages')) {
          expect(json(r)['type'], 'error');
        } else {
          expect(json(r)['error']['code'], 'unsupported_protocol');
        }
      }
      expect(seen, isEmpty);
    },
  );

  test(
    'ASR preserves binary file and TTS returns audio; blank keys stay blank',
    () async {
      final asr = register(
        CustomModelEndpoint.transcriptions,
        'openai',
        key: null,
      );
      final tts = register(CustomModelEndpoint.speech, 'openai', key: null);
      final bytes = [0, 255, 13, 10, 128, 97];
      final form = http.MultipartRequest('POST', root.resolve('/modelkit/asr'))
        ..fields.addAll({'model': asr.id, 'language': 'zh'})
        ..files.add(
          http.MultipartFile.fromBytes('file', bytes, filename: '录音.wav'),
        );
      expect((await form.send()).statusCode, 200);
      expect(seen.single.uri.path, '/v1/audio/transcriptions');
      final payload = latin1.decode(seen.single.bytes);
      expect(payload, contains(latin1.decode(bytes)));
      expect(payload, contains(asr.name));
      expect(payload, isNot(contains(asr.id)));
      reply = (r) {
        r.response.headers.set('content-type', 'audio/mpeg');
        return bytes;
      };
      final r = await post('/modelkit/tts', {
        'model': tts.id,
        'input': '你好',
        'voice': 'alloy',
      });
      expect(r.bodyBytes, bytes);
      expect(seen.last.uri.path, '/v1/audio/speech');
      expect(seen.last.headers.value('authorization'), isNull);
      expect(seen.last.headers.value('x-api-key'), isNull);
    },
  );

  test('public Responses SSE retains event names; internal agent builds native Responses by id', () async {
    final m = register(CustomModelEndpoint.responses, 'qwen');
    reply = (r) {
      r.response.headers.set('content-type', 'text/event-stream');
      return 'event: response.output_text.delta\ndata: {"type":"response.output_text.delta","delta":"hi"}\n\n'
          'event: response.completed\ndata: {"type":"response.completed","response":{"id":"r","status":"completed","output":[]}}\n\n';
    };
    final external = await post(CustomModelEndpoint.responses.gatewayPath, {
      'model': m.id,
      'input': 'hi',
      'stream': true,
    });
    expect(external.body, contains('event: response.output_text.delta'));
    final agent = await post('/modelkit/agent/responses/v1/chat/completions', {
      'model': m.id,
      'messages': [
        {'role': 'user', 'content': 'hello'},
      ],
      'stream': true,
    });
    expect(agent.statusCode, 200, reason: agent.body);
    expect(agent.body, contains('chat.completion.chunk'));
    expect(agent.body, contains('[DONE]'));
    expect(seen.last.uri.path, '/compatible-mode/v1/responses');
    final native = jsonDecode(utf8.decode(seen.last.bytes));
    expect(native['model'], m.name);
    expect(native['input'], isNotEmpty);
    expect(native.containsKey('messages'), isFalse);
  });

  test('OpenRouter image and video submit, poll and download through the mounted gateway', () async {
    final image = register(CustomModelEndpoint.images, 'agnes', prefix: '/v1');
    final video = register(CustomModelEndpoint.videos, 'agnes', prefix: '/v1');
    reply = (r) => switch (r.uri.path) {
      '/v1/images/generations' => {
        'data': [
          {'b64_json': 'YWJj'},
        ],
      },
      '/v1/videos' => {'video_id': 'v1-job', 'status': 'queued'},
      '/agnesapi' => {
        'status': 'completed',
        'url': 'data:video/mp4;base64,YWJj',
      },
      _ => throw StateError(r.uri.path),
    };
    final i = await post(CustomModelEndpoint.images.gatewayPath, {
      'model': image.id,
      'prompt': 'trees',
    });
    expect(i.statusCode, 200, reason: i.body);
    expect(json(i)['data'][0]['b64_json'], 'YWJj');
    final v = await post(CustomModelEndpoint.videos.gatewayPath, {
      'model': video.id,
      'prompt': 'trees',
    });
    expect(v.statusCode, 202, reason: v.body);
    expect(jsonDecode(utf8.decode(seen.last.bytes))['model'], video.name);
    final poll = Uri.parse(json(v)['polling_url']);
    expect(poll.path, startsWith('/modelkit/api/v1/videos/'));
    final headers = {'authorization': 'Bearer caller-key'};
    expect((await http.get(poll)).statusCode, 404);
    final status = await http.get(poll, headers: headers);
    expect(status.statusCode, 200, reason: status.body);
    final download = await http.get(
      Uri.parse('$poll/content'),
      headers: headers,
    );
    expect(download.bodyBytes, [97, 98, 99]);
    expect(seen.last.uri.queryParameters['model_name'], video.name);
    expect(seen.last.headers.value('authorization'), 'Bearer stored-key');
  });

  test(
    'OpenMusic returns a persistent task, polling location and track content',
    () async {
      final m = register(CustomModelEndpoint.music, 'elevenlabs');
      reply = (r) {
        r.response.headers.set('content-type', 'audio/mpeg');
        return [73, 68, 51, 0, 255];
      };
      final accepted = await post(CustomModelEndpoint.music.gatewayPath, {
        'model': m.id,
        'prompt': 'piano',
      });
      expect(accepted.statusCode, 202, reason: accepted.body);
      final uri = root.resolve(accepted.headers['location']!);
      expect(uri.path, startsWith('/modelkit/v1/music/'));
      final headers = {'authorization': 'Bearer caller-key'};
      http.Response? status;
      for (var i = 0; i < 100; i++) {
        status = await http.get(uri, headers: headers);
        if (json(status)['status'] == 'completed' ||
            json(status)['status'] == 'failed') {
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(json(status!)['status'], 'completed', reason: status.body);
      final audio = await http.get(
        root.resolve('${uri.path}/content'),
        headers: headers,
      );
      expect(audio.bodyBytes, [73, 68, 51, 0, 255]);
      expect(seen.single.uri.path, '/v1/music');
      expect(seen.single.headers.value('xi-api-key'), 'stored-key');
      expect(jsonDecode(utf8.decode(seen.single.bytes))['model_id'], m.name);
    },
  );
}
