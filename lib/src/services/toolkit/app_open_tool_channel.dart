import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'app_open_tool_contract.dart';
import 'app_open_tool_provider.dart';

/// Reads the API-defined registration frame on an already authenticated local
/// transport. The host authenticates the peer before calling this method.
Future<AppOpenToolRegistration> readAppOpenToolRegistration(
  AppOpenToolChannel channel, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final hello = await channel.frames.first.timeout(timeout);
  if (hello['type'] != 'register' ||
      hello['protocol'] != 1 ||
      utf8.encode(jsonEncode(hello)).length > 64 * 1024) {
    throw const FormatException('Invalid App OpenTool registration.');
  }
  final token = hello['appKitToken'];
  if (token is! String || token.isEmpty || token.length > 256) {
    throw const FormatException('An AppKit subscription is required.');
  }
  return AppOpenToolRegistration(
    declaration: AppOpenToolDeclaration.fromJson(hello),
    appKitToken: token,
  );
}

/// A local peer proves possession of the credential for its AppKit stream.
/// This credential is private to the App and host; never expose it to tools.
class AppOpenToolRegistration {
  const AppOpenToolRegistration({
    required this.declaration,
    required this.appKitToken,
  });

  final AppOpenToolDeclaration declaration;
  final String appKitToken;
}

/// Completes transport registration after the host accepts the peer identity.
Future<void> acceptAppOpenToolRegistration(AppOpenToolChannel channel) async {
  channel.allowFullFrames();
  await channel.send({'type': 'registered', 'protocol': 1});
}

class AppOpenToolDescription {
  const AppOpenToolDescription({required this.schema, required this.functions});
  final Map<String, dynamic> schema;
  final List<AppOpenToolFunction> functions;
}

/// Validate the API's version/load handshake before a host exposes a backend.
Future<AppOpenToolDescription> readAppOpenToolDescription(
  AppOpenToolSession session,
  AppOpenToolDeclaration declaration,
) async {
  final version = await session.request(
    'version',
    timeout: const Duration(seconds: 5),
  );
  if (version.status != 200 ||
      version.body is! Map ||
      (version.body as Map)['version'] is! String) {
    throw const FormatException('Invalid App OpenTool version response.');
  }
  final loaded = await session.request(
    'load',
    timeout: const Duration(seconds: 5),
  );
  if (loaded.status != 200 || loaded.body is! Map) {
    throw const FormatException('App OpenTool schema could not be loaded.');
  }
  final schema = Map<String, dynamic>.from(loaded.body as Map);
  return AppOpenToolDescription(
    schema: schema,
    functions: parseAppOpenToolSchema(schema, declaration),
  );
}

/// Length-prefixed JSON frames over an already authenticated local connection.
/// A frame consists of a four-byte big-endian length and a UTF-8 JSON object.
class AppOpenToolChannel {
  AppOpenToolChannel(this.socket, {int initialMaxFrameBytes = maxFrameBytes})
    : _maxIncomingFrameBytes = initialMaxFrameBytes {
    _subscription = socket.listen(_onBytes, onError: _onError, onDone: _onDone);
  }

  static const int maxFrameBytes = 16 * 1024 * 1024;
  final Socket socket;
  // The first subscriber reads the registration; the session then takes over.
  final _frames = StreamController<Map<String, dynamic>>.broadcast();
  late final StreamSubscription<Uint8List> _subscription;
  final _header = Uint8List(4);
  int _headerLength = 0;
  int? _expectedLength;
  BytesBuilder? _body;
  int _bodyLength = 0;
  int _maxIncomingFrameBytes;
  bool _closed = false;

  Stream<Map<String, dynamic>> get frames => _frames.stream;

  void allowFullFrames() => _maxIncomingFrameBytes = maxFrameBytes;

  Future<void> send(Map<String, Object?> message) async {
    if (_closed) throw const SocketException('App OpenTool connection closed.');
    final bytes = utf8.encode(jsonEncode(message));
    if (bytes.isEmpty || bytes.length > maxFrameBytes) {
      throw const FormatException('App OpenTool frame is too large.');
    }
    final header = ByteData(4)..setUint32(0, bytes.length, Endian.big);
    socket.add(header.buffer.asUint8List());
    socket.add(bytes);
    await socket.flush();
  }

  void _onBytes(Uint8List data) {
    try {
      var offset = 0;
      while (offset < data.length) {
        if (_expectedLength == null) {
          final remaining = 4 - _headerLength;
          final available = data.length - offset;
          final count = remaining < available ? remaining : available;
          _header.setRange(_headerLength, _headerLength + count, data, offset);
          _headerLength += count;
          offset += count;
          if (_headerLength != 4) continue;
          final length = ByteData.sublistView(_header).getUint32(0, Endian.big);
          if (length == 0 || length > _maxIncomingFrameBytes) {
            throw const FormatException('Invalid App OpenTool frame length.');
          }
          _expectedLength = length;
          _body = BytesBuilder(copy: false);
          _bodyLength = 0;
        }
        final remaining = _expectedLength! - _bodyLength;
        final available = data.length - offset;
        final count = remaining < available ? remaining : available;
        if (count > 0) {
          _body!.add(Uint8List.sublistView(data, offset, offset + count));
          _bodyLength += count;
          offset += count;
        }
        if (_bodyLength == _expectedLength) {
          final decoded = jsonDecode(utf8.decode(_body!.takeBytes()));
          if (decoded is! Map<String, dynamic>) {
            throw const FormatException(
              'App OpenTool frames must be JSON objects.',
            );
          }
          _expectedLength = null;
          _headerLength = 0;
          _body = null;
          _bodyLength = 0;
          _frames.add(decoded);
        }
      }
    } on Object catch (error, stack) {
      _onError(error, stack);
      socket.destroy();
    }
  }

  void _onError(Object error, [StackTrace? stack]) {
    if (!_frames.isClosed) _frames.addError(error, stack);
    socket.destroy();
    _onDone();
  }

  void _onDone() {
    if (_closed) return;
    _closed = true;
    if (!_frames.isClosed) _frames.close();
  }

  Future<void> close() async {
    _closed = true;
    await _subscription.cancel();
    socket.destroy();
    if (!_frames.isClosed) await _frames.close();
  }
}

class _PendingRequest {
  _PendingRequest({required this.method, required this.streaming});
  final String? method;
  final bool streaming;
  final response = Completer<AppOpenToolBackendResponse>();
  final events = StreamController<Map<String, dynamic>>();
  Timer? timer;
  int bufferedBytes = 0;
  int bufferedEvents = 0;
}

/// One live backend. Requests and stream events share the local channel and
/// are correlated independently, so a long stream does not block other calls.
class AppOpenToolSession {
  AppOpenToolSession({required this.channel, required this.onDisconnected}) {
    _subscription = channel.frames.listen(
      _onFrame,
      onError: _onError,
      onDone: _onDone,
    );
    _heartbeat = Timer.periodic(const Duration(seconds: 5), (_) {
      if (DateTime.now().difference(_lastHeartbeat) >
          const Duration(seconds: 15)) {
        unawaited(close());
      } else {
        unawaited(
          channel.send({'type': 'ping'}).catchError((Object _) => close()),
        );
      }
    });
  }

  static const maxConcurrentRequests = 32;
  final AppOpenToolChannel channel;
  final void Function(AppOpenToolSession session) onDisconnected;
  final Map<String, _PendingRequest> _pending = {};
  late final StreamSubscription<Map<String, dynamic>> _subscription;
  late final Timer _heartbeat;
  DateTime _lastHeartbeat = DateTime.now();
  int _nextId = 0;
  bool _closed = false;
  bool get isClosed => _closed;

  Future<AppOpenToolBackendResponse> request(
    String operation, {
    Map<String, Object?>? body,
    String? method,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final pending = _createPending(method: method, streaming: false);
    final id = _pending.entries
        .firstWhere((entry) => identical(entry.value, pending))
        .key;
    try {
      final results = await Future.wait<Object?>([
        channel.send({
          'type': 'request',
          'id': id,
          'operation': operation,
          if (body != null) 'body': body,
        }),
        pending.response.future,
      ]).timeout(timeout);
      return results.last as AppOpenToolBackendResponse;
    } on TimeoutException {
      unawaited(close());
      rethrow;
    } finally {
      _removePending(id);
    }
  }

  Future<AppOpenToolBackendStream> streamRequest(
    Map<String, Object?> body, {
    required String method,
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final pending = _createPending(method: method, streaming: true);
    final id = _pending.entries
        .firstWhere((entry) => identical(entry.value, pending))
        .key;
    pending.events.onCancel = () {
      if (_pending.containsKey(id)) {
        unawaited(
          channel.send({'type': 'cancel', 'id': id}).catchError((Object _) {}),
        );
        _removePending(id);
      }
    };
    try {
      final results = await Future.wait<Object?>([
        channel.send({
          'type': 'request',
          'id': id,
          'operation': 'streamCall',
          'body': body,
        }),
        pending.response.future,
      ]).timeout(timeout);
      final response = results.last as AppOpenToolBackendResponse;
      if (response.status < 200 || response.status >= 300) _removePending(id);
      return AppOpenToolBackendStream(
        response: response,
        events: pending.events.stream.map((event) {
          pending.bufferedEvents--;
          pending.bufferedBytes -= utf8.encode(jsonEncode(event)).length;
          return event;
        }),
      );
    } on TimeoutException {
      unawaited(close());
      _removePending(id);
      rethrow;
    } on Object {
      _removePending(id);
      rethrow;
    }
  }

  _PendingRequest _createPending({
    required String? method,
    required bool streaming,
  }) {
    if (_closed) {
      throw const AppOpenToolBackendException('App backend is unavailable.');
    }
    if (_pending.length >= maxConcurrentRequests) {
      throw const AppOpenToolBackendException(
        'App backend has too many concurrent requests.',
      );
    }
    final pending = _PendingRequest(method: method, streaming: streaming);
    _pending['${++_nextId}'] = pending;
    return pending;
  }

  void _onFrame(Map<String, dynamic> frame) {
    _lastHeartbeat = DateTime.now();
    final type = frame['type'];
    if (type == 'pong') return;
    final id = frame['id'];
    if (id is! String) return;
    final pending = _pending[id];
    if (pending == null) return;
    if (type == 'response') {
      final status = frame['status'];
      if (status is! int ||
          status < 100 ||
          status > 599 ||
          pending.response.isCompleted) {
        unawaited(close());
        return;
      }
      pending.response.complete(
        AppOpenToolBackendResponse(status: status, body: frame['body']),
      );
      if (pending.streaming) {
        pending.timer = Timer(
          const Duration(minutes: 30),
          () => _failPending(id, 'App OpenTool stream timed out.'),
        );
      }
    } else if (type == 'event' &&
        pending.streaming &&
        pending.response.isCompleted) {
      if (frame['event'] is! String || frame['data'] is! Map) {
        _failPending(id, 'App returned an invalid stream event.');
      } else if (!pending.events.isClosed) {
        final bytes = utf8.encode(jsonEncode(frame)).length;
        if (bytes > 1024 * 1024 ||
            pending.bufferedEvents >= 256 ||
            pending.bufferedBytes + bytes > 4 * 1024 * 1024) {
          unawaited(
            channel
                .send({'type': 'cancel', 'id': id})
                .catchError((Object _) {}),
          );
          _failPending(id, 'App OpenTool stream exceeded its buffer limit.');
        } else {
          pending.bufferedEvents++;
          pending.bufferedBytes += bytes;
          pending.events.add(frame);
        }
      }
    } else if (type == 'end' && pending.streaming) {
      if (!pending.response.isCompleted) {
        _failPending(id, 'App ended its stream before responding.');
      } else {
        _removePending(id);
      }
    }
  }

  void cancelMethod(String method) {
    for (final entry in _pending.entries.toList()) {
      if (entry.value.method == method) {
        unawaited(
          channel
              .send({'type': 'cancel', 'id': entry.key})
              .catchError((Object _) {}),
        );
        _failPending(
          entry.key,
          'App OpenTool method authorization was revoked.',
        );
      }
    }
  }

  void _failPending(String id, String message) {
    final pending = _pending[id];
    if (pending == null) return;
    final error = AppOpenToolBackendException(message);
    if (!pending.response.isCompleted) {
      pending.response.completeError(error);
    } else if (pending.streaming && !pending.events.isClosed) {
      pending.events.addError(error);
    }
    _removePending(id);
  }

  void _removePending(String id) {
    final pending = _pending.remove(id);
    pending?.timer?.cancel();
    if (pending != null && !pending.events.isClosed) {
      unawaited(pending.events.close());
    }
  }

  void _onError(Object error, StackTrace stack) => _onDone();

  void _onDone() {
    if (_closed) return;
    _closed = true;
    _heartbeat.cancel();
    for (final id in _pending.keys.toList()) {
      _failPending(id, 'App OpenTool backend disconnected.');
    }
    onDisconnected(this);
    unawaited(channel.close());
  }

  Future<void> close() async {
    if (_closed) return;
    _onDone();
    await _subscription.cancel();
    await channel.close();
  }
}
