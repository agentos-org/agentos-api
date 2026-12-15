import '../appkit/appkit_service.dart';
import 'app_open_tool_contract.dart';

/// The host discovers and manages App backends; the Gateway owns HTTP, ToolKit
/// adaptation, and event-stream serialization. No HTTP framework types cross
/// this boundary.
abstract interface class AppOpenToolProvider {
  /// Whether App tools can be accessed only by a direct loopback connection.
  bool get loopbackOnly;

  /// Whether only a host-issued internal tool client can discover or use them.
  /// AppKit bundle identifiers supplied by external clients do not grant access.
  bool get internalOnly;

  Future<List<Map<String, Object?>>> listTools({required bool all});

  /// Resolves a currently available App backend. The host decides whether an
  /// absent App is unknown or temporarily unavailable.
  Future<AppOpenToolBackend> resolve(String bundleId);
}

/// Host-side registration for HTTP-bound App OpenTool backends attached to a
/// live local AppKit subscription.
abstract interface class AppOpenToolRegistrar {
  Future<void> registerHttp(
    AppKitSubscription subscription,
    AppOpenToolDeclaration declaration, {
    required int port,
    required String callbackKey,
  });
}

/// A resolved live App backend. The host enforces its own function grants.
abstract interface class AppOpenToolBackend {
  Future<AppOpenToolBackendResponse> load({required Map<String, String> query});
  Future<AppOpenToolBackendResponse> call(AppOpenToolCall call);
  Future<AppOpenToolBackendStream> streamCall(AppOpenToolCall call);
}

class AppOpenToolCall {
  const AppOpenToolCall({
    required this.id,
    required this.method,
    required this.params,
    this.query = const {},
  });
  final String id;
  final String method;
  final Map<String, dynamic> params;
  final Map<String, String> query;

  Map<String, Object?> toJsonRpc() => {
    'jsonrpc': '2.0.0',
    'id': id,
    'method': method,
    'params': params,
  };
}

class AppOpenToolBackendResponse {
  const AppOpenToolBackendResponse({required this.status, this.body});
  final int status;
  final Object? body;
}

/// Events use the API wire contract: an `event` name and JSON-object `data`.
class AppOpenToolBackendStream {
  const AppOpenToolBackendStream({
    required this.response,
    required this.events,
  });
  final AppOpenToolBackendResponse response;
  final Stream<Map<String, dynamic>> events;
}

class AppOpenToolBackendException implements Exception {
  const AppOpenToolBackendException(this.message);
  final String message;
  @override
  String toString() => message;
}

class AppOpenToolNotFound implements Exception {
  const AppOpenToolNotFound();
}

class AppOpenToolPermissionDenied implements Exception {
  const AppOpenToolPermissionDenied();
}