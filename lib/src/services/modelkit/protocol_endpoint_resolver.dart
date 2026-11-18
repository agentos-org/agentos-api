/// Resolves the upstream endpoint, authentication scheme and extra headers for
/// non-chat-completions protocols (OpenAI Responses, Anthropic Messages).
///
/// Official provider endpoints differ per protocol (for example DeepSeek serves
/// Anthropic Messages under `/anthropic/v1/messages` while its chat
/// completions live elsewhere), so the table below is ported from the
/// `lite_oneapi` adapters. Hosts that are not in the table (self-hosted
/// gateways, aggregators such as NewAPI/LiteLLM/OpenRouter, local servers)
/// keep the generic behavior: the inbound request path is appended to the
/// configured base URL and the upstream decides what it supports.
library;

import 'model_protocol.dart';

/// How the gateway authenticates against the upstream.
enum UpstreamAuth {
  /// `Authorization: Bearer <key>` only.
  bearer,

  /// `x-api-key: <key>` only (Anthropic-style).
  xApiKey,

  /// Both headers, for unknown Anthropic-compatible gateways that disagree on
  /// which one they read.
  both,
}

/// Result of [resolveProtocolRoute].
class ProtocolRoute {
  const ProtocolRoute({
    this.uri,
    this.auth = UpstreamAuth.bearer,
    this.headers = const <String, String>{},
    this.unsupportedMessage,
  });

  /// Fully resolved upstream URI. `null` means "use the generic base URL + path
  /// resolution" (unknown host) unless [unsupportedMessage] is set.
  final Uri? uri;

  /// Credential scheme to use against the upstream.
  final UpstreamAuth auth;

  /// Extra headers the upstream requires for this protocol.
  final Map<String, String> headers;

  /// Set when the host is a known official provider endpoint that does not
  /// offer the requested protocol. The request must be rejected locally.
  final String? unsupportedMessage;

  /// Whether the request must be rejected without contacting the upstream.
  bool get isUnsupported => unsupportedMessage != null;

  /// Whether the generic base URL + path resolution applies.
  bool get usesGenericUri => uri == null && unsupportedMessage == null;
}

/// One protocol endpoint of an official provider.
class _Endpoint {
  const _Endpoint(this.path, {this.auth = UpstreamAuth.xApiKey});

  /// Absolute upstream path of the endpoint (without any sub-resource).
  final String path;

  /// Credential scheme required by the endpoint.
  final UpstreamAuth auth;
}

/// Official provider endpoints, keyed by host.
class _ProviderProfile {
  const _ProviderProfile({
    required this.name,
    required this.hosts,
    this.messages,
    this.responses,
    this.dashscopeSse = false,
  });

  /// Human readable provider name used in error messages.
  final String name;

  /// Lower-case hosts that identify the provider.
  final List<String> hosts;

  /// Anthropic Messages endpoint, or `null` when the provider has none.
  final _Endpoint? messages;

  /// OpenAI Responses endpoint, or `null` when the provider has none.
  final _Endpoint? responses;

  /// Whether streaming Responses calls need `x-dashscope-sse: enable`.
  final bool dashscopeSse;
}

const List<_ProviderProfile> _providerProfiles = <_ProviderProfile>[
  _ProviderProfile(
    name: 'OpenAI',
    hosts: <String>['api.openai.com'],
    responses: _Endpoint('/v1/responses', auth: UpstreamAuth.bearer),
  ),
  _ProviderProfile(
    name: 'Anthropic',
    hosts: <String>['api.anthropic.com'],
    messages: _Endpoint('/v1/messages'),
  ),
  _ProviderProfile(
    name: 'DeepSeek',
    hosts: <String>['api.deepseek.com'],
    messages: _Endpoint('/anthropic/v1/messages'),
    responses: _Endpoint('/responses', auth: UpstreamAuth.bearer),
  ),
  _ProviderProfile(
    name: 'Qwen',
    hosts: <String>[
      'dashscope.aliyuncs.com',
      'dashscope-intl.aliyuncs.com',
      'dashscope-us.aliyuncs.com',
    ],
    messages: _Endpoint('/apps/anthropic/v1/messages'),
    responses: _Endpoint(
      '/compatible-mode/v1/responses',
      auth: UpstreamAuth.bearer,
    ),
    dashscopeSse: true,
  ),
  _ProviderProfile(
    name: 'GLM',
    hosts: <String>['open.bigmodel.cn', 'api.z.ai'],
    messages: _Endpoint('/api/anthropic/v1/messages'),
  ),
  _ProviderProfile(
    name: 'Kimi',
    hosts: <String>['api.moonshot.cn', 'api.moonshot.ai'],
    messages: _Endpoint('/anthropic/v1/messages', auth: UpstreamAuth.bearer),
    responses: _Endpoint('/v1/responses', auth: UpstreamAuth.bearer),
  ),
  _ProviderProfile(
    name: 'MiniMax',
    hosts: <String>['api.minimax.io', 'api.minimaxi.com'],
    messages: _Endpoint('/anthropic/v1/messages'),
  ),
  _ProviderProfile(
    name: 'Doubao',
    hosts: <String>['ark.cn-beijing.volces.com'],
    messages: _Endpoint('/api/compatible/v1/messages'),
    responses: _Endpoint('/api/v3/responses', auth: UpstreamAuth.bearer),
  ),
  _ProviderProfile(
    name: 'Hunyuan',
    hosts: <String>['tokenhub.tencentcloudmaas.com'],
    messages: _Endpoint('/v1/messages'),
    responses: _Endpoint('/v1/responses', auth: UpstreamAuth.bearer),
  ),
];

_ProviderProfile? _findProfile(String host) {
  final lowerHost = host.toLowerCase();
  for (final profile in _providerProfiles) {
    if (profile.hosts.contains(lowerHost)) return profile;
  }
  return null;
}

/// Resolves how a [protocol] request must reach the upstream behind [baseUri].
///
/// - [ModelProtocol.chatCompletions] always yields the generic route with
///   bearer authentication, i.e. the behavior that existed before multi
///   protocol support.
/// - For [ModelProtocol.messages] and [ModelProtocol.responses], an official
///   provider host yields its dedicated endpoint (scheme, host and port come
///   from [baseUri], the path from the provider table, the sub-resource of
///   [requestPath] such as `/count_tokens` is appended and the query string is
///   dropped). A known host without the protocol yields an unsupported route.
///   Any other host yields the generic route; Messages then authenticates with
///   both `x-api-key` and `Authorization: Bearer`.
///
/// The configured host is always preserved, so region specific hosts such as
/// `api.moonshot.cn` and `api.moonshot.ai` keep using the account's region.
ProtocolRoute resolveProtocolRoute({
  required ModelProtocol protocol,
  required Uri baseUri,
  required String requestPath,
  required bool stream,
}) {
  if (protocol == ModelProtocol.chatCompletions) {
    return const ProtocolRoute();
  }

  final genericAuth = protocol == ModelProtocol.messages
      ? UpstreamAuth.both
      : UpstreamAuth.bearer;

  final profile = baseUri.host.isEmpty ? null : _findProfile(baseUri.host);
  if (profile == null) {
    return ProtocolRoute(auth: genericAuth);
  }

  final endpoint = protocol == ModelProtocol.messages
      ? profile.messages
      : profile.responses;
  if (endpoint == null) {
    final protocolName = protocol == ModelProtocol.messages
        ? 'the Anthropic Messages API (/v1/messages)'
        : 'the OpenAI Responses API (/v1/responses)';
    return ProtocolRoute(
      unsupportedMessage:
          '${profile.name} (${baseUri.host}) does not support $protocolName; '
          'use /v1/chat/completions instead.',
    );
  }

  final uri = Uri(
    scheme: baseUri.scheme,
    host: baseUri.host,
    port: baseUri.hasPort ? baseUri.port : null,
    path: '${endpoint.path}${modelProtocolSubPath(requestPath)}',
  );

  final headers = <String, String>{
    if (protocol == ModelProtocol.responses && stream && profile.dashscopeSse)
      'x-dashscope-sse': 'enable',
  };

  return ProtocolRoute(uri: uri, auth: endpoint.auth, headers: headers);
}
