import 'package:agentos_api/agentos_api.dart';
import 'package:test/test.dart';

ProtocolRoute _resolve(
  ModelProtocol protocol,
  String baseUrl, {
  String path = '',
  bool stream = false,
}) {
  final requestPath = path.isNotEmpty
      ? path
      : (protocol == ModelProtocol.messages ? '/v1/messages' : '/v1/responses');
  return resolveProtocolRoute(
    protocol: protocol,
    baseUri: Uri.parse(baseUrl),
    requestPath: requestPath,
    stream: stream,
  );
}

void main() {
  group('chat completions', () {
    test('always uses the generic route with bearer auth', () {
      final route = _resolve(
        ModelProtocol.chatCompletions,
        'https://api.deepseek.com',
        path: '/v1/chat/completions',
      );
      expect(route.usesGenericUri, isTrue);
      expect(route.auth, UpstreamAuth.bearer);
      expect(route.headers, isEmpty);
    });
  });

  group('Anthropic Messages on official hosts', () {
    final cases = <String, (String baseUrl, String expectedUrl, UpstreamAuth)>{
      'anthropic': (
        'https://api.anthropic.com/v1',
        'https://api.anthropic.com/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'deepseek': (
        'https://api.deepseek.com',
        'https://api.deepseek.com/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'deepseek with /v1 base': (
        'https://api.deepseek.com/v1',
        'https://api.deepseek.com/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'qwen': (
        'https://dashscope.aliyuncs.com/compatible-mode/v1',
        'https://dashscope.aliyuncs.com/apps/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'qwen intl': (
        'https://dashscope-intl.aliyuncs.com/compatible-mode/v1',
        'https://dashscope-intl.aliyuncs.com/apps/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'glm': (
        'https://open.bigmodel.cn/api/paas/v4',
        'https://open.bigmodel.cn/api/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'glm z.ai': (
        'https://api.z.ai/api/paas/v4',
        'https://api.z.ai/api/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'kimi cn keeps its region': (
        'https://api.moonshot.cn/v1',
        'https://api.moonshot.cn/anthropic/v1/messages',
        UpstreamAuth.bearer,
      ),
      'kimi global keeps its region': (
        'https://api.moonshot.ai/v1',
        'https://api.moonshot.ai/anthropic/v1/messages',
        UpstreamAuth.bearer,
      ),
      'minimax': (
        'https://api.minimax.io/v1',
        'https://api.minimax.io/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'minimax cn': (
        'https://api.minimaxi.com/v1',
        'https://api.minimaxi.com/anthropic/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'doubao': (
        'https://ark.cn-beijing.volces.com/api/v3',
        'https://ark.cn-beijing.volces.com/api/compatible/v1/messages',
        UpstreamAuth.xApiKey,
      ),
      'hunyuan': (
        'https://tokenhub.tencentcloudmaas.com/v1',
        'https://tokenhub.tencentcloudmaas.com/v1/messages',
        UpstreamAuth.xApiKey,
      ),
    };

    cases.forEach((name, spec) {
      test(name, () {
        final route = _resolve(ModelProtocol.messages, spec.$1);
        expect(route.isUnsupported, isFalse);
        expect(route.uri.toString(), spec.$2);
        expect(route.auth, spec.$3);
      });
    });

    test('appends sub-resources and drops the query string', () {
      final route = _resolve(
        ModelProtocol.messages,
        'https://api.anthropic.com',
        path: '/v1/messages/count_tokens?beta=true',
      );
      expect(
        route.uri.toString(),
        'https://api.anthropic.com/v1/messages/count_tokens',
      );
    });

    test('matches hosts case-insensitively and preserves ports', () {
      final route = _resolve(
        ModelProtocol.messages,
        'http://API.Anthropic.com:8443/v1',
      );
      expect(route.uri.toString(), 'http://api.anthropic.com:8443/v1/messages');
    });
  });

  group('OpenAI Responses on official hosts', () {
    final cases = <String, (String baseUrl, String expectedUrl)>{
      'openai': (
        'https://api.openai.com/v1',
        'https://api.openai.com/v1/responses',
      ),
      'deepseek': (
        'https://api.deepseek.com',
        'https://api.deepseek.com/responses',
      ),
      'qwen': (
        'https://dashscope.aliyuncs.com/compatible-mode/v1',
        'https://dashscope.aliyuncs.com/compatible-mode/v1/responses',
      ),
      'kimi': (
        'https://api.moonshot.cn/v1',
        'https://api.moonshot.cn/v1/responses',
      ),
      'doubao': (
        'https://ark.cn-beijing.volces.com/api/v3',
        'https://ark.cn-beijing.volces.com/api/v3/responses',
      ),
      'hunyuan': (
        'https://tokenhub.tencentcloudmaas.com/v1',
        'https://tokenhub.tencentcloudmaas.com/v1/responses',
      ),
    };

    cases.forEach((name, spec) {
      test(name, () {
        final route = _resolve(ModelProtocol.responses, spec.$1);
        expect(route.isUnsupported, isFalse);
        expect(route.uri.toString(), spec.$2);
        expect(route.auth, UpstreamAuth.bearer);
      });
    });

    test('appends sub-resources', () {
      final route = _resolve(
        ModelProtocol.responses,
        'https://api.openai.com/v1',
        path: '/v1/responses/resp_1/cancel',
      );
      expect(
        route.uri.toString(),
        'https://api.openai.com/v1/responses/resp_1/cancel',
      );
    });

    test('Qwen streaming requests enable DashScope SSE', () {
      const base = 'https://dashscope.aliyuncs.com/compatible-mode/v1';
      expect(
        _resolve(ModelProtocol.responses, base, stream: true).headers,
        <String, String>{'x-dashscope-sse': 'enable'},
      );
      expect(_resolve(ModelProtocol.responses, base).headers, isEmpty);
      expect(
        _resolve(
          ModelProtocol.responses,
          'https://api.openai.com/v1',
          stream: true,
        ).headers,
        isEmpty,
      );
    });
  });

  group('unsupported combinations on official hosts', () {
    test('OpenAI has no Messages endpoint', () {
      final route = _resolve(ModelProtocol.messages, 'https://api.openai.com');
      expect(route.isUnsupported, isTrue);
      expect(route.uri, isNull);
      expect(route.unsupportedMessage, contains('OpenAI'));
      expect(route.unsupportedMessage, contains('Anthropic Messages'));
    });

    test('Anthropic has no Responses endpoint', () {
      final route = _resolve(
        ModelProtocol.responses,
        'https://api.anthropic.com',
      );
      expect(route.isUnsupported, isTrue);
      expect(route.unsupportedMessage, contains('Anthropic'));
      expect(route.unsupportedMessage, contains('Responses'));
    });

    test('GLM, MiniMax have no Responses endpoint', () {
      expect(
        _resolve(
          ModelProtocol.responses,
          'https://open.bigmodel.cn',
        ).isUnsupported,
        isTrue,
      );
      expect(
        _resolve(
          ModelProtocol.responses,
          'https://api.minimax.io/v1',
        ).isUnsupported,
        isTrue,
      );
    });
  });

  group('unknown hosts', () {
    test('Messages falls back to the generic path with both credentials', () {
      final route = _resolve(
        ModelProtocol.messages,
        'https://gateway.example.com/v1',
      );
      expect(route.usesGenericUri, isTrue);
      expect(route.auth, UpstreamAuth.both);
      expect(route.headers, isEmpty);
    });

    test('Responses falls back to the generic path with bearer auth', () {
      final route = _resolve(
        ModelProtocol.responses,
        'http://127.0.0.1:8080',
        stream: true,
      );
      expect(route.usesGenericUri, isTrue);
      expect(route.auth, UpstreamAuth.bearer);
      expect(route.headers, isEmpty);
    });
  });
}
