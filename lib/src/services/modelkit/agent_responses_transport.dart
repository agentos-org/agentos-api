import 'dart:convert';
import 'dart:io';

// LiteAgent's released client picks its Responses encoder by model name. A
// custom model is addressed by an opaque id, so select that same encoder here.
// ignore: implementation_imports
import 'package:liteagent_core/src/core/llm/client/openai/openai_responses_converter.dart';
// ignore: implementation_imports
import 'package:lite_oneapi/src/sdk/streaming/sse_event_mapper.dart';
import 'package:shelf/shelf.dart';

import 'custom_model_endpoint.dart';
import 'model_client.dart';
import 'model_resolver.dart';

/// Local transport for the bundled Agent's Chat-shaped tool/message events.
/// The public ModelKit endpoints always validate the declared native protocol.
Future<Response> sendAgentResponses(Request request, ModelClient client) async {
  final peer =
      request.context['shelf.io.connection_info'] as HttpConnectionInfo?;
  if (peer?.remoteAddress.isLoopback != true) return Response.forbidden('');
  try {
    final body = jsonDecode(await request.readAsString());
    if (body is! Map<String, dynamic> ||
        body['model'] is! String ||
        body['messages'] is! List) {
      throw const FormatException('Expected an agent model id and messages.');
    }
    final id = body['model'] as String;
    final model = resolveModelId(
      await client.serviceLocator.getLlmModelList(),
      id,
    ).model;
    if (model == null ||
        !model.hasDeclaredEndpoint ||
        !model.declaredEndpoints.contains(CustomModelEndpoint.responses)) {
      throw const FormatException(
        'This agent model requires a registered Responses endpoint.',
      );
    }
    final stream = body['stream'] == true;
    final maxTokens =
        (body['max_completion_tokens'] ?? body['max_tokens']) as int?;
    final native = OpenAIResponsesConverter.buildRequest(
      model: model.name,
      messages: (body['messages'] as List).cast<Map<String, dynamic>>(),
      tools: (body['tools'] as List?)?.cast<Map<String, dynamic>>(),
      responseFormat: body['response_format'],
      enableThinking: body['enable_thinking'] as bool?,
      maxTokens: maxTokens,
      stream: stream,
    )..['model'] = id;
    if (!OpenAIResponsesConverter.requiresResponsesApi(model.name)) {
      if (maxTokens == null) {
        native.remove('max_output_tokens');
      } else {
        native['max_output_tokens'] = maxTokens;
      }
    }
    if (body.containsKey('tool_choice')) {
      final choice = body['tool_choice'];
      native['tool_choice'] = choice is Map && choice['function'] is Map
          ? {'type': 'function', 'name': choice['function']['name']}
          : choice;
    }
    final result = await client.send(
      task: ModelTask.chat,
      method: 'POST',
      path: CustomModelEndpoint.responses.path,
      body: utf8.encode(jsonEncode(native)),
      streamResponse: stream,
    );
    if (result.statusCode >= 300) {
      return Response(
        result.statusCode,
        headers: result.headers,
        body: result.bodyStream ?? result.bodyBytes,
      );
    }
    if (stream && result.bodyStream != null) {
      return Response.ok(
        _agentStream(result.bodyStream!),
        headers: const {'content-type': 'text/event-stream'},
        context: const {'shelf.io.buffer_output': false},
      );
    }
    final decoded =
        jsonDecode(utf8.decode(result.bodyBytes!)) as Map<String, dynamic>;
    return Response.ok(
      jsonEncode(OpenAIResponsesConverter.toChatCompletion(decoded)),
      headers: const {'content-type': 'application/json'},
    );
  } on FormatException catch (e) {
    return Response.badRequest(
      body: jsonEncode({
        'error': {'message': e.message},
      }),
      headers: const {'content-type': 'application/json'},
    );
  } on TypeError {
    return Response.badRequest(body: 'Invalid agent message or tool.');
  }
}

Stream<List<int>> _agentStream(Stream<List<int>> input) async* {
  final converter = OpenAIResponsesStreamConverter();
  await for (final event in LiteOneApiSseEventMapper.fromByteStream(input)) {
    for (final chunk in converter.convert(event.eventName ?? '', event.data)) {
      yield utf8.encode('data: ${jsonEncode(chunk)}\n\n');
    }
  }
  for (final chunk in converter.finish()) {
    yield utf8.encode('data: ${jsonEncode(chunk)}\n\n');
  }
  yield utf8.encode('data: [DONE]\n\n');
}
