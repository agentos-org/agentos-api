import 'package:lite_oneapi/lite_oneapi.dart' as lite;
// Lite OneAPI 0.6 exposes this registry through its Realtime module.
// ignore: implementation_imports
import 'package:lite_oneapi/src/realtime/route.dart' show RealtimeProvider;

import '../../config.dart';
import '../../locator.dart';

/// The declared input protocol and the Lite OneAPI adapter are independent.
/// Persist the canonical path so model records remain portable across releases.
enum CustomModelEndpoint {
  chat('chat', 'OpenAI Chat Completions', '/v1/chat/completions'),
  responses('chat', 'OpenAI Responses', '/v1/responses'),
  messages('chat', 'Anthropic Messages', '/v1/messages'),
  realtime('realtime', 'OpenAI Realtime', '/v1/realtime'),
  transcriptions(
    'asr',
    'OpenAI Audio Transcriptions',
    '/v1/audio/transcriptions',
  ),
  speech('tts', 'OpenAI Audio Speech', '/v1/audio/speech'),
  systemone('decision', 'Jev System One', '/v1/systemone'),
  decisions('decision', 'OpenAI Decisions', '/v1/decisions'),
  images('image', 'OpenRouter Images', '/api/v1/images'),
  videos('video', 'OpenRouter Videos', '/api/v1/videos'),
  music('music', 'LiteVar OpenMusic', '/v1/music'),
  embeddings('embedding', 'OpenAI Embeddings', '/v1/embeddings');

  const CustomModelEndpoint(this.task, this.label, this.path);
  final String task;
  final String label;
  final String path;

  static CustomModelEndpoint? parse(String? path) =>
      values.where((entry) => entry.path == path).firstOrNull;

  bool get isMedia => this == images || this == videos || this == music;

  // The published package exposes its three text registries. Its media
  // registries are private in 0.4.0 and are checked by the gateway constructors.
  List<String> get vendors => switch (this) {
    chat => ['openai_compatible', ...lite.channelAdapterMapper.keys],
    responses => ['openai_compatible', ...lite.responsesAdapterMapper.keys],
    messages => lite.messagesAdapterMapper.keys.toList(),
    realtime => [
      'openai_compatible',
      ...RealtimeProvider.values.map((p) => p.name),
    ],
    images => const [
      'doubao',
      'qwen',
      'agnes',
      'kling',
      'vidu',
      'minimax',
      'comfyui',
      'local-qwen-image',
      'local-bonsai-image',
    ],
    videos => const [
      'doubao',
      'qwen',
      'agnes',
      'kling',
      'vidu',
      'minimax',
      'comfyui',
      'local-minimax-h3',
    ],
    music => const [
      'minimax',
      'elevenlabs',
      'acestep',
      'mureka',
      'lyria',
      'minimax-local',
      'stable-audio-3',
      'yue2',
      'magenta-rt2',
    ],
    _ => const [],
  };

  bool supportsVendor(String vendor) =>
      vendors.isEmpty ? vendor == fixedVendor : vendors.contains(vendor);

  String get fixedVendor => this == systemone ? 'jev' : 'openai';

  static String realtimeBaseUrlHint(String vendor) {
    if (vendor == 'openai_compatible') return 'wss://realtime.example.com';
    final provider = RealtimeProvider.values
        .where((p) => p.name == vendor)
        .firstOrNull;
    return provider == null ? '' : 'https://${provider.host}';
  }

  String get gatewayPath => isMedia ? '/modelkit$path' : '/modelkit/$task$path';

  /// The bundled LiteAgent speaks Messages directly. For an opaque Responses
  /// model id its Chat events use the local native Responses encoder.
  String agentBaseUrl(int port) =>
      ApiConfig.getInternalUrl(port) +
      (this == responses
          ? '/modelkit/agent/responses/v1'
          : '/modelkit/chat/v1');

  String get agentAdapter => this == messages ? 'anthropic' : 'openai';

  bool accepts(String requestTask, String requestPath) {
    if (requestTask != task) return false;
    final incoming = requestPath
        .split('?')
        .first
        .replaceFirst(RegExp(r'/$'), '');
    if (incoming.isEmpty) {
      return this != responses &&
          this != messages &&
          this != decisions &&
          this != realtime;
    }
    if (incoming
        .split('/')
        .any((s) => s == '.' || s == '..' || s.contains('%'))) {
      return false;
    }
    final canonical =
        incoming.startsWith('/v1/') || incoming.startsWith('/api/')
        ? incoming
        : '/v1$incoming';
    return canonical == path ||
        (this == messages && canonical == '$path/count_tokens') ||
        (this == responses && canonical.startsWith('$path/'));
  }

  static bool validBaseUrl(String value, {bool allowWebSocket = false}) {
    final uri = Uri.tryParse(value);
    return uri != null &&
        (uri.scheme == 'http' ||
            uri.scheme == 'https' ||
            (allowWebSocket && (uri.scheme == 'ws' || uri.scheme == 'wss'))) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasQuery &&
        !uri.hasFragment;
  }

  static bool validRealtimeSettings(Object? value, String vendor) {
    if (value is! Map) return false;
    return value.entries.every(
      (entry) => switch (entry.key) {
        'endpoint' => _validRealtimePath(entry.value),
        'inputRate' =>
          (vendor == 'qwen' || vendor == 'glm') &&
              entry.value is int &&
              (entry.value == 16000 || entry.value == 24000),
        _ => false,
      },
    );
  }

  static bool _validRealtimePath(Object? value) {
    if (value is! String || !value.startsWith('/')) return false;
    final uri = Uri.tryParse(value);
    return uri != null &&
        !uri.hasAuthority &&
        !uri.hasQuery &&
        !uri.hasFragment &&
        uri.pathSegments.any((segment) => segment.isNotEmpty) &&
        value
            .split('/')
            .every((segment) => segment != '.' && segment != '..') &&
        !value.contains(RegExp(r'[\s\\%]'));
  }

  static bool validWorkflow(Object? data) =>
      data is Map &&
      data['workflow'] is Map &&
      (data['workflow'] as Map).isNotEmpty &&
      data['inputs'] is Map &&
      data['inputs']['prompt'] is String &&
      (data['inputs']['prompt'] as String).trim().isNotEmpty;

  static bool needsWorkflow(String? vendor) => const {
    'comfyui',
    'local-qwen-image',
    'local-minimax-h3',
  }.contains(vendor);
}

extension RegisteredAgentEndpoint on LlmModelInfo {
  bool get hasDeclaredEndpoint =>
      (isCustom || isAppModel) && modelEndpoints.isNotEmpty;

  Iterable<CustomModelEndpoint> get declaredEndpoints => modelEndpoints
      .map(CustomModelEndpoint.parse)
      .whereType<CustomModelEndpoint>()
      .where((endpoint) => endpoint.task == task);

  CustomModelEndpoint? get agentEndpoint {
    if (!hasDeclaredEndpoint || task != 'chat') return null;
    final endpoints = declaredEndpoints;
    if (endpoints.contains(CustomModelEndpoint.chat)) {
      return CustomModelEndpoint.chat;
    }
    return endpoints.firstOrNull;
  }
}
