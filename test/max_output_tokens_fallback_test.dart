import 'package:agentos_api/agentos_api.dart';
import 'package:test/test.dart';

LlmModelInfo _model({
  int? contextWindowSize,
  int? maxOutputTokens,
  String? task,
  String type = 'textGeneration',
}) {
  return LlmModelInfo(
    id: 'm',
    name: 'm-name',
    alias: 'm-alias',
    description: '',
    parameters: '',
    paramsB: 0,
    quantization: '',
    sizeGB: 0,
    minRAMGB: 0,
    downloadUrl: '',
    tags: const [],
    repoId: '',
    type: type,
    task: task,
    contextWindowSize: contextWindowSize,
    maxOutputTokens: maxOutputTokens,
  );
}

AppModelData _appModel({
  int? contextSize,
  int? maxOutputTokens,
  String task = 'chat',
}) {
  return AppModelData(
    id: 'a',
    name: 'a-name',
    task: task,
    appBundleId: 'com.demo.app',
    contextSize: contextSize,
    maxOutputTokens: maxOutputTokens,
  );
}

void main() {
  group('LlmModelInfo.effectiveMaxOutputTokens', () {
    test('contextWindowSize 非空且未设置 maxOutputTokens 时取同值', () {
      final model = _model(contextWindowSize: 8192);

      expect(model.maxOutputTokens, isNull);
      expect(model.effectiveMaxOutputTokens, 8192);
      expect(model.toJson()['maxOutputTokens'], 8192);
    });

    test('显式设置的 maxOutputTokens 优先，不会被上下文覆盖', () {
      final model = _model(contextWindowSize: 8192, maxOutputTokens: 2048);

      expect(model.effectiveMaxOutputTokens, 2048);
      expect(model.toJson()['maxOutputTokens'], 2048);
    });

    test('contextWindowSize 为空时只输出显式值，两者都没有则省略字段', () {
      expect(_model(maxOutputTokens: 1024).toJson()['maxOutputTokens'], 1024);
      expect(_model().toJson().containsKey('maxOutputTokens'), isFalse);
      expect(_model().toJson().containsKey('contextWindowSize'), isFalse);
    });
  });

  group('LlmModelInfo.effectiveMaxOutputTokens 仅 chat 模型返回', () {
    test('task 为非 chat 时不返回，即使有 contextWindowSize 与显式值', () {
      for (final task in ['embedding', 'asr', 'tts', 'decision']) {
        final model = _model(
          task: task,
          contextWindowSize: 8192,
          maxOutputTokens: 4096,
        );

        expect(model.effectiveMaxOutputTokens, isNull, reason: task);
        expect(
          model.toJson().containsKey('maxOutputTokens'),
          isFalse,
          reason: task,
        );
        expect(model.toJson()['contextWindowSize'], 8192, reason: task);
      }
    });

    test('task 为 chat 时按 contextWindowSize 回落', () {
      final model = _model(task: 'chat', contextWindowSize: 8192);

      expect(model.effectiveMaxOutputTokens, 8192);
    });

    test('没有 task 时按旧 type 推导', () {
      const nonChatTypes = [
        'embedding',
        'llm_embedding',
        'audioTextToText',
        'textToSpeech',
        'llm_decision',
      ];
      for (final type in nonChatTypes) {
        expect(
          _model(type: type, contextWindowSize: 8192).effectiveMaxOutputTokens,
          isNull,
          reason: type,
        );
      }
      for (final type in ['textGeneration', 'imageTextToText', 'chat', 'text']) {
        expect(
          _model(type: type, contextWindowSize: 8192).effectiveMaxOutputTokens,
          8192,
          reason: type,
        );
      }
    });
  });

  group('AppModelData.effectiveMaxOutputTokens', () {
    test('非 chat 任务不返回，存储值保持原样', () {
      for (final task in ['embedding', 'asr', 'tts', 'decision']) {
        final model = _appModel(
          task: task,
          contextSize: 4096,
          maxOutputTokens: 2048,
        );

        expect(model.maxOutputTokens, 2048, reason: task);
        expect(model.effectiveMaxOutputTokens, isNull, reason: task);
        expect(
          model.toJson().containsKey('maxOutputTokens'),
          isFalse,
          reason: task,
        );
        expect(model.toJson()['contextWindowSize'], 4096, reason: task);
      }
    });

    test('contextSize 非空且未设置 maxOutputTokens 时取同值，存储值保持为空', () {
      final model = _appModel(contextSize: 32768);

      expect(model.maxOutputTokens, isNull);
      expect(model.effectiveMaxOutputTokens, 32768);
      expect(model.toJson()['contextWindowSize'], 32768);
      expect(model.toJson()['maxOutputTokens'], 32768);
    });

    test('显式设置的 maxOutputTokens 优先', () {
      final model = _appModel(contextSize: 32768, maxOutputTokens: 4096);

      expect(model.toJson()['maxOutputTokens'], 4096);
    });

    test('两者都没有时省略字段', () {
      final json = _appModel().toJson();

      expect(json.containsKey('contextWindowSize'), isFalse);
      expect(json.containsKey('maxOutputTokens'), isFalse);
    });
  });
}
