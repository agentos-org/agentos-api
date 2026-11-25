import 'dart:async';

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import '../../locator.dart';

final Logger _logger = Logger('TransferKitService');

/// TransferKit service for sending files to nearby AgentOS devices.
///
/// Sending is device-level: an app picks a device discovered through
/// DiscoveryKit and the receiving device handles the incoming files in its
/// built-in nearby transfer UI. Apps cannot receive files, set a receive
/// policy or read the transfer history.
class TransferKitService {
  TransferKitService({required AgentOSServiceLocator serviceLocator})
    : _serviceLocator = serviceLocator;

  final AgentOSServiceLocator _serviceLocator;

  final Map<String, TransferSession> _transfers = {};
  final _transferProgressController = StreamController<TransferSession>.broadcast();
  StreamSubscription<TransferSession>? _progressSub;

  NearbyServiceLocator? get _nearby =>
      _serviceLocator is NearbyServiceLocator
          ? _serviceLocator as NearbyServiceLocator
          : null;

  bool get isAvailable => _nearby != null && _nearby!.nearbyTransferEnabled;

  void _ensureProgressListener() {
    if (_progressSub != null) return;
    final nearby = _nearby;
    if (nearby == null) return;
    final stream = nearby.fileTransferProgressStream;
    if (stream == null) return;
    _progressSub = stream.listen((session) {
      _transfers[session.transferId] = session;
      _transferProgressController.add(session);
    });
  }

  /// Send files to a target device.
  ///
  /// Returns a [TransferSession] immediately with state=preparing.
  /// The actual transfer runs asynchronously; progress is reported via
  /// [transferProgressStream].
  ///
  /// [bundleId] is resolved from the bearer token.
  /// [dataDir] is the app's sandboxed data directory for path validation.
  Future<TransferSession?> sendFiles({
    required String targetDeviceId,
    required String bundleId,
    required List<TransferFileInfo> files,
    String? dataDir,
  }) async {
    final nearby = _nearby;
    if (nearby == null || !nearby.nearbyTransferEnabled) {
      return null;
    }
    _ensureProgressListener();

    // Validate all file paths are within the app's sandbox (skip if no sandbox configured)
    if (dataDir != null) {
      for (final file in files) {
        if (!_isPathInSandbox(file.filePath, dataDir)) {
          _logger.warning(
            'TransferKit: path traversal attempt: ${file.filePath} not in $dataDir',
          );
          return null;
        }
      }
    }

    // Create a preliminary session to return immediately
    final preliminarySession = TransferSession(
      transferId: 'tf-pending',
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      files: files,
      state: TransferState.preparing,
    );

    // Launch the transfer asynchronously without awaiting completion
    nearby.sendFiles(
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      files: files,
    ).then((session) {
      _transfers[session.transferId] = session;
      // If it completed/failed immediately (e.g. peer not found), emit one event
      if (session.state == TransferState.failed ||
          session.state == TransferState.completed) {
        _transferProgressController.add(session);
      }
    }).catchError((Object e) {
      _logger.warning('TransferKit: sendFiles error: $e');
    });

    // Wait briefly for the runtime to create the real session and emit initial event
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // Find the real session from the progress listener
    final realSession = _transfers.values
        .where((s) =>
            s.targetDeviceId == targetDeviceId &&
            s.bundleId == bundleId &&
            s.state != TransferState.completed &&
            s.state != TransferState.cancelled)
        .lastOrNull;

    if (realSession != null) {
      return realSession;
    }

    // Check if a session was completed/failed immediately
    final finishedSession = _transfers.values
        .where((s) =>
            s.targetDeviceId == targetDeviceId && s.bundleId == bundleId)
        .lastOrNull;

    return finishedSession ?? preliminarySession;
  }

  /// Get transfer status.
  TransferSession? getTransferStatus(String transferId) =>
      _transfers[transferId];

  /// Get all transfers for a bundle.
  List<TransferSession> getTransfersForBundle(String bundleId) =>
      _transfers.values.where((t) => t.bundleId == bundleId).toList();

  /// Cancel a transfer.
  bool cancelTransfer(String transferId) {
    final session = _transfers[transferId];
    if (session == null) return false;
    if (session.state == TransferState.completed ||
        session.state == TransferState.cancelled) {
      return false;
    }
    session.state = TransferState.cancelled;
    return true;
  }

  /// Get transfer progress stream for SSE.
  Stream<TransferSession> get transferProgressStream {
    _ensureProgressListener();
    return _transferProgressController.stream;
  }

  void dispose() {
    _progressSub?.cancel();
    _transferProgressController.close();
  }

  // --- Private ---

  bool _isPathInSandbox(String filePath, String sandboxDir) {
    final canonicalFile = p.canonicalize(filePath);
    final canonicalDir = p.canonicalize(sandboxDir);
    return canonicalFile.startsWith(canonicalDir);
  }
}
