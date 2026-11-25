import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

import '../../locator.dart';
import '../../middleware.dart';
import '../../services/appkit/appkit_service.dart';
import '../../services/transferkit/transferkit_service.dart';

/// TransferKit controller for sending files to nearby AgentOS devices.
///
/// Apps can send files to a device and view or cancel their own transfers.
/// Receiving is owned by the host's built-in nearby transfer UI.
class TransferKitController {
  TransferKitController({
    required TransferKitService transferKitService,
    required AppKitService appKitService,
    String Function(String bundleId)? dataDirResolver,
  }) : _service = transferKitService,
       _appKitService = appKitService,
       _dataDirResolver = dataDirResolver;

  final TransferKitService _service;
  final AppKitService _appKitService;
  final String Function(String bundleId)? _dataDirResolver;

  Router get router {
    final router = Router();
    router.post('/send', requireBearer()(_send));
    router.get('/transfers', requireBearer()(_listTransfers));
    router.get('/transfers/<transferId>/status', _getStatusHandler);
    router.get('/transfers/<transferId>/stream', _streamProgressHandler);
    router.post('/transfers/<transferId>/cancel', _cancelHandler);
    return router;
  }

  /// Resolve the calling app's bundle id from a valid bearer token.
  /// Returns null when the token is missing or not registered.
  String? _callerBundleId(Request request) {
    final token = extractBearerToken(request);
    if (token == null || token.isEmpty) return null;
    if (!_appKitService.isTokenValid(token)) return null;
    return _appKitService.bundleIdForToken(token);
  }

  /// Look up a transfer owned by [bundleId]. Transfers of other apps (or of
  /// the built-in nearby transfer) are reported as not found.
  TransferSession? _ownedTransfer(String transferId, String bundleId) {
    final session = _service.getTransferStatus(transferId);
    if (session == null || session.bundleId != bundleId) return null;
    return session;
  }

  Response _transferNotFound() => Response.notFound(
    jsonEncode({'error': 'Transfer not found'}),
    headers: {'content-type': 'application/json'},
  );

  Future<Response> _getStatusHandler(Request request, String transferId) async {
    final bundleId = _callerBundleId(request);
    if (bundleId == null) return unauthorizedResponse();
    return _getStatus(transferId, bundleId);
  }

  Response _streamProgressHandler(Request request, String transferId) {
    final bundleId = _callerBundleId(request);
    if (bundleId == null) return unauthorizedResponse();
    return _streamProgress(transferId, bundleId);
  }

  Future<Response> _cancelHandler(Request request, String transferId) async {
    final bundleId = _callerBundleId(request);
    if (bundleId == null) return unauthorizedResponse();
    return _cancel(transferId, bundleId);
  }

  Future<Response> _send(Request request) async {
    final token = bearerTokenFrom(request);
    if (token == null) return unauthorizedResponse();

    final bundleId = _appKitService.bundleIdForToken(token);
    if (bundleId == null) return unauthorizedResponse('Invalid app token');

    if (!_service.isAvailable) {
      return Response(503,
        body: jsonEncode({'error': 'Nearby transfer is not available'}),
        headers: {'content-type': 'application/json'},
      );
    }

    final body = await request.readAsString();
    Map<String, dynamic> payload;
    try {
      payload = jsonDecode(body) as Map<String, dynamic>;
    } catch (_) {
      return Response(400, body: 'Invalid JSON');
    }

    final targetDeviceId = payload['targetDeviceId'] as String?;
    if (targetDeviceId == null || targetDeviceId.isEmpty) {
      return Response(400, body: 'targetDeviceId is required');
    }

    final rawFiles = payload['files'] as List?;
    if (rawFiles == null || rawFiles.isEmpty) {
      return Response(400, body: 'files is required and must not be empty');
    }

    final files = rawFiles.map((f) {
      final m = f as Map<String, dynamic>;
      return TransferFileInfo(
        fileName: m['fileName'] as String? ?? '',
        size: m['size'] as int? ?? 0,
        filePath: m['filePath'] as String? ?? '',
        mimeType: m['mimeType'] as String?,
      );
    }).toList();

    final dataDir = _dataDirResolver?.call(bundleId);

    final session = await _service.sendFiles(
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      files: files,
      dataDir: dataDir,
    );

    if (session == null) {
      return Response(400,
        body: jsonEncode({'error': 'Transfer failed or path validation error'}),
        headers: {'content-type': 'application/json'},
      );
    }

    if (session.state == TransferState.failed) {
      return Response(502,
        body: jsonEncode({
          'error': session.errorMessage ?? 'Target device unreachable',
          'transferId': session.transferId,
          'state': 'failed',
        }),
        headers: {'content-type': 'application/json'},
      );
    }

    return Response.ok(
      jsonEncode(session.toJson()),
      headers: {'content-type': 'application/json'},
    );
  }

  Future<Response> _listTransfers(Request request) async {
    final token = bearerTokenFrom(request);
    if (token == null) return unauthorizedResponse();

    final bundleId = _appKitService.bundleIdForToken(token);
    if (bundleId == null) return unauthorizedResponse('Invalid app token');

    final transfers = _service.getTransfersForBundle(bundleId);
    return Response.ok(
      jsonEncode(transfers.map((t) => t.toJson()).toList()),
      headers: {'content-type': 'application/json'},
    );
  }

  Future<Response> _getStatus(String transferId, String bundleId) async {
    final session = _ownedTransfer(transferId, bundleId);
    if (session == null) return _transferNotFound();

    return Response.ok(
      jsonEncode(session.toJson()),
      headers: {'content-type': 'application/json'},
    );
  }

  Response _streamProgress(String transferId, String bundleId) {
    final session = _ownedTransfer(transferId, bundleId);
    if (session == null) {
      return Response.notFound('Transfer not found');
    }

    StreamSubscription<TransferSession>? sub;
    Timer? keepAlive;
    final controller = StreamController<List<int>>(
      onCancel: () {
        sub?.cancel();
        keepAlive?.cancel();
      },
    );

    sub = _service.transferProgressStream
        .where((s) => s.transferId == transferId)
        .listen(
      (s) {
        final data = jsonEncode(s.toJson());
        controller.add(utf8.encode('data: $data\n\n'));
        if (s.state == TransferState.completed ||
            s.state == TransferState.failed) {
          keepAlive?.cancel();
          controller.close();
        }
      },
      onDone: () {
        keepAlive?.cancel();
        controller.close();
      },
      onError: (e) {
        keepAlive?.cancel();
        controller.close();
      },
    );

    keepAlive = Timer.periodic(
      const Duration(seconds: 15),
      (_) => controller.add(utf8.encode(': keep-alive\n\n')),
    );

    return Response.ok(
      controller.stream,
      headers: {
        'content-type': 'text/event-stream',
        'cache-control': 'no-cache',
        'connection': 'keep-alive',
      },
      context: {'shelf.io.buffer_output': false},
    );
  }

  Future<Response> _cancel(String transferId, String bundleId) async {
    if (_ownedTransfer(transferId, bundleId) == null) {
      return _transferNotFound();
    }

    final success = _service.cancelTransfer(transferId);
    if (!success) {
      return Response(400,
        body: jsonEncode({'error': 'Cannot cancel transfer'}),
        headers: {'content-type': 'application/json'},
      );
    }

    return Response.ok(
      jsonEncode({'status': 'cancelled'}),
      headers: {'content-type': 'application/json'},
    );
  }
}
