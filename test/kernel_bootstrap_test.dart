import 'package:agentos_api/src/locator.dart';
import 'package:agentos_api/src/services/modelkit/custom_model_endpoint.dart';
import 'package:agentos_api/src/services/kernel/kernel_bootstrap.dart';
import 'package:agentos_kernel/agentos_kernel.dart'
    show KernelLlmModel, KernelService;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:test/test.dart';

class _FakeServiceLocator implements AgentOSServiceLocator {
  _FakeServiceLocator({
    this.llmPort,
    this.models = const [],
    this.openToolHost = '127.0.0.1',
  });

  final int? llmPort;
  final List<LlmModelInfo> models;
  final String openToolHost;

  @override
  String get liteagentBaseUrl => 'http://127.0.0.1:9527/api/v1';

  String get openToolDaemonHost => openToolHost;

  @override
  Future<List<AppInfo>> getAppInfoList() async => const [];

  @override
  Future<List<LlmModelInfo>> getLlmModelList() async => models;

  @override
  Future<int?> getServicePort(String serviceKey, {String? modelId}) async {
    if (serviceKey == 'llm_chat') {
      return llmPort;
    }
    if (serviceKey == 'opentool') {
      return 19627;
    }
    return null;
  }

  @override
  Stream<ServiceStatusEvent> get serviceStatusStream => const Stream.empty();
}

class _FakeKernelService implements KernelService {
  List<KernelLlmModel>? updatedModels;
  LiteAgentSDK? updatedLiteAgentSdk;
  ({String host, int port})? updatedOpenToolDaemon;

  @override
  void updateLlmModels(
    List<KernelLlmModel> models, {
    bool refreshServices = false,
  }) {
    updatedModels = models;
  }

  @override
  Future<void> updateLiteAgentSdk(
    LiteAgentSDK sdk, {
    List<PresetOpenSpec>? presetOpenSpecList,
  }) async {
    updatedLiteAgentSdk = sdk;
  }

  @override
  void updateOpenToolDaemon({required String host, required int port}) {
    updatedOpenToolDaemon = (host: host, port: port);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw UnimplementedError('${invocation.memberName} not mocked');
}

void main() {
  test('syncLiteagentBaseUrlFromServiceLocator updates sdk base url', () async {
    final kernel = _FakeKernelService();
    final result = KernelBootstrapResult(
      kernelService: kernel,
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
    );
    final locator = _FakeServiceLocator(llmPort: 52010);

    final ok = await result.syncLiteagentBaseUrlFromServiceLocator(locator);

    expect(ok, isTrue);
    expect(result.liteAgentSdk.dio.options.baseUrl, locator.liteagentBaseUrl);
    expect(result.liteAgentSdk.sseService.baseUrl, locator.liteagentBaseUrl);
    expect(kernel.updatedLiteAgentSdk, isNotNull);
  });

  test('registered agents use ModelKit on its bound port and keep upstream credentials in the gateway', () async {
    final kernel = _FakeKernelService();
    final bootstrap = KernelBootstrapResult(
      kernelService: kernel,
      gatewayPort: 4567,
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
    );
    final locator = _FakeServiceLocator(
      models: [
        for (final endpoint in [
          CustomModelEndpoint.chat,
          CustomModelEndpoint.messages,
          CustomModelEndpoint.responses,
        ])
          LlmModelInfo(
            id: 'id-${endpoint.name}',
            name: 'vendor-${endpoint.name}',
            alias: 'display',
            isCustom: true,
            endpointProtocol: endpoint.path,
            task: 'chat',
            type: 'text',
            provider: 'qwen',
            baseUrl: 'https://private.example',
            apiKey: 'stored-only',
            description: '',
            parameters: '',
            paramsB: 0,
            quantization: '',
            sizeGB: 0,
            minRAMGB: 0,
            downloadUrl: '',
            tags: [],
            repoId: '',
          ),
      ],
    );
    expect(await bootstrap.syncLlmModelsFromServiceLocator(locator), isTrue);
    expect(kernel.updatedModels!.map((m) => m.model), [
      'id-chat',
      'id-messages',
      'id-responses',
    ]);
    for (final model in kernel.updatedModels!) {
      expect(Uri.parse(model.baseUrl).port, 4567);
      expect(model.apiKey, isEmpty);
    }
    expect(kernel.updatedModels![1].provider, 'anthropic');
    expect(
      kernel.updatedModels![2].baseUrl,
      endsWith('/modelkit/agent/responses/v1'),
    );
  });

  test('syncLlmModelsFromServiceLocator updates kernel models', () async {
    final kernel = _FakeKernelService();
    final result = KernelBootstrapResult(
      kernelService: kernel,
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
    );
    final locator = _FakeServiceLocator(
      llmPort: 52010,
      models: const [
        LlmModelInfo(
          id: 'qwen',
          name: 'Qwen',
          alias: 'qwen',
          description: 'test',
          parameters: '7B',
          paramsB: 7,
          quantization: 'q4',
          sizeGB: 4,
          minRAMGB: 8,
          downloadUrl: '',
          tags: ['chat'],
          repoId: 'repo',
          type: 'text',
          contextWindowSize: 8192,
        ),
      ],
    );

    final ok = await result.syncLlmModelsFromServiceLocator(locator);

    expect(ok, isTrue);
    expect(kernel.updatedModels, isNotNull);
    expect(kernel.updatedModels!.single.model, 'Qwen');
    expect(kernel.updatedModels!.single.type, 'text');
  });

  test(
    'syncLlmModelsFromServiceLocator returns false without llm port',
    () async {
      final kernel = _FakeKernelService();
      final result = KernelBootstrapResult(
        kernelService: kernel,
        liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
      );
      final locator = _FakeServiceLocator(llmPort: null);

      final ok = await result.syncLlmModelsFromServiceLocator(locator);

      expect(ok, isFalse);
      expect(kernel.updatedModels, isNull);
    },
  );

  test(
    'syncLlmModelsFromServiceLocator excludes a task-only embedding model',
    () async {
      final kernel = _FakeKernelService();
      final result = KernelBootstrapResult(
        kernelService: kernel,
        liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
      );
      final locator = _FakeServiceLocator(
        models: const [
          LlmModelInfo(
            id: 'remote-embedding-id',
            name: 'remote-embedding',
            alias: 'remote-embedding',
            description: '',
            parameters: '',
            paramsB: 0,
            quantization: '',
            sizeGB: 0,
            minRAMGB: 0,
            downloadUrl: '',
            tags: ['remote'],
            repoId: '',
            type: '',
            task: 'embedding',
            baseUrl: 'https://embedding.example/v1',
          ),
        ],
      );

      final ok = await result.syncLlmModelsFromServiceLocator(locator);

      expect(ok, isFalse);
      expect(kernel.updatedModels, isNull);
    },
  );

  test('syncServicesFromServiceLocator updates available services', () async {
    final kernel = _FakeKernelService();
    final result = KernelBootstrapResult(
      kernelService: kernel,
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
    );
    final locator = _FakeServiceLocator(
      llmPort: 52010,
      models: const [
        LlmModelInfo(
          id: 'qwen',
          name: 'Qwen',
          alias: 'qwen',
          description: 'test',
          parameters: '7B',
          paramsB: 7,
          quantization: 'q4',
          sizeGB: 4,
          minRAMGB: 8,
          downloadUrl: '',
          tags: ['chat'],
          repoId: 'repo',
          type: 'text',
          contextWindowSize: 8192,
        ),
        LlmModelInfo(
          id: 'bge-local',
          name: 'bge-local',
          alias: 'bge-local',
          description: 'embedding model',
          parameters: 'embedding',
          paramsB: 0,
          quantization: 'q8',
          sizeGB: 0,
          minRAMGB: 0,
          downloadUrl: '',
          tags: ['embedding'],
          repoId: 'repo',
          type: 'llm_embedding',
        ),
      ],
    );

    final ok = await result.syncServicesFromServiceLocator(locator);

    expect(ok, isTrue);
    expect(result.liteAgentSdk.dio.options.baseUrl, locator.liteagentBaseUrl);
    expect(kernel.updatedModels, isNotNull);
    expect(kernel.updatedModels!.map((model) => model.model), ['Qwen']);
    expect(kernel.updatedOpenToolDaemon, isNotNull);
    expect(kernel.updatedOpenToolDaemon!.host, '127.0.0.1');
    expect(kernel.updatedOpenToolDaemon!.port, 19627);
  });

  test('resolveRuntimeConfig injects opentool daemon runtime values', () async {
    final locator = _FakeServiceLocator(
      llmPort: 52010,
      openToolHost: 'daemon.internal',
    );

    final runtime = await KernelBootstrap.resolveRuntimeConfig(locator);

    expect(runtime.opentoolDaemonHost, 'daemon.internal');
    expect(runtime.opentoolDaemonPort, 19627);
  });
}
