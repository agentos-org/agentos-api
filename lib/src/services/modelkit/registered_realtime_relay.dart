// Lite OneAPI 0.6 keeps its embeddable Realtime types under src.
// ignore_for_file: implementation_imports

import 'dart:convert';

import 'package:lite_oneapi/src/model.dart' show ModelMapping, RealtimeModel;
import 'package:lite_oneapi/src/realtime/route.dart';
import 'package:lite_oneapi/src/realtime/session.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../../locator.dart';
import 'custom_model_endpoint.dart';
import 'model_resolver.dart';

/// Uses Lite OneAPI's protocol adapters for sessions resolved by ModelKit.
class RegisteredRealtimeRelay {
  RegisteredRealtimeRelay(this._locator);

  static const _endpoint = CustomModelEndpoint.realtime;
  final AgentOSServiceLocator _locator;
  final _connections = <WebSocketChannel>{};
  bool _closed = false;

  static bool acceptsModel(LlmModelInfo model) =>
      model.isRealtime &&
      model.hasDeclaredEndpoint &&
      model.modelEndpoints.contains(_endpoint.path) &&
      _endpoint.supportsVendor(model.provider) &&
      CustomModelEndpoint.validBaseUrl(
        model.baseUrl ?? '',
        allowWebSocket: true,
      );

  Future<Response> handle(Request request) async {
    if (request.method != 'GET' ||
        request.headers['upgrade']?.toLowerCase() != 'websocket' ||
        !request.canHijack) {
      return _error(
        426,
        'upgrade_required',
        'A WebSocket upgrade is required.',
      );
    }
    final id = request.url.queryParameters['model']?.trim();
    if (id == null || id.isEmpty) {
      return _error(400, 'missing_model', 'A ModelKit model ID is required.');
    }

    final LlmModelInfo? model;
    try {
      model = resolveModelId(await _locator.getLlmModelList(), id).model;
    } on Exception {
      return _error(
        502,
        'model_lookup_failed',
        'Could not load the model list.',
      );
    }
    if (_closed) {
      return _error(
        503,
        'service_unavailable',
        'The gateway is shutting down.',
      );
    }
    if (model == null) {
      return _error(404, 'model_not_found', 'Unknown or unavailable model.');
    }
    if (!acceptsModel(model)) {
      return _error(
        400,
        'unsupported_protocol',
        'The model has no registered Realtime endpoint.',
      );
    }

    final RealtimeRoute route;
    try {
      route = _upstreamRoute(model);
    } on RealtimeError catch (error) {
      return _error(error.status, error.code, error.message);
    } on FormatException {
      return _error(
        400,
        'invalid_adapter_settings',
        'Invalid saved Realtime adapter settings.',
      );
    }
    final key = model.apiKey?.trim() ?? '';
    final upstreamHeaders = {
      if (key.isNotEmpty)
        if (route.provider == RealtimeProvider.doubao)
          'X-Api-Key': key
        else
          'Authorization': 'Bearer $key',
    };

    return webSocketHandler(
      (channel, _) async {
        if (_closed) {
          await channel.sink.close(1001);
          return;
        }
        _connections.add(channel);
        try {
          await RealtimeSession(route, channel).run(upstreamHeaders);
        } finally {
          _connections.remove(channel);
        }
      },
      protocols: const ['realtime'],
      pingInterval: const Duration(seconds: 30),
    )(request);
  }

  // Build the route from the saved record. Standalone Lite OneAPI accepts
  // routing overrides and credentials in the handshake, which ModelKit owns.
  static RealtimeRoute _upstreamRoute(LlmModelInfo model) {
    final settings = model.adapterSettings == null
        ? const <String, Object?>{}
        : jsonDecode(model.adapterSettings!);
    if (!CustomModelEndpoint.validRealtimeSettings(settings, model.provider)) {
      throw const FormatException('Invalid saved Realtime settings.');
    }
    final options = settings as Map;
    final adapter = model.provider == 'openai_compatible'
        ? 'openai'
        : model.provider;
    final name = model.name;
    // Match Lite OneAPI's shipped aliases for these public deployments.
    final upstreamModel = switch ((adapter, name)) {
      ('doubao', 'doubao-seeduplex') => '1.2.6.1',
      ('doubao', 'doubao-seed-realtime-1.0') => '1.3.0.0',
      _ => name,
    };
    final endpoint =
        options['endpoint'] as String? ??
        (adapter == 'doubao' && upstreamModel == '1.3.0.0'
            ? '/api/v3/realtime'
            : null);
    final rate =
        options['inputRate'] as int? ??
        switch ((adapter, name)) {
          (
            'qwen',
            'qwen3.8-omni-flash-realtime' || 'qwen3-omni-flash-realtime',
          ) =>
            16000,
          _ => null,
        };
    final mapping = ModelMapping(
      models: [],
      realtime: [
        RealtimeModel(
          names: [model.id],
          adapter: adapter,
          baseUrl: model.baseUrl,
          upstreamModel: upstreamModel,
          endpoint: endpoint,
          inputRate: rate,
        ),
      ],
    );
    final selection = Request(
      'GET',
      Uri.http('localhost', _endpoint.path, {'model': model.id}),
    );
    return RealtimeRoute.resolve(selection, mapping);
  }

  Future<void> close() async {
    _closed = true;
    await Future.wait([
      for (final channel in _connections.toList()) channel.sink.close(1001),
    ]);
  }

  static Response _error(int status, String code, String message) => Response(
    status,
    body: jsonEncode({
      'error': {
        'type': status >= 500 ? 'server_error' : 'invalid_request_error',
        'code': code,
        'message': message,
      },
    }),
    headers: {
      'content-type': 'application/json',
      if (status == 426) 'upgrade': 'websocket',
    },
  );
}
