import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';
import 'package:agentos_kernel/agentos_kernel.dart';
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';

import 'locator.dart';
import 'controllers/agentkit/agentkit_controller.dart';
import 'controllers/authkit/authkit_controller.dart';
import 'controllers/appkit/appkit_controller.dart';
import 'controllers/notifykit/notifykit_controller.dart';
import 'controllers/cronkit/cronkit_controller.dart';
import 'controllers/discoverykit/discoverykit_controller.dart';
import 'controllers/modelkit/modelkit_controller.dart';
import 'controllers/ragkit/ragkit_controller.dart';
import 'controllers/system_controller.dart';
import 'controllers/toolkit/toolkit_controller.dart';
import 'controllers/transferkit/transferkit_controller.dart';
import 'controllers/harnesskit/harnesskit_controller.dart';
import 'config.dart';
import 'middleware.dart';
import 'services/authkit/authkit_bridge.dart';
import 'services/appkit/appkit_service.dart';
import 'services/notifykit/notifykit_service.dart';
import 'services/appkit/opentool_availability_service.dart';
import 'services/appkit/opentool_provisioning_service.dart';
import 'services/authkit/authkit_service.dart';
import 'services/cronkit/cronkit_model_ref_store.dart';
import 'services/discoverykit/discoverykit_service.dart';
import 'services/modelkit/model_client.dart';
import 'services/toolkit/opentool_client.dart';
import 'services/harnesskit/harnesskit_client.dart';
import 'services/transferkit/transferkit_service.dart';
import 'models/app/app_models.dart';

String _createGatewayInstanceId() {
  final now = DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(16);
  return 'gw-$now';
}

/// Creates the complete API Gateway request handler
///
/// Includes all routes: system endpoints, AgentKit, AppKit, proxy routes
///
/// [serviceLocator] Service locator for dynamic backend service discovery
/// [kernelFuture] Future that resolves to KernelService for intent detection and metrics
/// [enableLogging] Whether to enable request logging (default: true)
/// [enableCors] Whether to enable CORS middleware (default: true)
/// [gatewayPort] Gateway port (used for service discovery response)
Handler createGatewayHandler({
  required AgentOSServiceLocator serviceLocator,
  required Future<KernelService?> kernelFuture,
  required LiteAgentSDK liteAgentSdk,
  bool enableLogging = true,
  bool enableCors = true,
  int gatewayPort = ApiConfig.defaultPort,
  OpenToolProvisioner? openToolProvisioner,
  OpenToolAvailabilityTracker? openToolAvailabilityTracker,
  void Function(AuthKitService authKitService)? onAuthKitReady,
  void Function(AuthKitBridge bridge)? onAuthKitBridgeReady,
  HarnessKitClient? harnessKitClient,
  HarnessKitClientRegistry? harnessKitClientRegistry,
  String? internalHarnessToolToken,
  void Function(String token)? onHarnessKitReady,
  AppKitService? appKitServiceOverride,
  Set<String> appToolConsumerBundleIds = const {},
  NotifyKitService? notifyKitService,
  void Function(NotifyKitService service)? onNotifyKitReady,
  void Function(AppKitService service)? onAppKitReady,
}) {
  final router = createGatewayRouter(
    serviceLocator: serviceLocator,
    kernelFuture: kernelFuture,
    liteAgentSdk: liteAgentSdk,
    gatewayPort: gatewayPort,
    openToolProvisioner: openToolProvisioner,
    openToolAvailabilityTracker: openToolAvailabilityTracker,
    onAuthKitReady: onAuthKitReady,
    onAuthKitBridgeReady: onAuthKitBridgeReady,
    harnessKitClient: harnessKitClient,
    harnessKitClientRegistry: harnessKitClientRegistry,
    internalHarnessToolToken: internalHarnessToolToken,
    onHarnessKitReady: onHarnessKitReady,
    appKitServiceOverride: appKitServiceOverride,
    appToolConsumerBundleIds: appToolConsumerBundleIds,
    notifyKitService: notifyKitService,
    onNotifyKitReady: onNotifyKitReady,
    onAppKitReady: onAppKitReady,
  );

  var pipeline = const Pipeline();

  if (enableCors) {
    pipeline = pipeline.addMiddleware(cors());
  }

  if (enableLogging) {
    pipeline = pipeline.addMiddleware(
      logRequests(
        logger: (String message, bool isError) {
          if (isError) {
            requestLogger.severe(message);
          } else {
            requestLogger.info(message);
          }
        },
      ),
    );
  }

  return pipeline.addHandler(router.call);
}

/// Creates the complete API Gateway Router
///
/// Includes all routes: system endpoints, AgentKit, AppKit, proxy routes
Router createGatewayRouter({
  required AgentOSServiceLocator serviceLocator,
  required Future<KernelService?> kernelFuture,
  required LiteAgentSDK liteAgentSdk,
  int gatewayPort = ApiConfig.defaultPort,
  OpenToolProvisioner? openToolProvisioner,
  OpenToolAvailabilityTracker? openToolAvailabilityTracker,
  void Function(AuthKitService authKitService)? onAuthKitReady,
  void Function(AuthKitBridge bridge)? onAuthKitBridgeReady,
  HarnessKitClient? harnessKitClient,
  HarnessKitClientRegistry? harnessKitClientRegistry,
  String? internalHarnessToolToken,
  void Function(String token)? onHarnessKitReady,
  AppKitService? appKitServiceOverride,
  Set<String> appToolConsumerBundleIds = const {},
  NotifyKitService? notifyKitService,
  void Function(NotifyKitService service)? onNotifyKitReady,
  void Function(AppKitService service)? onAppKitReady,
}) {
  final instanceId = _createGatewayInstanceId();
  requestLogger.info('Creating gateway router instanceId=$instanceId');
  final router = Router();

  // System endpoints (version)
  final systemController = SystemController(
    gatewayPort: gatewayPort,
    kernelFuture: kernelFuture,
  );
  router.mount('/', systemController.router.call);

  // AppKit service (shared instance for token-bundleId resolution)
  final appKitService =
      appKitServiceOverride ??
      AppKitService(appToolConsumerBundleIds: appToolConsumerBundleIds);
  // Lets the host push shell-originated events (for example
  // `notification.activated`) to Apps through their AppKit SSE channel.
  onAppKitReady?.call(appKitService);

  // AgentKit API (LiteAgent SDK, requires Token)
  final agentKitController = AgentKitController(
    sdk: liteAgentSdk,
    appKitService: appKitService,
    kernelFuture: kernelFuture,
    serviceLocator: serviceLocator,
  );
  router.mount('${ApiConfig.agentkitPath}/', agentKitController.router.call);

  // AppKit API (app registration/subscription)
  final resolvedOpenToolProvisioner =
      openToolProvisioner ??
      OpenToolProvisioningService(serviceLocator: serviceLocator);
  final resolvedOpenToolAvailabilityTracker =
      openToolAvailabilityTracker ??
      OpenToolAvailabilityService(
        serviceLocator: serviceLocator,
        appKitService: appKitService,
      );
  if (openToolAvailabilityTracker == null) {
    appKitService.addSubscriptionCleanup(
      resolvedOpenToolAvailabilityTracker.dispose,
    );
  }
  final appKitController = AppKitController(
    service: appKitService,
    openToolProvisioner: resolvedOpenToolProvisioner,
    openToolAvailabilityTracker: resolvedOpenToolAvailabilityTracker,
  );
  router.mount('${ApiConfig.appkitPath}/', appKitController.router.call);

  // NotifyKit API. App source identity comes from the AppKit bearer token;
  // the service owns grouping, deduplication and presentation policy.
  final resolvedNotifyKitService = notifyKitService ?? NotifyKitService();
  final notifyKitController = NotifyKitController(
    service: resolvedNotifyKitService,
    appKitService: appKitService,
  );
  router.mount('${ApiConfig.notifykitPath}/', notifyKitController.router.call);
  onNotifyKitReady?.call(resolvedNotifyKitService);

  // CronKit API (cron task management, requires Token)
  final cronKitModelRefStore = HiveCronKitModelRefStore();
  final cronKitController = CronKitController(
    kernelFuture: kernelFuture,
    appKitService: appKitService,
    serviceLocator: serviceLocator,
    modelRefStore: cronKitModelRefStore,
    liteAgentBaseUrl: serviceLocator.liteagentBaseUrl,
  );
  router.mount('${ApiConfig.cronkitPath}/', cronKitController.router.call);

  final ragKitController = RagKitController(
    kernelFuture: kernelFuture,
    appKitService: appKitService,
  );
  router.mount('${ApiConfig.ragkitPath}/', ragKitController.router.call);

  // ToolKit API (proxy to OpenTool, requires Token)
  final openToolClient = OpenToolClient(serviceLocator: serviceLocator);
  final toolKitController = ToolKitController(
    client: openToolClient,
    appKitService: appKitService,
    serviceLocator: serviceLocator,
    gatewayPort: gatewayPort,
  );
  router.mount('${ApiConfig.toolkitPath}/', toolKitController.router.call);

  // HarnessKit API forwards every AppKit-authenticated request to the shared
  // host runtime. App bundle identity is retained for data scoping, and each
  // run can provide its own tool policy; custom hosts can inject client overrides.
  if (harnessKitClient != null || harnessKitClientRegistry != null) {
    // Some hosts explicitly request a host-issued ToolKit credential.
    // Others use ordinary AppKit registration for their configured bundles.
    if (harnessKitClient != null && onHarnessKitReady != null) {
      final harnessAgentosToken = appKitService
          .registerInternalToolClient(
            AppBundleDto(bundleId: defaultHarnessKitBundleId),
            token: internalHarnessToolToken,
          )
          .token;
      onHarnessKitReady(harnessAgentosToken);
    }
    final harnessKitController = HarnessKitController(
      client: harnessKitClient,
      clientRegistry: harnessKitClientRegistry,
      appKitService: appKitService,
    );
    router.mount(
      '${ApiConfig.harnesskitPath}/',
      harnessKitController.router.call,
    );
  }

  // ModelKit API (task-oriented model proxy: chat / embedding / asr / tts).
  final modelClient = ModelClient(
    serviceLocator: serviceLocator,
    kernelFuture: kernelFuture,
  );
  final modelKitController = ModelKitController(
    kernelFuture: kernelFuture,
    client: modelClient,
    appKitService: appKitService,
  );
  router.mount('${ApiConfig.modelkitPath}/', modelKitController.router.call);

  // AuthKit API (Server OAuth delivery + login session for other Kits)
  final authKitService = AuthKitService(
    serviceLocator: serviceLocator,
    appKitService: appKitService,
  );
  final authKitBridge = AuthKitBridge();
  final authKitController = AuthKitController(
    bridge: authKitBridge,
    appKitService: appKitService,
  );
  router.mount('${ApiConfig.authkitPath}/', authKitController.router.call);
  onAuthKitReady?.call(authKitService);
  onAuthKitBridgeReady?.call(authKitBridge);

  // DiscoveryKit API (nearby device discovery)
  final discoveryKitService = DiscoveryKitService(
    serviceLocator: serviceLocator,
    authKitService: authKitService,
    appKitService: appKitService,
  );
  final discoveryKitController = DiscoveryKitController(
    service: discoveryKitService,
    appKitService: appKitService,
  );
  router.mount(
    '${ApiConfig.discoverykitPath}/',
    discoveryKitController.router.call,
  );

  // TransferKit API (file transfer between devices)
  final transferKitService = TransferKitService(
    serviceLocator: serviceLocator,
    appKitService: appKitService,
  );
  final transferKitController = TransferKitController(
    transferKitService: transferKitService,
    appKitService: appKitService,
    authKitService: authKitService,
  );
  router.mount(
    '${ApiConfig.transferkitPath}/',
    transferKitController.router.call,
  );

  return router;
}
