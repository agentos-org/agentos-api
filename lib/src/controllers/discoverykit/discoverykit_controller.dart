import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../locator.dart';
import '../../middleware.dart';
import '../../services/appkit/appkit_service.dart';
import '../../services/discoverykit/discoverykit_service.dart';

/// DiscoveryKit controller for nearby AgentOS device discovery.
///
/// All routes are device-level and read-only: apps can list nearby devices,
/// subscribe to device changes and query this device's own info.
class DiscoveryKitController {
  DiscoveryKitController({
    required DiscoveryKitService service,
    required AppKitService appKitService,
  }) : _service = service,
       _appKitService = appKitService;

  final DiscoveryKitService _service;
  final AppKitService _appKitService;

  Router get router {
    final router = Router();
    router.get('/peers', requireBearer()(_getPeers));
    router.get('/peers/stream', requireBearer()(_streamPeers));
    router.get('/self', requireBearer()(_getSelf));
    return router;
  }

  /// Whether the request carries a valid registered app token.
  bool _hasValidToken(Request request) {
    final token = bearerTokenFrom(request);
    return token != null && _appKitService.isTokenValid(token);
  }

  Future<Response> _getPeers(Request request) async {
    if (!_hasValidToken(request)) {
      return unauthorizedResponse('Invalid app token');
    }

    final peers = _service.getPeers();
    return Response.ok(
      jsonEncode(peers.map((p) => p.toJson()).toList()),
      headers: {'content-type': 'application/json'},
    );
  }

  Response _streamPeers(Request request) {
    if (!_hasValidToken(request)) {
      return unauthorizedResponse('Invalid app token');
    }

    final peerStream = _service.getPeerEventStream();
    if (peerStream == null) {
      return Response.ok(
        const Stream<List<int>>.empty(),
        headers: {
          'content-type': 'text/event-stream',
          'cache-control': 'no-cache',
          'connection': 'keep-alive',
        },
      );
    }

    StreamSubscription<PeerDeviceEvent>? sub;
    final controller = StreamController<List<int>>(
      onCancel: () => sub?.cancel(),
    );

    sub = peerStream.listen(
      (event) {
        final data = jsonEncode({
          'type': event.type.name,
          'device': event.device.toJson(),
        });
        controller.add(utf8.encode('event: peer.${event.type.name}\ndata: $data\n\n'));
      },
      onDone: () => controller.close(),
      onError: (e) => controller.close(),
    );

    return Response.ok(
      controller.stream,
      headers: {
        'content-type': 'text/event-stream',
        'cache-control': 'no-cache',
        'connection': 'keep-alive',
      },
    );
  }

  Future<Response> _getSelf(Request request) async {
    if (!_hasValidToken(request)) {
      return unauthorizedResponse('Invalid app token');
    }

    final selfInfo = _service.getSelfInfo();
    if (selfInfo == null) {
      return Response.ok(
        jsonEncode({'nearbyTransferEnabled': false}),
        headers: {'content-type': 'application/json'},
      );
    }

    return Response.ok(
      jsonEncode(selfInfo),
      headers: {'content-type': 'application/json'},
    );
  }
}
