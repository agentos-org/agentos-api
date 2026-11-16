import 'dart:async';

import 'package:logging/logging.dart';

/// Local delivery bridge for third-party app authorization requests (new AuthKit flow).
///
/// In the new flow the authorization authority is the AgentOS Server: the third-party server first creates an authorization request on the Server
/// and gets a `launchUri`; the third-party client delivers the `launchUri` to this machine through the SDK,
/// and AgentOS Desktop talks to the Server and shows a trusted authorization page.
///
/// This class only handles the "delivery" part and deliberately does not do the following:
/// - it does not talk to the AgentOS Server (Desktop does that with its own session credentials)
/// - it does not issue or hold any OAuth credentials
/// - it does not persist authorization records
///
/// It is therefore unrelated to the local `AuthKitService` that will be retired, and can live on independently.
class AuthKitBridge {
  AuthKitBridge({Logger? logger})
      : _logger = logger ?? Logger('agentos_api.authkit');

  final Logger _logger;

  AuthKitHandler? _handler;

  /// Whether the host (Desktop) has registered a handler.
  bool get hasHandler => _handler != null;

  /// Registered by the host once the UI is ready; registering again replaces the old handler.
  void registerHandler(AuthKitHandler handler) {
    _handler = handler;
    _logger.info('AuthKit handler registered');
  }

  void unregisterHandler() {
    _handler = null;
    _logger.info('AuthKit handler unregistered');
  }

  /// Deliver the authorization request to the host for display.
  ///
  /// When [waitForDecision] is false (default), the host returns [AuthKitPresentationStatus.opened] as soon as the authorization page is shown,
  /// without waiting for user action - the third-party client should rely on the transaction state of
  /// its own server rather than on the local return value.
  ///
  /// When [waitForDecision] is true it waits at most [decisionTimeout]; on timeout it still returns
  /// `opened` (shown but no conclusion yet), which is not treated as a failure.
  Future<AuthKitPresentation> deliver(
    AuthKitDelivery delivery, {
    bool waitForDecision = false,
    Duration decisionTimeout = const Duration(minutes: 3),
  }) async {
    final handler = _handler;
    if (handler == null) {
      _logger.warning(
        'AuthKit delivery rejected: no handler registered '
        '(bundleId=${delivery.bundleId})',
      );
      return AuthKitPresentation.failed(
        errorCode: AuthKitErrorCodes.desktopNotReady,
        message: 'AgentOS Desktop is not ready to present authorization',
      );
    }

    AuthKitPresentationHandle handle;
    try {
      handle = await handler(delivery);
    } catch (e, s) {
      _logger.severe('AuthKit handler threw: $e', e, s);
      return AuthKitPresentation.failed(
        errorCode: AuthKitErrorCodes.deliveryFailed,
        message: 'Failed to present authorization request',
      );
    }

    if (handle.presentation.status != AuthKitPresentationStatus.opened) {
      return handle.presentation;
    }

    final decision = handle.decision;
    if (!waitForDecision || decision == null) {
      return handle.presentation;
    }

    try {
      return await decision.timeout(decisionTimeout);
    } on TimeoutException {
      _logger.info(
        'AuthKit decision wait timed out, reporting opened '
        '(requestId=${delivery.requestId})',
      );
      return handle.presentation;
    } catch (e, s) {
      _logger.warning('AuthKit decision failed: $e', e, s);
      return AuthKitPresentation.failed(
        errorCode: AuthKitErrorCodes.deliveryFailed,
        message: 'Authorization decision could not be completed',
      );
    }
  }
}

/// Host handler: receives the delivery and returns the presentation result + an optional decision Future.
typedef AuthKitHandler = Future<AuthKitPresentationHandle>
    Function(AuthKitDelivery delivery);

/// Payload of one delivery.
class AuthKitDelivery {
  const AuthKitDelivery({
    required this.launchUri,
    required this.requestId,
    this.bundleId,
  });

  /// The original launch address that the third-party server got from the AgentOS Server, passed through unchanged.
  final String launchUri;

  /// The authorization request identifier parsed from [launchUri]; an opaque value to this machine.
  final String requestId;

  /// The AppKit bundleId of the sender. Only used for logs and local identification (e.g. bringing the window to the front),
  /// it is **not** the authorization subject - the subject is the `client_id` on the Server side.
  final String? bundleId;
}

/// The result of the presentation phase and (optionally) the later result of the user's decision.
class AuthKitPresentationHandle {
  const AuthKitPresentationHandle({
    required this.presentation,
    this.decision,
  });

  AuthKitPresentationHandle.opened({this.decision})
      : presentation = const AuthKitPresentation(
          status: AuthKitPresentationStatus.opened,
        );

  final AuthKitPresentation presentation;

  /// Completes after the user makes a choice; null when unsupported.
  final Future<AuthKitPresentation>? decision;
}

/// Local interaction state.
///
/// Deliberately contains no OAuth credentials: `submitted` only means Desktop has submitted the user's decision to the
/// AgentOS Server and does not mean the third-party login has completed.
enum AuthKitPresentationStatus { opened, submitted, denied, failed }

class AuthKitPresentation {
  const AuthKitPresentation({
    required this.status,
    this.errorCode,
    this.message,
  });

  const AuthKitPresentation.failed({
    required this.errorCode,
    this.message,
  }) : status = AuthKitPresentationStatus.failed;

  final AuthKitPresentationStatus status;
  final String? errorCode;
  final String? message;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'status': status.name,
        if (errorCode != null) 'errorCode': errorCode,
        if (message != null) 'message': message,
      };
}

/// Error codes for the delivery and presentation phases. The SDK-side enum must stay consistent with these.
class AuthKitErrorCodes {
  AuthKitErrorCodes._();

  /// The local gateway is unreachable (determined by the SDK from a connection failure).
  static const String desktopNotRunning = 'desktop_not_running';

  /// The gateway is running but Desktop has not registered an authorization handler yet (UI not ready).
  static const String desktopNotReady = 'desktop_not_ready';

  /// Desktop is not logged in to an AgentOS account.
  static const String desktopNotLoggedIn = 'desktop_not_logged_in';

  /// The `launchUri` is invalid (scheme/host mismatch or missing request_id).
  static const String invalidLaunchUri = 'invalid_launch_uri';

  /// The authorization request has expired.
  static const String authorizationExpired = 'authorization_expired';

  /// The authorization request does not exist or has already been handled.
  static const String authorizationNotFound = 'authorization_not_found';

  /// The AgentOS Server cannot be reached.
  static const String serverUnavailable = 'server_unavailable';

  /// The delivery channel failed.
  static const String deliveryFailed = 'delivery_failed';

  /// Timed out waiting for the local interaction.
  static const String timeout = 'timeout';
}

/// Parsing and validation of `agentos://oauth2/authorize?request_id=...`.
///
/// Desktop and the gateway share one implementation so that the validation rules in the two places cannot drift apart. Validity only depends on whether scheme /
/// host / path / `request_id` are present; `request_id` itself is treated as an opaque value.
class AuthKitLaunchUri {
  const AuthKitLaunchUri({
    required this.raw,
    required this.requestId,
  });

  static const String scheme = 'agentos';
  static const String host = 'oauth2';
  static const String path = '/authorize';
  static const String requestIdParam = 'request_id';

  final String raw;
  final String requestId;

  /// Returns null on parse failure (invalid scheme/host/path or missing `request_id`).
  static AuthKitLaunchUri? tryParse(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    if (uri.scheme.toLowerCase() != scheme) return null;
    if (uri.host.toLowerCase() != host) return null;

    final normalizedPath = uri.path.isEmpty ? path : uri.path;
    if (normalizedPath.toLowerCase() != path) return null;

    final requestId = uri.queryParameters[requestIdParam]?.trim();
    if (requestId == null || requestId.isEmpty) return null;

    return AuthKitLaunchUri(raw: trimmed, requestId: requestId);
  }

  static bool matches(Uri uri) {
    if (uri.scheme.toLowerCase() != scheme) return false;
    if (uri.host.toLowerCase() != host) return false;
    final normalizedPath = uri.path.isEmpty ? path : uri.path;
    return normalizedPath.toLowerCase() == path;
  }
}
