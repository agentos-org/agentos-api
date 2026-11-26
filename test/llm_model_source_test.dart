import 'package:agentos_api/agentos_api.dart';
import 'package:test/test.dart';

LlmModelInfo _model({
  String? baseUrl,
  bool isCustom = false,
  bool isAppModel = false,
  String? appBundleId,
  String? appName,
  LlmModelBillingType? billingType,
  String? cardName,
  String? planNameZh,
  String? planNameEn,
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
    billingType: billingType,
    cardName: cardName,
    planNameZh: planNameZh,
    planNameEn: planNameEn,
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
        billingType: LlmModelBillingType.benefitCard,
        cardName: 'Pro card',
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

  group('LlmModelInfo.toJson 计费字段', () {
    const platformUrl = 'https://platform.example.test/v1';

    test('系统模型携带 billingType 的 wire 值', () {
      for (final type in LlmModelBillingType.values) {
        final json = _model(baseUrl: platformUrl, billingType: type).toJson();
        expect(json['billingType'], type.wireName);
        expect(json['source'], 'platform');
      }
    });

    test('billingType 未知时不下发', () {
      final json = _model(baseUrl: platformUrl).toJson();
      for (final key in ['billingType', 'cardName', 'planNameZh', 'planNameEn']) {
        expect(json.containsKey(key), isFalse, reason: key);
      }
    });

    test('权益卡模型平铺携带 billingType / cardName，source 不变', () {
      final json = _model(
        baseUrl: platformUrl,
        billingType: LlmModelBillingType.benefitCard,
        cardName: 'Pro card',
      ).toJson();

      expect(json['source'], 'platform');
      expect(json['billingType'], 'benefit card');
      expect(json['cardName'], 'Pro card');
      expect(json.containsKey('planNameZh'), isFalse);
      expect(json.containsKey('planNameEn'), isFalse);
      // The name and alias are the plain model values.
      expect(json['name'], 'm-name');
      expect(json['alias'], 'm-alias');
      // The old flat fields are gone.
      expect(json.containsKey('isBenefitCard'), isFalse);
      expect(json.containsKey('benefitCardId'), isFalse);
      expect(json.containsKey('benefitCardName'), isFalse);
    });

    test('套餐模型携带 billingType 与中英文套餐名', () {
      final json = _model(
        baseUrl: platformUrl,
        billingType: LlmModelBillingType.inPlan,
        planNameZh: '专业版',
        planNameEn: 'Pro',
      ).toJson();

      expect(json['billingType'], 'in plan');
      expect(json['planNameZh'], '专业版');
      expect(json['planNameEn'], 'Pro');
      expect(json.containsKey('cardName'), isFalse);
    });

    test('空的 cardName / 套餐名不会下发', () {
      final json = _model(
        baseUrl: platformUrl,
        billingType: LlmModelBillingType.benefitCard,
        cardName: '',
        planNameZh: '',
        planNameEn: '',
      ).toJson();

      expect(json['billingType'], 'benefit card');
      expect(json.containsKey('cardName'), isFalse);
      expect(json.containsKey('planNameZh'), isFalse);
      expect(json.containsKey('planNameEn'), isFalse);
    });

    test('本地、自定义、应用模型不携带任何计费字段', () {
      for (final model in [
        _model(billingType: LlmModelBillingType.free, cardName: 'Card', planNameZh: '套餐'),
        _model(
          baseUrl: 'https://example.test/v1',
          isCustom: true,
          billingType: LlmModelBillingType.free,
          cardName: 'Card',
        ),
        _model(
          baseUrl: 'https://app.example.test/v1',
          isAppModel: true,
          appBundleId: 'com.example.app',
          billingType: LlmModelBillingType.inPlan,
          planNameEn: 'Pro',
        ),
      ]) {
        final json = model.toJson();
        for (final key in ['billingType', 'cardName', 'planNameZh', 'planNameEn']) {
          expect(json.containsKey(key), isFalse, reason: '${model.source.wireName} $key');
        }
        expect(model.billingJson, isEmpty);
      }
    });
  });

  group('LlmModelBillingType', () {
    test('wireName 与后端取值一致且互不相同', () {
      final wireNames = LlmModelBillingType.values.map((t) => t.wireName).toList();
      expect(wireNames, ['free', 'in plan', 'pay as you go', 'benefit card']);
      expect(wireNames.toSet(), hasLength(LlmModelBillingType.values.length));
    });

    test('tryParse 往返一致，忽略首尾空白与大小写，未知值返回 null', () {
      for (final type in LlmModelBillingType.values) {
        expect(LlmModelBillingType.tryParse(type.wireName), type);
      }
      expect(LlmModelBillingType.tryParse(' Pay As You Go '), LlmModelBillingType.payAsYouGo);
      expect(LlmModelBillingType.tryParse(null), isNull);
      expect(LlmModelBillingType.tryParse(''), isNull);
      expect(LlmModelBillingType.tryParse('subscription'), isNull);
      // The wire names of the earlier gateway are not the server's, so they are unknown now.
      expect(LlmModelBillingType.tryParse('plan'), isNull);
      expect(LlmModelBillingType.tryParse('payAsYouGo'), isNull);
    });

    test('defaultOrderOf 依次为 free、in plan、pay as you go、未知、benefit card', () {
      final types = <LlmModelBillingType?>[
        LlmModelBillingType.benefitCard,
        null,
        LlmModelBillingType.payAsYouGo,
        LlmModelBillingType.inPlan,
        LlmModelBillingType.free,
      ]..sort((a, b) => LlmModelBillingType.defaultOrderOf(a).compareTo(LlmModelBillingType.defaultOrderOf(b)));

      expect(types, [
        LlmModelBillingType.free,
        LlmModelBillingType.inPlan,
        LlmModelBillingType.payAsYouGo,
        null,
        LlmModelBillingType.benefitCard,
      ]);
    });
  });

  group('sortByBillingType', () {
    (String, LlmModelBillingType?) item(String id, LlmModelBillingType? type) => (id, type);
    List<String> ids(List<(String, LlmModelBillingType?)> items) => [for (final i in items) i.$1];

    test('orders free, in plan, pay as you go, unknown and benefit card models', () {
      final sorted = sortByBillingType([
        item('card', LlmModelBillingType.benefitCard),
        item('payg', LlmModelBillingType.payAsYouGo),
        item('unknown', null),
        item('free', LlmModelBillingType.free),
        item('plan', LlmModelBillingType.inPlan),
      ], (i) => i.$2);

      expect(ids(sorted), ['free', 'plan', 'payg', 'unknown', 'card']);
    });

    test('is stable: the same billing type keeps the given order', () {
      final sorted = sortByBillingType([
        item('payg-2', LlmModelBillingType.payAsYouGo),
        item('free-2', LlmModelBillingType.free),
        item('payg-1', LlmModelBillingType.payAsYouGo),
        item('free-1', LlmModelBillingType.free),
        item('plan-b', LlmModelBillingType.inPlan),
        item('plan-a', LlmModelBillingType.inPlan),
      ], (i) => i.$2);

      expect(ids(sorted), ['free-2', 'free-1', 'plan-b', 'plan-a', 'payg-2', 'payg-1']);
    });

    test('keeps a list without any billing type as it is', () {
      final input = [for (var i = 20; i > 0; i--) item('m$i', null)];

      expect(ids(sortByBillingType(input, (i) => i.$2)), ids(input));
    });

    test('keeps the order of many equal items (not just small lists)', () {
      final input = [
        for (var i = 0; i < 100; i++) item('m$i', i.isEven ? LlmModelBillingType.free : LlmModelBillingType.inPlan),
      ];

      final sorted = ids(sortByBillingType(input, (i) => i.$2));

      expect(sorted, [
        for (var i = 0; i < 100; i += 2) 'm$i',
        for (var i = 1; i < 100; i += 2) 'm$i',
      ]);
    });

    test('returns a new list and leaves the input untouched', () {
      final input = [
        item('payg', LlmModelBillingType.payAsYouGo),
        item('free', LlmModelBillingType.free),
      ];

      final sorted = sortByBillingType(input, (i) => i.$2);

      expect(ids(input), ['payg', 'free']);
      expect(identical(sorted, input), isFalse);
      expect(sortByBillingType(const <(String, LlmModelBillingType?)>[], (i) => i.$2), isEmpty);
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
