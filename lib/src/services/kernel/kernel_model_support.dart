import 'package:agentos_kernel/agentos_kernel.dart' as kernel;

import '../../locator.dart';
import '../../config.dart';
import '../modelkit/custom_model_endpoint.dart';

const Set<String> _nonTextInferenceModelDenylist = {
  'embedding',
  'llm_embedding',
  // A decision model only answers scoring questions and does not generate text, so it cannot be synced to Kernel as a text inference model.
  'decision',
  'llm_decision',
  'text_to_speech',
  'texttospeech',
  'tts',
  'audio_text_to_text',
  'audiotexttotext',
  'asr',
  'realtime',
};

List<kernel.KernelLlmModel> buildKernelLlmModels(
  List<LlmModelInfo> models, {
  String? llmBaseUrl,
  String? llmApiKey,
  String? fallbackModel,
  int gatewayPort = ApiConfig.defaultPort,
}) {
  final mapped = models
      .where(supportsTextInference)
      .where((model) {
        if (model.isRemote) return true;
        return llmBaseUrl != null && llmBaseUrl.isNotEmpty;
      })
      .map(
        (model) => kernel.KernelLlmModel(
          baseUrl:
              model.agentEndpoint?.agentBaseUrl(gatewayPort) ??
              model.baseUrl ??
              llmBaseUrl!,
          apiKey: model.agentEndpoint != null
              ? ''
              : model.apiKey ?? llmApiKey ?? '',
          model: model.agentEndpoint != null ? model.id : model.name,
          type: model.type,
          description: model.description,
          parameters: model.parameters,
          paramsB: model.paramsB,
          quantization: model.quantization,
          sizeGB: model.sizeGB,
          contextWindowSize: model.contextWindowSize,
          provider: model.agentEndpoint?.agentAdapter ?? model.provider,
        ),
      )
      .toList();
  if (mapped.isNotEmpty) {
    return mapped;
  }
  final fallback = fallbackModel?.trim();
  if (fallback == null || fallback.isEmpty || llmBaseUrl == null) {
    return const [];
  }
  return [
    kernel.KernelLlmModel(
      baseUrl: llmBaseUrl,
      apiKey: llmApiKey ?? '',
      model: fallback,
      description: 'Configured model',
      parameters: fallback,
      paramsB: 0,
      quantization: 'unknown',
      sizeGB: 0,
    ),
  ];
}

bool supportsTextInference(LlmModelInfo model) {
  if (model.isAppModel || model.hasDeclaredEndpoint) {
    return model.agentEndpoint != null;
  }
  final normalizedTask = model.task?.trim().toLowerCase();
  if (normalizedTask != null && normalizedTask.isNotEmpty) {
    return normalizedTask == 'chat';
  }
  final normalizedType = model.type.trim().toLowerCase();
  if (normalizedType.isEmpty) {
    return true;
  }
  if (_nonTextInferenceModelDenylist.contains(normalizedType)) {
    return false;
  }
  if (normalizedType.contains('embedding') ||
      normalizedType.contains('speech') ||
      normalizedType.contains('audio') ||
      normalizedType.contains('asr') ||
      normalizedType.contains('tts')) {
    return false;
  }
  return true;
}
