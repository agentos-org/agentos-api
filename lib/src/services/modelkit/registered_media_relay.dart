// The 0.4 release exports the HTTP gateway, but its injectable media catalogs
// and stores are in src. Keep these imports at the ModelKit integration boundary.
// ignore_for_file: implementation_imports
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:lite_oneapi/src/media/access.dart';
import 'package:lite_oneapi/src/media/gateway.dart';
import 'package:lite_oneapi/src/media/jobs.dart';
import 'package:lite_oneapi/src/media/model.dart';
import 'package:lite_oneapi/src/media/route.dart';
import 'package:lite_oneapi/src/media/transport.dart';
import 'package:lite_oneapi/src/model.dart' show ApiKey, ApiKeyType, Env;
import 'package:lite_oneapi/src/music/gateway.dart';
import 'package:lite_oneapi/src/music/model.dart';
import 'package:lite_oneapi/src/music/route.dart';
import 'package:lite_oneapi/src/music/tasks.dart';
import 'package:shelf/shelf.dart';

import '../../locator.dart';
import 'custom_model_endpoint.dart';
import 'model_resolver.dart';

class RegisteredMediaRelay {
  RegisteredMediaRelay(this.locator, Directory directory)
    : jobs = MediaJobStore(Directory('${directory.path}/video')),
      _tasks = _MusicTasks(Directory('${directory.path}/music'));

  final AgentOSServiceLocator locator;
  final MediaJobStore jobs;
  final _MusicTasks _tasks;
  final _client = http.Client();
  MusicGateway? _music;
  String? _musicSignature;
  Future<void> _creation = Future.value();

  void close() => _client.close();

  Future<Response> handle(Request request) async {
    final route = MediaRoute.fromRequest(request);
    final music = MusicRoute.fromRequest(request);
    if (route == null && music == null) return Response.notFound('');
    final endpoint = music != null
        ? CustomModelEndpoint.music
        : route!.kind == MediaKind.images
        ? CustomModelEndpoint.images
        : CustomModelEndpoint.videos;
    final models = await locator.getLlmModelList();
    final registered = models
        .where(
          (m) =>
              m.hasDeclaredEndpoint &&
              m.isRemote &&
              m.endpointProtocol == endpoint.path &&
              m.task == endpoint.task &&
              endpoint.vendors.contains(m.provider),
        )
        .toList();
    try {
      if (request.method == 'POST' && (music?.tail ?? route!.tail).isEmpty) {
        final bytes = await readMediaBytes(
          request.read(),
          music == null ? mediaMaxBody : 12 * 1024 * 1024,
          overflowStatus: 413,
        );
        final data = jsonDecode(utf8.decode(bytes));
        if (data is! Json || data['model'] is! String) {
          throw const FormatException('Expected a model in a JSON object.');
        }
        final identifier = data['model'] as String;
        final id = music == null && identifier.startsWith('agentos/')
            ? identifier.substring(8)
            : identifier;
        final model =
            resolveModelId(models, id).model ??
            resolveModelIdentifier(registered, id).model ??
            resolveModelIdentifier(models, id).model;
        if (model == null) {
          return _error(404, 'model_not_found', 'Unknown model.');
        }
        if (!registered.contains(model)) {
          final required = CustomModelEndpoint.parse(model.endpointProtocol)
              ?.gatewayPath;
          return _error(
            400,
            'unsupported_protocol',
            required == null
                ? 'This model has no declared media endpoint.'
                : 'Model "${model.id}" requires $required.',
          );
        }
        // OpenRouter media model slugs contain a namespace. Both the stable
        // ModelKit id and the slug returned by the OpenRouter catalog are valid.
        data['model'] = music == null ? 'agentos/${model.id}' : model.id;
        request = request.change(
          body: utf8.encode(jsonEncode(data)),
          headers: {'content-length': null},
        );
      }
      final access = _ModelMediaAccess(registered);
      if (music != null) {
        // Poll and download using the same gateway that owns the worker.
        if (music.tail.firstOrNull != 'models' &&
            !(music.tail.isEmpty && request.method == 'POST') &&
            _music != null) {
          return await _music!.handle(request, music);
        }
        final signature = mediaFingerprint(
          jsonEncode([
            for (final m in registered)
              [m.id, m.name, m.alias, m.provider, m.baseUrl, m.apiKey],
          ]),
        );
        final result = _creation.then((_) async {
          if (_musicSignature != signature) {
            await _tasks.idle;
            _music = MusicGateway(
              models: registered.map(
                (m) => MusicModel.fromJson(_config(m, endpoint)),
              ),
              tasks: _tasks,
              access: access,
              httpClient: _client,
            );
            _musicSignature = signature;
          }
          return _music!.handle(request, music);
        });
        _creation = result.then<void>((_) {}, onError: (Object _) {});
        return await result;
      }
      final gateway = MediaGateway(
        models: registered.map(
          (m) => MediaModel.fromJson(_config(m, endpoint)),
        ),
        jobs: jobs,
        access: access,
        httpClient: _client,
      );
      return await gateway.handle(request, route!);
    } on FormatException catch (e) {
      return _error(400, 'invalid_request', e.message);
    } on MediaException catch (e) {
      return _error(e.status, 'invalid_request', e.message);
    }
  }

  static Json _config(LlmModelInfo m, CustomModelEndpoint endpoint) => {
    'id': endpoint == CustomModelEndpoint.music ? m.id : 'agentos/${m.id}',
    'name': m.alias.isEmpty ? m.name : m.alias,
    'kind': endpoint == CustomModelEndpoint.images ? 'images' : 'videos',
    'adapter': m.provider,
    'upstreamModel': m.name,
    'baseUrl': _mediaRoot(m),
    'keyName': m.id,
    'authenticated': m.apiKey?.isNotEmpty == true,
    'settings': {
      if (m.adapterSettings != null) ...jsonDecode(m.adapterSettings!) as Json,
      'description': m.description,
    },
  };

  // The media adapters append their native paths to the configured service
  // root. Also accept common versioned Base URLs for those adapters.
  static String _mediaRoot(LlmModelInfo m) {
    final uri = Uri.parse(m.baseUrl!);
    final version = switch (m.provider) {
      'doubao' => '/api/v3',
      'agnes' || 'elevenlabs' || 'mureka' || 'minimax-local' => '/v1',
      'minimax' => m.task == 'video' ? '/v2' : '/v1',
      'lyria' => '/v1beta',
      'vidu' => '/ent/v2',
      _ => '',
    };
    final path = uri.path.replaceFirst(RegExp(r'/$'), '');
    return version.isNotEmpty && path.endsWith(version)
        ? uri
              .replace(path: path.substring(0, path.length - version.length))
              .toString()
        : uri.toString();
  }

  static Response _error(int status, String code, String message) => Response(
    status,
    body: jsonEncode({
      'error': {
        'type': 'invalid_request_error',
        'code': code,
        'message': message,
      },
    }),
    headers: const {'content-type': 'application/json'},
  );
}

/// ModelKit already handles caller access. Distinct session credentials own
/// distinct jobs, while the upstream only receives the model's stored key.
class _ModelMediaAccess extends MediaAccess {
  _ModelMediaAccess(List<LlmModelInfo> models)
    : super(
        environment: Env(
          adapterKeys: {
            for (final m in models)
              if (m.apiKey?.isNotEmpty == true)
                m.id: [ApiKey(type: ApiKeyType.bearer, apiKey: m.apiKey!)],
          },
        ),
      );

  @override
  String authenticate(Request request) {
    final auth = request.headers['authorization'];
    return auth == null || auth.isEmpty ? 'anonymous' : 'session:$auth';
  }
}

/// Lite OneAPI marks a running music task interrupted when read by a different
/// gateway instance. Finish accepted jobs before replacing its model catalog.
class _MusicTasks extends MusicTaskStore {
  _MusicTasks(super.directory);
  final _active = <(String, String)>{};
  Completer<void>? _idle;
  Future<void> get idle => _idle?.future ?? Future.value();

  @override
  Future<void> save(String owner, MusicTask task) async {
    try {
      await super.save(owner, task);
      if (task.status.active) {
        _active.add((owner, task.id));
        _idle ??= Completer<void>();
      }
    } finally {
      if (!task.status.active &&
          _active.remove((owner, task.id)) &&
          _active.isEmpty) {
        _idle?.complete();
        _idle = null;
      }
    }
  }
}
