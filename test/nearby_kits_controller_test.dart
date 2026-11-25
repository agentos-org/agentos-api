import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:agentos_api/agentos_api.dart';
import 'package:agentos_kernel/agentos_kernel.dart' show KernelService;
import 'package:http/http.dart';
import 'package:liteagent_sdk_dart/liteagent_sdk_dart.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:test/test.dart';

/// Nearby capable locator that records the sends it receives.
class _FakeNearbyLocator extends DefaultServiceLocator
    implements NearbyServiceLocator {
  bool enabled = true;
  final List<PeerDevice> peers = [];
  final sentBundleIds = <String>[];
  final progress = StreamController<TransferSession>.broadcast();
  final peerEvents = StreamController<PeerDeviceEvent>.broadcast();

  @override
  Future<UserProfile?> getUserProfile() async => null;

  @override
  Stream<UserProfile?> get userProfileChangedStream => const Stream.empty();

  @override
  String get deviceFingerprint => 'self-device';

  @override
  String get deviceDisplayName => 'self-host';

  @override
  bool get nearbyTransferEnabled => enabled;

  @override
  Stream<bool> get nearbyTransferEnabledStream => const Stream.empty();

  @override
  List<PeerDevice> get discoveredPeers => peers;

  @override
  Stream<PeerDeviceEvent> get peerEventStream => peerEvents.stream;

  @override
  PeerDevice selfDeviceAsPeer() => const PeerDevice(
    deviceId: 'self-device',
    name: 'Self',
    deviceName: 'self-host',
    deviceType: 'desktop',
    host: '127.0.0.1',
    port: 53417,
  );

  @override
  Future<TransferSession> sendFiles({
    required String targetDeviceId,
    required String bundleId,
    required List<TransferFileInfo> files,
    String? targetHost,
    int? targetPort,
  }) async {
    sentBundleIds.add(bundleId);
    final session = TransferSession(
      transferId: 'tf-${sentBundleIds.length}',
      targetDeviceId: targetDeviceId,
      bundleId: bundleId,
      files: files,
      state: TransferState.transferring,
    );
    progress.add(session);
    return session;
  }

  @override
  Stream<TransferSession>? get fileTransferProgressStream => progress.stream;

  @override
  void setReceivePolicy(FileReceivePolicy policy) {}

  @override
  FileReceivePolicy getReceivePolicy() => FileReceivePolicy.autoAccept;

  @override
  void setSaveDirectory(String path) {}
}

void main() {
  late HttpServer server;
  late String host;
  late _FakeNearbyLocator locator;

  setUp(() async {
    locator = _FakeNearbyLocator();
    final handler = createGatewayHandler(
      serviceLocator: locator,
      kernelFuture: Future<KernelService?>.value(null),
      liteAgentSdk: LiteAgentSDK(baseUrl: 'http://127.0.0.1:9527/api/v1'),
      enableLogging: false,
    );
    server = await shelf_io.serve(handler, InternetAddress.loopbackIPv4, 0);
    host = 'http://${server.address.host}:${server.port}';
  });

  tearDown(() async {
    await server.close(force: true);
    await locator.progress.close();
    await locator.peerEvents.close();
  });

  group('DiscoveryKit', () {
    test('rejects missing and unregistered tokens', () async {
      for (final path in ['/peers', '/peers/stream', '/self']) {
        final missing = await get(Uri.parse('$host/discoverykit$path'));
        expect(missing.statusCode, 401, reason: path);

        final bogus = await get(
          Uri.parse('$host/discoverykit$path'),
          headers: {'authorization': 'Bearer sk-not-registered'},
        );
        expect(bogus.statusCode, 401, reason: path);
      }
    });

    test('lists device-level peers without apps and excludes self', () async {
      locator.peers.addAll(const [
        PeerDevice(
          deviceId: 'peer-1',
          name: 'Peer',
          deviceName: 'peer-host',
          deviceType: 'desktop',
          host: '192.168.1.20',
          port: 53417,
        ),
        PeerDevice(
          deviceId: 'self-device',
          name: 'Self',
          deviceName: 'self-host',
          deviceType: 'desktop',
          host: '192.168.1.21',
          port: 53417,
        ),
      ]);
      final token = await _registerBundle(host, 'com.demo.nearby');

      final response = await get(
        Uri.parse('$host/discoverykit/peers'),
        headers: {'authorization': 'Bearer $token'},
      );

      expect(response.statusCode, 200);
      final peers = jsonDecode(response.body) as List<dynamic>;
      expect(peers, hasLength(1));
      final peer = peers.single as Map<String, dynamic>;
      expect(peer['deviceId'], 'peer-1');
      expect(peer.containsKey('apps'), isFalse);
    });

    test('self info carries the nearby switch and no app fields', () async {
      final token = await _registerBundle(host, 'com.demo.nearby');

      final response = await get(
        Uri.parse('$host/discoverykit/self'),
        headers: {'authorization': 'Bearer $token'},
      );

      expect(response.statusCode, 200);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['deviceId'], 'self-device');
      expect(body['nearbyTransferEnabled'], isTrue);
      expect(body.containsKey('apps'), isFalse);
      expect(body.containsKey('registered'), isFalse);
    });

    test('has no register, unregister or receive routes', () async {
      final token = await _registerBundle(host, 'com.demo.nearby');
      final headers = {'authorization': 'Bearer $token'};

      expect(
        (await post(
          Uri.parse('$host/discoverykit/register'),
          headers: headers,
        )).statusCode,
        404,
      );
      expect(
        (await post(
          Uri.parse('$host/discoverykit/unregister'),
          headers: headers,
        )).statusCode,
        404,
      );
    });
  });

  group('TransferKit', () {
    Map<String, dynamic> sendBody({Map<String, dynamic>? extra}) => {
      'targetDeviceId': 'peer-1',
      'files': [
        {'fileName': 'a.txt', 'size': 1, 'filePath': '/tmp/a.txt'},
      ],
      ...?extra,
    };

    test('rejects missing and unregistered tokens', () async {
      final missing = await get(Uri.parse('$host/transferkit/transfers'));
      expect(missing.statusCode, 401);

      final bogusStatus = await get(
        Uri.parse('$host/transferkit/transfers/tf-1/status'),
        headers: {'authorization': 'Bearer sk-not-registered'},
      );
      expect(bogusStatus.statusCode, 401);
    });

    test('sends at device level and ignores a target app field', () async {
      final token = await _registerBundle(host, 'com.demo.sender');

      final response = await post(
        Uri.parse('$host/transferkit/send'),
        headers: {
          'authorization': 'Bearer $token',
          'content-type': 'application/json',
        },
        body: jsonEncode(sendBody(extra: {'targetBundleId': 'com.other.app'})),
      );

      expect(response.statusCode, 200);
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      expect(body['bundleId'], 'com.demo.sender');
      expect(body['targetDeviceId'], 'peer-1');
      expect(body.containsKey('userId'), isFalse);
      expect(body.containsKey('targetBundleId'), isFalse);
      expect(locator.sentBundleIds, ['com.demo.sender']);
    });

    test('an app only sees and controls its own transfers', () async {
      final owner = await _registerBundle(host, 'com.demo.owner');
      final other = await _registerBundle(host, 'com.demo.other');

      final sent = await post(
        Uri.parse('$host/transferkit/send'),
        headers: {
          'authorization': 'Bearer $owner',
          'content-type': 'application/json',
        },
        body: jsonEncode(sendBody()),
      );
      final transferId =
          (jsonDecode(sent.body) as Map<String, dynamic>)['transferId']
              as String;

      final ownerStatus = await get(
        Uri.parse('$host/transferkit/transfers/$transferId/status'),
        headers: {'authorization': 'Bearer $owner'},
      );
      expect(ownerStatus.statusCode, 200);

      final otherStatus = await get(
        Uri.parse('$host/transferkit/transfers/$transferId/status'),
        headers: {'authorization': 'Bearer $other'},
      );
      expect(otherStatus.statusCode, 404);

      final otherStream = await get(
        Uri.parse('$host/transferkit/transfers/$transferId/stream'),
        headers: {'authorization': 'Bearer $other'},
      );
      expect(otherStream.statusCode, 404);

      final otherCancel = await post(
        Uri.parse('$host/transferkit/transfers/$transferId/cancel'),
        headers: {'authorization': 'Bearer $other'},
      );
      expect(otherCancel.statusCode, 404);

      final otherList = await get(
        Uri.parse('$host/transferkit/transfers'),
        headers: {'authorization': 'Bearer $other'},
      );
      expect(jsonDecode(otherList.body), isEmpty);

      final ownerCancel = await post(
        Uri.parse('$host/transferkit/transfers/$transferId/cancel'),
        headers: {'authorization': 'Bearer $owner'},
      );
      expect(ownerCancel.statusCode, 200);
    });

    test('has no receive, respond or history routes', () async {
      final token = await _registerBundle(host, 'com.demo.nearby');
      final headers = {'authorization': 'Bearer $token'};

      expect(
        (await get(
          Uri.parse('$host/transferkit/receive/stream'),
          headers: headers,
        )).statusCode,
        404,
      );
      expect(
        (await put(
          Uri.parse('$host/transferkit/receive/policy'),
          headers: headers,
          body: jsonEncode({'policy': 'requireConfirm'}),
        )).statusCode,
        404,
      );
      expect(
        (await post(
          Uri.parse('$host/transferkit/transfers/tf-1/respond'),
          headers: headers,
          body: jsonEncode({'accept': true}),
        )).statusCode,
        404,
      );
      expect(
        (await get(
          Uri.parse('$host/transferkit/history'),
          headers: headers,
        )).statusCode,
        404,
      );
    });
  });
}

Future<String> _registerBundle(String host, String bundleId) async {
  final response = await post(
    Uri.parse('$host/appkit/register'),
    headers: {'content-type': 'application/json'},
    body: jsonEncode(<String, dynamic>{'bundleId': bundleId}),
  );
  if (response.statusCode < 200 || response.statusCode >= 300) {
    throw StateError('registerBundle failed: ${response.statusCode}');
  }
  return (jsonDecode(response.body) as Map<String, dynamic>)['token'] as String;
}
