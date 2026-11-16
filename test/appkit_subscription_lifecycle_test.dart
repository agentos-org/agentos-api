import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

class _StatusLocator extends DefaultServiceLocator {
  _StatusLocator(this.statuses);
  final Stream<ServiceStatusEvent> statuses;
  @override
  Stream<ServiceStatusEvent> get serviceStatusStream => statuses;
}

void main() {
  test(
    'bundle capabilities use ordinary registration and survive a restart',
    () async {
      final first = AppKitService(
        appToolConsumerBundleIds: const {'com.example.agent'},
      );
      final agent = first
          .registerBundle(AppBundleDto(bundleId: 'com.example.agent'))
          .token;
      final other = first
          .registerBundle(AppBundleDto(bundleId: 'com.example.other'))
          .token;
      final sameClaim = first
          .registerBundle(AppBundleDto(bundleId: 'com.example.agent'))
          .token;
      expect(agent, isNot(startsWith('sk-internal-')));
      expect(first.isInternalToolToken(agent), isTrue);
      expect(first.isInternalToolToken(sameClaim), isTrue);
      expect(first.isInternalToolToken(other), isFalse);

      final ended = Completer<void>();
      final subscription = first
          .subscribe(agent)
          .listen((_) {}, onDone: ended.complete);
      first.closeSubscriptions();
      await ended.future.timeout(const Duration(seconds: 2));
      await subscription.cancel();
      final next = first.nextGeneration();
      expect(next.isTokenValid(agent), isTrue);
      expect(next.isInternalToolToken(agent), isTrue);
      expect(next.isInternalToolToken(sameClaim), isTrue);
      expect(next.isInternalToolToken(other), isFalse);
      expect(next.canSubscribe(agent), isTrue);
      expect(first.canSubscribe(agent), isFalse);

      final revoked = next.nextGeneration(appToolConsumerBundleIds: const {});
      expect(revoked.isTokenValid(agent), isTrue);
      expect(revoked.isInternalToolToken(agent), isFalse);
      next.closeSubscriptions();
      revoked.closeSubscriptions();
    },
  );

  test(
    'Gateway uses ordinary bundle registration without a host token',
    () async {
      late AppKitService service;
      createGatewayHandler(
        serviceLocator: DefaultServiceLocator(),
        kernelFuture: Future<KernelService?>.value(null),
        liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:1'),
        harnessKitClient: HarnessKitClient(
          baseUri: Uri.parse('http://127.0.0.1:1'),
          internalBearerToken: 'sidecar-test',
        ),
        appToolConsumerBundleIds: const {'com.example.agent'},
        onAppKitReady: (value) => service = value,
        enableLogging: false,
      );
      expect(service.registeredBundleIds, isEmpty);
      final token = service
          .registerBundle(AppBundleDto(bundleId: 'com.example.agent'))
          .token;
      expect(token, isNot(startsWith('sk-internal-')));
      expect(service.isInternalToolToken(token), isTrue);
      service.closeSubscriptions();
      await service.subscriptionCleanup;
    },
  );

  test('closing a Gateway also disposes its OpenTool tracker', () async {
    final cancelled = Completer<void>();
    final statuses = StreamController<ServiceStatusEvent>.broadcast(
      onCancel: () => cancelled.complete(),
    );
    late AppKitService appKit;
    createGatewayHandler(
      serviceLocator: _StatusLocator(statuses.stream),
      kernelFuture: Future<KernelService?>.value(null),
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:1'),
      enableLogging: false,
      onAppKitReady: (service) => appKit = service,
    );
    expect(statuses.hasListener, isTrue);
    appKit.closeSubscriptions();
    await appKit.subscriptionCleanup;
    await cancelled.future.timeout(const Duration(seconds: 2));
    expect(statuses.hasListener, isFalse);
    await statuses.close();
  });

  test(
    'a recreated Gateway restores the host-only Harness credential',
    () async {
      final services = <AppKitService>[];
      String? token;
      void build({String? previous}) {
        createGatewayHandler(
          serviceLocator: DefaultServiceLocator(),
          kernelFuture: Future<KernelService?>.value(null),
          liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:1'),
          harnessKitClient: HarnessKitClient(
            baseUri: Uri.parse('http://127.0.0.1:1'),
            internalBearerToken: 'sidecar-test',
          ),
          internalHarnessToolToken: previous,
          onHarnessKitReady: (value) => token = value,
          onAppKitReady: services.add,
          enableLogging: false,
        );
      }

      build();
      final original = token!;
      services.first.closeSubscriptions();
      await services.first.subscriptionCleanup;
      build(previous: original);
      expect(token, original);
      expect(services.last.isInternalToolToken(original), isTrue);
      final forged = services.last
          .registerBundle(AppBundleDto(bundleId: defaultHarnessKitBundleId))
          .token;
      expect(services.last.isInternalToolToken(forged), isFalse);
      services.last.closeSubscriptions();
      await services.last.subscriptionCleanup;
    },
  );
  test(
    'host can restore its internal credential after gateway replacement',
    () {
      final first = AppKitService();
      final token = first
          .registerInternalToolClient(
            AppBundleDto(bundleId: 'com.example.harness'),
          )
          .token;
      first.closeSubscriptions();
      final second = AppKitService();
      final restored = second
          .registerInternalToolClient(
            AppBundleDto(bundleId: 'com.example.harness'),
            token: token,
          )
          .token;
      final forged = second
          .registerBundle(AppBundleDto(bundleId: 'com.example.harness'))
          .token;
      expect(restored, token);
      expect(second.isInternalToolToken(token), isTrue);
      expect(second.isInternalToolToken(forged), isFalse);
      expect(
        () => second.registerInternalToolClient(
          AppBundleDto(bundleId: 'com.example.other'),
          token: 'predictable',
        ),
        throwsArgumentError,
      );
      second.closeSubscriptions();
    },
  );

  test(
    'subscription and binding generations protect the current session',
    () async {
      final service = AppKitService();
      final token = service
          .registerBundle(AppBundleDto(bundleId: 'com.example.app'))
          .token;
      final outsider = service
          .registerBundle(AppBundleDto(bundleId: 'com.example.app'))
          .token;
      final closed = <AppKitSubscription>[];
      final events = service.subscriptionClosed.listen(closed.add);
      final offline = <String>[];
      final offlineEvents = service.appOfflineStream.listen(offline.add);
      final first = service.subscribe(token).listen((_) {});
      final old = service.appOpenToolSubscription(token, 'com.example.app')!;
      final firstBinding = service.claimAppOpenToolSubscription(old)!;
      expect(service.canSubscribe(outsider), isFalse);
      final secondBinding = service.claimAppOpenToolSubscription(old)!;
      service.releaseAppOpenToolSubscription(firstBinding);
      expect(service.canSubscribe(outsider), isFalse);

      final second = service.subscribe(token).listen((_) {});
      expect(closed, [same(old)]);
      final current = service.appOpenToolSubscription(
        token,
        'com.example.app',
      )!;
      expect(service.isCurrentSubscription(old), isFalse);
      expect(service.isCurrentSubscription(current), isTrue);
      await first.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(service.isCurrentSubscription(current), isTrue);
      expect(closed, [same(old)]);
      expect(offline, isEmpty);
      service.releaseAppOpenToolSubscription(secondBinding);
      final cancelled = second.cancel();
      expect(closed, [same(old), same(current)]);
      final third = service.subscribe(token).listen((_) {});
      await cancelled;
      await Future<void>.delayed(Duration.zero);
      expect(offline, isEmpty);
      await third.cancel();
      await Future<void>.delayed(Duration.zero);
      expect(offline, ['com.example.app']);
      await events.cancel();
      await offlineEvents.cancel();
    },
  );

  test(
    'HTTP SSE delivers events, respects CORS, and observes client EOF',
    () async {
      final service = AppKitService();
      final token = service
          .registerBundle(AppBundleDto(bundleId: 'com.example.app'))
          .token;
      final closed = Completer<void>();
      final events = service.subscriptionClosed.listen((_) {
        if (!closed.isCompleted) closed.complete();
      });
      final controller = AppKitController(service: service);
      final handler = const Pipeline()
          .addMiddleware(cors())
          .addHandler(controller.router.call);
      final server = await shelf_io.serve(
        handler,
        InternetAddress.loopbackIPv4,
        0,
      );
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/subscribe'),
        );
        request.headers.set('authorization', 'Bearer $token');
        request.headers.set('origin', 'http://localhost:3000');
        final response = await request.close();
        expect(response.statusCode, 200);
        expect(response.headers.value('access-control-allow-origin'), '*');
        expect(response.headers.contentType?.mimeType, 'text/event-stream');
        final welcome = Completer<void>();
        final notice = Completer<void>();
        var text = '';
        response.transform(utf8.decoder).listen((part) {
          text += part;
          if (!welcome.isCompleted && text.contains('event: welcome\n')) {
            welcome.complete();
          }
          if (!notice.isCompleted &&
              text.contains('event: notice\ndata: {"ok":true}\n')) {
            notice.complete();
          }
        });
        await welcome.future.timeout(const Duration(seconds: 3));
        service.pushEvent(
          'com.example.app',
          EventDto(event: 'notice', data: '{"ok":true}'),
        );
        await notice.future.timeout(const Duration(seconds: 3));
        final watch = Stopwatch()..start();
        client.close(force: true);
        await closed.future.timeout(const Duration(seconds: 2));
        expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
        expect(service.isAppOnline('com.example.app'), isFalse);
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await events.cancel();
      }
    },
  );

  test(
    'host shutdown closes detached subscriptions and notifies the client',
    () async {
      final service = AppKitService();
      final token = service
          .registerBundle(AppBundleDto(bundleId: 'com.example.app'))
          .token;
      final server = await shelf_io.serve(
        AppKitController(service: service).router.call,
        InternetAddress.loopbackIPv4,
        0,
      );
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/subscribe'),
        );
        request.headers.set('authorization', 'Bearer $token');
        final response = await request.close();
        final welcome = Completer<void>();
        final ended = Completer<void>();
        response.listen((_) {
          if (!welcome.isCompleted) welcome.complete();
        }, onDone: ended.complete);
        await welcome.future.timeout(const Duration(seconds: 3));
        service.closeSubscriptions();
        expect(service.isAppOnline('com.example.app'), isFalse);
        expect(service.canSubscribe(token), isFalse);
        await ended.future.timeout(const Duration(seconds: 2));
      } finally {
        client.close(force: true);
        await server.close(force: true);
      }
    },
  );
}
