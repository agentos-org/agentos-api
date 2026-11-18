/// Token accounting for proxied SSE streams.
///
/// The gateway forwards streams untouched; this parser only observes them to
/// feed LLM metrics (time to first token, tokens per second, completion token
/// count). It understands the three chat protocols served by ModelKit.
library;

import 'dart:convert';

import 'model_protocol.dart';

/// What a chunk of an SSE stream contributed to the usage counters.
class StreamUsageDelta {
  const StreamUsageDelta({
    required this.incrementalTokens,
    this.absoluteCompletionTokens,
    required this.hasContent,
  });

  /// Number of content events seen in this chunk (one token per event).
  final int incrementalTokens;

  /// Authoritative completion token count reported by the upstream, if this
  /// chunk carried one. It is a running total, not an increment.
  final int? absoluteCompletionTokens;

  /// Whether this chunk carried generated content or a final usage report.
  final bool hasContent;
}

/// Mutable accumulator shared by the per-protocol event handlers.
class _UsageAccumulator {
  int incrementalTokens = 0;
  int? absoluteCompletionTokens;
  bool hasContent = false;

  void recordAbsolute(int completionTokens) {
    final previous = absoluteCompletionTokens ?? 0;
    if (completionTokens > previous) {
      absoluteCompletionTokens = completionTokens;
    }
    hasContent = true;
  }

  void recordContent() {
    incrementalTokens++;
    hasContent = true;
  }
}

/// Parses [data], the next chunk of an SSE stream spoken in [protocol].
///
/// [buffer] carries the trailing partial event between calls and must be the
/// same instance for the lifetime of one stream.
///
/// - Chat Completions: `choices[].delta.content` counts as content,
///   `usage.completion_tokens` is the absolute total.
/// - Anthropic Messages: non-empty `content_block_delta` text / thinking /
///   tool-input deltas count as content, `message_delta.usage.output_tokens`
///   is the absolute total. `message_start` is ignored on purpose: it arrives
///   before the first token and reports a placeholder output count.
/// - OpenAI Responses: output text, reasoning and function-call argument
///   deltas count as content, `response.completed|incomplete|failed` carry
///   `response.usage.output_tokens` as the absolute total.
StreamUsageDelta parseStreamUsage(
  ModelProtocol protocol,
  List<int> data,
  StringBuffer buffer,
) {
  final acc = _UsageAccumulator();

  try {
    final text = utf8.decode(data, allowMalformed: true);
    buffer.write(text);

    var content = buffer.toString();
    if (protocol != ModelProtocol.chatCompletions) {
      // Chat streams are re-framed to LF by the SSE normalizer; the other
      // protocols are passed through untouched, so tolerate CRLF framing.
      content = content.replaceAll('\r\n', '\n');
    }
    final events = content.split('\n\n');
    buffer.clear();
    if (!content.endsWith('\n\n') && events.isNotEmpty) {
      buffer.write(events.removeLast());
    }

    for (final event in events) {
      if (event.trim().isEmpty) continue;
      final lines = event.split('\n');
      for (final line in lines) {
        if (!line.startsWith('data:')) continue;
        final jsonStr = line.substring(5).trim();
        if (jsonStr == '[DONE]') continue;
        try {
          final json = jsonDecode(jsonStr) as Map<String, dynamic>;
          switch (protocol) {
            case ModelProtocol.chatCompletions:
              _parseChatEvent(json, acc);
            case ModelProtocol.messages:
              _parseMessagesEvent(json, acc);
            case ModelProtocol.responses:
              _parseResponsesEvent(json, acc);
          }
        } catch (_) {
          // Ignore events that are not valid JSON objects.
        }
      }
    }
  } catch (_) {
    if (data.isNotEmpty) {
      acc.incrementalTokens = 1;
      acc.hasContent = true;
    }
  }

  return StreamUsageDelta(
    incrementalTokens: acc.incrementalTokens,
    absoluteCompletionTokens: acc.absoluteCompletionTokens,
    hasContent: acc.hasContent,
  );
}

void _parseChatEvent(Map<String, dynamic> json, _UsageAccumulator acc) {
  final usage = json['usage'] as Map<String, dynamic>?;
  if (usage != null) {
    final completionTokens = usage['completion_tokens'];
    if (completionTokens is int && completionTokens > 0) {
      acc.recordAbsolute(completionTokens);
      return;
    }
  }
  final choices = json['choices'] as List<dynamic>?;
  if (choices == null || choices.isEmpty) return;
  for (final choice in choices) {
    if (choice is! Map<String, dynamic>) continue;
    final delta = choice['delta'] as Map<String, dynamic>?;
    if (delta != null && delta.containsKey('content')) {
      final content = delta['content'];
      if (content != null && content.toString().isNotEmpty) {
        acc.recordContent();
      }
    }
  }
}

void _parseMessagesEvent(Map<String, dynamic> json, _UsageAccumulator acc) {
  switch (json['type']) {
    case 'content_block_delta':
      final delta = json['delta'];
      if (delta is! Map) return;
      for (final key in const ['text', 'thinking', 'partial_json']) {
        final value = delta[key];
        if (value is String && value.isNotEmpty) {
          acc.recordContent();
          return;
        }
      }
    case 'message_delta':
      final usage = json['usage'];
      if (usage is! Map) return;
      final outputTokens = usage['output_tokens'];
      if (outputTokens is int && outputTokens > 0) {
        acc.recordAbsolute(outputTokens);
      }
  }
}

const Set<String> _responsesContentDeltaTypes = <String>{
  'response.output_text.delta',
  'response.refusal.delta',
  'response.reasoning_text.delta',
  'response.reasoning_summary_text.delta',
  'response.function_call_arguments.delta',
};

const Set<String> _responsesTerminalTypes = <String>{
  'response.completed',
  'response.incomplete',
  'response.failed',
};

void _parseResponsesEvent(Map<String, dynamic> json, _UsageAccumulator acc) {
  final type = json['type'];
  if (type is! String) return;
  if (_responsesContentDeltaTypes.contains(type)) {
    final delta = json['delta'];
    if (delta is String && delta.isNotEmpty) acc.recordContent();
    return;
  }
  if (_responsesTerminalTypes.contains(type)) {
    final response = json['response'];
    if (response is! Map) return;
    final usage = response['usage'];
    if (usage is! Map) return;
    final outputTokens = usage['output_tokens'];
    if (outputTokens is int && outputTokens > 0) {
      acc.recordAbsolute(outputTokens);
    }
  }
}
