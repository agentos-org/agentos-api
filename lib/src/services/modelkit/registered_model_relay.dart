import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:lite_oneapi/lite_oneapi.dart' as lite;
// The published gateway exposes its adapter registries, but not their Meta type.
// Keep the 0.4 adapter integration here, without loading its file-based global config.
// ignore: implementation_imports
import 'package:lite_oneapi/src/api/meta.dart';
// ignore: implementation_imports
import 'package:lite_oneapi/src/adapters/adapter.dart';
// ignore: implementation_imports
import 'package:lite_oneapi/src/define.dart';
// ignore: implementation_imports
import 'package:lite_oneapi/src/adapters/exception.dart';
import 'package:mime/mime.dart';
import 'package:shelf/shelf.dart' as shelf;

import '../../locator.dart';
import 'custom_model_endpoint.dart';
import 'model_protocol.dart';

/// A request prepared by the registered vendor's Lite OneAPI adapter. ModelKit
/// supplies the transport so SSE, multipart uploads and binary audio stay bytes.
class RegisteredModelRelay {
  // Consumed on the Harness -> ModelKit hop only. In particular, never add
  // this to the adapter's upstream request header allowlist.
  static const progressHeader = 'x-agentos-staged-progress';
  static final _progressRequest = RegExp(
    r'^(attempt-[A-Za-z0-9_-]{22}) (stream-[A-Za-z0-9_-]{22})$',
  );

  RegisteredModelRelay._(
    this.uri,
    this.headers,
    this.body,
    this.adapter,
    this.meta,
    this._progress,
  );
  final Uri uri;
  final Map<String, String> headers;
  final List<int>? body;
  final LLMAdapter adapter;
  final Meta meta;
  final (String, String)? _progress;

  static Future<RegisteredModelRelay> prepare({
    required LlmModelInfo model,
    required CustomModelEndpoint endpoint,
    required String method,
    required String path,
    required Map<String, String> headers,
    required Map<String, String> query,
    required List<int>? body,
    required ModelMultipart? multipart,
    required bool stream,
  }) async {
    final base = model.baseUrl ?? '';
    if (!CustomModelEndpoint.validBaseUrl(base)) {
      throw const FormatException('Invalid registered upstream Base URL.');
    }
    final vendor = model.provider == 'openai_compatible'
        ? 'openai'
        : model.provider;
    final adapter = switch (endpoint) {
      CustomModelEndpoint.responses => lite.responsesAdapterMapper[vendor],
      CustomModelEndpoint.messages => lite.messagesAdapterMapper[vendor],
      CustomModelEndpoint.chat => lite.channelAdapterMapper[vendor],
      _ => lite.channelAdapterMapper['openai'],
    };
    if (adapter == null || !endpoint.supportsVendor(model.provider)) {
      throw FormatException(
        'Adapter ${model.provider} does not support ${endpoint.path}.',
      );
    }
    if (endpoint == CustomModelEndpoint.transcriptions && multipart == null) {
      throw const FormatException(
        'Audio transcriptions require multipart/form-data.',
      );
    }

    if (endpoint != CustomModelEndpoint.transcriptions && multipart != null) {
      throw const FormatException('This endpoint requires a JSON body.');
    }
    final resource =
        endpoint == CustomModelEndpoint.responses ||
            endpoint == CustomModelEndpoint.messages
        ? modelProtocolSubPath(path)
        : '';
    Map<String, dynamic>? data;
    if (multipart == null && body != null && body.isNotEmpty) {
      final decoded = jsonDecode(utf8.decode(body));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('Expected a JSON object.');
      }
      data = decoded;
      for (final key in const [
        'base_url',
        'baseUrl',
        'endpoint',
        'url_path',
        'urlPath',
        'adapter',
        'channel',
        'apiKey',
        'api_key',
      ]) {
        data.remove(key);
      }
      if (resource.isEmpty || data.containsKey('model')) {
        data['model'] = model.name;
      }
    }
    final request = shelf.Request(
      method,
      Uri.parse('http://localhost${endpoint.path}'),
      headers: {
        if (multipart != null) 'content-type': multipart.contentType,
        if (multipart == null) 'content-type': 'application/json',
        for (final name in const [
          'anthropic-version',
          'anthropic-beta',
          'accept',
        ])
          if (headers[name] != null) name: headers[name]!,
      },
    );
    // Lite OneAPI's published model mapping supplies versioned roots for
    // Doubao and GLM. Other canonical prefixes come from the adapter itself.
    final providerRoot = switch (vendor) {
      'doubao' => '/api/v3',
      'glm' => '/api/paas/v4',
      _ => '',
    };
    final meta =
        Meta(model: model.name, isStream: stream, requestBody: jsonEncode(data))
          ..adapterName = vendor
          ..mode = getByPath(endpoint.path)
          ..baseUrl = 'http://localhost$providerRoot'
          ..isCustomBaseUrl = model.provider == 'openai_compatible'
          ..useOriginalAuthorization = true
          ..originalApiKeyWithBearer = '';
    adapter.init(meta);
    // Ask the adapter for its native path. Credentials go only to the
    // configured origin, including when that origin is a private reverse proxy.
    try {
      final nativePath = Uri.parse(adapter.getRequestURL(request, meta)).path;
      final uri = _upstreamUri(
        Uri.parse(base),
        nativePath + resource,
        query,
        providerRoot,
      );
      meta
        ..baseUrl = uri.origin
        ..endpoint = uri.path
        ..isCustomBaseUrl = true;
      // Run vendor-specific URL validation on the actual destination as well.
      final checkedUri = Uri.parse(adapter.getRequestURL(request, meta))
          .replace(queryParameters: query.isEmpty ? null : query);
      final outboundHeaders = {
        for (final entry in adapter.setupRequestHeaders(request, meta).entries)
          if (entry.key.toLowerCase() != 'content-length' &&
              entry.key.toLowerCase() != 'host')
            entry.key.toLowerCase(): entry.value,
      };
      if (endpoint == CustomModelEndpoint.speech) {
        outboundHeaders['accept'] = headers['accept'] ?? '*/*';
      }
      final key = model.apiKey?.trim() ?? '';
      if (key.isNotEmpty) {
        outboundHeaders[adapter.apiKeyHeaderName.toLowerCase()] = adapter
            .formatOriginalApiKey('Bearer $key');
      }
      List<int>? bytes;
      if (multipart != null) {
        bytes = multipart.withModel(model.name);
      } else if (data != null) {
        final outbound = endpoint.task == 'chat' && resource.isEmpty
            ? await adapter.convertRequest(request, meta)
            : data;
        if (endpoint == CustomModelEndpoint.chat &&
            model.provider == 'openai_compatible' &&
            _qwen3.hasMatch(model.name) &&
            data['enable_thinking'] == false) {
          // The OpenAI adapter strips this hint. Compatible Qwen servers
          // read it at the top level or via the vLLM/SGLang chat template.
          // Keep the registered URL, auth and explicit reasoning effort.
          final template = outbound['chat_template_kwargs'];
          if (template != null &&
              (template is! Map ||
                  (template.containsKey('enable_thinking') &&
                      template['enable_thinking'] != false))) {
            throw const FormatException(
              'Invalid or conflicting Qwen thinking controls.',
            );
          }
          outbound['enable_thinking'] = false;
          outbound['chat_template_kwargs'] = {
            if (template is Map) ...template,
            'enable_thinking': false,
          };
        }
        bytes = utf8.encode(jsonEncode(outbound));
      }
      final progress =
          stream && vendor == 'deepseek' && endpoint == CustomModelEndpoint.chat
          ? _progressRequest.firstMatch(headers[progressHeader] ?? '')
          : null;
      return RegisteredModelRelay._(
        checkedUri,
        outboundHeaders,
        bytes,
        adapter,
        meta,
        progress == null ? null : (progress[1]!, progress[2]!),
      );
    } on UnsupportedRequestException catch (error) {
      throw FormatException(error.message);
    }
  }

  static final _qwen3 = RegExp(
    r'(?:^|/)qwen3(?:[.:-]|$)',
    caseSensitive: false,
  );

  Future<shelf.Response?> adaptResponse(
    int status,
    Map<String, String> headers,
    Stream<List<int>> stream,
  ) async {
    if (meta.mode != RelayMode.ChatCompletions) return null;
    return adapter.doResponse(
      shelf.Response(
        status,
        headers: headers,
        body: stream,
        context: {
          if (_progress != null) 'lite_oneapi.stagedProgress': _progress,
        },
      ),
      meta,
    );
  }

  static Uri _upstreamUri(
    Uri base,
    String path,
    Map<String, String> query,
    String providerRoot,
  ) {
    var deployment = base.path.replaceFirst(RegExp(r'/$'), '');
    if (providerRoot.isNotEmpty && deployment.endsWith(providerRoot)) {
      deployment = deployment.substring(
        0,
        deployment.length - providerRoot.length,
      );
    } else if (providerRoot.isNotEmpty &&
        path.startsWith('$providerRoot/') &&
        RegExp(r'/v[0-9]+$').hasMatch(deployment)) {
      // An explicitly versioned alternate API root, such as a coding plan.
      path = path.substring(providerRoot.length);
    }
    final prefix = Uri.parse(base.origin)
        .replace(path: deployment)
        .pathSegments
        .where((item) => item.isNotEmpty)
        .toList();
    final route = path.split('/').where((item) => item.isNotEmpty).toList();
    var overlap = prefix.length < route.length ? prefix.length : route.length;
    while (overlap > 0 &&
        prefix.sublist(prefix.length - overlap).join('/') !=
            route.take(overlap).join('/')) {
      overlap--;
    }
    // A common Base URL ends in /v1 even when the native route inserts a
    // provider prefix immediately before that version (e.g. DashScope).
    if (overlap == 0 &&
        prefix.isNotEmpty &&
        RegExp(r'^v[0-9]+$').hasMatch(prefix.last)) {
      if (route.firstOrNull == 'v1') {
        overlap = 1;
      } else if (route.contains('v1')) {
        prefix.removeLast();
      }
    }
    return base.replace(
      pathSegments: [...prefix, ...route.skip(overlap)],
      queryParameters: query.isEmpty ? null : query,
    );
  }
}

class ModelMultipart {
  ModelMultipart._(this.contentType, this.boundary, this.parts, this.model);
  final String contentType;
  final String boundary;
  final List<({Map<String, String> headers, List<int> bytes, bool model})>
  parts;
  final String? model;

  static Future<ModelMultipart?> parse(String? type, List<int>? body) async {
    if (type == null || !type.toLowerCase().startsWith('multipart/form-data')) {
      return null;
    }
    final boundary = HeaderValue.parse(type).parameters['boundary'];
    if (boundary == null || boundary.isEmpty || body == null) {
      throw const FormatException('Missing multipart boundary or body.');
    }
    final parts =
        <({Map<String, String> headers, List<int> bytes, bool model})>[];
    String? model;
    await for (final part in MimeMultipartTransformer(
      boundary,
    ).bind(Stream.value(body))) {
      final disposition = HeaderValue.parse(
        part.headers['content-disposition'] ?? '',
      );
      final isModel =
          disposition.value.toLowerCase() == 'form-data' &&
          disposition.parameters['name'] == 'model' &&
          !disposition.parameters.containsKey('filename');
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in part) {
        buffer.add(chunk);
      }
      final bytes = buffer.takeBytes();
      if (isModel) {
        if (model != null) {
          throw const FormatException('Duplicate multipart model field.');
        }
        model = utf8.decode(bytes).trim();
      }
      parts.add((headers: part.headers, bytes: bytes, model: isModel));
    }
    return ModelMultipart._(type, boundary, parts, model);
  }

  List<int> withModel(String name) => [
    for (final part in parts) ...[
      ...ascii.encode('--$boundary\r\n'),
      for (final entry in part.headers.entries)
        ...utf8.encode('${entry.key}: ${entry.value}\r\n'),
      13,
      10,
      ...(part.model ? utf8.encode(name) : part.bytes),
      13,
      10,
    ],
    if (model == null)
      ...utf8.encode(
        '--$boundary\r\nContent-Disposition: form-data; name="model"\r\n\r\n$name\r\n',
      ),
    ...ascii.encode('--$boundary--\r\n'),
  ];
}
