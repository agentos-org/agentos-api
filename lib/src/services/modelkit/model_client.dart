import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:agentos_kernel/agentos_kernel.dart';
import 'package:unique_id_dart/unique_id_dart.dart';

import '../../config.dart';
import '../../locator.dart';
import '../../middleware.dart';
import 'model_protocol.dart';
import 'custom_model_endpoint.dart';
import 'registered_model_relay.dart';
import 'model_resolver.dart';
import 'protocol_endpoint_resolver.dart';
import 'sse_normalizer.dart';
import 'stream_usage_parser.dart';

/// Response returned by [ModelClient.send].
class ModelClientResponse {
  ModelClientResponse({
    required this.statusCode,
    required this.headers,
    this.bodyBytes,
    this.bodyStream,
  });

  final int statusCode;
  final Map<String, String> headers;
  final List<int>? bodyBytes;
  final Stream<List<int>>? bodyStream;
}

/// Task-oriented model categorization.
///
/// Vision-language models live behind [ModelTask.chat] and are identified by
/// `capabilities.vision = true` rather than a separate task.
enum ModelTask {
  /// Chat / completions (text + vision).
  chat,

  /// Text and multimodal embeddings.
  embedding,

  /// Automatic speech recognition (speech-to-text).
  asr,

  /// Text-to-speech.
  tts,

  /// Typed-question decision models (llama.cpp `/v1/systemone`).
  ///
  /// Decision models answer by scoring caller-provided options and never
  /// generate text, so they are kept apart from [chat] and [embedding].
  decision,

  /// Image generation.
  image,

  /// Video generation.
  video,

  /// Music generation.
  music,
}

/// Convenience helpers on [ModelTask].
extension ModelTaskX on ModelTask {
  bool get isMediaGeneration =>
      this == ModelTask.image ||
      this == ModelTask.video ||
      this == ModelTask.music;

  /// Canonical service identifier used with `AgentOSServiceLocator`.
  String get serviceKey {
    switch (this) {
      case ModelTask.chat:
        return ApiConfig.serviceLlmChat;
      case ModelTask.embedding:
        return ApiConfig.serviceLlmEmbedding;
      case ModelTask.asr:
        return ApiConfig.serviceLlmAsr;
      case ModelTask.tts:
        return ApiConfig.serviceLlmTts;
      case ModelTask.decision:
        return ApiConfig.serviceLlmDecision;
      case ModelTask.image:
      case ModelTask.video:
      case ModelTask.music:
        throw UnsupportedError('$name has no ModelKit service');
    }
  }

  /// Wire identifier used in routing tables and request bodies.
  String get wireName => name;

  /// Default upstream endpoint when the caller hits the task root.
  String get defaultEndpoint {
    switch (this) {
      case ModelTask.chat:
        return '/chat/completions';
      case ModelTask.embedding:
        return '/embeddings';
      case ModelTask.asr:
        return '/audio/transcriptions';
      case ModelTask.tts:
        return '/audio/speech';
      case ModelTask.decision:
        return '/systemone';
      case ModelTask.image:
      case ModelTask.video:
      case ModelTask.music:
        throw UnsupportedError('$name has no ModelKit inference endpoint');
    }
  }

  /// English display name.
  String get displayName {
    switch (this) {
      case ModelTask.chat:
        return 'Chat';
      case ModelTask.embedding:
        return 'Embedding';
      case ModelTask.asr:
        return 'Speech-to-Text';
      case ModelTask.tts:
        return 'Text-to-Speech';
      case ModelTask.decision:
        return 'Decision';
      case ModelTask.image:
        return 'Image Generation';
      case ModelTask.video:
        return 'Video Generation';
      case ModelTask.music:
        return 'Music Generation';
    }
  }
}

/// Task-oriented model proxy client.
///
/// Entry point for ModelKit. It speaks [ModelTask], routes chat
/// (text + vision) through a single endpoint, and identifies VLM by
/// `capabilities.vision` on the resolved model rather than by a dedicated
/// path.
class ModelClient {
  static const int _errorBodyPreviewLimit = 512;

  /// `anthropic-version` sent to Anthropic Messages upstreams when the client
  /// did not specify one.
  static const String _defaultAnthropicVersion = '2023-06-01';

  ModelClient({
    HttpClient? httpClient,
    AgentOSServiceLocator? serviceLocator,
    required Future<KernelService?> kernelFuture,
  }) : _httpClient = httpClient ?? HttpClient(),
       _serviceLocator = serviceLocator ?? DefaultServiceLocator(),
       _kernelFuture = kernelFuture;

  final HttpClient _httpClient;
  final AgentOSServiceLocator _serviceLocator;
  final Future<KernelService?> _kernelFuture;

  /// Service locator currently in use.
  AgentOSServiceLocator get serviceLocator => _serviceLocator;

  /// Forwards a request to the upstream service responsible for [task].
  Future<ModelClientResponse> send({
    required ModelTask task,
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
  }) async {
    if (task.isMediaGeneration) {
      throw UnsupportedError(
        '${task.wireName} has no ModelKit inference endpoint',
      );
    }
    final requestId = uniqueId();
    final stopwatch = Stopwatch()..start();
    final requestStartTime = DateTime.now();

    // Chat requests may speak OpenAI Chat Completions, OpenAI Responses or
    // Anthropic Messages; the path decides. Bodies are never converted between
    // protocols, only forwarded.
    final protocol = task == ModelTask.chat
        ? detectModelProtocol(path)
        : ModelProtocol.chatCompletions;

    ModelMultipart? multipart;
    try {
      multipart = await ModelMultipart.parse(headers?['content-type'], body);
    } on Exception {
      return _gatewayErrorResponse(
        task: task,
        protocol: protocol,
        statusCode: 400,
        type: 'invalid_request_error',
        code: 'invalid_multipart',
        message: 'Invalid multipart form.',
      );
    }
    var modelIdentifier =
        multipart?.model ??
        (multipart == null ? _extractModelName(body) : null) ??
        queryParameters?['model'];
    var baseUrl = multipart == null ? _extractBaseUrl(body) : null;

    final kernel = await _kernelFuture;
    LlmMetrics? metrics;

    // When no model is specified for chat, fall back to kernel's default LLM
    // configuration if one is available.
    if (kernel != null &&
        task == ModelTask.chat &&
        (modelIdentifier == null || modelIdentifier.isEmpty)) {
      final availableConfig = kernel.getAvailableLlmConfig();
      if (availableConfig != null) {
        modelIdentifier = availableConfig.model;
        baseUrl ??= availableConfig.baseUrl;
      }
    }

    final resolvedModel = modelIdentifier != null && modelIdentifier.isNotEmpty
        ? await _resolveModel(modelIdentifier)
        : null;

    if (resolvedModel == null &&
        modelIdentifier != null &&
        _matchesRegisteredAppModel(modelIdentifier)) {
      return _gatewayErrorResponse(
        task: task,
        protocol: protocol,
        statusCode: 503,
        message: 'App model "$modelIdentifier" is unavailable',
        type: 'server_error',
        code: 'service_unavailable',
      );
    }
    RegisteredModelRelay? registered;
    if (resolvedModel != null &&
        (resolvedModel.hasDeclaredEndpoint || resolvedModel.isAppModel)) {
      final endpoints = resolvedModel.declaredEndpoints;
      final endpoint = endpoints
          .where((entry) => entry.accepts(task.name, path))
          .firstOrNull;
      if (endpoint == null) {
        final paths = endpoints.map((entry) => entry.gatewayPath).join(', ');
        return _gatewayErrorResponse(
          task: task,
          protocol: protocol,
          statusCode: 400,
          message: paths.isEmpty
              ? 'Model "${resolvedModel.id}" has no supported endpoint protocol.'
              : 'Model "${resolvedModel.id}" requires one of: $paths.',
          type: 'invalid_request_error',
          code: 'unsupported_protocol',
        );
      }
      try {
        registered = await RegisteredModelRelay.prepare(
          model: resolvedModel,
          endpoint: endpoint,
          method: method,
          path: path,
          headers: headers ?? const {},
          query: {...?queryParameters}..remove('model'),
          body: body,
          multipart: multipart,
          stream: streamResponse,
        );
      } on Exception catch (e) {
        return _gatewayErrorResponse(
          task: task,
          protocol: protocol,
          statusCode: 400,
          message: e.toString(),
          type: 'invalid_request_error',
          code: 'invalid_request',
        );
      }
    }
    if (resolvedModel?.isMediaGeneration == true) {
      return _gatewayErrorResponse(
        task: task,
        protocol: protocol,
        statusCode: 400,
        message: 'This model has no ModelKit inference endpoint',
        type: 'invalid_request_error',
        code: 'unsupported_model',
      );
    }

    final modelName = resolvedModel?.name ?? modelIdentifier;
    var requestBody = registered != null
        ? registered.body
        : _rewriteRequestBodyModel(
            body,
            resolvedModel: resolvedModel,
            upstreamModel: modelName,
          );
    // The compatibility shims below rewrite Chat Completions `messages`; the
    // Responses and Messages schemas are forwarded untouched.
    if (registered == null && protocol == ModelProtocol.chatCompletions) {
      requestBody = _injectReasoningContentPlaceholder(
        requestBody,
        task: task,
        modelName: modelName,
      );
      requestBody = _normalizeNullContentInToolCallMessages(
        requestBody,
        task: task,
      );
    }

    if (kernel != null && modelName != null) {
      metrics = kernel.createLlmMetrics(
        requestId: requestId,
        baseUrl: resolvedModel?.baseUrl ?? baseUrl ?? 'unknown',
        model: modelName,
        apiKey: null,
        jobId: null,
        userId: null,
      );
      metrics.start();
    }

    final Uri uri;
    final bool isRemoteRoute;
    final ProtocolRoute protocolRoute;
    String? remoteApiKey;

    if (registered != null) {
      isRemoteRoute = true;
      protocolRoute = const ProtocolRoute();
      uri = registered.uri;
    } else if (resolvedModel != null && resolvedModel.isRemote) {
      isRemoteRoute = true;
      final remoteBaseUri = Uri.parse(resolvedModel.baseUrl!);
      protocolRoute = resolveProtocolRoute(
        protocol: protocol,
        baseUri: remoteBaseUri,
        requestPath: path,
        stream: streamResponse,
      );
      if (protocolRoute.isUnsupported) {
        stopwatch.stop();
        final message = protocolRoute.unsupportedMessage!;
        metrics?.failed(message);
        requestLogger.warning(
          'Model proxy rejected unsupported protocol: '
          'task=${task.wireName} '
          'model=${modelName ?? '-'} '
          'protocol=${protocol.wireName} '
          'host=${remoteBaseUri.host}',
        );
        return _gatewayErrorResponse(
          task: task,
          protocol: protocol,
          statusCode: 400,
          message: message,
          type: 'invalid_request_error',
          code: 'unsupported_protocol',
        );
      }
      uri =
          protocolRoute.uri ??
          _buildUri(
            remoteBaseUri,
            path,
            queryParameters,
            task: task,
            protocol: protocol,
          );
      remoteApiKey = resolvedModel.apiKey;
      if ((remoteApiKey == null || remoteApiKey.isEmpty) && kernel != null) {
        final availableConfig = kernel.getAvailableLlmConfig();
        if (availableConfig != null) {
          remoteApiKey = availableConfig.apiKey;
        }
      }
    } else {
      isRemoteRoute = false;
      protocolRoute = const ProtocolRoute();
      final port = await _lookupServicePort(
        task,
        resolvedModel?.id ?? modelIdentifier,
      );
      if (port == null) {
        stopwatch.stop();
        final errorMsg = modelIdentifier != null && modelIdentifier.isNotEmpty
            ? 'Model "$modelIdentifier" unavailable'
            : '${task.displayName} service unavailable';
        metrics?.failed(errorMsg);
        return _gatewayErrorResponse(
          task: task,
          protocol: protocol,
          statusCode: 503,
          message: errorMsg,
          type: 'server_error',
          code: 'service_unavailable',
        );
      }
      final baseUri = Uri.parse(ApiConfig.getInternalUrl(port));
      uri = _buildUri(
        baseUri,
        path,
        queryParameters,
        task: task,
        protocol: protocol,
      );
    }

    try {
      final request = await _httpClient.openUrl(method, uri);
      // Do not reuse pooled keep-alive connections for proxied (especially
      // streaming) upstream calls. A streaming response that is torn down early
      // (client disconnect, upstream error mid-stream) can be returned to the
      // pool with a lingering subscription on its underlying socket. The next
      // request reusing that connection then fails on its first
      // `response.listen`/`fold` with "Bad state: Stream has already been
      // listened to". Forcing a fresh connection per request eliminates that
      // class of corruption.
      request.persistentConnection = false;
      // On remote routes the gateway owns the credentials. Non-chat protocols
      // also drop the client's API-key style headers (Anthropic SDKs always
      // send a placeholder `x-api-key`) so they never reach a third party.
      if (registered != null) {
        request.followRedirects = false;
        registered.headers.forEach(request.headers.set);
      } else {
        _applyRequestHeaders(
          request,
          headers,
          stripAuth: isRemoteRoute,
          stripApiKeyHeaders:
              isRemoteRoute && protocol != ModelProtocol.chatCompletions,
        );
        if (isRemoteRoute) {
          _applyRemoteCredentials(
            request,
            apiKey: remoteApiKey,
            route: protocolRoute,
            protocol: protocol,
            inboundHeaders: headers,
          );
        }
      }
      if (requestBody != null && requestBody.isNotEmpty) {
        request.add(requestBody);
      }
      final response = await request.close();
      final upstreamHeaders = _sanitizeResponseHeaders(response.headers);
      final adapted = await registered?.adaptResponse(
        response.statusCode,
        upstreamHeaders,
        response,
      );
      final responseStatus = adapted?.statusCode ?? response.statusCode;
      final responseHeaders = adapted?.headers ?? upstreamHeaders;
      final responseStream = adapted?.read() ?? response;
      if (responseStatus >= 400 && streamResponse) {
        requestLogger.warning(
          'Model proxy upstream error: '
          'task=${task.wireName} '
          'model=${modelName ?? '-'} '
          'method=$method '
          'uri=$uri '
          'status=$responseStatus '
          'stream=true',
        );

        final errorBytes = await responseStream.fold<List<int>>(<int>[], (
          buf,
          data,
        ) {
          buf.addAll(data);
          return buf;
        });
        // Anthropic clients (e.g. Claude Code) parse the native error text, so
        // Messages errors are forwarded verbatim.
        final normalized = protocol == ModelProtocol.messages
            ? null
            : _normalizeContextSizeError(errorBytes, responseStatus);
        if (normalized != null) {
          stopwatch.stop();
          metrics?.failed('context_length_exceeded');
          return ModelClientResponse(
            statusCode: normalized.statusCode,
            headers: const {'content-type': 'application/json'},
            bodyBytes: normalized.bodyBytes,
          );
        }

        return ModelClientResponse(
          statusCode: responseStatus,
          headers: responseHeaders,
          bodyBytes: errorBytes,
        );
      }

      if (streamResponse) {
        // Re-frame quirky upstream chat SSE into canonical OpenAI before it
        // reaches the client, so third-party apps only need vanilla OpenAI
        // compatibility (see [_normalizeChatSseStream]).
        // Responses and Messages streams are already canonical for their own
        // SDKs and must not be re-framed as Chat Completions chunks.
        final Stream<List<int>> upstream =
            task == ModelTask.chat && protocol == ModelProtocol.chatCompletions
            ? (registered == null
                  ? normalizeChatSseStream(responseStream)
                  : responseStream)
            : responseStream;
        final monitoredStream = _createMonitoredStream(
          metrics: metrics,
          protocol: protocol,
          stream: upstream,
          startStopwatch: stopwatch,
          requestStartTime: requestStartTime,
        );

        return ModelClientResponse(
          statusCode: responseStatus,
          headers: responseHeaders,
          bodyStream: monitoredStream,
        );
      }

      final bytes = await responseStream.fold<List<int>>(<int>[], (
        buffer,
        data,
      ) {
        buffer.addAll(data);
        return buffer;
      });

      if (responseStatus >= 400) {
        final bodyPreview = response.statusCode >= 400
            ? ' bodyPreview="${_truncateForLog(_decodeResponseBody(bytes))}"'
            : '';
        requestLogger.warning(
          'Model proxy upstream error: '
          'task=${task.wireName} '
          'model=${modelName ?? '-'} '
          'method=$method '
          'uri=$uri '
          'status=$responseStatus$bodyPreview',
        );

        final normalized = protocol == ModelProtocol.messages
            ? null
            : _normalizeContextSizeError(bytes, responseStatus);
        if (normalized != null) {
          stopwatch.stop();
          metrics?.failed('context_length_exceeded');
          return ModelClientResponse(
            statusCode: normalized.statusCode,
            headers: const {'content-type': 'application/json'},
            bodyBytes: normalized.bodyBytes,
          );
        }
      }

      stopwatch.stop();
      final totalTokens = _extractTokenCountFromResponse(bytes);
      metrics?.completed(totalTokens ?? 0);

      // Normalize a non-streaming chat completion body to OpenAI-canonical
      // shape (reasoning field name, tool-call deltas) for the same reason
      // the streaming path is normalized.
      final responseBytes =
          task == ModelTask.chat &&
              protocol == ModelProtocol.chatCompletions &&
              responseStatus < 400
          ? normalizeChatJsonBody(bytes)
          : bytes;

      return ModelClientResponse(
        statusCode: responseStatus,
        headers: responseHeaders,
        bodyBytes: responseBytes,
      );
    } catch (e, stackTrace) {
      stopwatch.stop();
      metrics?.failed(e.toString());
      requestLogger.severe(
        'Model proxy request failed: '
        'task=${task.wireName} '
        'model=${modelName ?? '-'} '
        'method=$method '
        'uri=$uri '
        'error=$e',
        e,
        stackTrace,
      );

      return _gatewayErrorResponse(
        task: task,
        protocol: protocol,
        statusCode: 502,
        message: e.toString(),
        type: 'server_error',
        code: 'backend_unavailable',
        legacyMessageField: true,
      );
    }
  }

  /// Builds an error response generated by the gateway itself (not relayed
  /// from an upstream).
  ///
  /// The body follows the native error shape of [protocol] so SDKs of that
  /// protocol can parse it. Chat Completions and Responses bodies keep the
  /// gateway's `service` field; [legacyMessageField] additionally mirrors the
  /// message at the top level, as Chat Completions clients of this gateway
  /// have always received it.
  ModelClientResponse _gatewayErrorResponse({
    required ModelTask task,
    required ModelProtocol protocol,
    required int statusCode,
    required String message,
    required String type,
    required String code,
    bool legacyMessageField = false,
  }) {
    final body = protocol.errorBody(message: message, type: type, code: code);
    if (protocol != ModelProtocol.messages) {
      body['service'] = task.serviceKey;
      if (legacyMessageField && protocol == ModelProtocol.chatCompletions) {
        body['message'] = message;
      }
    }
    return ModelClientResponse(
      statusCode: statusCode,
      headers: const {'content-type': 'application/json'},
      bodyBytes: utf8.encode(jsonEncode(body)),
    );
  }

  /// Resolves a port for [task] from the service locator.
  Future<int?> _lookupServicePort(ModelTask task, String? modelId) {
    return _serviceLocator.getServicePort(task.serviceKey, modelId: modelId);
  }

  /// Wraps the upstream stream with token-counting instrumentation.
  Stream<List<int>> _createMonitoredStream({
    required LlmMetrics? metrics,
    required ModelProtocol protocol,
    required Stream<List<int>> stream,
    required Stopwatch startStopwatch,
    required DateTime requestStartTime,
  }) {
    bool firstTokenReceived = false;
    int totalTokenCount = 0;
    DateTime? lastReportTime;
    int tokensSinceLastReport = 0;
    final buffer = StringBuffer();
    const reportIntervalMs = 1000;
    const minTokensForReport = 10;

    return stream.transform(
      StreamTransformer<List<int>, List<int>>.fromHandlers(
        handleData: (data, sink) {
          final parseResult = parseStreamUsage(protocol, data, buffer);
          var tokens = parseResult.incrementalTokens;
          final absoluteCompletionTokens = parseResult.absoluteCompletionTokens;
          if (absoluteCompletionTokens != null) {
            if (absoluteCompletionTokens > totalTokenCount) {
              tokens += absoluteCompletionTokens - totalTokenCount;
              totalTokenCount = absoluteCompletionTokens;
            }
          } else {
            totalTokenCount += tokens;
          }
          tokensSinceLastReport += tokens;

          final now = DateTime.now();
          if (!firstTokenReceived && (tokens > 0 || parseResult.hasContent)) {
            firstTokenReceived = true;
            metrics?.setFirstToken(now);
            lastReportTime = now;
          }
          if (lastReportTime != null &&
              tokensSinceLastReport >= minTokensForReport) {
            final elapsed = now.difference(lastReportTime!);
            if (elapsed.inMilliseconds >= reportIntervalMs) {
              final tps =
                  tokensSinceLastReport / max(1, elapsed.inMilliseconds) * 1000;
              metrics?.setTokenPerSecond(tps);
              lastReportTime = now;
              tokensSinceLastReport = 0;
            }
          }
          sink.add(data);
        },
        handleError: (error, stackTrace, sink) {
          metrics?.failed(error.toString());
          sink.addError(error, stackTrace);
        },
        handleDone: (sink) {
          startStopwatch.stop();
          metrics?.completed(totalTokenCount);
          sink.close();
        },
      ),
    );
  }

  /// Distinct resolution warnings already logged by this client.
  ///
  /// Resolution runs on every request, so an ambiguous identifier would
  /// otherwise flood the log; each distinct message is written once.
  final Set<String> _loggedResolutionWarnings = <String>{};

  /// Upper bound for [_loggedResolutionWarnings] so a client sending many
  /// distinct identifiers cannot grow it without limit.
  static const int _maxLoggedResolutionWarnings = 256;

  bool _matchesRegisteredAppModel(String identifier) {
    final locator = _serviceLocator;
    if (locator is! AppModelStore) return false;
    final candidates = modelIdentifierCandidates(identifier);
    return (locator as AppModelStore).appModels.any(
      (model) =>
          candidates.contains(model.id) ||
          candidates.contains(model.name) ||
          (model.alias.isNotEmpty && candidates.contains(model.alias)),
    );
  }

  Future<LlmModelInfo?> _resolveModel(String identifier) async {
    final models = await _serviceLocator.getLlmModelList();
    // Layered resolution (see [resolveModelIdentifier]): exact id first, then
    // first-party alias / name, then app models, so an app-registered id /
    // alias / name can never override a first-party model. The chat model list
    // exposes ids shaped like `alias (name)`, which the resolver also accepts.
    var resolution = resolveModelIdentifier(models, identifier);
    final matched = resolution.model;
    if (matched != null &&
        matched.isMediaGeneration &&
        matched.id != identifier) {
      // Keep inference models addressable when a media registration reuses their name.
      final inferenceMatch = resolveModelIdentifier(
        models.where((model) => !model.isMediaGeneration).toList(),
        identifier,
      );
      if (inferenceMatch.found) resolution = inferenceMatch;
    }
    for (final warning in resolution.warnings) {
      if (_loggedResolutionWarnings.length >= _maxLoggedResolutionWarnings) {
        _loggedResolutionWarnings.clear();
      }
      if (_loggedResolutionWarnings.add(warning)) {
        requestLogger.warning('ModelKit model resolution: $warning');
      }
    }
    return resolution.model;
  }

  String? _extractModelName(List<int>? body) {
    if (body == null || body.isEmpty) return null;
    try {
      final bodyString = utf8.decode(body);
      final json = jsonDecode(bodyString) as Map<String, dynamic>;
      return json['model'] as String?;
    } catch (_) {
      return null;
    }
  }

  String? _extractBaseUrl(List<int>? body) {
    if (body == null || body.isEmpty) return null;
    try {
      final bodyString = utf8.decode(body);
      final json = jsonDecode(bodyString) as Map<String, dynamic>;
      return json['base_url'] as String?;
    } catch (_) {
      return null;
    }
  }

  int? _extractTokenCountFromResponse(List<int> bytes) {
    try {
      final text = utf8.decode(bytes);
      final json = jsonDecode(text) as Map<String, dynamic>;
      final usage = json['usage'] as Map<String, dynamic>?;
      if (usage != null) {
        final totalTokens = usage['total_tokens'];
        if (totalTokens is int) return totalTokens;
        final completionTokens = usage['completion_tokens'];
        if (completionTokens is int) return completionTokens;
        // The usage of the decision model (/v1/systemone) uses input_tokens / output_tokens.
        final inputTokens = usage['input_tokens'];
        final outputTokens = usage['output_tokens'];
        if (inputTokens is int) {
          return inputTokens + (outputTokens is int ? outputTokens : 0);
        }
      }
    } catch (_) {
      // ignore
    }
    return null;
  }

  Uri _buildUri(
    Uri baseUri,
    String path,
    Map<String, String>? queryParameters, {
    required ModelTask task,
    ModelProtocol protocol = ModelProtocol.chatCompletions,
  }) {
    // A base URL that already points at the chat completions endpoint would
    // otherwise be used verbatim; for Responses / Messages requests it has to
    // be reduced to its API root first.
    final basePath = protocol == ModelProtocol.chatCompletions
        ? baseUri.path
        : _stripChatCompletionsSuffix(baseUri.path);
    final joinedPath = _resolveUpstreamPath(basePath, path, task);
    return baseUri.replace(
      path: joinedPath,
      queryParameters: (queryParameters == null || queryParameters.isEmpty)
          ? null
          : queryParameters,
    );
  }

  /// Removes a trailing `/chat/completions` from [path] (and a trailing slash).
  String _stripChatCompletionsSuffix(String path) {
    final normalized = _normalizeBasePath(path);
    const suffix = '/chat/completions';
    if (normalized.endsWith(suffix)) {
      return normalized.substring(0, normalized.length - suffix.length);
    }
    return normalized;
  }

  void _applyRequestHeaders(
    HttpClientRequest request,
    Map<String, String>? headers, {
    bool stripAuth = false,
    bool stripApiKeyHeaders = false,
  }) {
    if (headers == null) return;
    headers.forEach((name, value) {
      final lowerName = name.toLowerCase();
      if (_isHopByHopHeader(lowerName) ||
          lowerName == RegisteredModelRelay.progressHeader ||
          lowerName == 'host' ||
          lowerName == 'content-length' ||
          (stripAuth && lowerName == 'authorization') ||
          (stripApiKeyHeaders &&
              (lowerName == 'x-api-key' || lowerName == 'api-key'))) {
        return;
      }
      request.headers.set(name, value, preserveHeaderCase: true);
    });
  }

  /// Applies the gateway-owned credentials and protocol headers to a request
  /// sent to a remote upstream.
  ///
  /// Chat Completions keeps its historical behavior: `Authorization: Bearer`
  /// only. For the other protocols [route] decides between `Authorization`,
  /// `x-api-key` or both. Anthropic Messages additionally requires an
  /// `anthropic-version` header, defaulted when the client did not send one.
  void _applyRemoteCredentials(
    HttpClientRequest request, {
    required String? apiKey,
    required ProtocolRoute route,
    required ModelProtocol protocol,
    required Map<String, String>? inboundHeaders,
  }) {
    if (apiKey != null && apiKey.isNotEmpty) {
      final auth = route.auth;
      if (auth == UpstreamAuth.bearer || auth == UpstreamAuth.both) {
        request.headers.set(
          'Authorization',
          'Bearer $apiKey',
          preserveHeaderCase: true,
        );
      }
      if (auth == UpstreamAuth.xApiKey || auth == UpstreamAuth.both) {
        request.headers.set('x-api-key', apiKey, preserveHeaderCase: true);
      }
    }

    if (protocol == ModelProtocol.messages) {
      final clientSentVersion =
          inboundHeaders?.keys.any(
            (name) => name.toLowerCase() == 'anthropic-version',
          ) ??
          false;
      if (!clientSentVersion) {
        request.headers.set(
          'anthropic-version',
          _defaultAnthropicVersion,
          preserveHeaderCase: true,
        );
      }
    }

    route.headers.forEach((name, value) {
      request.headers.set(name, value, preserveHeaderCase: true);
    });
  }

  Map<String, String> _sanitizeResponseHeaders(HttpHeaders headers) {
    final result = <String, String>{};
    headers.forEach((name, values) {
      final lowerName = name.toLowerCase();
      if (_isHopByHopHeader(lowerName) ||
          lowerName == RegisteredModelRelay.progressHeader ||
          lowerName == 'content-length' ||
          lowerName == 'content-encoding') {
        return;
      }
      result[name] = values.join(',');
    });
    return result;
  }

  bool _isHopByHopHeader(String name) {
    switch (name) {
      case 'connection':
      case 'keep-alive':
      case 'proxy-authenticate':
      case 'proxy-authorization':
      case 'te':
      case 'trailers':
      case 'transfer-encoding':
      case 'upgrade':
        return true;
    }
    return false;
  }

  String _resolveUpstreamPath(
    String basePath,
    String requestPath,
    ModelTask task,
  ) {
    final normalizedBase = _normalizeBasePath(basePath);
    final normalizedRequest = _normalizeRequestPath(requestPath);
    final defaultEndpoint = task.defaultEndpoint;

    if (_isCompleteEndpointPath(normalizedBase, defaultEndpoint)) {
      return normalizedBase;
    }

    if (_extractTrailingVersionSegment(normalizedBase) != null) {
      final requestSuffix = _stripLeadingVersionSegment(normalizedRequest);
      if (_isEmptyRequestPath(normalizedRequest) ||
          requestSuffix != normalizedRequest) {
        final normalizedSuffix = _normalizeEndpointSuffix(
          requestSuffix,
          defaultEndpoint,
        );
        if (normalizedSuffix != null) {
          return '$normalizedBase$normalizedSuffix';
        }
      }
    } else if (normalizedBase.isEmpty) {
      final normalizedSuffix = _normalizeEndpointSuffix(
        normalizedRequest,
        defaultEndpoint,
      );
      final requestVersion = _extractLeadingVersionSegment(normalizedRequest);
      if (normalizedSuffix != null) {
        final versionPrefix = requestVersion ?? '/v1';
        return '$versionPrefix$normalizedSuffix';
      }
    } else if (normalizedBase.isNotEmpty) {
      final requestVersion = _extractLeadingVersionSegment(normalizedRequest);
      final requestSuffix = requestVersion != null
          ? _stripLeadingVersionSegment(normalizedRequest)
          : normalizedRequest;
      final normalizedSuffix = _normalizeEndpointSuffix(
        requestSuffix,
        defaultEndpoint,
      );
      if (normalizedSuffix != null) {
        final versionPrefix = requestVersion ?? '/v1';
        return '$normalizedBase$versionPrefix$normalizedSuffix';
      }
    }

    return _joinPaths(normalizedBase, normalizedRequest);
  }

  String _joinPaths(String basePath, String path) {
    if (basePath.endsWith('/')) {
      return '${basePath.substring(0, basePath.length - 1)}$path';
    }
    return '$basePath$path';
  }

  String _normalizeBasePath(String path) {
    if (path.isEmpty || path == '/') return '';
    return path.endsWith('/') ? path.substring(0, path.length - 1) : path;
  }

  String _normalizeRequestPath(String path) {
    if (path.isEmpty || path == '/') return '/';
    return path.startsWith('/') ? path : '/$path';
  }

  bool _isEmptyRequestPath(String path) => path == '/';

  bool _isCompleteEndpointPath(String basePath, String endpoint) {
    return basePath == endpoint || basePath.endsWith(endpoint);
  }

  String? _extractTrailingVersionSegment(String path) {
    if (path.isEmpty) return null;
    final segments = Uri(path: path).pathSegments;
    if (segments.isEmpty) return null;
    final lastSegment = segments.last;
    return _isVersionSegment(lastSegment) ? '/$lastSegment' : null;
  }

  String? _extractLeadingVersionSegment(String path) {
    final segments = Uri(path: path).pathSegments;
    if (segments.isEmpty) return null;
    final firstSegment = segments.first;
    return _isVersionSegment(firstSegment) ? '/$firstSegment' : null;
  }

  String _stripLeadingVersionSegment(String path) {
    final segments = Uri(path: path).pathSegments;
    if (segments.isEmpty || !_isVersionSegment(segments.first)) {
      return path;
    }
    if (segments.length == 1) return '/';
    return '/${segments.skip(1).join('/')}';
  }

  bool _isVersionSegment(String segment) {
    return RegExp(r'^v\d+$').hasMatch(segment);
  }

  String? _normalizeEndpointSuffix(String path, String? defaultEndpoint) {
    if (_isEmptyRequestPath(path)) return defaultEndpoint;
    final pathWithoutVersion = _stripLeadingVersionSegment(path);
    if (_isEmptyRequestPath(pathWithoutVersion)) return defaultEndpoint;
    return pathWithoutVersion;
  }

  List<int>? _rewriteRequestBodyModel(
    List<int>? body, {
    required LlmModelInfo? resolvedModel,
    required String? upstreamModel,
  }) {
    if (body == null ||
        body.isEmpty ||
        resolvedModel == null ||
        !resolvedModel.isRemote ||
        upstreamModel == null ||
        upstreamModel.isEmpty) {
      return body;
    }
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) return body;
      if (decoded['model'] == upstreamModel) return body;
      decoded['model'] = upstreamModel;
      return utf8.encode(jsonEncode(decoded));
    } catch (_) {
      return body;
    }
  }

  /// Compatibility shim for "thinking-mode" models that require
  /// `reasoning_content` to be replayed on assistant messages carrying
  /// `tool_calls`.
  ///
  /// Some providers (currently DeepSeek V4+, Xiaomi MiMo V2.5+) reject
  /// multi-turn requests with `400 The reasoning_content in the thinking
  /// mode must be passed back to the API.` whenever an assistant message
  /// containing `tool_calls` is missing the `reasoning_content` from the
  /// turn that produced those tool calls. Most OpenAI-compatible clients
  /// (e.g. `@ai-sdk/openai`) silently drop the field on the way in and
  /// never replay it. This gateway-level shim injects an empty
  /// `reasoning_content` so the upstream validator passes; the previous
  /// turn's chain-of-thought context is lost but multi-turn tool calling
  /// keeps working.
  ///
  /// Family matching is governed by [_reasoningContentFamilies] — version
  /// numbers compare numerically, so any future same-family release
  /// (e.g. `deepseek-v5`, `MiMo-V3`) inherits the rule automatically.
  /// Scoped to [ModelTask.chat].
  List<int>? _injectReasoningContentPlaceholder(
    List<int>? body, {
    required ModelTask task,
    required String? modelName,
  }) {
    if (body == null || body.isEmpty) return body;
    if (task != ModelTask.chat) return body;
    if (modelName == null || !_requiresReasoningContentReplay(modelName)) {
      return body;
    }
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) return body;
      final messages = decoded['messages'];
      if (messages is! List) return body;

      var mutated = false;
      for (final message in messages) {
        if (message is! Map) continue;
        if (message['role'] != 'assistant') continue;
        final toolCalls = message['tool_calls'];
        if (toolCalls is! List || toolCalls.isEmpty) continue;
        final existing = message['reasoning_content'];
        if (existing is String && existing.isNotEmpty) continue;
        message['reasoning_content'] = '';
        mutated = true;
      }

      if (!mutated) return body;
      return utf8.encode(jsonEncode(decoded));
    } catch (_) {
      return body;
    }
  }

  /// Replaces explicit `"content": null` with `""` on assistant messages that
  /// carry `tool_calls`. Some upstream providers (notably QWen/DashScope)
  /// reject 400 when `content` is null even though `tool_calls` is present.
  List<int>? _normalizeNullContentInToolCallMessages(
    List<int>? body, {
    required ModelTask task,
  }) {
    if (body == null || body.isEmpty) return body;
    if (task != ModelTask.chat) return body;
    try {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) return body;
      final messages = decoded['messages'];
      if (messages is! List) return body;

      var mutated = false;
      for (final message in messages) {
        if (message is! Map) continue;
        if (message['role'] != 'assistant') continue;
        final toolCalls = message['tool_calls'];
        if (toolCalls is! List || toolCalls.isEmpty) continue;
        if (message.containsKey('content') && message['content'] == null) {
          message['content'] = '';
          mutated = true;
        }
      }

      if (!mutated) return body;
      return utf8.encode(jsonEncode(decoded));
    } catch (_) {
      return body;
    }
  }

  /// Model families that enforce the thinking-mode `reasoning_content`
  /// replay contract. To extend coverage, add another entry here.
  static final List<_ReasoningContentFamily> _reasoningContentFamilies = [
    // DeepSeek V4 and above: deepseek-v4, deepseek-v4-pro, deepseek-v4-flash,
    // and any future v5 / v6 / v4.x release.
    _ReasoningContentFamily(
      pattern: RegExp(r'deepseek-v(\d+)(?:\.(\d+))?', caseSensitive: false),
      minVersion: const [4],
    ),
    // Xiaomi MiMo V2.5 and above: MiMo-V2.5, MiMo-V2.6, MiMo-V3, MiMo-V4, ...
    _ReasoningContentFamily(
      pattern: RegExp(r'mimo-v(\d+)(?:\.(\d+))?', caseSensitive: false),
      minVersion: const [2, 5],
    ),
  ];

  static bool _requiresReasoningContentReplay(String modelName) {
    for (final family in _reasoningContentFamilies) {
      final match = family.pattern.firstMatch(modelName);
      if (match == null) continue;
      final major = int.tryParse(match.group(1) ?? '');
      if (major == null) continue;
      final minor = int.tryParse(match.group(2) ?? '0') ?? 0;
      if (_compareVersionParts([major, minor], family.minVersion) >= 0) {
        return true;
      }
    }
    return false;
  }

  /// Element-wise numeric comparison padding the shorter list with zeros
  /// (so `[3]` reads as `[3, 0]` and `[2, 5]` outranks `[2]`).
  static int _compareVersionParts(List<int> a, List<int> b) {
    final length = a.length > b.length ? a.length : b.length;
    for (var i = 0; i < length; i++) {
      final av = i < a.length ? a[i] : 0;
      final bv = i < b.length ? b[i] : 0;
      if (av != bv) return av.compareTo(bv);
    }
    return 0;
  }

  _NormalizedError? _normalizeContextSizeError(
    List<int> bytes,
    int statusCode,
  ) {
    if (bytes.isEmpty) return null;
    try {
      final body = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      if (body is! Map<String, dynamic>) return null;

      final error = body['error'];
      String? message;
      int? nPromptTokens;
      int? nCtx;
      bool matched = false;

      if (error is Map<String, dynamic>) {
        final type = error['type'] as String?;
        final code = error['code'];
        final codeStr = code is String ? code : (code is int ? '$code' : null);
        message = error['message'] as String?;
        final status = error['status'] as String?;
        nPromptTokens = error['n_prompt_tokens'] as int?;
        nCtx = error['n_ctx'] as int?;

        if (type == 'exceed_context_size_error') {
          matched = true;
        } else if (codeStr == 'context_length_exceeded') {
          matched = true;
        } else if (status == 'INVALID_ARGUMENT' &&
            message != null &&
            _isContextSizeMessage(message)) {
          matched = true;
        } else if (type == 'invalid_request_error' &&
            message != null &&
            _isContextSizeMessage(message)) {
          matched = true;
        } else if (message != null && _isContextSizeMessage(message)) {
          matched = true;
        }
      } else if (error is String && _isContextSizeMessage(error)) {
        message = error;
        matched = true;
      }

      if (!matched) return null;

      if (nPromptTokens == null || nCtx == null) {
        final extracted = _extractTokenCounts(message, nPromptTokens, nCtx);
        nPromptTokens ??= extracted.requested;
        nCtx ??= extracted.limit;
      }

      final userMessage = (nPromptTokens != null && nCtx != null)
          ? "This model's maximum context length is $nCtx tokens. "
                "However, your messages resulted in $nPromptTokens tokens. "
                "Please reduce the length of the messages."
          : message ?? 'The request exceeds the available context size.';

      final normalized = {
        'error': {
          'message': userMessage,
          'type': 'context_length_exceeded',
          'code': 'context_length_exceeded',
          // ignore: use_null_aware_elements
          if (nPromptTokens != null) 'n_prompt_tokens': nPromptTokens,
          // ignore: use_null_aware_elements
          if (nCtx != null) 'n_ctx': nCtx,
        },
      };
      return _NormalizedError(
        statusCode: 400,
        bodyBytes: utf8.encode(jsonEncode(normalized)),
      );
    } catch (_) {
      return null;
    }
  }

  static final _contextSizePatterns = [
    RegExp(
      r'exceeds?\s+the\s+available\s+context\s+size',
      caseSensitive: false,
    ),
    RegExp(
      r'input\s+is\s+larger\s+than\s+the\s+max\s+context\s+size',
      caseSensitive: false,
    ),
    RegExp(r'context\s+size\s+has\s+been\s+exceeded', caseSensitive: false),
    RegExp(
      r"maximum\s+context\s+length\s+is\s+\d+\s+tokens",
      caseSensitive: false,
    ),
    RegExp(r'exceeds?\s+the\s+context\s+window', caseSensitive: false),
    RegExp(r'exceed\s+context\s+window', caseSensitive: false),
    RegExp(
      r'requested\s+tokens.*exceed\s+context\s+window',
      caseSensitive: false,
    ),
    RegExp(r'prompt\s+is\s+too\s+long', caseSensitive: false),
    RegExp(r'exceed\s+context\s+limit', caseSensitive: false),
    RegExp(
      r'input\s+token\s+count\s*\(\d+\)\s*exceeds\s+the\s+maximum\s+number\s+of\s+tokens\s+allowed',
      caseSensitive: false,
    ),
    RegExp(
      r'keep\s+the\s+first\s+\d+\s+tokens\s+when\s+context\s+the\s+overflows',
      caseSensitive: false,
    ),
    RegExp(
      r'tokens\s+to\s+keep\s+from\s+the\s+initial\s+prompt\s+is\s+greater\s+than\s+the\s+context\s+length',
      caseSensitive: false,
    ),
    RegExp(r'token.{0,20}limit.{0,20}exceed', caseSensitive: false),
  ];

  bool _isContextSizeMessage(String message) {
    return _contextSizePatterns.any((p) => p.hasMatch(message));
  }

  static final _tokenCountPatterns = [
    RegExp(
      r'maximum\s+context\s+length\s+is\s+(\d+)\s+tokens.*?(\d+)\s+tokens',
      caseSensitive: false,
    ),
    RegExp(
      r'request\s*\((\d+)\s*tokens?\).*?context\s+size\s*\((\d+)\s*tokens?\)',
      caseSensitive: false,
    ),
    RegExp(
      r'prompt\s+is\s+too\s+long:\s*(\d+)\s*tokens?\s*>\s*(\d+)',
      caseSensitive: false,
    ),
    RegExp(
      r'exceed\s+context\s+limit:\s*(\d+)\s*\+\s*\d+\s*>\s*(\d+)',
      caseSensitive: false,
    ),
    RegExp(
      r'input\s+token\s+count\s*\((\d+)\).*?tokens\s+allowed\s*\((\d+)\)',
      caseSensitive: false,
    ),
    RegExp(
      r'keep\s+the\s+first\s+(\d+)\s+tokens.*?context\s+length\s+of\s+(?:only\s+)?(\d+)\s+tokens',
      caseSensitive: false,
    ),
  ];

  _TokenCountResult _extractTokenCounts(
    String? message,
    int? existingRequested,
    int? existingLimit,
  ) {
    if (existingRequested != null && existingLimit != null) {
      return _TokenCountResult(
        requested: existingRequested,
        limit: existingLimit,
      );
    }
    if (message == null || message.isEmpty) {
      return _TokenCountResult(
        requested: existingRequested,
        limit: existingLimit,
      );
    }
    for (final pattern in _tokenCountPatterns) {
      final match = pattern.firstMatch(message);
      if (match != null && match.groupCount >= 2) {
        final g1 = int.tryParse(match.group(1) ?? '');
        final g2 = int.tryParse(match.group(2) ?? '');
        if (g1 != null && g2 != null) {
          if (pattern == _tokenCountPatterns[0]) {
            return _TokenCountResult(
              requested: existingRequested ?? g2,
              limit: existingLimit ?? g1,
            );
          }
          return _TokenCountResult(
            requested: existingRequested ?? g1,
            limit: existingLimit ?? g2,
          );
        }
      }
    }
    return _TokenCountResult(
      requested: existingRequested,
      limit: existingLimit,
    );
  }

  String _decodeResponseBody(List<int> bytes) {
    if (bytes.isEmpty) return '';
    return utf8.decode(bytes, allowMalformed: true);
  }

  String _truncateForLog(String value) {
    final normalized = value.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (normalized.length <= _errorBodyPreviewLimit) return normalized;
    return '${normalized.substring(0, _errorBodyPreviewLimit)}...';
  }
}

class _NormalizedError {
  final int statusCode;
  final List<int> bodyBytes;
  const _NormalizedError({required this.statusCode, required this.bodyBytes});
}

class _TokenCountResult {
  final int? requested;
  final int? limit;
  const _TokenCountResult({this.requested, this.limit});
}

/// Descriptor for a model family that requires `reasoning_content` to be
/// present on assistant messages with `tool_calls`.
///
/// [pattern] must capture the model's numeric version as groups 1 (major)
/// and optionally 2 (minor). [minVersion] is `[major, minor]` (or `[major]`
/// when only the major matters) and is compared numerically; the shim is
/// applied when the parsed version is `>= minVersion`.
class _ReasoningContentFamily {
  const _ReasoningContentFamily({
    required this.pattern,
    required this.minVersion,
  });

  final RegExp pattern;
  final List<int> minVersion;
}
