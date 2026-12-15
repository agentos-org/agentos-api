import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../locator.dart';
import '../../middleware.dart';
import '../../services/appkit/appkit_service.dart';
import '../../services/harnesskit/harnesskit_client.dart';
import '../../services/modelkit/model_resolver.dart';

/// Gateway bridge for AppKit-authenticated HarnessKit requests.
///
/// Every valid AppKit bundle uses the shared host runtime unless the host has
/// registered an explicit client override. Bundle identity scopes app data;
/// each run carries its own tool policy. The App process never serves the
/// HarnessKit protocol.
class HarnessKitController {
  HarnessKitController({
    HarnessKitClient? client,
    HarnessKitClientRegistry? clientRegistry,
    this._serviceLocator,
    required this._appKitService,
    this.bundleId = defaultHarnessKitBundleId,
  }) : _client = client,
       _clientRegistry = clientRegistry {
    if (client == null && clientRegistry == null) {
      throw ArgumentError(
        'A HarnessKit client or client registry must be provided',
      );
    }
  }

  final HarnessKitClient? _client;
  final AgentOSServiceLocator? _serviceLocator;
  final HarnessKitClientRegistry? _clientRegistry;
  final AppKitService _appKitService;
  final String bundleId;
  final Map<String, String> _scopedRunOwners = <String, String>{};

  Router get router {
    final router = Router();
    final guard = requireBearer();
    router.all('/', guard(_forwardRoot));
    router.all('/<path|.*>', guard(_forwardPath));
    return router;
  }

  Future<Response> _forwardRoot(Request request) =>
      _forward(request, path: '/');

  Future<Response> _forwardPath(Request request) {
    final rawPath = request.params['path'] ?? '';
    return _forward(request, path: rawPath.isEmpty ? '/' : '/$rawPath');
  }

  Future<Response> _forward(Request request, {required String path}) async {
    final token = bearerTokenFrom(request);
    if (token == null || token.isEmpty || !_appKitService.isTokenValid(token)) {
      requestLogger.warning('HarnessKit: invalid bearer token.');
      return unauthorizedResponse();
    }
    final appBundleId = _appKitService.bundleIdForToken(token);
    if (appBundleId == null) {
      requestLogger.warning('HarnessKit: token has no AppKit bundle.');
      return unauthorizedResponse();
    }
    final isHarnessApp = appBundleId == bundleId;
    final scope = isHarnessApp ? null : _HarnessKitBundleScope(appBundleId);
    final isEngineControlPath = RegExp(r'^/v1/runtime/harness-engine/*$')
        .hasMatch(path);
    final isEngineStatusRead =
        request.method.toUpperCase() == 'GET' && isEngineControlPath;
    final workspacePath = RegExp(r'^/v1/workspaces(?:/|$)').hasMatch(path);
    final method = request.method.toUpperCase();
    // A callback registration points at a local app process. Never let a
    // remotely connected client use it to address the host's loopback network.
    if (method == 'PUT' &&
        RegExp(r'^/v1/threads/[^/]+/private-tools$').hasMatch(path) &&
        (isHarnessApp || !isDirectLoopbackRequest(request))) {
      return _hostAccessDenied(appBundleId);
    }
    final scopedWorkspaceRequest =
        ((method == 'GET' || method == 'POST') && path == '/v1/workspaces') ||
        (method == 'PATCH' &&
            RegExp(r'^/v1/workspaces/[^/]+$').hasMatch(path)) ||
        (method == 'POST' &&
            RegExp(r'^/v1/workspaces/[^/]+/(?:validate|relink)$')
                .hasMatch(path));
    if (!isHarnessApp &&
        ((isEngineControlPath && !isEngineStatusRead) ||
            path == '/v1/ops/snapshot' ||
            (workspacePath && !scopedWorkspaceRequest) ||
            RegExp(r'^/admin/api/harness(?:/|$)').hasMatch(path))) {
      return _hostAccessDenied(appBundleId);
    }
    final client = isHarnessApp
        ? _client ?? _clientRegistry?.resolve(appBundleId)
        : _clientRegistry?.resolve(appBundleId) ?? _client;
    if (client == null) {
      requestLogger.warning('HarnessKit: runtime is not configured.');
      return Response(
        503,
        body: jsonEncode({
          'error': {
            'code': 'harness_unavailable',
            'message': 'HarnessKit runtime is not configured',
          },
        }),
        headers: const {'content-type': 'application/json'},
      );
    }

    try {
      final requiresIsolation = RegExp(
        r'^/v1/(?:threads|runs|workspaces|ops)(?:/|$)',
      ).hasMatch(path);
      if (requiresIsolation &&
          !await _supportsAppIsolation(client, appBundleId)) {
        return Response(
          503,
          body: jsonEncode({
            'error': {
              'code': 'harness_isolation_unavailable',
              'message': 'Harness runtime must support application isolation',
            },
          }),
          headers: const {'content-type': 'application/json'},
        );
      }
      final requestBody = await _readBodyBytes(request);
      final scopedPath = scope?.scopeRequestPath(path) ?? path;
      final scopedQuery =
          scope?.scopeRequestQuery(path, request.url.queryParameters) ??
          request.url.queryParameters;
      final scopedBody =
          await scope?.scopeRequestBody(
            requestBody,
            method: request.method,
            path: path,
            serviceLocator: _serviceLocator,
          ) ??
          requestBody;
      final response = await client.send(
        method: request.method,
        path: scopedPath,
        headers: request.headers,
        queryParameters: scopedQuery,
        body: scopedBody,
        streamResponse: _isStreamingRequest(request, path),
        actorBundleId: appBundleId,
      );
      final runOwner = scope?.runOwnerFromResponse(path, response.bodyBytes);
      if (runOwner != null) {
        _scopedRunOwners[_runOwnerKey(appBundleId, runOwner.key)] =
            runOwner.value;
        if (_scopedRunOwners.length > 4096) {
          _scopedRunOwners.remove(_scopedRunOwners.keys.first);
        }
      }
      if (scope != null &&
          request.method.toUpperCase() == 'GET' &&
          RegExp(r'^/v1/runs/[^/]+/result$').hasMatch(path) &&
          response.statusCode >= 200 &&
          response.statusCode < 300) {
        final runtimeRunId = scope.runtimeRunIdFromResultPath(path);
        final knownThreadId = runtimeRunId == null
            ? null
            : _scopedRunOwners[_runOwnerKey(appBundleId, runtimeRunId)];
        if (!scope.runResultBelongsToBundle(
          response.bodyBytes,
          knownThreadId: knownThreadId,
        )) {
          return Response(
            404,
            body: jsonEncode({
              'error': {'code': 'not_found', 'message': 'Unknown run'},
            }),
            headers: const {'content-type': 'application/json'},
          );
        }
      }
      if (response.bodyStream != null) {
        final bodyStream = scope != null && path.endsWith('/events')
            ? _scopeEventStream(response.bodyStream!, scope)
            : response.bodyStream!;
        return Response(
          response.statusCode,
          body: bodyStream,
          headers: response.headers,
          context: const {'shelf.io.buffer_output': false},
        );
      }
      final bodyBytes = scope == null
          ? response.bodyBytes
          : scope.rewriteResponseBody(
              method: request.method,
              path: path,
              statusCode: response.statusCode,
              body: response.bodyBytes,
            );
      return Response(
        response.statusCode,
        body: bodyBytes,
        headers: response.headers,
      );
    } catch (error) {
      requestLogger.warning('HarnessKit proxy unavailable: $error');
      return Response(
        502,
        body: jsonEncode({
          'error': {
            'code': 'harness_unavailable',
            'message': 'Harness service unavailable',
          },
        }),
        headers: const {'content-type': 'application/json'},
      );
    }
  }

  String _runOwnerKey(String appBundleId, String runtimeRunId) =>
      '$appBundleId\u0000$runtimeRunId';

  Future<bool> _supportsAppIsolation(
    HarnessKitClient client,
    String appBundleId,
  ) async {
    final response = await client.send(
      method: 'GET',
      path: '/v1/access-context',
      actorBundleId: appBundleId,
    );
    if (response.statusCode != 200 || response.bodyBytes == null) return false;
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes!));
      return body is Map && body['appIsolation'] == 'v1';
    } on FormatException {
      return false;
    }
  }

  Response _hostAccessDenied(String appBundleId) {
    requestLogger.warning(
      'HarnessKit: host runtime access denied for $appBundleId.',
    );
    return Response(
      403,
      body: jsonEncode({
        'error': {
          'code': 'harness_host_access_forbidden',
          'message':
              'Only the built-in Harness App can access host runtime controls',
        },
      }),
      headers: const {'content-type': 'application/json'},
    );
  }

  Stream<List<int>> _scopeEventStream(
    Stream<List<int>> source,
    _HarnessKitBundleScope scope,
  ) async* {
    final frame = <String>[];
    var pending = '';

    await for (final chunk in source.transform(utf8.decoder)) {
      pending += chunk;
      while (true) {
        final newline = pending.indexOf('\n');
        if (newline < 0) break;
        var line = pending.substring(0, newline);
        pending = pending.substring(newline + 1);
        if (line.endsWith('\r')) line = line.substring(0, line.length - 1);
        if (line.isEmpty) {
          final rewritten = scope.rewriteSseFrame(frame);
          if (rewritten.isNotEmpty) yield utf8.encode('$rewritten\n\n');
          frame.clear();
        } else {
          frame.add(line);
        }
      }
    }
    if (pending.isNotEmpty) frame.add(pending);
    if (frame.isNotEmpty) {
      final rewritten = scope.rewriteSseFrame(frame);
      if (rewritten.isNotEmpty) yield utf8.encode('$rewritten\n\n');
    }
  }

  bool _isStreamingRequest(Request request, String path) {
    final accept = request.headers['accept']?.toLowerCase() ?? '';
    return accept.contains('text/event-stream') || path.endsWith('/events');
  }

  Future<List<int>?> _readBodyBytes(Request request) async {
    if (request.method == 'GET' || request.method == 'HEAD') return null;
    final bytes = await request.read().fold<List<int>>(<int>[], (buffer, data) {
      buffer.addAll(data);
      return buffer;
    });
    return bytes.isEmpty ? null : bytes;
  }
}

/// Maps an authenticated external App's Harness identifiers into a private
/// namespace inside the shared Harness runtime. The built-in Harness skips
/// this adapter so it keeps its existing IDs and shared sidebar history.
final class _HarnessKitBundleScope {
  _HarnessKitBundleScope(String bundleId)
    : _prefix =
          '__agentos_bundle_${base64Url.encode(utf8.encode(bundleId)).replaceAll('=', '')}_';

  final String _prefix;

  String _encode(String value) =>
      base64Url.encode(utf8.encode(value)).replaceAll('=', '');

  String _decode(String value) {
    final padded = value.padRight(
      value.length + (4 - value.length % 4) % 4,
      '=',
    );
    return utf8.decode(base64Url.decode(padded));
  }

  String _toRuntimeId(String publicId) => '$_prefix${_encode(publicId)}';

  String _toPublicScopedId(String runtimeId) {
    if (!runtimeId.startsWith(_prefix)) return runtimeId;
    try {
      return _decode(runtimeId.substring(_prefix.length));
    } on FormatException {
      return runtimeId;
    }
  }

  String _toPublicRunId(String runtimeId) => '$_prefix${_encode(runtimeId)}';

  String _toRuntimeScopedId(String publicId) {
    if (!publicId.startsWith(_prefix)) return _toRuntimeId(publicId);
    try {
      return _decode(publicId.substring(_prefix.length));
    } on FormatException {
      return _toRuntimeId(publicId);
    }
  }

  String scopeRequestPath(String path) {
    final threadMatch = RegExp(r'^/v1/threads/([^/]+)(/.*)?$').firstMatch(path);
    if (threadMatch != null) {
      final rawId = Uri.decodeComponent(threadMatch.group(1)!);
      final suffix = threadMatch.group(2) ?? '';
      return '/v1/threads/${Uri.encodeComponent(_toRuntimeId(rawId))}$suffix';
    }

    final runMatch = RegExp(r'^/v1/runs/([^/]+)/result$').firstMatch(path);
    if (runMatch != null) {
      final rawId = Uri.decodeComponent(runMatch.group(1)!);
      return '/v1/runs/${Uri.encodeComponent(_toRuntimeScopedId(rawId))}/result';
    }
    return path;
  }

  Map<String, String> scopeRequestQuery(
    String path,
    Map<String, String> query,
  ) {
    if (!path.endsWith('/events') || !query.containsKey('runId')) return query;
    return <String, String>{
      ...query,
      'runId': _toRuntimeScopedId(query['runId']!),
    };
  }

  MapEntry<String, String>? runOwnerFromResponse(
    String requestPath,
    List<int>? body,
  ) {
    if (body == null ||
        !RegExp(r'^/v1/threads/[^/]+/(runs|commands)$').hasMatch(requestPath)) {
      return null;
    }
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map) return null;
      final runId = decoded['runId'];
      final threadId = decoded['threadId'];
      if (runId is! String ||
          runId.isEmpty ||
          threadId is! String ||
          !threadId.startsWith(_prefix)) {
        return null;
      }
      return MapEntry(runId, threadId);
    } on FormatException {
      return null;
    }
  }

  String? runtimeRunIdFromResultPath(String path) {
    final match = RegExp(r'^/v1/runs/([^/]+)/result$').firstMatch(path);
    if (match == null) return null;
    return _toRuntimeScopedId(Uri.decodeComponent(match.group(1)!));
  }

  bool runResultBelongsToBundle(
    List<int>? body, {
    required String? knownThreadId,
  }) {
    String? resultThreadId;
    try {
      final decoded = body == null ? null : jsonDecode(utf8.decode(body));
      if (decoded is Map && decoded['summary'] is Map) {
        final summary = decoded['summary'] as Map;
        final threadId = summary['threadId'];
        if (threadId is String) resultThreadId = threadId;
      }
    } on FormatException {
      return false;
    }
    if (resultThreadId != null) {
      return resultThreadId.startsWith(_prefix) &&
          (knownThreadId == null || knownThreadId == resultThreadId);
    }
    return knownThreadId != null && knownThreadId.startsWith(_prefix);
  }

  Future<List<int>?> scopeRequestBody(
    List<int>? body, {
    required String method,
    required String path,
    required AgentOSServiceLocator? serviceLocator,
  }) async {
    if (body == null || body.isEmpty) return body;
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return body;
    }
    if (decoded is! Map) return body;
    final value = decoded.map<String, Object?>(
      (key, value) => MapEntry(key.toString(), value),
    );
    if (serviceLocator != null &&
        method == 'POST' &&
        path.endsWith('/commands') &&
        const {
          'submit_turn',
          'edit_latest_and_resend',
        }.contains(value['type'])) {
      await _bindVisionLimits(value['llmConfigOverride'], serviceLocator);
    }
    for (final key in <String>[
      'threadId',
      if (method.toUpperCase() == 'POST' &&
          RegExp(r'^/v1/threads/*$').hasMatch(path))
        'sourceThreadId',
    ]) {
      final id = value[key];
      if (id is String) value[key] = _toRuntimeId(id);
    }
    for (final key in const <String>['commandId', 'requestId']) {
      final id = value[key];
      if (id is String) value[key] = _toRuntimeId(id);
    }
    final runId = value['runId'];
    if (runId is String) {
      value['runId'] = _toRuntimeScopedId(runId);
    }
    final targetRunId = value['targetRunId'];
    if (targetRunId is String) {
      value['targetRunId'] = _toRuntimeScopedId(targetRunId);
    }
    return utf8.encode(jsonEncode(value));
  }

  // Older apps send only the selected vision IDs and context windows.
  // Bind the same public ceilings as /modelkit/models at submission, leaving
  // selection, approvals, credentials and resume commands untouched.
  Future<void> _bindVisionLimits(
    Object? config,
    AgentOSServiceLocator locator,
  ) async {
    if (config is! Map || config['provider'] != 'agentos') return;
    final options = config['providerOptions'];
    final vision = options is Map ? options['visionAssistance'] : null;
    if (vision is! Map || vision['mode'] == 'off') return;
    final candidates = vision['models'];
    if (candidates is! List || candidates.isEmpty) return;
    final models = await locator.getLlmModelList();
    for (final candidate in candidates.whereType<Map>()) {
      final id = candidate['id'];
      if (id is! String) continue;
      final model = resolveModelId(models, id).model;
      if (model == null ||
          !(model.vision || model.inputModalities.contains('image'))) {
        continue;
      }
      final cap = model.effectiveMaxOutputTokens;
      final requested = candidate['maxOutputTokens'];
      if (cap != null &&
          cap > 0 &&
          (requested is! int || requested <= 0 || requested > cap)) {
        candidate['maxOutputTokens'] = cap;
      }
    }
  }

  List<int>? rewriteResponseBody({
    required String method,
    required String path,
    required int statusCode,
    required List<int>? body,
  }) {
    if (body == null || body.isEmpty) {
      return body;
    }
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return body;
    }
    if (decoded is! Map) return body;
    final value = decoded.map<String, Object?>(
      (key, value) => MapEntry(key.toString(), value),
    );
    final rejectedReceipt =
        statusCode == 400 &&
        RegExp(r'^/v1/threads/[^/]+/commands$').hasMatch(path) &&
        value['commandId'] is String &&
        value['status'] == 'rejected';
    if ((statusCode < 200 || statusCode >= 300) && !rejectedReceipt) {
      return body;
    }

    if (method.toUpperCase() == 'GET' && path == '/v1/threads') {
      final threads = value['threads'];
      if (threads is List) {
        value['threads'] = threads
            .whereType<Map>()
            .where((thread) {
              if (thread['threadId'] is! String) return false;
              return (thread['threadId'] as String).startsWith(_prefix);
            })
            .map((thread) {
              final scopedThread = thread.map<String, Object?>(
                (key, value) => MapEntry(key.toString(), value),
              );
              _rewriteThreadSnapshot(scopedThread);
              return scopedThread;
            })
            .toList();
      }
    } else {
      if (value['messages'] is List && value['threadId'] is String) {
        _rewriteThreadSnapshot(value);
      } else {
        _rewriteProtocolFields(value);
      }
      final summary = value['summary'];
      if (summary is Map) {
        final summaryMap = summary.map<String, Object?>(
          (key, value) => MapEntry(key.toString(), value),
        );
        _rewriteProtocolFields(summaryMap);
        value['summary'] = summaryMap;
      }
    }
    return utf8.encode(jsonEncode(value));
  }

  void _rewriteThreadSnapshot(Map<String, Object?> thread) {
    _rewriteProtocolFields(thread);
    final summaries = thread['runSummaries'];
    if (summaries is List) {
      thread['runSummaries'] = summaries.map((summary) {
        if (summary is! Map) return summary;
        final scoped = summary.map<String, Object?>(
          (key, value) => MapEntry(key.toString(), value),
        );
        _rewriteProtocolFields(scoped);
        return scoped;
      }).toList();
    }
    final messages = thread['messages'];
    if (messages is List) {
      thread['messages'] = messages.map((message) {
        if (message is! Map) return message;
        final scoped = message.map<String, Object?>(
          (key, value) => MapEntry(key.toString(), value),
        );
        final metadata = scoped['metadata'];
        if (metadata is Map) {
          final scopedMetadata = metadata.map<String, Object?>(
            (key, value) => MapEntry(key.toString(), value),
          );
          final runId = scopedMetadata['harnessRunId'];
          if (runId is String) {
            scopedMetadata['harnessRunId'] = _toPublicRunId(runId);
          }
          final outcome = scopedMetadata['harnessOutcome'];
          if (outcome is Map) {
            final scopedOutcome = outcome.map<String, Object?>(
              (key, value) => MapEntry(key.toString(), value),
            );
            _rewriteProtocolFields(scopedOutcome);
            scopedMetadata['harnessOutcome'] = scopedOutcome;
          }
          scoped['metadata'] = scopedMetadata;
        }
        return scoped;
      }).toList();
    }
  }

  void _rewriteProtocolFields(Map<String, Object?> value) {
    for (final key in const <String>['threadId']) {
      final item = value[key];
      if (item is String) value[key] = _toPublicScopedId(item);
    }
    for (final key in const <String>['runId', 'activeRunId', 'commandId']) {
      final item = value[key];
      if (item is String) {
        value[key] = key == 'commandId'
            ? _toPublicScopedId(item)
            : _toPublicRunId(item);
      }
    }
    final events = value['events'];
    if (events is String) value['events'] = _rewriteEventsPath(events);
  }

  void _rewriteEventDataIds(Map<String, Object?> value) {
    _rewriteProtocolFields(value);
    for (final entry in value.entries.toList()) {
      final item = entry.value;
      if (item is Map) {
        final nested = item.map<String, Object?>(
          (key, value) => MapEntry(key.toString(), value),
        );
        _rewriteEventDataIds(nested);
        value[entry.key] = nested;
      } else if (item is List) {
        value[entry.key] = item.map((element) {
          if (element is Map) {
            final nested = element.map<String, Object?>(
              (key, value) => MapEntry(key.toString(), value),
            );
            _rewriteEventDataIds(nested);
            return nested;
          }
          return element;
        }).toList();
      }
    }
  }

  String _rewriteEventsPath(String value) {
    final uri = Uri.tryParse(value);
    if (uri == null || !uri.path.startsWith('/v1/threads/')) return value;
    final segments = uri.pathSegments;
    if (segments.length != 4 ||
        segments[0] != 'v1' ||
        segments[1] != 'threads') {
      return value;
    }
    final threadId = _toPublicScopedId(segments[2]);
    final query = <String, String>{...uri.queryParameters};
    final runId = query['runId'];
    if (runId != null) query['runId'] = _toPublicRunId(runId);
    return uri
        .replace(
          pathSegments: <String>['v1', 'threads', threadId, segments[3]],
          queryParameters: query.isEmpty ? null : query,
        )
        .toString();
  }

  String rewriteSseFrame(List<String> lines) {
    final dataLines = lines
        .where((line) => line.startsWith('data:'))
        .toList(growable: false);
    if (dataLines.isEmpty) return lines.join('\n');
    final rawData = dataLines
        .map((line) {
          final value = line.substring(5);
          return value.startsWith(' ') ? value.substring(1) : value;
        })
        .join('\n');
    Object? decoded;
    try {
      decoded = jsonDecode(rawData);
    } on FormatException {
      return lines.join('\n');
    }
    if (decoded is! Map) return lines.join('\n');
    final data = decoded.map<String, Object?>(
      (key, value) => MapEntry(key.toString(), value),
    );
    _rewriteProtocolFields(data);
    final eventData = data['data'];
    if (eventData is Map) {
      final eventDataMap = eventData.map<String, Object?>(
        (key, value) => MapEntry(key.toString(), value),
      );
      _rewriteEventDataIds(eventDataMap);
      data['data'] = eventDataMap;
    }
    final output = <String>[];
    var wroteData = false;
    for (final line in lines) {
      if (!line.startsWith('data:')) {
        output.add(line);
      } else if (!wroteData) {
        output.add('data: ${jsonEncode(data)}');
        wroteData = true;
      }
    }
    return output.join('\n');
  }
}
