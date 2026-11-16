import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

void main() {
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
