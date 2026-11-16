import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../config.dart';
import '../../locator.dart';
import '../../middleware.dart';
import '../../services/appkit/appkit_service.dart';
import '../../services/toolkit/app_open_tool_provider.dart';
import '../../services/toolkit/opentool_client.dart';
import 'app_open_tool_http_adapter.dart';

/// ToolKit Controller
///
/// Proxies requests to OpenTool service
class ToolKitController {
  ToolKitController({
    OpenToolClient? client,
    AppKitService? appKitService,
    AgentOSServiceLocator? serviceLocator,
    int gatewayPort = ApiConfig.defaultPort,
  }) : _client = client ?? OpenToolClient(),
       _appKitService = appKitService ?? AppKitService(),
       _serviceLocator = serviceLocator,
       _gatewayPort = gatewayPort;

  final OpenToolClient _client;
  final AppKitService _appKitService;
  final AgentOSServiceLocator? _serviceLocator;
  final int _gatewayPort;

  AppOpenToolProvider? get _appToolProvider =>
      _serviceLocator?.appOpenToolProvider;

  Router get router {
    final router = Router();
    final guard = requireBearer();

    router.get('/list', guard(_forwardList));
    router.get('/<toolId>/load', guard(_forwardToolLoad));
    router.post('/<toolId>/call', guard(_forwardToolCall));
    router.post('/<toolId>/streamCall', guard(_forwardToolStreamCall));

    return router;
  }

  Future<Response> _forwardList(Request request) async {
    if (!_isAuthorized(request)) {
      requestLogger.warning('ToolKit: invalid bearer token.');
      return unauthorizedResponse();
    }
    final provider = _appToolProvider;
    if (provider == null ||
        !AppOpenToolHttpAdapter.allowsRequest(
          provider,
          request,
          internalCaller: _isInternalToolCaller(request),
        )) {
      return _proxy(request, path: '/list');
    }

    // Query independent sources concurrently. A daemon which accepts the
    // connection but never replies must not hide healthy App capabilities.
    final daemonFuture = _proxy(
      request,
      path: '/list',
      timeout: const Duration(seconds: 2),
    );
    final appFuture = () async {
      try {
        final tools = await provider
            .listTools(all: request.url.queryParameters['all'] == '1')
            .timeout(const Duration(seconds: 2));
        return (tools, true);
      } on Object {
        return (<Map<String, Object?>>[], false);
      }
    }();
    final daemon = await daemonFuture;

    final daemonBody = await daemon.read().expand((chunk) => chunk).toList();
    List<Object?> daemonTools = const [];
    try {
      final decoded = jsonDecode(utf8.decode(daemonBody));
      if (decoded is List) daemonTools = decoded;
    } on Object {
      // Keep App-owned tools discoverable while the OpenTool daemon is down.
    }
    final (appTools, appSourceAvailable) = await appFuture;
    if (daemon.statusCode < 200 || daemon.statusCode >= 300) {
      // A successful empty App source is authoritative too. Consumers must
      // discard disconnected Apps even if the independent daemon is down.
      if (daemonTools.isEmpty && appTools.isEmpty && !appSourceAvailable) {
        return daemon.change(body: daemonBody);
      }
    }
    return Response.ok(
      jsonEncode([...daemonTools, ...appTools]),
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );
  }

  Future<Response> _forwardToolLoad(Request request) async {
    final toolId = request.params['toolId'];
    if (toolId == null || toolId.isEmpty) {
      return Response.notFound('Tool not found');
    }
    if (!_isAuthorized(request)) {
      requestLogger.warning('ToolKit: invalid bearer token.');
      return unauthorizedResponse();
    }
    final appResponse = await _forwardAppRequest(request, toolId, 'load');
    return appResponse ?? _proxy(request, path: '/$toolId/load');
  }

  Future<Response> _forwardToolCall(Request request) async {
    final toolId = request.params['toolId'];
    if (toolId == null || toolId.isEmpty) {
      return Response.notFound('Tool not found');
    }
    if (!_isAuthorized(request)) {
      requestLogger.warning('ToolKit: invalid bearer token.');
      return unauthorizedResponse();
    }
    final appResponse = await _forwardAppRequest(request, toolId, 'call');
    return appResponse ?? _proxy(request, path: '/$toolId/call');
  }

  Future<Response> _forwardToolStreamCall(Request request) async {
    final toolId = request.params['toolId'];
    if (toolId == null || toolId.isEmpty) {
      return Response.notFound('Tool not found');
    }
    if (!_isAuthorized(request)) {
      requestLogger.warning('ToolKit: invalid bearer token.');
      return unauthorizedResponse();
    }
    final appResponse = await _forwardAppRequest(request, toolId, 'streamCall');
    return appResponse ??
        _proxy(request, path: '/$toolId/streamCall', stream: true);
  }

  Future<Response?> _forwardAppRequest(
    Request request,
    String toolId,
    String operation,
  ) async {
    final provider = _appToolProvider;
    if (provider == null) return null;
    return AppOpenToolHttpAdapter(
      provider: provider,
      gatewayPort: _gatewayPort,
    ).handleToolRequest(
      request: request,
      toolId: toolId,
      operation: operation,
      internalCaller: _isInternalToolCaller(request),
    );
  }

  bool _isInternalToolCaller(Request request) {
    final token = bearerTokenFrom(request);
    return token != null && _appKitService.isInternalToolToken(token);
  }

  bool _isAuthorized(Request request) {
    final token = bearerTokenFrom(request);
    return token != null &&
        token.isNotEmpty &&
        _appKitService.isTokenValid(token);
  }

  Future<Response> _proxy(
    Request request, {
    required String path,
    bool stream = false,
    Duration? timeout,
  }) async {
    try {
      final bodyBytes = await _readBodyBytes(request);
      final headers = Map<String, String>.from(request.headers);
      if (_isInternalToolCaller(request)) {
        // The daemon and its tools must never receive the privileged Harness
        // credential. Preserve the existing headers of ordinary callers.
        headers.removeWhere((name, _) => name.toLowerCase() == 'authorization');
      }
      final response = timeout == null
          ? await _client.send(
              method: request.method,
              path: path,
              queryParameters: request.url.queryParameters,
              headers: headers,
              body: bodyBytes,
              streamResponse: stream,
            )
          : await _client.sendBufferedWithTimeout(
              method: request.method,
              path: path,
              queryParameters: request.url.queryParameters,
              headers: headers,
              body: bodyBytes,
              timeout: timeout,
            );
      if (response.bodyStream != null) {
        return Response(
          response.statusCode,
          body: response.bodyStream,
          headers: response.headers,
          context: const {'shelf.io.buffer_output': false},
        );
      }
      return Response(
        response.statusCode,
        body: response.bodyBytes,
        headers: response.headers,
      );
    } on TimeoutException {
      return Response(503, body: 'OpenTool daemon unavailable.');
    } on Exception catch (error) {
      return Response(502, body: 'OpenTool proxy error: $error');
    }
  }

  Future<List<int>?> _readBodyBytes(Request request) async {
    if (request.method == 'GET' || request.method == 'HEAD') {
      return null;
    }
    final bytes = await request.read().fold<List<int>>(<int>[], (buffer, data) {
      buffer.addAll(data);
      return buffer;
    });
    return bytes.isEmpty ? null : bytes;
  }
}
