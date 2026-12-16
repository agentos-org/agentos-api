import 'dart:convert';
import 'dart:io' show Directory;

import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../locator.dart';
import '../../middleware.dart';
import '../../services/modelkit/app_model_id.dart';
import '../../services/modelkit/model_client.dart';
import '../../services/modelkit/custom_model_endpoint.dart';
import '../../services/modelkit/registered_media_relay.dart';
import '../../services/modelkit/registered_realtime_relay.dart';
import '../../services/modelkit/agent_responses_transport.dart';
import '../../services/modelkit/model_list_guard.dart';
import '../../services/modelkit/model_protocol.dart';
import '../../services/appkit/appkit_service.dart';

/// Request error of the app model write APIs: carries an HTTP status code, which each handler converts uniformly into a JSON response.
class _AppModelRequestException implements Exception {
  const _AppModelRequestException(this.status, this.message);

  final int status;
  final String message;

  @override
  String toString() => '_AppModelRequestException($status): $message';
}

/// ModelKit Controller
///
/// Task-oriented gateway controller, including HTTP inference and Realtime.
/// Vision-language models live
/// behind `/chat` and are identified by `capabilities.vision = true` on the
/// resolved model.
class ModelKitController {
  /// Creates a [ModelKitController].
  ///
  /// [kernelFuture] Future that resolves to KernelService for metrics tracking.
  /// [client] Optional [ModelClient] instance (created automatically if not
  /// provided).
  /// [appKitService] is used to resolve the Bearer token to the caller's bundleId;
  /// the `/app-models` write APIs depend on it to verify the caller's identity and model ownership; when it is missing these write APIs
  /// reject everything (fail closed).
  ModelKitController({
    required Future<KernelService?> kernelFuture,
    ModelClient? client,
    AppKitService? appKitService,
    String? modelJobDirectory,
  }) : _client = client ?? ModelClient(kernelFuture: kernelFuture),
       _appKitService = appKitService {
    _media = RegisteredMediaRelay(
      _client.serviceLocator,
      Directory(modelJobDirectory ?? '.data/modelkit'),
    );
    _realtime = RegisteredRealtimeRelay(_client.serviceLocator);
    appKitService?.addSubscriptionCleanup(_media.close);
    appKitService?.addSubscriptionCleanup(_realtime.close);
  }

  late final RegisteredMediaRelay _media;
  late final RegisteredRealtimeRelay _realtime;

  final ModelClient _client;
  final AppKitService? _appKitService;

  /// Tail of the serialization queue for app model writes.
  ///
  /// Reading `appModels` from the storage layer and `addAppModel`/`updateAppModel` are not atomic,
  /// so concurrent registrations with the same id could "both read nothing -> both append" and create duplicates; therefore write operations
  /// must be queued inside the same controller.
  Future<void> _appModelWriteTail = Future<void>.value();

  /// Backing client (exposed for compatibility shims).
  ModelClient get client => _client;

  Router get router {
    final router = Router();

    router.get('/models', _listModels);
    router.post(
      '/agent/responses/v1/chat/completions',
      (Request r) => sendAgentResponses(r, _client),
    );

    router.get('/chat/models', _listChatModels);
    router.get('/chat/models/', _listChatModels);
    router.get('/chat/v1/models', _listChatModels);
    router.get('/chat/v1/models/', _listChatModels);

    // App model registration API
    router.get('/app-models', _listAppModels);
    router.post('/app-models', _registerAppModel);
    router.put('/app-models/<id>', _updateAppModel);
    router.delete('/app-models/<id>', _unregisterAppModel);
    router.post('/app-models/<id>/toggle', _toggleAppModel);

    final realtime = CustomModelEndpoint.realtime;
    router.all('/${realtime.task}${realtime.path}', _realtime.handle);
    for (final endpoint in CustomModelEndpoint.values.where((e) => e.isMedia)) {
      router.all(endpoint.path, _media.handle);
      router.all('${endpoint.path}/<tail|.*>', _media.handle);
    }
    _registerForwardRoutes(router, ModelTask.chat);
    _registerForwardRoutes(router, ModelTask.embedding);
    _registerForwardRoutes(router, ModelTask.asr);
    _registerForwardRoutes(router, ModelTask.tts);
    _registerForwardRoutes(router, ModelTask.decision);

    return router;
  }

  void _registerForwardRoutes(Router router, ModelTask task) {
    final prefix = task.wireName;
    router.all('/$prefix', _createDefaultForward(task));
    router.all('/$prefix/', _createDefaultForward(task));
    router.all('/$prefix/<path|.*>', _createForward(task));
  }

  Handler _createDefaultForward(ModelTask task) {
    return (Request request) => _proxy(request, task: task, path: '/');
  }

  Handler _createForward(ModelTask task) {
    return (Request request) async {
      final path = request.params['path'] ?? '';
      return _proxy(request, task: task, path: '/$path');
    };
  }

  List<String> _catalogEndpoints(LlmModelInfo model, ModelTask task) {
    if (model.modelEndpoints.isNotEmpty) return model.modelEndpoints;
    final endpoint = switch (task) {
      ModelTask.chat
          when model.source == LlmModelSource.platform &&
              model.provider == 'anthropic' =>
        CustomModelEndpoint.messages,
      ModelTask.chat => CustomModelEndpoint.chat,
      ModelTask.embedding => CustomModelEndpoint.embeddings,
      ModelTask.asr => CustomModelEndpoint.transcriptions,
      ModelTask.tts => CustomModelEndpoint.speech,
      ModelTask.decision => CustomModelEndpoint.systemone,
      ModelTask.realtime => CustomModelEndpoint.realtime,
      ModelTask.image || ModelTask.video || ModelTask.music => null,
    };
    return endpoint == null ? const [] : [endpoint.path];
  }

  /// Lists models in the **task-oriented ModelKit wire schema**.
  ///
  /// Each entry carries a ModelKit `task`,
  /// `input` / `output` modality wire names, and a `capabilities` block.
  Future<Response> _listModels(Request request) async {
    try {
      final models = await _client.serviceLocator.getLlmModelList();
      final availableModels = <Map<String, dynamic>>[];

      for (final model in models) {
        if (!await _isModelAvailable(model)) continue;

        final task = _resolveTask(model);
        if (task == null) continue;

        availableModels.add(<String, dynamic>{
          'id': model.id,
          'name': model.name,
          'alias': model.alias,
          'description': model.description,
          'task': task.wireName,
          'modelEndpoints': _catalogEndpoints(model, task),
          if (model.hasDeclaredEndpoint) ...{
            'provider': model.provider,
            'endpointProtocol': model.endpointProtocol,
          } else if (model.source == LlmModelSource.platform &&
              task == ModelTask.chat &&
              model.provider == 'anthropic')
            'endpointProtocol': CustomModelEndpoint.messages.path,
          'input': model.inputModalities.isNotEmpty
              ? model.inputModalities
              : _defaultInputs(task, vision: model.vision),
          'output': model.outputModalities.isNotEmpty
              ? model.outputModalities
              : _defaultOutputs(task),
          'capabilities': {
            'vision': model.vision,
            'tool_call': model.toolCall,
            'stream': model.stream,
            'reasoning': model.reasoning,
          },
          if (model.contextWindowSize != null)
            'contextWindowSize': model.contextWindowSize,
          if (model.effectiveMaxOutputTokens != null)
            'maxOutputTokens': model.effectiveMaxOutputTokens,
          'isRemote': model.isRemote,
          'isCustom': model.isCustom,
          // Mutually exclusive source classification: local / platform / custom / app.
          // Consumers should read it first instead of deriving it from the booleans above.
          'source': model.source.wireName,
          if (model.isAppModel) 'isAppModel': true,
          if (model.appBundleId != null) 'appBundleId': model.appBundleId,
          if (model.isAppModel && (model.appName ?? '').isNotEmpty)
            'appName': model.appName,
          // Only system models carry the server's billing fields (`billingType`, `cardName`, `planNameZh`,
          // `planNameEn`); a benefit card model stays `platform` and `cardName` tells which card it belongs to.
          ...model.billingJson,
        });
      }

      return Response.ok(
        jsonEncode(availableModels),
        headers: const {'content-type': 'application/json'},
      );
    } on Exception catch (error) {
      return Response(502, body: 'Model list error: $error');
    }
  }

  /// Lists models in the **llama.cpp combined wire schema** used by
  /// `/chat/v1/models` and `/chat/models`.
  ///
  /// The payload mirrors what llama.cpp emits (an OpenAI-style `object`/`data` block),
  /// but aggregates **all** available models — remote and local, every task — just like `/models`,
  /// instead of only the models loaded by a single llama backend.
  Future<Response> _listChatModels(Request request) async {
    try {
      final models = await _client.serviceLocator.getLlmModelList();
      final created = DateTime.now().millisecondsSinceEpoch ~/ 1000;

      final chatModels = <LlmModelInfo>[];
      for (final model in models) {
        if (!await _isModelAvailable(model)) continue;

        final task = _resolveTask(model);
        if (task == null || task != ModelTask.chat) continue;

        chatModels.add(model);
      }

      // When a menu label (`alias (name)` / `name`) is not unique in the list, the conflicting entries fall back to their real id,
      // otherwise a client sending the label back could only hit the first entry in the list and the other models could not be addressed precisely.
      final menuIds = resolveMenuIds(
        models: chatModels,
        labels: [
          for (final model in chatModels)
            model.hasDeclaredEndpoint ? model.id : _menuModelLabel(model),
        ],
      );

      final openaiData = <Map<String, dynamic>>[
        for (var i = 0; i < chatModels.length; i++)
          <String, dynamic>{
            'id': menuIds[i],
            'aliases': _aliases(chatModels[i]),
            'tags': const <String>[],
            'object': 'model',
            'created': created,
            'owned_by': chatModels[i].provider,
            'meta': <String, dynamic>{
              'modelEndpoints': _catalogEndpoints(
                chatModels[i],
                ModelTask.chat,
              ),
              if (chatModels[i].hasDeclaredEndpoint)
                'endpointProtocol': chatModels[i].endpointProtocol,
              if (chatModels[i].contextWindowSize != null)
                'n_ctx': chatModels[i].contextWindowSize,
            },
          },
      ];

      return Response.ok(
        jsonEncode({'object': 'list', 'data': openaiData}),
        headers: const {'content-type': 'application/json'},
      );
    } on Exception catch (error) {
      return Response(502, body: 'Model list error: $error');
    }
  }

  /// Builds the menu-facing model label that becomes the OpenAI-style `id`.
  ///
  /// Prefers the alias, appending the canonical name as `alias (name)` when the
  /// two differ, and falls back to name then id. Mirrors the desktop client's
  /// `_displayMenuModelLabel` so the `id` it sends back can be resolved by
  /// [ModelClient].
  static String? _menuModelLabel(LlmModelInfo model) {
    final alias = model.alias.trim();
    if (alias.isNotEmpty) {
      final name = model.name.trim();
      if (name.isNotEmpty && name != alias) {
        return '$alias ($name)';
      }
      return alias;
    }
    final name = model.name.trim();
    if (name.isNotEmpty) {
      return name;
    }
    final id = model.id.trim();
    if (id.isNotEmpty) {
      return id;
    }
    return null;
  }

  static List<String> _aliases(LlmModelInfo model) {
    final aliases = <String>[model.name];
    if (model.alias.isNotEmpty && model.alias != model.name) {
      aliases.add(model.alias);
    }
    return aliases;
  }

  /// Prefer [LlmModelInfo.task] (new locators emit it directly); fall back to
  /// inferring from [LlmModelInfo.type] for legacy locators.
  static ModelTask? _resolveTask(LlmModelInfo model) {
    final taskName = model.task;
    if (taskName != null) {
      for (final t in ModelTask.values) {
        if (t.name == taskName) return t;
      }
    }
    return _inferTaskFromModelType(model.type);
  }

  static List<String> _defaultInputs(ModelTask task, {bool vision = false}) {
    switch (task) {
      case ModelTask.chat:
        return vision ? const ['text', 'image'] : const ['text'];
      case ModelTask.realtime:
        return ['text', 'audio', if (vision) 'image'];
      case ModelTask.embedding:
      case ModelTask.image:
      case ModelTask.video:
      case ModelTask.music:
        return const ['text'];
      case ModelTask.asr:
        return const ['audio'];
      case ModelTask.tts:
        return const ['text'];
      case ModelTask.decision:
        return vision ? const ['text', 'image'] : const ['text'];
    }
  }

  static List<String> _defaultOutputs(ModelTask task) {
    switch (task) {
      case ModelTask.realtime:
        return const ['text', 'audio'];
      case ModelTask.chat:
        return const ['text'];
      case ModelTask.embedding:
        return const ['text'];
      case ModelTask.asr:
        return const ['text'];
      case ModelTask.tts:
      case ModelTask.music:
        return const ['audio'];
      case ModelTask.image:
        return const ['image'];
      case ModelTask.video:
        return const ['video'];
      case ModelTask.decision:
        // Kept consistent with architecture.output_modalities of llama.cpp `/v1/models`.
        return const ['decisions'];
    }
  }

  Future<bool> _isModelAvailable(LlmModelInfo model) async {
    if (_resolveTask(model) == ModelTask.realtime) {
      return RegisteredRealtimeRelay.acceptsModel(model);
    }
    if (model.isAppModel && !model.hasDeclaredEndpoint) return false;
    if (model.isRemote) return true;
    final task = _inferTaskFromModelType(model.type);
    if (task == null || task.isMediaGeneration) return false;
    final port = await _client.serviceLocator.getServicePort(
      task.serviceKey,
      modelId: model.id,
    );
    return port != null;
  }

  /// Infers the [ModelTask] from a legacy `LlmModelInfo.type` string.
  ///
  /// Accepts both new task names (`chat`, `embedding`, `asr`, `tts`) and the
  /// legacy IO-oriented identifiers (`textGeneration`, `imageTextToText`,
  /// `audioTextToText`, `textToSpeech`).
  static ModelTask? _inferTaskFromModelType(String modelType) {
    final normalized = modelType.trim().toLowerCase();
    if (normalized.isEmpty) return null;
    // Direct task names
    switch (normalized) {
      case 'chat':
        return ModelTask.chat;
      case 'decision':
      case 'llm_decision':
      case 'systemone':
        return ModelTask.decision;
      case 'embedding':
        return ModelTask.embedding;
      case 'asr':
      case 'audiotexttotext':
      case 'speechtotext':
        return ModelTask.asr;
      case 'tts':
      case 'texttospeech':
        return ModelTask.tts;
      case 'image':
        return ModelTask.image;
      case 'video':
        return ModelTask.video;
      case 'music':
        return ModelTask.music;
      case 'realtime':
        return ModelTask.realtime;
    }
    if (normalized.contains('embedding')) return ModelTask.embedding;
    if (normalized.contains('speech') || normalized.contains('tts')) {
      return ModelTask.tts;
    }
    if (normalized.contains('asr') || normalized.contains('audio')) {
      return ModelTask.asr;
    }
    if (normalized.contains('vision') ||
        normalized.contains('image') ||
        normalized.contains('text')) {
      return ModelTask.chat;
    }
    return null;
  }

  Future<Response> _proxy(
    Request request, {
    required ModelTask task,
    required String path,
  }) async {
    try {
      final bodyBytes = await _readBodyBytes(request);
      final isStream = _detectStreamRequest(request, bodyBytes);

      final response = await _client.send(
        task: task,
        method: request.method,
        path: path,
        queryParameters: request.url.queryParameters,
        headers: request.headers,
        body: bodyBytes,
        streamResponse: isStream,
      );

      if (response.bodyStream != null) {
        return Response(
          response.statusCode,
          body: response.bodyStream,
          headers: response.headers,
          context: const {'shelf.io.buffer_output': false},
        );
      }

      final responseBody = _postProcessResponse(task, path, response.bodyBytes);
      return Response(
        response.statusCode,
        body: responseBody,
        headers: response.headers,
      );
    } on Exception catch (error) {
      final protocol = task == ModelTask.chat
          ? detectModelProtocol(path)
          : ModelProtocol.chatCompletions;
      if (protocol == ModelProtocol.chatCompletions) {
        return Response(502, body: 'Model proxy error: $error');
      }
      // Responses / Messages SDKs expect their native JSON error shape.
      return Response(
        502,
        body: jsonEncode(
          protocol.errorBody(
            message: 'Model proxy error: $error',
            type: 'server_error',
            code: 'backend_unavailable',
          ),
        ),
        headers: const {'content-type': 'application/json'},
      );
    }
  }

  bool _detectStreamRequest(Request request, List<int>? bodyBytes) {
    final accept = request.headers['accept'] ?? '';
    if (accept.contains('text/event-stream')) return true;
    if (bodyBytes != null && bodyBytes.isNotEmpty) {
      try {
        final bodyString = String.fromCharCodes(bodyBytes);
        if (bodyString.contains('"stream":true') ||
            bodyString.contains('"stream": true')) {
          return true;
        }
      } catch (_) {
        // ignore
      }
    }
    return false;
  }

  /// Post-processes TTS voices response by stripping filesystem paths from
  /// the upstream `qwen3-tts-server` model keys.
  List<int>? _postProcessResponse(
    ModelTask task,
    String path,
    List<int>? bodyBytes,
  ) {
    if (task != ModelTask.tts ||
        !path.contains('audio/voices') ||
        bodyBytes == null ||
        bodyBytes.isEmpty) {
      return bodyBytes;
    }
    try {
      final text = utf8.decode(bodyBytes);
      final json = jsonDecode(text);
      if (json is! Map<String, dynamic>) return bodyBytes;
      final normalized = <String, dynamic>{};
      for (final entry in json.entries) {
        final key = entry.key;
        final sep = key.lastIndexOf('/');
        final backslash = key.lastIndexOf('\\');
        final lastSep = sep > backslash ? sep : backslash;
        final basename = lastSep >= 0 ? key.substring(lastSep + 1) : key;
        normalized[basename] = entry.value;
      }
      return utf8.encode(jsonEncode(normalized));
    } catch (_) {
      return bodyBytes;
    }
  }

  // ===========================================================================
  // App model registration API
  // ===========================================================================

  /// List the models registered by all third-party apps
  Future<Response> _listAppModels(Request request) async {
    try {
      final models = _getAppModelsFromStore();
      return Response.ok(
        jsonEncode(models.map((m) => m.toJson()).toList()),
        headers: const {'content-type': 'application/json'},
      );
    } on Exception catch (error) {
      return Response(500, body: 'App models list error: $error');
    }
  }

  /// Third-party app registers a model
  ///
  /// Requires an AppKit Bearer token. The model belongs to the bundleId that the token maps to:
  /// - `appBundleId` in the body may be omitted; if provided it must match the token, otherwise 403;
  ///   the bundleId that the token maps to must match `[A-Za-z0-9._-]{1,128}`, otherwise 400;
  /// - the model id is a 12-character hashid generated by the gateway from `bundleId + name` (see [AppModelId.generate]),
  ///   and returned in the `id` of the response. This hashid is also the `id` in `/modelkit/models`,
  ///   and the id used by later PUT / DELETE / toggle calls to maintain the model;
  /// - by default the model names registered by one app are distinct: registration upserts by (bundleId, name) -
  ///   if a model with the same name already exists under this bundle -> it is updated as a "full replacement" (keeping the enabled/disabled state and the original id),
  ///   and the response carries `updated: true`, so repeated registration is idempotent;
  /// - if the hashid of a new name is already taken (by a model of this app that was renamed later and kept it,
  ///   or, with very small probability, a cross-app hash collision) -> 409, another model is never overwritten silently.
  Future<Response> _registerAppModel(Request request) async {
    try {
      final callerBundleId = _requireCallerBundleId(request);
      final store = _requireAppModelStore();
      final body = await _readJsonObject(request);

      return await _serializeAppModelWrite(() async {
        final name = _optionalString(body, 'name') ?? '';
        if (name.isEmpty) {
          throw const _AppModelRequestException(400, 'name is required');
        }
        if (!AppModelId.isValidBundleId(callerBundleId)) {
          throw _AppModelRequestException(
            400,
            AppModelId.bundleIdRequirement(callerBundleId),
          );
        }

        final declaredBundleId = _optionalString(body, 'appBundleId') ?? '';
        if (declaredBundleId.isNotEmpty && declaredBundleId != callerBundleId) {
          throw const _AppModelRequestException(
            403,
            'appBundleId does not match the bundle of the bearer token',
          );
        }

        // Names are unique within one app: the same name means the same model, so it keeps its id and is fully replaced.
        final existing = _findAppModelByName(store, callerBundleId, name);
        final String id;
        if (existing != null) {
          id = existing.id;
        } else {
          id = AppModelId.generate(bundleId: callerBundleId, name: name);
          // The hashid of the new name is already taken by another model: reject it to avoid overwriting.
          final holder = _findAppModelById(store, id);
          if (holder != null) {
            throw _AppModelRequestException(
              409,
              'app model id "$id" derived from name "$name" is already in use '
              '(by model "${holder.name}"); unregister it first or pick a '
              'different name',
            );
          }
        }

        final task = _resolveRegisteredTask(
          body['task'],
          fallback: ModelTask.chat,
        );
        final route = _appRoute(body, task);
        final capabilities = _capabilitiesField(body);
        final inputs = _normalizeInputModalities(
          task,
          _optionalModalities(body, 'input') ?? const <String>[],
          provider: route.vendor,
        );
        final outputs = _normalizeOutputModalities(
          task,
          _optionalModalities(body, 'output') ?? const <String>[],
          provider: route.vendor,
        );
        final caps = _normalizeCapabilities(
          task,
          stream: _optionalBool(capabilities, 'stream'),
          toolCall: _optionalBool(capabilities, 'tool_call'),
          reasoning: _optionalBool(capabilities, 'reasoning'),
        );

        final appName = _optionalString(body, 'appName');
        final record = AppModelData(
          id: id,
          name: name,
          alias: _optionalString(body, 'alias') ?? '',
          description: _optionalString(body, 'description') ?? '',
          task: task.name,
          provider: route.vendor,
          modelEndpoints: route.paths,
          adapterSettings: route.settings,
          inputModalities: inputs,
          outputModalities: outputs,
          stream: caps.stream,
          toolCall: caps.toolCall,
          reasoning: caps.reasoning,
          baseUrl: route.baseUrl,
          apiKey: _optionalString(body, 'apiKey'),
          contextSize: _optionalInt(body, 'contextWindowSize'),
          maxOutputTokens: _optionalInt(body, 'maxOutputTokens'),
          isDisabled: existing?.isDisabled ?? false,
          appBundleId: callerBundleId,
          appName: _nonEmptyOr(
            appName,
            _nonEmptyOr(existing?.appName, callerBundleId),
          ),
        );

        final replaced =
            existing != null && await store.updateAppModel(id, record);
        if (!replaced) await store.addAppModel(record);

        return _appModelJson({
          'success': true,
          'id': id,
          if (existing != null) 'updated': true,
        });
      });
    } on _AppModelRequestException catch (error) {
      return _appModelError(error.status, error.message);
    } on Exception catch (error) {
      return _appModelError(500, 'Register app model error: $error');
    }
  }

  /// Update an app model (partial update)
  ///
  /// `id` is the hashid returned at registration: lookup is limited to the caller's own models, not found -> 404
  /// (models of other apps are invisible to the caller). Renaming (`name`) does not change `id`.
  /// `appBundleId` cannot be changed; when `task` changes, any input/output/capabilities that are not given explicitly
  /// are reset to the new task's defaults, so modalities and capabilities of the old task (e.g. chat) do not linger.
  Future<Response> _updateAppModel(Request request, String id) async {
    try {
      final callerBundleId = _requireCallerBundleId(request);
      final store = _requireAppModelStore();
      final body = await _readJsonObject(request);

      return await _serializeAppModelWrite(() async {
        final existing = _requireOwnedAppModel(store, id, callerBundleId);

        final declaredBundleId = _optionalString(body, 'appBundleId') ?? '';
        if (declaredBundleId.isNotEmpty &&
            declaredBundleId != existing.appBundleId) {
          throw const _AppModelRequestException(
            400,
            'appBundleId cannot be changed',
          );
        }

        final existingTask =
            _inferTaskFromModelType(existing.task) ?? ModelTask.chat;
        final task = _resolveRegisteredTask(
          body['task'],
          fallback: existingTask,
        );
        final taskChanged = task != existingTask;
        final route = _appRoute(body, task, existing: existing);
        final resetModalities =
            taskChanged ||
            (task == ModelTask.realtime &&
                (existing.provider == 'doubao') != (route.vendor == 'doubao'));

        final capabilities = _capabilitiesField(body);
        final inputs = _normalizeInputModalities(
          task,
          _optionalModalities(body, 'input') ??
              (resetModalities ? const <String>[] : existing.inputModalities),
          provider: route.vendor,
        );
        final outputs = _normalizeOutputModalities(
          task,
          _optionalModalities(body, 'output') ??
              (resetModalities ? const <String>[] : existing.outputModalities),
          provider: route.vendor,
        );
        final caps = _normalizeCapabilities(
          task,
          stream:
              _optionalBool(capabilities, 'stream') ??
              (taskChanged ? null : existing.stream),
          toolCall:
              _optionalBool(capabilities, 'tool_call') ??
              (taskChanged ? null : existing.toolCall),
          reasoning:
              _optionalBool(capabilities, 'reasoning') ??
              (taskChanged ? null : existing.reasoning),
        );

        // A rename also must not collide with another model of the same app (name is unique within an app).
        // A rename does not change the id: the id is a stable handle assigned at registration.
        final name = _nonEmptyOr(_optionalString(body, 'name'), existing.name);
        if (name != existing.name) {
          _requireUniqueNameInApp(
            store,
            bundleId: existing.appBundleId,
            name: name,
            excludeId: id,
          );
        }

        // Reuse credentials only for the same upstream provider and origin.
        final newKey = _optionalString(body, 'apiKey') ?? '';

        final oldBase = Uri.tryParse(existing.baseUrl ?? '');
        final newBase = Uri.parse(route.baseUrl);
        final keepKey =
            existing.provider == route.vendor &&
            oldBase?.authority == newBase.authority &&
            oldBase?.scheme == newBase.scheme;
        final updated = AppModelData(
          id: id,
          name: name,
          alias: _optionalString(body, 'alias') ?? existing.alias,
          description:
              _optionalString(body, 'description') ?? existing.description,
          task: task.name,
          provider: route.vendor,
          modelEndpoints: route.paths,
          adapterSettings: route.settings,
          inputModalities: inputs,
          outputModalities: outputs,
          stream: caps.stream,
          toolCall: caps.toolCall,
          reasoning: caps.reasoning,
          baseUrl: route.baseUrl,
          apiKey: newKey.isNotEmpty
              ? newKey
              : (keepKey ? existing.apiKey : null),
          contextSize:
              _optionalInt(body, 'contextWindowSize') ?? existing.contextSize,
          maxOutputTokens:
              _optionalInt(body, 'maxOutputTokens') ?? existing.maxOutputTokens,
          isDisabled: existing.isDisabled,
          appBundleId: existing.appBundleId,
          appName: _nonEmptyOr(
            _optionalString(body, 'appName'),
            existing.appName,
          ),
        );

        if (!await store.updateAppModel(id, updated)) {
          throw _AppModelRequestException(404, 'app model not found: $id');
        }
        return _appModelJson({'success': true});
      });
    } on _AppModelRequestException catch (error) {
      return _appModelError(error.status, error.message);
    } on Exception catch (error) {
      return _appModelError(500, 'Update app model error: $error');
    }
  }

  /// Third-party app unregisters a model (`id` is the hashid returned at registration, not found -> 404)
  Future<Response> _unregisterAppModel(Request request, String id) async {
    try {
      final callerBundleId = _requireCallerBundleId(request);
      final store = _requireAppModelStore();

      return await _serializeAppModelWrite(() async {
        final existing = _requireOwnedAppModel(store, id, callerBundleId);
        if (!await store.deleteAppModel(existing.id)) {
          throw _AppModelRequestException(404, 'app model not found: $id');
        }
        return _appModelJson({'success': true});
      });
    } on _AppModelRequestException catch (error) {
      return _appModelError(error.status, error.message);
    } on Exception catch (error) {
      return _appModelError(500, 'Unregister app model error: $error');
    }
  }

  /// Toggle the disabled state of an app model (`id` is the hashid returned at registration, not found -> 404)
  Future<Response> _toggleAppModel(Request request, String id) async {
    try {
      final callerBundleId = _requireCallerBundleId(request);
      final store = _requireAppModelStore();

      return await _serializeAppModelWrite(() async {
        final existing = _requireOwnedAppModel(store, id, callerBundleId);
        if (!await store.toggleAppModelDisabled(existing.id)) {
          throw _AppModelRequestException(404, 'app model not found: $id');
        }
        return _appModelJson({'success': true});
      });
    } on _AppModelRequestException catch (error) {
      return _appModelError(error.status, error.message);
    } on Exception catch (error) {
      return _appModelError(500, 'Toggle app model error: $error');
    }
  }

  // --- App model store helpers ---

  AppModelStore? get _appModelStore {
    final locator = _client.serviceLocator;
    if (locator is AppModelStore) return locator as AppModelStore;
    return null;
  }

  List<AppModelData> _getAppModelsFromStore() {
    return _appModelStore?.appModels ?? const [];
  }

  /// Look up an app model of [bundleId] by hashid (models of other apps are treated as non-existent).
  static AppModelData? _findAppModel(
    AppModelStore store,
    String bundleId,
    String id,
  ) {
    for (final model in store.appModels) {
      if (model.appBundleId == bundleId && model.id == id) return model;
    }
    return null;
  }

  /// Look up an app model by hashid without restricting ownership (the hashid is globally unique in the gateway).
  static AppModelData? _findAppModelById(AppModelStore store, String id) {
    for (final model in store.appModels) {
      if (model.id == id) return model;
    }
    return null;
  }

  /// Look up an app model of [bundleId] by name (name is treated as unique within one app).
  static AppModelData? _findAppModelByName(
    AppModelStore store,
    String bundleId,
    String name,
  ) {
    for (final model in store.appModels) {
      if (model.appBundleId == bundleId && model.name == name) return model;
    }
    return null;
  }

  // --- App model write: auth / validation / normalization ---

  /// Resolve the caller's bundleId via `Authorization: Bearer <AppKit token>`.
  ///
  /// Throws 401 when the token is missing or invalid, or the gateway is not wired to [AppKitService] (fail closed).
  String _requireCallerBundleId(Request request) {
    final service = _appKitService;
    final token = extractBearerToken(request);
    final bundleId = (service == null || token == null || token.isEmpty)
        ? null
        : service.bundleIdForToken(token)?.trim();
    if (bundleId == null || bundleId.isEmpty) {
      throw const _AppModelRequestException(
        401,
        'Missing or invalid AppKit bearer token',
      );
    }
    return bundleId;
  }

  /// Throws 501 when the current gateway's locator does not support app model persistence,
  /// so a write API never "succeeds" while actually saving nothing.
  AppModelStore _requireAppModelStore() {
    final store = _appModelStore;
    if (store == null) {
      throw const _AppModelRequestException(
        501,
        'App model registration is not supported by this gateway',
      );
    }
    return store;
  }

  /// Fetch the model with hashid [id] under the caller's bundle ([callerBundleId]);
  /// not found -> 404. Models of other apps are invisible to the caller,
  /// so there is no path that "modifies someone else's model", and 403 is no longer needed.
  static AppModelData _requireOwnedAppModel(
    AppModelStore store,
    String id,
    String callerBundleId,
  ) {
    final existing = _findAppModel(store, callerBundleId, id);
    if (existing == null) {
      throw _AppModelRequestException(404, 'app model not found: $id');
    }
    return existing;
  }

  /// Models with the same name must not exist under the same app ([bundleId]): if there is a model whose id is not [excludeId]
  /// but whose name is the same, throws 409.
  ///
  /// - uniqueness is only within the same bundle; different apps may use the same name;
  /// - disabled models still occupy their name;
  /// - name is matched exactly after trim (case-sensitive), consistent with how `id` is compared.
  ///
  /// Must be called inside the serialized section of [_serializeAppModelWrite] so that it forms an atomic operation with the write that follows.
  static void _requireUniqueNameInApp(
    AppModelStore store, {
    required String bundleId,
    required String name,
    required String excludeId,
  }) {
    for (final model in store.appModels) {
      if (model.appBundleId == bundleId &&
          model.id != excludeId &&
          model.name == name) {
        throw _AppModelRequestException(
          409,
          'app model name "$name" is already registered by this app '
          '(id "${model.id}")',
        );
      }
    }
  }

  /// Run app model write operations serially (see [_appModelWriteTail]).
  Future<T> _serializeAppModelWrite<T>(Future<T> Function() action) {
    final run = _appModelWriteTail.then((_) => action());
    // The queue tail swallows exceptions so that one failure does not block later writes.
    _appModelWriteTail = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<Map<String, dynamic>> _readJsonObject(Request request) async {
    final bytes = await _readBodyBytes(request);
    if (bytes == null || bytes.isEmpty) {
      throw const _AppModelRequestException(400, 'empty body');
    }
    final Object? decoded;
    try {
      // Must decode as UTF-8: String.fromCharCodes would garble Chinese appName/description.
      decoded = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw const _AppModelRequestException(400, 'invalid json body');
    }
    if (decoded is! Map<String, dynamic>) {
      throw const _AppModelRequestException(400, 'invalid json body');
    }
    return decoded;
  }

  static Response _appModelJson(Map<String, dynamic> data) => Response.ok(
    jsonEncode(data),
    headers: const {'content-type': 'application/json'},
  );

  static Response _appModelError(int status, String message) => Response(
    status,
    body: jsonEncode({'error': message}),
    headers: const {'content-type': 'application/json'},
  );

  /// Read an optional string field (trimmed); returns null when missing, throws 400 on a type mismatch.
  static String? _optionalString(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value == null) return null;
    if (value is! String) {
      throw _AppModelRequestException(400, '$key must be a string');
    }
    return value.trim();
  }

  /// Read an optional integer field; returns null when missing, throws 400 on a type mismatch.
  static int? _optionalInt(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value == null) return null;
    if (value is! num) {
      throw _AppModelRequestException(400, '$key must be a number');
    }
    return value.toInt();
  }

  /// Read the optional `capabilities` object; returns null when missing, throws 400 on a type mismatch.
  static Map<String, dynamic>? _capabilitiesField(Map<String, dynamic> body) {
    final value = body['capabilities'];
    if (value == null) return null;
    if (value is! Map<String, dynamic>) {
      throw const _AppModelRequestException(
        400,
        'capabilities must be an object',
      );
    }
    return value;
  }

  /// Read a boolean item of `capabilities`; returns null when missing, throws 400 on a type mismatch.
  static bool? _optionalBool(Map<String, dynamic>? capabilities, String key) {
    final value = capabilities?[key];
    if (value == null) return null;
    if (value is! bool) {
      throw _AppModelRequestException(
        400,
        'capabilities.$key must be a boolean',
      );
    }
    return value;
  }

  /// Read an optional modality array (lower-cased, empties removed, de-duplicated); returns null when missing, throws 400 on a type mismatch.
  static List<String>? _optionalModalities(
    Map<String, dynamic> body,
    String key,
  ) {
    final value = body[key];
    if (value == null) return null;
    if (value is! List) {
      throw _AppModelRequestException(400, '$key must be an array of strings');
    }
    final result = <String>[];
    for (final item in value) {
      if (item is! String) continue;
      final normalized = item.trim().toLowerCase();
      if (normalized.isNotEmpty && !result.contains(normalized)) {
        result.add(normalized);
      }
    }
    return result;
  }

  static ({List<String> paths, String vendor, String baseUrl, String? settings})
  _appRoute(
    Map<String, dynamic> body,
    ModelTask task, {
    AppModelData? existing,
  }) {
    final rawPaths = switch (body) {
      {'modelEndpoints': final Object? value} => value,
      {'endpointProtocol': final Object? value} => [value],
      _ => existing?.modelEndpoints,
    };
    if (rawPaths is! List || rawPaths.isEmpty) {
      throw const _AppModelRequestException(
        400,
        'modelEndpoints must be a non-empty array of endpoint paths',
      );
    }
    final endpoints = <CustomModelEndpoint>{};
    for (final path in rawPaths) {
      final endpoint = CustomModelEndpoint.parse(
        path is String ? path.trim() : null,
      );
      if (endpoint == null || endpoint.task != task.name) {
        throw _AppModelRequestException(
          400,
          'modelEndpoints must contain supported paths for ${task.name}',
        );
      }
      endpoints.add(endpoint);
    }
    final paths = endpoints
        .map((endpoint) => endpoint.path)
        .toList(growable: false);
    final primary = endpoints.contains(CustomModelEndpoint.chat)
        ? CustomModelEndpoint.chat
        : endpoints.first;
    final baseUrl = _optionalString(body, 'baseUrl') ?? existing?.baseUrl ?? '';
    final isRealtime = primary == CustomModelEndpoint.realtime;
    if (!CustomModelEndpoint.validBaseUrl(
      baseUrl,
      allowWebSocket: isRealtime,
    )) {
      throw _AppModelRequestException(
        400,
        isRealtime
            ? 'A valid HTTP(S) or WS(S) baseUrl is required'
            : 'A valid HTTP(S) baseUrl is required',
      );
    }
    final defaultVendor = switch (primary) {
      CustomModelEndpoint.chat => 'openai_compatible',
      CustomModelEndpoint.responses => 'openai',
      CustomModelEndpoint.messages => 'anthropic',
      CustomModelEndpoint.realtime => 'openai',
      _ => primary.vendors.isEmpty ? primary.fixedVendor : '',
    };
    final existingVendor = existing?.provider;
    final vendor =
        _optionalString(body, 'provider') ??
        (existingVendor != null &&
                endpoints.every((e) => e.supportsVendor(existingVendor))
            ? existingVendor
            : null) ??
        defaultVendor;
    if (!endpoints.every((endpoint) => endpoint.supportsVendor(vendor))) {
      throw _AppModelRequestException(
        400,
        'Select a provider that supports ${paths.join(', ')}',
      );
    }
    final supplied = body['adapterSettings'];
    String? settings;
    if (isRealtime) {
      if (!body.containsKey('adapterSettings') &&
          existing?.task == task.name &&
          existing?.provider == vendor) {
        settings = existing?.adapterSettings;
      } else if (supplied != null) {
        if (!CustomModelEndpoint.validRealtimeSettings(supplied, vendor)) {
          throw const _AppModelRequestException(
            400,
            'Invalid Realtime adapterSettings. Use an absolute endpoint path '
            'and, for Qwen or GLM, inputRate 16000 or 24000.',
          );
        }
        if ((supplied as Map).isNotEmpty) settings = jsonEncode(supplied);
      }
    } else if (CustomModelEndpoint.needsWorkflow(vendor)) {
      if (!body.containsKey('adapterSettings') &&
          existing != null &&
          existing.provider == vendor &&
          existing.modelEndpoints.contains(primary.path)) {
        settings = existing.adapterSettings;
      } else if (CustomModelEndpoint.validWorkflow(supplied)) {
        settings = jsonEncode(supplied);
      }
      if (settings == null) {
        throw const _AppModelRequestException(
          400,
          'adapterSettings requires an inline workflow and inputs.prompt',
        );
      }
    } else if (supplied != null) {
      throw _AppModelRequestException(
        400,
        'adapterSettings is not supported for $vendor',
      );
    }
    return (paths: paths, vendor: vendor, baseUrl: baseUrl, settings: settings);
  }

  static String _nonEmptyOr(String? value, String fallback) =>
      (value == null || value.isEmpty) ? fallback : value;

  /// Strictly parse `task` in a register/update request.
  ///
  /// Accepts the wire names in [ModelTask] and the decision aliases
  /// `systemone` and `llm_decision`, case-insensitively. Uses [fallback]
  /// when the value is missing or empty.
  /// Unknown values return HTTP 400.
  static ModelTask _resolveRegisteredTask(
    Object? raw, {
    required ModelTask fallback,
  }) {
    if (raw == null) return fallback;
    if (raw is! String) {
      throw const _AppModelRequestException(400, 'task must be a string');
    }
    final normalized = raw.trim().toLowerCase();
    if (normalized.isEmpty) return fallback;
    if (normalized == 'systemone' || normalized == 'llm_decision') {
      return ModelTask.decision;
    }
    for (final task in ModelTask.values) {
      if (task.name == normalized || task.wireName == normalized) return task;
    }
    throw _AppModelRequestException(
      400,
      'unsupported task "${raw.trim()}"; expected one of: '
      '${ModelTask.values.map((t) => t.wireName).join(', ')}',
    );
  }

  /// Normalize the input modalities.
  ///
  /// - decision: only `text` is allowed as input (`image` optionally for multimodal); `decisions` belongs to the
  ///   output and is not allowed as input; defaults to `[text]`.
  /// - other tasks: keep the values given by the caller but drop `decisions` (it only belongs to the output of decision),
  ///   and use [_defaultInputs] when empty.
  static List<String> _normalizeInputModalities(
    ModelTask task,
    List<String> requested, {
    required String provider,
  }) {
    if (task == ModelTask.decision) {
      final allowed = requested
          .where((m) => m == 'text' || m == 'image')
          .toList(growable: false);
      if (allowed.isEmpty) return const ['text'];
      return ['text', if (allowed.contains('image')) 'image'];
    }
    if (task == ModelTask.realtime && provider == 'doubao')
      return const ['audio'];
    final kept = requested
        .where(
          (m) => task == ModelTask.realtime
              ? const ['text', 'audio', 'image'].contains(m)
              : m != 'decisions',
        )
        .toList();
    return kept.isEmpty ? _defaultInputs(task) : kept;
  }

  /// Normalize the output modalities: decision is fixed to `[decisions]`; other tasks keep the values given by the caller but
  /// drop `decisions`, and use [_defaultOutputs] when empty.
  static List<String> _normalizeOutputModalities(
    ModelTask task,
    List<String> requested, {
    required String provider,
  }) {
    if (task == ModelTask.decision) return _defaultOutputs(task);
    if (task == ModelTask.realtime && provider == 'doubao')
      return const ['audio'];
    final kept = requested
        .where(
          (m) => task == ModelTask.realtime
              ? const ['text', 'audio'].contains(m)
              : m != 'decisions',
        )
        .toList();
    return kept.isEmpty ? _defaultOutputs(task) : kept;
  }

  /// Normalize the capability flags.
  ///
  /// decision (`/v1/systemone`) neither streams nor supports tool calls or reasoning, so these are forced to false whatever
  /// the caller passes. Media generation defaults all capability flags to false.
  /// Other tasks keep the historical defaults.
  static ({bool stream, bool toolCall, bool reasoning}) _normalizeCapabilities(
    ModelTask task, {
    bool? stream,
    bool? toolCall,
    bool? reasoning,
  }) {
    if (task == ModelTask.decision) {
      return (stream: false, toolCall: false, reasoning: false);
    }
    if (task == ModelTask.realtime) {
      return (
        stream: true,
        toolCall: toolCall ?? false,
        reasoning: reasoning ?? false,
      );
    }
    return (
      stream: stream ?? !task.isMediaGeneration,
      toolCall: toolCall ?? false,
      reasoning: reasoning ?? !task.isMediaGeneration,
    );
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
