import 'dart:async';
import 'dart:io';

import '../../locator.dart';
import '../../config.dart';

/// OpenTool client response
class OpenToolClientResponse {
  OpenToolClientResponse({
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

/// OpenTool Client
///
/// Used to proxy requests to OpenTool service
class OpenToolClient {
  /// Creates OpenToolClient
  ///
  /// Priority:
  /// 1. Explicitly provided [baseUri]
  /// 2. Obtained from [serviceLocator]
  /// 3. Use default port
  OpenToolClient({
    Uri? baseUri,
    HttpClient? httpClient,
    AgentOSServiceLocator? serviceLocator,
  }) : _baseUri = baseUri,
       _httpClient = httpClient ?? HttpClient(),
       _ownsHttpClient = httpClient == null,
       _serviceLocator = serviceLocator ?? DefaultServiceLocator();

  static final Object _cancellationKey = Object();
  final Uri? _baseUri;
  final HttpClient _httpClient;
  final bool _ownsHttpClient;
  final AgentOSServiceLocator _serviceLocator;

  /// Gets the currently used ServiceLocator
  AgentOSServiceLocator get serviceLocator => _serviceLocator;

  /// Sends a buffered request with a deadline that also cancels its I/O.
  ///
  /// Keep calling [send] so implementations overriding it remain usable. The
  /// cancellation context is private to this request, not the shared client.
  /// With an injected shared [HttpClient], a connection still being opened
  /// cannot be aborted individually until `openUrl` returns its request.
  Future<OpenToolClientResponse> sendBufferedWithTimeout({
    required String method,
    required String path,
    required Duration timeout,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
  }) {
    final cancellation = _RequestCancellation();
    return runZoned(
      () => send(
        method: method,
        path: path,
        headers: headers,
        queryParameters: queryParameters,
        body: body,
      ),
      zoneValues: {_cancellationKey: cancellation},
    ).timeout(
      timeout,
      onTimeout: () {
        cancellation.cancel();
        throw TimeoutException('OpenTool request timed out', timeout);
      },
    );
  }

  /// Sends request to OpenTool service
  Future<OpenToolClientResponse> send({
    required String method,
    required String path,
    Map<String, String>? headers,
    Map<String, String>? queryParameters,
    List<int>? body,
    bool streamResponse = false,
  }) async {
    final cancellation =
        Zone.current[_cancellationKey] as _RequestCancellation?;
    // A private client also lets a timeout cancel an in-progress connection
    // attempt without closing requests using the normal shared client.
    final privateClient = cancellation != null && _ownsHttpClient
        ? HttpClient()
        : null;
    cancellation?.onCancel(() => privateClient?.close(force: true));
    try {
      final baseUri = await _resolveBaseUri();
      cancellation?.throwIfCancelled();
      if (baseUri == null) {
        return OpenToolClientResponse(
          statusCode: 503,
          headers: {'content-type': 'application/json'},
          bodyBytes: '{"error": "OpenTool service unavailable"}'.codeUnits,
        );
      }

      final uri = _buildUri(baseUri, path, queryParameters);
      final request = await (privateClient ?? _httpClient).openUrl(method, uri);
      cancellation?.onCancel(request.abort);
      cancellation?.throwIfCancelled();
      _applyRequestHeaders(request, headers);
      if (body != null && body.isNotEmpty) {
        request.add(body);
      }
      final response = await request.close();
      final responseHeaders = _sanitizeResponseHeaders(response.headers);
      if (streamResponse) {
        return OpenToolClientResponse(
          statusCode: response.statusCode,
          headers: responseHeaders,
          bodyStream: response,
        );
      }
      final List<int> bytes;
      if (cancellation == null) {
        bytes = await response.fold<List<int>>(<int>[], (buffer, data) {
          buffer.addAll(data);
          return buffer;
        });
      } else {
        final iterator = StreamIterator(response);
        cancellation.onCancel(
          () => unawaited(iterator.cancel().catchError((Object _) {})),
        );
        cancellation.throwIfCancelled();
        bytes = <int>[];
        try {
          while (await iterator.moveNext()) {
            bytes.addAll(iterator.current);
          }
        } finally {
          await iterator.cancel();
        }
      }
      return OpenToolClientResponse(
        statusCode: response.statusCode,
        headers: responseHeaders,
        bodyBytes: bytes,
      );
    } finally {
      privateClient?.close(force: true);
    }
  }

  Future<Uri?> _resolveBaseUri() async {
    if (_baseUri != null) {
      return _baseUri;
    }
    final port = await _serviceLocator.getServicePort(
      ApiConfig.serviceOpentool,
    );
    if (port == null) {
      return null;
    }
    return Uri.parse(ApiConfig.getInternalOpenToolUrl(port));
  }

  Uri _buildUri(
    Uri baseUri,
    String path,
    Map<String, String>? queryParameters,
  ) {
    final joinedPath = _joinPaths(baseUri.path, path);
    return baseUri.replace(
      path: joinedPath,
      queryParameters: (queryParameters == null || queryParameters.isEmpty)
          ? null
          : queryParameters,
    );
  }

  void _applyRequestHeaders(
    HttpClientRequest request,
    Map<String, String>? headers,
  ) {
    if (headers == null) {
      return;
    }
    headers.forEach((name, value) {
      final lowerName = name.toLowerCase();
      if (_isHopByHopHeader(lowerName) ||
          lowerName == 'host' ||
          lowerName == 'content-length') {
        return;
      }
      request.headers.set(name, value);
    });
  }

  Map<String, String> _sanitizeResponseHeaders(HttpHeaders headers) {
    final result = <String, String>{};
    headers.forEach((name, values) {
      final lowerName = name.toLowerCase();
      if (_isHopByHopHeader(lowerName) ||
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

  String _joinPaths(String basePath, String path) {
    final normalizedBase = basePath.isEmpty || basePath == '/' ? '' : basePath;
    final normalizedNext = path.startsWith('/') ? path : '/$path';
    if (normalizedBase.endsWith('/')) {
      return '${normalizedBase.substring(0, normalizedBase.length - 1)}'
          '$normalizedNext';
    }
    return '$normalizedBase$normalizedNext';
  }
}

class _RequestCancellation {
  bool _cancelled = false;
  final _callbacks = <void Function()>[];

  void onCancel(void Function() callback) {
    if (_cancelled) {
      callback();
    } else {
      _callbacks.add(callback);
    }
  }

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final callback in _callbacks) {
      callback();
    }
    _callbacks.clear();
  }

  void throwIfCancelled() {
    if (_cancelled) throw TimeoutException('OpenTool request was cancelled');
  }
}
