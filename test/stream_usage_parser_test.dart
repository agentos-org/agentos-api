import 'dart:convert';

import 'package:agentos_api/src/services/modelkit/model_protocol.dart';
import 'package:agentos_api/src/services/modelkit/stream_usage_parser.dart';
import 'package:test/test.dart';

List<int> _sse(List<Map<String, dynamic>> events, {String eol = '\n'}) {
  final buffer = StringBuffer();
  for (final event in events) {
    buffer.write('data: ${jsonEncode(event)}$eol$eol');
  }
  return utf8.encode(buffer.toString());
}

void main() {
  group('chat completions', () {
    test('counts content deltas and reads the usage total', () {
      final buffer = StringBuffer();
      final first = parseStreamUsage(
        ModelProtocol.chatCompletions,
        _sse([
          {
            'choices': [
              {
                'delta': {'content': 'Hel'},
              },
            ],
          },
          {
            'choices': [
              {
                'delta': {'content': 'lo'},
              },
            ],
          },
          {
            'choices': [
              {
                'delta': {'content': ''},
              },
            ],
          },
        ]),
        buffer,
      );
      expect(first.incrementalTokens, 2);
      expect(first.hasContent, isTrue);
      expect(first.absoluteCompletionTokens, isNull);

      final second = parseStreamUsage(
        ModelProtocol.chatCompletions,
        _sse([
          {
            'usage': {'completion_tokens': 12, 'prompt_tokens': 3},
          },
        ]),
        buffer,
      );
      expect(second.incrementalTokens, 0);
      expect(second.absoluteCompletionTokens, 12);
      expect(second.hasContent, isTrue);
    });

    test('ignores [DONE] and keeps partial events across chunks', () {
      final buffer = StringBuffer();
      final payload = utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': 'a'},
            },
          ],
        })}\n\ndata: [DONE]\n\n',
      );
      final head = payload.sublist(0, 20);
      final tail = payload.sublist(20);

      final first = parseStreamUsage(
        ModelProtocol.chatCompletions,
        head,
        buffer,
      );
      expect(first.incrementalTokens, 0);
      final second = parseStreamUsage(
        ModelProtocol.chatCompletions,
        tail,
        buffer,
      );
      expect(second.incrementalTokens, 1);
    });
  });

  group('Anthropic Messages', () {
    test('counts text, thinking and tool input deltas', () {
      final result = parseStreamUsage(
        ModelProtocol.messages,
        _sse([
          {
            'type': 'message_start',
            'message': {
              'usage': {'input_tokens': 25, 'output_tokens': 1},
            },
          },
          {
            'type': 'content_block_start',
            'index': 0,
            'content_block': {'type': 'text', 'text': ''},
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': 'Hi'},
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'thinking_delta', 'thinking': 'hmm'},
          },
          {
            'type': 'content_block_delta',
            'index': 1,
            'delta': {'type': 'input_json_delta', 'partial_json': '{"a":'},
          },
          {
            'type': 'content_block_delta',
            'index': 1,
            'delta': {'type': 'signature_delta', 'signature': 'abc'},
          },
          {
            'type': 'content_block_delta',
            'index': 0,
            'delta': {'type': 'text_delta', 'text': ''},
          },
        ]),
        StringBuffer(),
      );
      expect(result.incrementalTokens, 3);
      expect(result.hasContent, isTrue);
      // message_start reports a placeholder output count and must not make
      // the first-token detection fire early.
      expect(result.absoluteCompletionTokens, isNull);
    });

    test('message_start alone does not count as content', () {
      final result = parseStreamUsage(
        ModelProtocol.messages,
        _sse([
          {
            'type': 'message_start',
            'message': {
              'usage': {'input_tokens': 25, 'output_tokens': 1},
            },
          },
        ]),
        StringBuffer(),
      );
      expect(result.incrementalTokens, 0);
      expect(result.hasContent, isFalse);
      expect(result.absoluteCompletionTokens, isNull);
    });

    test('message_delta reports the absolute output tokens', () {
      final result = parseStreamUsage(
        ModelProtocol.messages,
        _sse([
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'},
            'usage': {'output_tokens': 42},
          },
          {'type': 'message_stop'},
        ]),
        StringBuffer(),
      );
      expect(result.absoluteCompletionTokens, 42);
      expect(result.hasContent, isTrue);
    });

    test('handles CRLF framed events and named event lines', () {
      final payload = utf8.encode(
        'event: content_block_delta\r\n'
        'data: ${jsonEncode({
          'type': 'content_block_delta',
          'delta': {'type': 'text_delta', 'text': 'Hi'},
        })}\r\n\r\n',
      );
      final result = parseStreamUsage(
        ModelProtocol.messages,
        payload,
        StringBuffer(),
      );
      expect(result.incrementalTokens, 1);
    });
  });

  group('OpenAI Responses', () {
    test('counts output, reasoning and function argument deltas', () {
      final result = parseStreamUsage(
        ModelProtocol.responses,
        _sse([
          {'type': 'response.created', 'response': {}},
          {'type': 'response.output_text.delta', 'delta': 'Hi'},
          {'type': 'response.reasoning_summary_text.delta', 'delta': 'think'},
          {'type': 'response.function_call_arguments.delta', 'delta': '{"a"'},
          {'type': 'response.output_text.delta', 'delta': ''},
          {'type': 'response.audio.delta', 'delta': 'AAAA'},
        ]),
        StringBuffer(),
      );
      expect(result.incrementalTokens, 3);
      expect(result.hasContent, isTrue);
      expect(result.absoluteCompletionTokens, isNull);
    });

    test('terminal events report the absolute output tokens', () {
      for (final type in [
        'response.completed',
        'response.incomplete',
        'response.failed',
      ]) {
        final result = parseStreamUsage(
          ModelProtocol.responses,
          _sse([
            {
              'type': type,
              'response': {
                'usage': {
                  'input_tokens': 5,
                  'output_tokens': 33,
                  'total_tokens': 38,
                },
              },
            },
          ]),
          StringBuffer(),
        );
        expect(result.absoluteCompletionTokens, 33, reason: type);
      }
    });

    test('ignores malformed events', () {
      final result = parseStreamUsage(
        ModelProtocol.responses,
        utf8.encode('data: not-json\n\ndata: [1,2]\n\ndata: {"type":5}\n\n'),
        StringBuffer(),
      );
      expect(result.incrementalTokens, 0);
      expect(result.hasContent, isFalse);
    });
  });
}
