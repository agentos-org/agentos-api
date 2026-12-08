import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../middleware.dart';
import '../../locator.dart';
import '../../services/toolkit/app_open_tool_contract.dart';
import '../../services/toolkit/app_open_tool_provider.dart';
import '../../models/app/app_models.dart';
import '../../services/appkit/appkit_service.dart';
import '../../services/appkit/opentool_availability_service.dart';
import '../../services/appkit/opentool_provisioning_service.dart';

class AppKitController {
  AppKitController({
    AppKitService? service,
    this.serviceLocator,
    OpenToolProvisioner? openToolProvisioner,
    OpenToolAvailabilityTracker? openToolAvailabilityTracker,
  }) : _service = service ?? AppKitService(),
       _openToolProvisioner = openToolProvisioner,
       _openToolAvailabilityTracker = openToolAvailabilityTracker;

  final AgentOSServiceLocator? serviceLocator;
  final AppKitService _service;
  final OpenToolProvisioner? _openToolProvisioner;
  final OpenToolAvailabilityTracker? _openToolAvailabilityTracker;

  Router get router {
    final router = Router();
    router.post('/opentool/register', requireBearer()(_registerOpenTool));
    router.post('/register', _registerBundle);
    router.get('/subscribe', requireBearer()(_subscribe));
    return router;
  }

  Future<Response> _registerOpenTool(Request request) async {
    if (!isDirectLoopbackRequest(request)) {
      return Response.forbidden(
        'App registration requires a loopback connection.',
      );
    }
    final token = bearerTokenFrom(request);
    final bundle = token == null ? null : _service.bundleIdForToken(token);
    if (bundle == null) return unauthorizedResponse();
    final subscription = _service.appOpenToolSubscription(token!, bundle);
    if (subscription == null) {
      return Response.forbidden('A local AppKit subscription is required.');
    }
    final registrar = serviceLocator?.appOpenToolProvider;
    if (registrar is! AppOpenToolRegistrar) {
      return Response(503, body: 'App OpenTool registration unavailable.');
    }
    try {
      const limit = 64 * 1024;
      if ((request.contentLength ?? 0) > limit) return Response(413);
      final bytes = <int>[];
      await for (final chunk in request.read().timeout(
        const Duration(seconds: 5),
      )) {
        if (bytes.length + chunk.length > limit) return Response(413);
        bytes.addAll(chunk);
      }
      final payload = jsonDecode(utf8.decode(bytes));
      if (payload is! Map<String, dynamic> || payload['bundleId'] != bundle) {
        return Response(400, body: 'Invalid App registration.');
      }
      final port = payload['port'];
      final key = payload['callbackKey'];
      if (port is! int ||
          port < 1 ||
          port > 65535 ||
          key is! String ||
          !RegExp(r'^[0-9a-f]{64}$').hasMatch(key)) {
        return Response(400, body: 'Invalid callback port or key.');
      }
      await (registrar as AppOpenToolRegistrar).registerHttp(
        subscription,
        AppOpenToolDeclaration.fromJson(payload),
        port: port,
        callbackKey: key,
      );
      return Response.ok(
        jsonEncode({'toolId': 'app:$bundle'}),
        headers: {
          'content-type': 'application/json',
          'cache-control': 'no-store',
        },
      );
    } on FormatException {
      return Response(400, body: 'Invalid App OpenTool declaration or schema.');
    } on TimeoutException {
      return Response(504, body: 'App registration timed out.');
    } on Object {
      return Response(
        502,
        body: 'App OpenTool callback could not be registered.',
      );
    }
  }

  Future<Response> _registerBundle(Request request) async {
    final payload = await _readJsonBody(request);
    if (payload == null) {
      requestLogger.warning('AppKit register: invalid JSON payload.');
      return Response(400, body: 'Invalid JSON payload.');
    }
    late final AppBundleDto bundle;
    try {
      bundle = AppBundleDto.fromJson(payload);
    } on FormatException catch (error) {
      requestLogger.warning('AppKit register: ${error.message}');
      return Response(400, body: error.message);
    }
    if (bundle.bundleId.isEmpty) {
      requestLogger.warning('AppKit register: missing bundleId.');
      return Response(400, body: 'bundleId is required');
    }
    var token = _service.registerBundle(bundle);
    final availabilityGeneration = _openToolAvailabilityTracker
        ?.replaceBundleDeclarations(bundle.bundleId, bundle.opentoolServers);
    if (bundle.opentoolServers.isNotEmpty) {
      final results = await Future.wait(
        bundle.opentoolServers.map(
          (declaration) => _ensureOpenToolServer(
            bundle.bundleId,
            declaration,
            availabilityGeneration: availabilityGeneration,
          ),
        ),
      );
      token = token.withOpenToolServers(results);
    }
    requestLogger.info('AppKit register: bundleId=${bundle.bundleId}');
    final body = jsonEncode(token.toJson());
    return Response.ok(body, headers: {'content-type': 'application/json'});
  }

  Response _subscribe(Request request) {
    final token = bearerTokenFrom(request);
    if (token == null || token.isEmpty) {
      requestLogger.warning('AppKit subscribe: missing bearer token.');
      return unauthorizedResponse();
    }
    if (!_service.isTokenValid(token)) {
      requestLogger.warning('AppKit subscribe: invalid bearer token.');
      return unauthorizedResponse();
    }
    if (!_service.canSubscribe(token)) {
      return Response(
        409,
        body: 'The App subscription is owned by another session.',
      );
    }
    final toolEventScope = request.url.queryParameters['toolEvents'];
    AppKitToolEventSubscription? toolEvents;
    if (toolEventScope != null) {
      if (toolEventScope == 'all') {
        toolEvents = AppKitToolEventSubscription(bundleId: '', all: true);
      } else if (toolEventScope == 'selected') {
        final toolIds = <String>{
          ...(request.url.queryParametersAll['toolId'] ?? const <String>[]),
          ...(request.url.queryParameters['toolIds']
                  ?.split(',')
                  .map((id) => id.trim()) ??
              const <String>[]),
        }..removeWhere((id) => id.isEmpty);
        toolEvents = AppKitToolEventSubscription(
          bundleId: '',
          all: false,
          toolIds: toolIds,
        );
      } else {
        return Response(400, body: 'toolEvents must be "all" or "selected"');
      }
    }
    final bundleId = _service.bundleIdForToken(token);
    requestLogger.info('AppKit subscribe: accepted bundleId=$bundleId');
    Stream<EventDto> createSource() => _service.subscribe(
      token,
      toolEvents: toolEvents,
      localConnection: isDirectLoopbackRequest(request),
    );
    if (request.canHijack) {
      // A Shelf response stream only learns about a closed client when its
      // next write fails. Watch the socket's read side instead, so a local
      // FIN/RST immediately ends the matching subscription.
      request.hijack((channel) {
        StreamSubscription<EventDto>? subscription;
        StreamSubscription<List<int>>? peer;
        Timer? keepAlive;
        var stopped = false;

        void stop() {
          if (stopped) return;
          stopped = true;
          keepAlive?.cancel();
          unawaited(subscription?.cancel());
          unawaited(peer?.cancel());
          unawaited(channel.sink.close().catchError((Object _) {}));
        }

        final cors = request.context[corsEnabledContextKey] == true
            ? 'Access-Control-Allow-Origin: *\r\n'
                  'Access-Control-Allow-Methods: GET, POST, PUT, DELETE, OPTIONS\r\n'
                  'Access-Control-Allow-Headers: Origin, Content-Type, Accept, Authorization\r\n'
                  'Access-Control-Max-Age: 86400\r\n'
            : '';
        // Detaching the socket is asynchronous. A different connection could
        // have claimed the App while it was being detached, and a failed
        // detach must never leave a phantom subscription in the registry.
        if (!_service.canSubscribe(token)) {
          channel.sink.add(
            utf8.encode(
              'HTTP/1.1 409 Conflict\r\n'
              'Content-Length: 0\r\n'
              'Connection: close\r\n'
              '$cors\r\n',
            ),
          );
          unawaited(channel.sink.close().catchError((Object _) {}));
          return;
        }
        final source = createSource();
        channel.sink.add(
          utf8.encode(
            'HTTP/1.1 200 OK\r\n'
            'Content-Type: text/event-stream\r\n'
            'Cache-Control: no-cache\r\n'
            'Connection: close\r\n'
            '$cors\r\n',
          ),
        );
        peer = channel.stream.listen(
          (_) {},
          onDone: stop,
          onError: (Object _) => stop(),
        );
        subscription = source.listen(
          (event) {
            final id = event.id == null ? '' : 'id: ${event.id}\n';
            channel.sink.add(
              utf8.encode(
                '${id}event: ${event.event}\ndata: ${event.data}\n\n',
              ),
            );
          },
          onError: (Object _) => stop(),
          onDone: stop,
        );
        keepAlive = Timer.periodic(
          const Duration(seconds: 15),
          (_) => channel.sink.add(utf8.encode(': keep-alive\n\n')),
        );
        channel.sink.done.then((_) => stop(), onError: (Object _) => stop());
      });
    }
    final source = createSource();
    final controller = StreamController<List<int>>();
    StreamSubscription<EventDto>? subscription;
    Timer? keepAlive;

    void stop() {
      keepAlive?.cancel();
      keepAlive = null;
      subscription?.cancel();
      subscription = null;
      if (!controller.isClosed) {
        controller.close();
      }
    }

    controller.onListen = () {
      subscription = source.listen(
        (event) {
          final id = event.id == null ? '' : 'id: ${event.id}\n';
          final payload = '${id}event: ${event.event}\ndata: ${event.data}\n\n';
          controller.add(utf8.encode(payload));
        },
        onError: controller.addError,
        onDone: stop,
      );
      keepAlive = Timer.periodic(
        const Duration(seconds: 15),
        (_) => controller.add(utf8.encode(': keep-alive\n\n')),
      );
    };
    controller.onCancel = stop;

    return Response.ok(
      controller.stream,
      headers: const {
        'content-type': 'text/event-stream',
        'cache-control': 'no-cache',
        'connection': 'keep-alive',
      },
      context: const {'shelf.io.buffer_output': false},
    );
  }

  Future<Map<String, dynamic>?> _readJsonBody(Request request) async {
    try {
      final rawBody = await request.readAsString();
      if (rawBody.isEmpty) {
        return <String, dynamic>{};
      }
      final decoded = jsonDecode(rawBody);
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      if (decoded is Map) {
        return Map<String, dynamic>.from(decoded);
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  Future<OpenToolRegistrationDto> _ensureOpenToolServer(
    String bundleId,
    OpenToolServerDeclarationDto declaration, {
    int? availabilityGeneration,
  }) async {
    final provisioner = _openToolProvisioner;
    if (provisioner == null) {
      _publishProvisionFailure(
        bundleId,
        OpenToolProvisioningFailure(
          declaration: declaration,
          code: 'daemonUnavailable',
          message: 'OpenTool provisioning is not configured',
        ),
      );
      return OpenToolRegistrationDto(
        ref: declaration.ref,
        name: declaration.name,
        status: OpenToolRegistrationStatus.starting,
      );
    }
    final result = await provisioner.ensureRunning(
      declaration,
      onSuccess: (success) {
        _publishProvisionSuccess(bundleId, success);
        _trackOpenTool(
          bundleId,
          availabilityGeneration,
          success.declaration,
          success.server,
          success.id,
        );
      },
      onFailure: (failure) => _publishProvisionFailure(bundleId, failure),
    );
    final server = result.server;
    final id = result.id;
    if (result.status == OpenToolRegistrationStatus.running &&
        server != null &&
        id != null) {
      _trackOpenTool(bundleId, availabilityGeneration, declaration, server, id);
    }
    return result;
  }

  void _trackOpenTool(
    String bundleId,
    int? generation,
    OpenToolServerDeclarationDto declaration,
    OpenToolResolvedServerDto server,
    String id,
  ) {
    final tracker = _openToolAvailabilityTracker;
    if (tracker == null || generation == null) {
      return;
    }
    tracker.track(
      bundleId: bundleId,
      generation: generation,
      declaration: declaration,
      server: server,
      toolId: id,
    );
  }

  void _publishProvisionSuccess(
    String bundleId,
    OpenToolProvisioningSuccess success,
  ) {
    _service.publishAppEvent(
      bundleId,
      _service.createAppEvent(
        type: AppEventType.toolkitProvisionSucceeded,
        source: 'toolkit',
        subject: success.declaration.ref,
        data: success.toEventData(),
      ),
    );
  }

  void _publishProvisionFailure(
    String bundleId,
    OpenToolProvisioningFailure failure,
  ) {
    _service.publishAppEvent(
      bundleId,
      _service.createAppEvent(
        type: AppEventType.toolkitProvisionFailed,
        source: 'toolkit',
        subject: failure.declaration.ref,
        data: failure.toEventData(),
      ),
    );
  }
}
