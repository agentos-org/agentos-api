import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

void main() {
  late _FakeHarness upstream;
  late Handler gateway;

  setUp(() {
    upstream = _FakeHarness();
    gateway = createGatewayHandler(
      serviceLocator: _Catalog(),
      kernelFuture: Future<KernelService?>.value(null),
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:1/api/v1'),
      enableLogging: false,
      harnessKitClient: upstream,
    );
  });

  Future<String> register(String bundleId) async {
    final response = await gateway(
      Request(
        'POST',
        Uri.parse('http://localhost/appkit/register'),
        headers: {'content-type': 'application/json'},
        body: jsonEncode({'bundleId': bundleId}),
      ),
    );
    expect(response.statusCode, 200);
    return (jsonDecode(await response.readAsString()) as Map)['token']
        as String;
  }

  Future<(Response, Map<String, dynamic>)> call(
    String token,
    String method,
    String path, [
    Map<String, Object?>? body,
  ]) async {
    final response = await gateway(
      Request(
        method,
        Uri.parse('http://localhost/harnesskit$path'),
        headers: {
          'authorization': 'Bearer $token',
          'content-type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
      ),
    );
    return (
      response,
      jsonDecode(await response.readAsString()) as Map<String, dynamic>,
    );
  }

  test('external vision requests bind catalog caps and keep approvals and selection', () async {
    final token = await register('com.test.vision');
    for (final (type, requested, expected) in [
      ('submit_turn', null, 16000),
      ('edit_latest_and_resend', 99999, 16000),
      ('submit_turn', 512, 512),
      ('resume_run', null, null),
    ]) {
      await call(token, 'POST', '/v1/threads/app/commands', {
        'type': type,
        'commandId': 'test-$type-$requested',
        'toolPolicy': {'approvalMode': 'ask'},
        'llmConfigOverride': {
          'provider': 'agentos',
          'model': 'main',
          'maxTokens': 24000,
          'providerOptions': {
            'visionAssistance': {
              'mode': 'model',
              'modelId': 'reader',
              'models': [
                {
                  'id': 'reader',
                  'contextWindowSize': 256000,
                  'maxOutputTokens': ?requested,
                },
                {'id': 'unregistered'},
              ],
            },
          },
        },
      });
      final config = upstream.body!['llmConfigOverride'];
      final vision = config['providerOptions']['visionAssistance'];
      expect(config['maxTokens'], 24000);
      expect(vision['modelId'], 'reader');
      expect(vision['models'], [
        {
          'id': 'reader',
          'contextWindowSize': 256000,
          'maxOutputTokens': ?expected,
        },
        {'id': 'unregistered'},
      ]);
      expect(upstream.body!['toolPolicy']['approvalMode'], 'ask');
      expect(jsonEncode(upstream.body).contains('fixture-credential'), isFalse);
    }
  });

  test('remote requests cannot register private app callbacks', () async {
    final token = await register('com.test.appA');
    final (response, _) = await call(
      token,
      'PUT',
      '/v1/threads/chat/private-tools',
      {'endpoint': 'http://127.0.0.1:8123/'},
    );
    expect(response.statusCode, 403);
  });

  test('local app registration is forwarded with a scoped thread id', () async {
    final token = await register('com.test.appA');
    final server = await shelf_io.serve(
      gateway,
      InternetAddress.loopbackIPv4,
      0,
    );
    try {
      final response = await http.put(
        Uri.parse(
          'http://127.0.0.1:${server.port}/harnesskit/v1/threads/chat/private-tools',
        ),
        headers: {
          'authorization': 'Bearer $token',
          'content-type': 'application/json',
        },
        body: jsonEncode({'endpoint': 'http://127.0.0.1:8123/'}),
      );
      expect(response.statusCode, 200);
      expect(upstream.actor, 'com.test.appA');
      expect(upstream.lastPath, startsWith('/v1/threads/'));
      expect(upstream.lastPath, endsWith('/private-tools'));
      expect(upstream.lastPath, isNot('/v1/threads/chat/private-tools'));
    } finally {
      await server.close(force: true);
    }
  });

  test('fork scopes both source and target for each app, but not the built-in host', () async {
    final a = await register('com.test.appA');
    final b = await register('com.test.appB');
    final host = await register('com.litevar.agentosHarness');
    final request = {
      'sourceThreadId': 'host-thread',
      'threadId': 'copy',
      'throughTurnId': 'turn-1',
      'title': 'copy',
    };
    await call(a, 'POST', '/v1/threads', request);
    final appA = Map<String, dynamic>.from(upstream.body!);
    await call(b, 'POST', '/v1/threads', request);
    final appB = Map<String, dynamic>.from(upstream.body!);
    expect(appA['sourceThreadId'], isNot('host-thread'));
    expect(appA['threadId'], isNot('copy'));
    expect(appA['sourceThreadId'], isNot(appB['sourceThreadId']));
    expect(appA['throughTurnId'], 'turn-1');
    await call(host, 'POST', '/v1/threads', request);
    expect(upstream.body, request);
  });

  test(
    'run IDs from receipts and snapshots round trip into steering',
    () async {
      final token = await register('com.test.appA');
      final (_, receipt) = await call(
        token,
        'POST',
        '/v1/threads/chat/commands',
        {'type': 'submit_turn', 'commandId': 'one', 'input': 'hello'},
      );
      final publicRunId = receipt['runId'] as String;
      expect(publicRunId, isNot('run-7'));
      await call(token, 'POST', '/v1/threads/chat/commands', {
        'type': 'submit_turn',
        'commandId': 'steer',
        'queueMode': 'steer',
        'runId': publicRunId,
      });
      expect(upstream.body!['runId'], 'run-7');
      final (_, snapshot) = await call(token, 'GET', '/v1/threads/chat');
      final summaries = snapshot['runSummaries'] as List;
      final metadata = (snapshot['messages'] as List).first['metadata'] as Map;
      expect(snapshot['threadId'], 'chat');
      expect(snapshot['activeRunId'], publicRunId);
      expect(summaries.single['runId'], publicRunId);
      expect(summaries.single['threadId'], 'chat');
      expect(metadata['harnessRunId'], publicRunId);
      expect((metadata['harnessOutcome'] as Map)['runId'], publicRunId);
      expect((metadata['custom'] as Map)['runId'], 'user-content');
    },
  );

  test('rejected command receipts expose the caller command ID', () async {
    final token = await register('com.test.appA');
    final (response, receipt) = await call(
      token,
      'POST',
      '/v1/threads/chat/commands',
      {'type': 'reject', 'commandId': 'original-command', 'threadId': 'chat'},
    );
    expect(response.statusCode, 400);
    expect(receipt['status'], 'rejected');
    expect(receipt['commandId'], 'original-command');
    expect(receipt['threadId'], 'chat');
  });

  test(
    'an app can fork its own thread but not a host or another app thread',
    () async {
      final a = await register('com.test.appA');
      final b = await register('com.test.appB');
      final original = {
        'sourceThreadId': 'owned',
        'threadId': 'branch',
        'throughTurnId': 'turn-1',
        'title': 'branch',
      };
      await call(a, 'POST', '/v1/threads', original);
      upstream.knownSources.add(upstream.body!['sourceThreadId'] as String);
      upstream.enforceForkOwnership = true;
      final (own, _) = await call(a, 'POST', '/v1/threads', original);
      expect(own.statusCode, 201);
      final (other, _) = await call(b, 'POST', '/v1/threads', original);
      expect(other.statusCode, 404);
      final (host, _) = await call(a, 'POST', '/v1/threads', {
        ...original,
        'sourceThreadId': 'host-thread',
      });
      expect(host.statusCode, 404);
    },
  );

  test('third-party workspace requests use app identity and preserve host controls', () async {
    final token = await register('com.test.appA');
    for (final (method, path, body)
        in <(String, String, Map<String, Object?>?)>[
          ('GET', '/v1/workspaces', null),
          (
            'POST',
            '/v1/workspaces',
            {
              'folderPaths': ['/project'],
            },
          ),
          ('PATCH', '/v1/workspaces/own', {'name': 'renamed'}),
          ('POST', '/v1/workspaces/own/relink', {'rootPath': '/other'}),
          ('POST', '/v1/workspaces/own/validate', <String, Object?>{}),
        ]) {
      final (response, _) = await call(token, method, path, body);
      expect(response.statusCode, 200, reason: '$method $path');
      expect(upstream.actor, 'com.test.appA');
      expect(upstream.lastMethod, method);
      expect(upstream.lastPath, path);
      expect(upstream.body, body);
    }
    for (final (method, path, body)
        in <(String, String, Map<String, Object?>?)>[
          ('DELETE', '/v1/workspaces/own', null),
          ('POST', '/v1/workspaces/own/unknown', null),
          ('GET', '/admin/api/harness/skills', null),
          ('PUT', '/v1/runtime/harness-engine', {'engine': 'codex'}),
          ('GET', '/v1/ops/snapshot', null),
        ]) {
      final previousCalls = upstream.calls;
      final (response, value) = await call(token, method, path, body);
      expect(response.statusCode, 403, reason: '$method $path');
      expect((value['error'] as Map)['code'], 'harness_host_access_forbidden');
      expect(upstream.calls, previousCalls);
    }
    upstream.supportsIsolation = false;
    final (denied, value) = await call(token, 'POST', '/v1/workspaces', {
      'folderPaths': ['/project'],
    });
    expect(denied.statusCode, 503);
    expect((value['error'] as Map)['code'], 'harness_isolation_unavailable');
    expect(upstream.lastPath, '/v1/access-context');
  });

  test('a scoped runtime can resume an app-owned workspace; old runtimes fail closed', () async {
    final token = await register('com.test.appA');
    upstream.workspaceBound = true;
    final (response, value) = await call(
      token,
      'POST',
      '/v1/threads/chat/commands',
      {'type': 'resume_run', 'commandId': 'resume', 'targetRunId': 'run-7'},
    );
    expect(response.statusCode, 202);
    expect(value['status'], 'accepted');
    upstream.supportsIsolation = false;
    final (denied, body) = await call(token, 'GET', '/v1/threads');
    expect(denied.statusCode, 503);
    expect((body['error'] as Map)['code'], 'harness_isolation_unavailable');
    final (deniedWrite, _) = await call(
      token,
      'POST',
      '/v1/threads/chat/commands',
      {'type': 'submit_turn', 'commandId': 'blocked', 'workspaceId': 'other'},
    );
    expect(deniedWrite.statusCode, 503);
  });

  test(
    'gateway uses token identity instead of a caller-supplied app header',
    () async {
      final token = await register('com.test.appA');
      final response = await gateway(
        Request(
          'GET',
          Uri.parse('http://localhost/harnesskit/v1/workspaces'),
          headers: {
            'authorization': 'Bearer $token',
            'x-agentos-app-bundle-id': 'com.litevar.agentosHarness',
          },
        ),
      );
      expect(response.statusCode, 200);
      await response.readAsString();
      expect(upstream.actor, 'com.test.appA');
    },
  );
}

final class _Catalog extends DefaultServiceLocator {
  @override
  Future<List<LlmModelInfo>> getLlmModelList() async => [
    LlmModelInfo(
      id: 'reader',
      name: 'fixture',
      alias: 'fixture',
      task: 'chat',
      type: 'chat',
      description: '',
      parameters: '',
      paramsB: 0,
      quantization: '',
      sizeGB: 0,
      minRAMGB: 0,
      downloadUrl: '',
      tags: [],
      repoId: '',
      provider: 'openai_compatible',
      apiKey: 'fixture-credential',
      vision: true,
      contextWindowSize: 256000,
      maxOutputTokens: 16000,
    ),
  ];
}

final class _FakeHarness extends HarnessKitClient {
  _FakeHarness()
    : super(
        baseUri: Uri.parse('http://127.0.0.1:1'),
        internalBearerToken: 'dummy',
      );
  Map<String, dynamic>? body;
  int calls = 0;
  final Set<String> knownSources = {'host-thread'};
  bool enforceForkOwnership = false;
  bool workspaceBound = false;
  bool supportsIsolation = true;
  String? actor;
  String? lastMethod;
  String? lastPath;
  @override
  Future<HarnessKitClientResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
    String? actorBundleId,
  }) async {
    calls++;
    actor = actorBundleId;
    lastMethod = method;
    lastPath = path;
    if (path == '/v1/access-context') {
      return HarnessKitClientResponse(
        statusCode: 200,
        headers: {'content-type': 'application/json'},
        bodyBytes: utf8.encode(
          jsonEncode({
            'mode': 'local',
            if (supportsIsolation) 'appIsolation': 'v1',
          }),
        ),
      );
    }
    this.body = body == null || body.isEmpty
        ? null
        : jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    Map<String, Object?> response;
    var status = 200;
    if (path == '/v1/threads' && method == 'POST') {
      final source = this.body!['sourceThreadId'] as String;
      status = enforceForkOwnership && !knownSources.contains(source)
          ? 404
          : 201;
      response = status == 201
          ? {'threadId': this.body!['threadId'], 'messages': []}
          : {
              'error': {'code': 'not_found'},
            };
    } else if (path.endsWith('/commands')) {
      status = this.body!['type'] == 'reject' ? 400 : 202;
      response = {
        'threadId': this.body!['threadId'],
        'commandId': this.body!['commandId'],
        'runId': 'run-7',
        'status': status == 400 ? 'rejected' : 'accepted',
      };
    } else {
      final threadId = Uri.decodeComponent(path.split('/').last);
      response = {
        'threadId': threadId,
        'activeRunId': 'run-7',
        if (workspaceBound)
          'workspaceContext': {'workspaceId': 'host-workspace'},
        'runSummaries': [
          {'threadId': threadId, 'runId': 'run-7'},
        ],
        'messages': [
          {
            'role': 'assistant',
            'content': 'unchanged',
            'metadata': {
              'harnessRunId': 'run-7',
              'harnessOutcome': {'status': 'failed', 'runId': 'run-7'},
              'custom': {'runId': 'user-content'},
            },
          },
        ],
      };
    }
    return HarnessKitClientResponse(
      statusCode: status,
      headers: {'content-type': 'application/json'},
      bodyBytes: utf8.encode(jsonEncode(response)),
    );
  }
}
