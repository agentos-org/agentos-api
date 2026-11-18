import 'package:agentos_api/agentos_api.dart';
import 'package:test/test.dart';

void main() {
  group('detectModelProtocol', () {
    test('keeps chat completions for the legacy and default paths', () {
      expect(detectModelProtocol('/'), ModelProtocol.chatCompletions);
      expect(detectModelProtocol(''), ModelProtocol.chatCompletions);
      expect(
        detectModelProtocol('/v1/chat/completions'),
        ModelProtocol.chatCompletions,
      );
      expect(
        detectModelProtocol('/chat/completions'),
        ModelProtocol.chatCompletions,
      );
      expect(
        detectModelProtocol('/v1/completions'),
        ModelProtocol.chatCompletions,
      );
      expect(detectModelProtocol('/v1/models'), ModelProtocol.chatCompletions);
    });

    test('detects Anthropic Messages', () {
      expect(detectModelProtocol('/v1/messages'), ModelProtocol.messages);
      expect(detectModelProtocol('/messages'), ModelProtocol.messages);
      expect(
        detectModelProtocol('/v1/messages/count_tokens'),
        ModelProtocol.messages,
      );
      expect(
        detectModelProtocol('/v1/messages?beta=true'),
        ModelProtocol.messages,
      );
      expect(detectModelProtocol('/v2/messages'), ModelProtocol.messages);
    });

    test('detects OpenAI Responses and its sub-resources', () {
      expect(detectModelProtocol('/v1/responses'), ModelProtocol.responses);
      expect(detectModelProtocol('/responses'), ModelProtocol.responses);
      expect(
        detectModelProtocol('/v1/responses/resp_1/cancel'),
        ModelProtocol.responses,
      );
    });

    test('does not treat nested or lookalike segments as protocols', () {
      expect(
        detectModelProtocol('/v1/chat/messages'),
        ModelProtocol.chatCompletions,
      );
      expect(
        detectModelProtocol('/v1/messagesX'),
        ModelProtocol.chatCompletions,
      );
      expect(
        detectModelProtocol('/vx/messages'),
        ModelProtocol.chatCompletions,
      );
    });
  });

  group('modelProtocolSubPath', () {
    test('returns the part after the protocol segment', () {
      expect(modelProtocolSubPath('/v1/messages'), '');
      expect(modelProtocolSubPath('/v1/messages/'), '');
      expect(
        modelProtocolSubPath('/v1/messages/count_tokens'),
        '/count_tokens',
      );
      expect(
        modelProtocolSubPath('/v1/responses/resp_1/cancel'),
        '/resp_1/cancel',
      );
      expect(
        modelProtocolSubPath('/v1/messages/count_tokens?beta=true'),
        '/count_tokens',
      );
      expect(modelProtocolSubPath('/'), '');
    });
  });

  group('ModelProtocol.errorBody', () {
    test('uses the Anthropic shape for Messages', () {
      final body = ModelProtocol.messages.errorBody(
        message: 'boom',
        type: 'server_error',
        code: 'backend_unavailable',
      );
      expect(body, <String, dynamic>{
        'type': 'error',
        'error': <String, dynamic>{'type': 'api_error', 'message': 'boom'},
      });
    });

    test('keeps non-server error types for Messages', () {
      final body = ModelProtocol.messages.errorBody(
        message: 'bad',
        type: 'invalid_request_error',
        code: 'unsupported_protocol',
      );
      expect((body['error'] as Map)['type'], 'invalid_request_error');
    });

    test('uses the OpenAI shape for Responses and Chat Completions', () {
      for (final protocol in [
        ModelProtocol.responses,
        ModelProtocol.chatCompletions,
      ]) {
        final body = protocol.errorBody(
          message: 'boom',
          type: 'server_error',
          code: 'backend_unavailable',
        );
        expect(body, <String, dynamic>{
          'error': <String, dynamic>{
            'message': 'boom',
            'type': 'server_error',
            'code': 'backend_unavailable',
          },
        });
      }
    });
  });
}
