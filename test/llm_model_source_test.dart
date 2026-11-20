import 'package:agentos_api/agentos_api.dart';
import 'package:test/test.dart';

LlmModelInfo _model({
  String? baseUrl,
  bool isCustom = false,
  bool isAppModel = false,
  String? appBundleId,
  String? appName,
  bool isBenefitCard = false,
  String? benefitCardId,
  String? benefitCardName,
  LlmModelBillingType? billingType,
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
    type: 'textGeneration',
    baseUrl: baseUrl,
    isCustom: isCustom,
    isAppModel: isAppModel,
    appBundleId: appBundleId,
    appName: appName,
    isBenefitCard: isBenefitCard,
    benefitCardId: benefitCardId,
    benefitCardName: benefitCardName,
    billingType: billingType,
  );
}

void main() {
  group('LlmModelInfo.source 推导', () {
    test('没有 baseUrl 的模型是 local', () {
      expect(_model().source, LlmModelSource.local);
      expect(_model(baseUrl: '').source, LlmModelSource.local);
    });

    test('有 baseUrl 且非自定义的模型是 platform', () {
      expect(
        _model(baseUrl: 'https://platform.example.test/v1').source,
        LlmModelSource.platform,
      );
    });

    test('有 baseUrl 且自定义的模型是 custom', () {
      expect(
        _model(baseUrl: 'https://example.test/v1', isCustom: true).source,
        LlmModelSource.custom,
      );
    });

    test('应用模型是 app，且不会被误判为 platform', () {
      final model = _model(
        baseUrl: 'https://app.example.test/v1',
        isAppModel: true,
        appBundleId: 'com.example.app',
      );
      // A legacy consumer that only looks at isRemote/isCustom would treat it as platform.
      expect(model.isRemote, isTrue);
      expect(model.isCustom, isFalse);
      expect(model.source, LlmModelSource.app);
    });

    test('应用模型优先级最高：即使没有 baseUrl 或被标记为 custom 也归 app', () {
      expect(_model(isAppModel: true).source, LlmModelSource.app);
      expect(
        _model(
          baseUrl: 'https://example.test/v1',
          isCustom: true,
          isAppModel: true,
        ).source,
        LlmModelSource.app,
      );
    });

    test('没有 baseUrl 时，即便 isCustom 为 true 也不是 custom（以运行位置为准）', () {
      expect(_model(isCustom: true).source, LlmModelSource.local);
    });

    test('权益卡模型仍是 platform，是否权益卡不改变 source', () {
      final model = _model(
        baseUrl: 'https://platform.example.test/v1',
        isBenefitCard: true,
        benefitCardId: 'card-1',
        benefitCardName: 'Pro card',
      );

      expect(model.source, LlmModelSource.platform);
      expect(model.isRemote, isTrue);
      expect(model.isCustom, isFalse);
      expect(model.isAppModel, isFalse);
    });
  });

  group('LlmModelInfo.toJson', () {
    test('始终携带 source，并保持旧布尔字段不变', () {
      final local = _model().toJson();
      expect(local['source'], 'local');
      expect(local.containsKey('isCustom'), isFalse);
      expect(local.containsKey('isAppModel'), isFalse);
      expect(local.containsKey('appName'), isFalse);

      final custom = _model(
        baseUrl: 'https://example.test/v1',
        isCustom: true,
      ).toJson();
      expect(custom['source'], 'custom');
      expect(custom['isCustom'], isTrue);
    });

    test('应用模型携带 appBundleId 与 appName', () {
      final json = _model(
        baseUrl: 'https://app.example.test/v1',
        isAppModel: true,
        appBundleId: 'com.example.app',
        appName: 'Example',
      ).toJson();
      expect(json['source'], 'app');
      expect(json['isAppModel'], isTrue);
      expect(json['appBundleId'], 'com.example.app');
      expect(json['appName'], 'Example');
    });

    test('空 appName 不会下发', () {
      final json = _model(
        baseUrl: 'https://app.example.test/v1',
        isAppModel: true,
        appBundleId: 'com.example.app',
        appName: '',
      ).toJson();
      expect(json.containsKey('appName'), isFalse);
    });
  });

  group('LlmModelInfo.toJson 权益卡字段', () {
    test('权益卡模型平铺携带 isBenefitCard / benefitCardId / benefitCardName，source 不变', () {
      final json = _model(
        baseUrl: 'https://platform.example.test/v1',
        isBenefitCard: true,
        benefitCardId: 'card-1',
        benefitCardName: 'Pro card',
      ).toJson();

      expect(json['source'], 'platform');
      expect(json['isBenefitCard'], isTrue);
      expect(json['benefitCardId'], 'card-1');
      expect(json['benefitCardName'], 'Pro card');
      // The name and alias are the plain model values.
      expect(json['name'], 'm-name');
      expect(json['alias'], 'm-alias');
    });

    test('非权益卡模型不携带任何权益卡字段', () {
      for (final model in [
        _model(),
        _model(baseUrl: 'https://platform.example.test/v1'),
        _model(baseUrl: 'https://example.test/v1', isCustom: true),
        _model(
          baseUrl: 'https://app.example.test/v1',
          isAppModel: true,
          appBundleId: 'com.example.app',
        ),
      ]) {
        final json = model.toJson();
        expect(json.containsKey('isBenefitCard'), isFalse);
        expect(json.containsKey('benefitCardId'), isFalse);
        expect(json.containsKey('benefitCardName'), isFalse);
      }
    });

    test('未提供或为空的卡 id / 名称不会下发，标记仍保留', () {
      final json = _model(
        baseUrl: 'https://platform.example.test/v1',
        isBenefitCard: true,
        benefitCardId: 'card-1',
        benefitCardName: '',
      ).toJson();

      expect(json['isBenefitCard'], isTrue);
      expect(json['benefitCardId'], 'card-1');
      expect(json.containsKey('benefitCardName'), isFalse);
    });

    test('没有标记时，残留的卡 id / 名称也不会下发', () {
      final json = _model(
        baseUrl: 'https://platform.example.test/v1',
        benefitCardId: 'card-1',
        benefitCardName: 'Pro card',
      ).toJson();

      expect(json.containsKey('isBenefitCard'), isFalse);
      expect(json.containsKey('benefitCardId'), isFalse);
      expect(json.containsKey('benefitCardName'), isFalse);
    });
  });

  group('LlmModelInfo.toJson billingType', () {
    const platformUrl = 'https://platform.example.test/v1';

    test('系统模型携带 billingType 的 wire 值', () {
      for (final type in LlmModelBillingType.values) {
        final json = _model(baseUrl: platformUrl, billingType: type).toJson();
        expect(json['billingType'], type.wireName);
        expect(json['source'], 'platform');
      }
    });

    test('billingType 未知时不下发', () {
      expect(_model(baseUrl: platformUrl).toJson().containsKey('billingType'), isFalse);
    });

    test('权益卡模型不携带 billingType', () {
      final json = _model(
        baseUrl: platformUrl,
        isBenefitCard: true,
        benefitCardId: 'card-1',
        billingType: LlmModelBillingType.payAsYouGo,
      ).toJson();
      expect(json.containsKey('billingType'), isFalse);
      expect(json['isBenefitCard'], isTrue);
    });

    test('本地、自定义、应用模型不携带 billingType', () {
      for (final model in [
        _model(billingType: LlmModelBillingType.free),
        _model(
          baseUrl: 'https://example.test/v1',
          isCustom: true,
          billingType: LlmModelBillingType.free,
        ),
        _model(
          baseUrl: 'https://app.example.test/v1',
          isAppModel: true,
          appBundleId: 'com.example.app',
          billingType: LlmModelBillingType.plan,
        ),
      ]) {
        expect(model.toJson().containsKey('billingType'), isFalse);
        expect(model.billingJson, isEmpty);
      }
    });
  });

  group('LlmModelBillingType', () {
    test('wireName 固定且互不相同', () {
      final wireNames = LlmModelBillingType.values.map((t) => t.wireName).toList();
      expect(wireNames, ['free', 'plan', 'payAsYouGo']);
    });

    test('tryParse 往返一致，未知值返回 null', () {
      for (final type in LlmModelBillingType.values) {
        expect(LlmModelBillingType.tryParse(type.wireName), type);
      }
      expect(LlmModelBillingType.tryParse(null), isNull);
      expect(LlmModelBillingType.tryParse(''), isNull);
      expect(LlmModelBillingType.tryParse('subscription'), isNull);
    });
  });

  group('LlmModelSource', () {
    test('wireName 与枚举名一致且互不相同', () {
      final wireNames = LlmModelSource.values.map((s) => s.wireName).toList();
      expect(wireNames, ['local', 'platform', 'custom', 'app']);
      expect(wireNames.toSet(), hasLength(LlmModelSource.values.length));
    });

    test('tryParse 往返一致，未知值返回 null', () {
      for (final source in LlmModelSource.values) {
        expect(LlmModelSource.tryParse(source.wireName), source);
      }
      expect(LlmModelSource.tryParse('system'), isNull);
      expect(LlmModelSource.tryParse(''), isNull);
      expect(LlmModelSource.tryParse(null), isNull);
    });
  });
}
