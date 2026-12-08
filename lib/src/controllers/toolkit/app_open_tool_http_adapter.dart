import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';

import '../../middleware.dart';
import '../../services/toolkit/app_open_tool_contract.dart';
import '../../services/toolkit/app_open_tool_provider.dart';

/// Adapts a locally connected App's AgentOS OpenTool binding to ToolKit.
class AppOpenToolHttpAdapter {
  AppOpenToolHttpAdapter({required this.provider, required this.gatewayPort});

  static const _prefix = 'app:';
  static const _maxRequestBytes = 1024 * 1024;
  final AppOpenToolProvider provider;
  final int gatewayPort;

  Future<Response?> handleToolRequest({
    required Request request,
    required String toolId,
    required String operation,
    required bool internalCaller,
  }) async {
    // shelf_router passes path parameters in their encoded form. Existing
    // AgentOS SDKs encode ':' in app:<bundleId> before calling ToolKit.
    try {
      toolId = Uri.decodeComponent(toolId);
    } on FormatException {
      return null;
    }
    if (!toolId.startsWith(_prefix)) return null;
    if (provider.internalOnly && !internalCaller) {
      return _error(404, 'app_tool_not_found', 'App OpenTool not found.');
    }
    if (provider.loopbackOnly && !isDirectLoopbackRequest(request)) {
      return _error(
        403,
        'app_tool_loopback_only',
        'App tools require a local ToolKit connection.',
      );
    }
    final bundleId = toolId.substring(_prefix.length);
    if (!AppOpenToolDeclaration.validBundleId(bundleId) ||
        !const {'load', 'call', 'streamCall'}.contains(operation)) {
      return _error(404, 'app_tool_not_found', 'App OpenTool not found.');
    }
    try {
      final backend = await provider
          .resolve(bundleId)
          .timeout(const Duration(seconds: 5));
      if (operation == 'load') {
        final loaded = await backend
            .load(query: request.url.queryParameters)
            .timeout(const Duration(seconds: 10));
        if (loaded.status < 200 || loaded.status >= 300) {
          return _backendError(loaded);
        }
        if (loaded.body is! Map) throw const _InvalidBackendResponse();
        final schema = Map<String, dynamic>.from(loaded.body as Map);
        // Do not expose the App's private backend address or supplied headers.
        final server = schema['server'];
        schema['server'] = <String, Object?>{
          if (server is Map && server['description'] is String)
            'description': server['description'],
          'url':
              '${provider.loopbackOnly ? 'http://127.0.0.1:$gatewayPort' : request.requestedUri.origin}/toolkit/${Uri.encodeComponent(toolId)}',
        };
        return _json(200, schema);
      }
      final raw = await _readBody(request);
      final call = _parseCall(raw);
      final invocation = AppOpenToolCall(
        id: call.id,
        method: call.method,
        params: call.arguments,
        query: request.url.queryParameters,
      );
      if (operation == 'call') {
        final AppOpenToolBackendResponse response;
        try {
          response = await backend
              .call(invocation)
              .timeout(const Duration(seconds: 95));
        } on AppOpenToolPermissionDenied {
          return _json(200, {'id': call.id, 'result': _deniedResult()});
        }
        if (response.status < 200 || response.status >= 300) {
          return _backendError(response);
        }
        final result = _rpcResult(response.body, call.id);
        return _json(200, {'id': call.id, 'result': result});
      }
      final AppOpenToolBackendStream stream;
      try {
        stream = await backend
            .streamCall(invocation)
            .timeout(const Duration(seconds: 95));
      } on AppOpenToolPermissionDenied {
        return _deniedStream();
      }
      if (stream.response.status < 200 || stream.response.status >= 300) {
        return _backendError(stream.response);
      }
      return Response.ok(
        _mapStream(stream.events, call.id),
        headers: const {
          'content-type': 'text/event-stream; charset=utf-8',
          'cache-control': 'no-store',
        },
        context: const {'shelf.io.buffer_output': false},
      );
    } on _RequestTooLarge {
      return _error(
        413,
        'app_tool_request_too_large',
        'App OpenTool requests are limited to 1 MiB.',
      );
    } on FormatException catch (error) {
      return _error(400, 'invalid_app_tool_request', error.message);
    } on TimeoutException {
      return _error(504, 'app_tool_timeout', 'App OpenTool request timed out.');
    } on _InvalidBackendResponse {
      return _error(
        502,
        'invalid_app_tool_response',
        'App OpenTool backend returned an invalid response.',
      );
    } on AppOpenToolNotFound {
      return _error(404, 'app_tool_not_found', 'App OpenTool not found.');
    } on AppOpenToolBackendException {
      return _error(
        503,
        'app_backend_unavailable',
        'App OpenTool backend is unavailable.',
      );
    } on Object {
      return _error(
        502,
        'invalid_app_tool_response',
        'App OpenTool backend returned an invalid response.',
      );
    }
  }

  /// Uses socket metadata, not a client-controlled Host or forwarding header.
  static bool allowsRequest(
    AppOpenToolProvider provider,
    Request request, {
    required bool internalCaller,
  }) =>
      (!provider.internalOnly || internalCaller) &&
      (!provider.loopbackOnly || isDirectLoopbackRequest(request));

  Future<List<int>> _readBody(Request request) async {
    final result = <int>[];
    await for (final chunk in request.read().timeout(
      const Duration(seconds: 10),
    )) {
      if (result.length + chunk.length > _maxRequestBytes) {
        throw const _RequestTooLarge();
      }
      result.addAll(chunk);
    }
    return result;
  }

  _FunctionCall _parseCall(List<int> bytes) {
    final Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes));
    } on Object {
      throw const FormatException('OpenTool call must be valid JSON.');
    }
    if (value is! Map<String, dynamic>) {
      throw const FormatException('OpenTool call must be a JSON object.');
    }
    final id = value['id'];
    final method = value['name'] ?? value['method'];
    final arguments =
        value['arguments'] ?? value['params'] ?? const <String, Object?>{};
    if (id is! String ||
        id.isEmpty ||
        id.length > 128 ||
        method is! String ||
        !AppOpenToolDeclaration.validMethod(method) ||
        arguments is! Map<String, dynamic>) {
      throw const FormatException(
        'OpenTool call id, name, or arguments are invalid.',
      );
    }
    return _FunctionCall(id: id, method: method, arguments: arguments);
  }

  Map<String, Object?> _rpcResult(Object? body, String expectedId) {
    if (body is! Map ||
        body['jsonrpc'] != '2.0.0' ||
        body['id'] != expectedId) {
      throw const _InvalidBackendResponse();
    }
    final error = body['error'];
    if (error is Map) {
      if (error['code'] is! num || error['message'] is! String) {
        throw const _InvalidBackendResponse();
      }
      return {
        'ok': false,
        'is_error': true,
        'error': {
          'code': error['code'],
          'message': error['message'],
          if (error['data'] != null) 'data': error['data'],
        },
      };
    }
    if (!body.containsKey('result')) throw const _InvalidBackendResponse();
    final result = body['result'];
    if (result is Map) {
      return {
        for (final entry in result.entries)
          if (entry.key is String) entry.key as String: entry.value,
      };
    }
    return {'value': result};
  }

  Stream<List<int>> _mapStream(
    Stream<Map<String, dynamic>> source,
    String expectedId,
  ) async* {
    var done = false;
    try {
      await for (final frame in source.timeout(const Duration(seconds: 90))) {
        if (done) {
          throw const FormatException('OpenTool event received after DONE.');
        }
        final event = (frame['event'] as String).toUpperCase();
        if (!const {'START', 'DATA', 'ERROR', 'DONE'}.contains(event)) {
          throw const FormatException('Invalid OpenTool stream event.');
        }
        final data = frame['data'];
        final Object? output = event == 'DATA' || event == 'ERROR'
            ? _rpcResult(data, expectedId)
            : data;
        yield utf8.encode('event: $event\ndata: ${jsonEncode(output)}\n\n');
        if (event == 'DONE') done = true;
      }
      if (!done) {
        throw const AppOpenToolBackendException(
          'App OpenTool stream ended before DONE.',
        );
      }
    } on Object {
      yield utf8.encode(
        'event: ERROR\ndata: ${jsonEncode({
          'ok': false,
          'is_error': true,
          'error': {'code': -32000, 'message': 'App OpenTool stream ended unexpectedly.'},
        })}\n\n',
      );
    }
  }

  Response _backendError(AppOpenToolBackendResponse response) => _error(
    response.status,
    'app_backend_error',
    'App OpenTool backend returned an error.',
  );

  Map<String, Object?> _deniedResult() => {
    'ok': false,
    'is_error': true,
    'error': {
      'code': -32003,
      'message': 'OpenTool method is not enabled in OpenTool App Tools.',
    },
  };

  Response _deniedStream() => Response.ok(
    'event: ERROR\ndata: ${jsonEncode(_deniedResult())}\n\n',
    headers: const {
      'content-type': 'text/event-stream; charset=utf-8',
      'cache-control': 'no-store',
    },
  );

  Response _error(int status, String code, String message) =>
      _json(status, {'code': code, 'error': message});
  Response _json(int status, Object? value) => Response(
    status,
    body: jsonEncode(value),
    headers: const {'content-type': 'application/json; charset=utf-8'},
  );
}

class _FunctionCall {
  const _FunctionCall({
    required this.id,
    required this.method,
    required this.arguments,
  });
  final String id;
  final String method;
  final Map<String, dynamic> arguments;
}

class _RequestTooLarge implements Exception {
  const _RequestTooLarge();
}

class _InvalidBackendResponse implements Exception {
  const _InvalidBackendResponse();
}
