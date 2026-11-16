import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:logging/logging.dart';
import 'package:unique_id_dart/unique_id_dart.dart';

import '../../models/agent/agent_models.dart';
import '../../models/app/app_models.dart';

final Logger _appKitLogger = Logger('agentos_server');

class AppKitService {
  AppKitService({Set<String> appToolConsumerBundleIds = const {}})
    : _appToolConsumerBundleIds = Set.unmodifiable(appToolConsumerBundleIds);

  static const int _maxPendingEventsPerBundle = 100;

  final Set<String> _appToolConsumerBundleIds;
  final List<String> _apps = [];
  final Map<String, _RegisteredApp> _tokenRegistry = {};
  final Map<String, String> _bundleTokens = {};
  final Map<String, List<String>> _bundleAgents = {};

  final Map<String, StreamController<EventDto>> _subscribers = {};
  final Map<String, AppKitSubscription> _activeSubscriptions = {};
  final Map<String, AppKitOpenToolBinding> _openToolBindings = {};
  bool _subscriptionsClosed = false;
  final List<FutureOr<void> Function()> _subscriptionCleanupCallbacks = [];
  Future<void> _subscriptionCleanup = Future<void>.value();
  final _subscriptionClosedController =
      StreamController<AppKitSubscription>.broadcast(sync: true);
  final Map<String, List<EventDto>> _pendingEvents = {};
  final Map<String, AppKitToolEventSubscription> _toolEventSubscriptions = {};
  final Set<String> _localToolEventSubscribers = {};
  final Set<String> _internalToolEventSubscribers = {};
  final _toolEventSubscriptionController =
      StreamController<AppKitToolEventSubscriptionChange>.broadcast();

  final _appOfflineController = StreamController<String>.broadcast();

  /// Stream of bundleIds that have gone offline (SSE disconnected).
  Stream<String> get appOfflineStream =>
      _appOfflineController.stream.where((bundleId) => !isAppOnline(bundleId));

  /// Exact subscription generations closed, for host lifecycle integration.
  Stream<AppKitSubscription> get subscriptionClosed =>
      _subscriptionClosedController.stream;

  /// A bound App cannot have its subscription replaced by another token that
  /// merely claims the same bundle id.
  bool canSubscribe(String token) {
    if (_subscriptionsClosed) return false;
    final app = _registeredAppForToken(token);
    if (app == null) return false;
    final binding = _openToolBindings[app.bundleId];
    return binding == null || binding._subscription._token == token;
  }

  /// Resolve a live, local stream by the exact bearer credential. A bundle id
  /// alone is self-declared and is not proof of ownership.
  AppKitSubscription? appOpenToolSubscription(String token, String bundleId) {
    final subscription = _activeSubscriptions[bundleId];
    if (subscription == null ||
        subscription._token != token ||
        !subscription.localConnection ||
        !isAppOnline(bundleId)) {
      return null;
    }
    return subscription;
  }

  bool isCurrentSubscription(AppKitSubscription subscription) =>
      identical(_activeSubscriptions[subscription.bundleId], subscription) &&
      isAppOnline(subscription.bundleId);

  /// Claim after native peer verification and the version/load handshake.
  /// Replacing a claim uses object identity, so an old peer cannot release it.
  AppKitOpenToolBinding? claimAppOpenToolSubscription(
    AppKitSubscription subscription,
  ) {
    if (!isCurrentSubscription(subscription)) return null;
    final existing = _openToolBindings[subscription.bundleId];
    if (existing != null &&
        existing._subscription._token != subscription._token) {
      return null;
    }
    final binding = AppKitOpenToolBinding._(subscription);
    _openToolBindings[subscription.bundleId] = binding;
    return binding;
  }

  void releaseAppOpenToolSubscription(AppKitOpenToolBinding binding) {
    final bundleId = binding._subscription.bundleId;
    if (identical(_openToolBindings[bundleId], binding)) {
      _openToolBindings.remove(bundleId);
    }
  }

  /// Tool lifecycle subscriptions currently attached to AppKit connections.
  Stream<AppKitToolEventSubscriptionChange> get toolEventSubscriptionChanges =>
      _toolEventSubscriptionController.stream;

  Iterable<AppKitToolEventSubscription> get toolEventSubscriptions =>
      List.unmodifiable(_toolEventSubscriptions.values);

  /// Whether the current subscription was established over loopback.
  bool isLocalToolEventSubscriber(String bundleId) =>
      _localToolEventSubscribers.contains(bundleId);

  /// Whether the subscriber's registered bundle can use internal App tools.
  bool isInternalToolEventSubscriber(String bundleId) =>
      _internalToolEventSubscribers.contains(bundleId);

  List<String> listApps() => List.unmodifiable(_apps);

  /// Bundle IDs of apps that have registered via [registerBundle].
  Iterable<String> get registeredBundleIds => _bundleTokens.keys;

  bool isTokenValid(String token) => _registeredAppForToken(token) != null;

  /// Whether this registered token can use internal App tools.
  bool isInternalToolToken(String token) =>
      _registeredAppForToken(token)?.internalToolAccess == true;

  String? bundleIdForToken(String token) =>
      _registeredAppForToken(token)?.bundleId;

  String? appGroupIdForToken(String token) =>
      _registeredAppForToken(token)?.appGroupId;

  String? effectiveAppGroupIdForToken(String token) {
    return _registeredAppForToken(token)?.effectiveAppGroupId;
  }

  void registerApp(String rawDefinition) {
    // Legacy placeholder registration.
    if (rawDefinition.isNotEmpty) {
      _apps.add(rawDefinition);
    }
  }

  TokenInfo registerBundle(AppBundleDto bundle) => _registerBundle(
    bundle,
    internalToolAccess: _appToolConsumerBundleIds.contains(bundle.bundleId),
  );

  /// Host-only issuance for its trusted ToolKit worker. This is never exposed
  /// by AppKit's public registration handler. A host may re-register its own
  /// existing credential when replacing a Gateway while that worker is live.
  TokenInfo registerInternalToolClient(AppBundleDto bundle, {String? token}) =>
      _registerBundle(
        bundle,
        internalToolAccess: true,
        hostIssued: true,
        existingToken: token,
      );

  TokenInfo _registerBundle(
    AppBundleDto bundle, {
    required bool internalToolAccess,
    bool hostIssued = false,
    String? existingToken,
  }) {
    if (existingToken != null &&
        (!internalToolAccess ||
            !RegExp(r'^sk-internal-[A-Za-z0-9_-]{40,}$')
                .hasMatch(existingToken) ||
            _tokenRegistry.containsKey(existingToken))) {
      throw ArgumentError('Invalid or duplicate internal tool credential.');
    }
    final token = existingToken ?? _issueToken(internal: hostIssued);
    final registered = _RegisteredApp(
      token: token,
      bundleId: bundle.bundleId,
      appGroupId: bundle.appGroupId,
      internalToolAccess: internalToolAccess,
      hostIssued: hostIssued,
    );
    _bundleTokens[bundle.bundleId] = token;
    _tokenRegistry[token] = registered;
    _appKitLogger.info(
      'AppKitService registerBundle: bundleId=${registered.bundleId} appGroupId=${registered.effectiveAppGroupId}',
    );
    return TokenInfo(
      token: token,
      bundleId: registered.bundleId,
      appGroupId: registered.effectiveAppGroupId,
    );
  }

  /// Copies registered identities into a fresh Gateway generation without
  /// retaining any subscriptions, backends, or queued events.
  ///
  /// This keeps normal AppKit credentials usable when the Gateway restarts
  /// while the clients that registered them are still running.
  AppKitService nextGeneration({Set<String>? appToolConsumerBundleIds}) {
    final next = AppKitService(
      appToolConsumerBundleIds:
          appToolConsumerBundleIds ?? _appToolConsumerBundleIds,
    );
    for (final entry in _tokenRegistry.entries) {
      final app = entry.value;
      next._tokenRegistry[entry.key] = _RegisteredApp(
        token: app.token,
        bundleId: app.bundleId,
        appGroupId: app.appGroupId,
        internalToolAccess:
            app.hostIssued ||
            next._appToolConsumerBundleIds.contains(app.bundleId),
        hostIssued: app.hostIssued,
      );
    }
    next._bundleTokens.addAll(_bundleTokens);
    next._apps.addAll(_apps);
    return next;
  }

  bool bindAgents({required String token, required List<AgentInfoDto> agents}) {
    final bundleId = bundleIdForToken(token);
    if (bundleId == null) {
      return false;
    }
    _bundleAgents[bundleId] = agents.map((e) => e.id).toList();
    return true;
  }

  Stream<EventDto> subscribe(
    String token, {
    AppKitToolEventSubscription? toolEvents,
    bool localConnection = true,
  }) {
    final registered = _registeredAppForToken(token);
    if (registered == null || !canSubscribe(token)) {
      return const Stream<EventDto>.empty();
    }

    final bundleId = registered.bundleId;
    final existing = _subscribers[bundleId];
    if (existing != null && !existing.isClosed) {
      _subscriptionEnded(bundleId, existing, replacing: true);
      existing.close();
    }
    final currentSubscription = AppKitSubscription._(
      bundleId,
      token,
      localConnection,
    );
    if (localConnection) {
      _localToolEventSubscribers.add(bundleId);
    } else {
      _localToolEventSubscribers.remove(bundleId);
    }
    if (registered.internalToolAccess) {
      _internalToolEventSubscribers.add(bundleId);
    } else {
      _internalToolEventSubscribers.remove(bundleId);
    }

    late final StreamController<EventDto> controller;
    if (toolEvents == null) {
      _toolEventSubscriptions.remove(bundleId);
    } else {
      _toolEventSubscriptions[bundleId] = toolEvents.withBundleId(bundleId);
    }
    _toolEventSubscriptionController.add(
      AppKitToolEventSubscriptionChange(
        bundleId: bundleId,
        subscription: _toolEventSubscriptions[bundleId],
      ),
    );
    controller = StreamController<EventDto>(
      onListen: () {
        controller.add(
          EventDto(
            event: 'welcome',
            data: jsonEncode({
              'bundleId': bundleId,
              'appGroupId': registered.effectiveAppGroupId,
            }),
          ),
        );
        final pending = _pendingEvents.remove(bundleId);
        if (pending != null) {
          for (final event in pending) {
            controller.add(event);
          }
        }
      },
      onCancel: () {
        _subscriptionEnded(bundleId, controller);
        controller.close();
      },
    );

    _subscribers[bundleId] = controller;
    _activeSubscriptions[bundleId] = currentSubscription;
    return controller.stream;
  }

  void _subscriptionEnded(
    String bundleId,
    StreamController<EventDto> controller, {
    bool replacing = false,
  }) {
    if (!identical(_subscribers[bundleId], controller)) return;
    _subscribers.remove(bundleId);
    final subscription = _activeSubscriptions.remove(bundleId);
    _toolEventSubscriptions.remove(bundleId);
    _localToolEventSubscribers.remove(bundleId);
    _internalToolEventSubscribers.remove(bundleId);
    _toolEventSubscriptionController.add(
      AppKitToolEventSubscriptionChange(bundleId: bundleId),
    );
    if (subscription != null) _subscriptionClosedController.add(subscription);
    if (!replacing) {
      _appOfflineController.add(bundleId);
      _appKitLogger.info('AppKitService: app went offline: $bundleId');
    }
  }

  bool isAppOnline(String bundleId) {
    final controller = _subscribers[bundleId];
    return controller != null && !controller.isClosed;
  }

  /// Close the gateway's live subscriptions before a host stops or replaces
  /// it. Hijacked HTTP sockets are no longer owned by dart:io's HttpServer.
  /// This permanently rejects new subscriptions on this service instance.
  void closeSubscriptions() {
    if (_subscriptionsClosed) return;
    _subscriptionsClosed = true;
    for (final entry in _subscribers.entries.toList()) {
      _subscriptionEnded(entry.key, entry.value);
      unawaited(entry.value.close());
    }
    _openToolBindings.clear();
    final callbacks = List<FutureOr<void> Function()>.of(
      _subscriptionCleanupCallbacks,
    );
    _subscriptionCleanupCallbacks.clear();
    _subscriptionCleanup = Future.wait<void>(
      callbacks.map((callback) => Future<void>.sync(callback)),
    );
  }

  /// Registers Gateway-owned work that must stop with these subscriptions.
  void addSubscriptionCleanup(FutureOr<void> Function() cleanup) {
    if (_subscriptionsClosed) {
      _subscriptionCleanup = _subscriptionCleanup.then((_) => cleanup());
    } else {
      _subscriptionCleanupCallbacks.add(cleanup);
    }
  }

  Future<void> get subscriptionCleanup => _subscriptionCleanup;

  bool pushEvent(String bundleId, EventDto event) {
    final controller = _subscribers[bundleId];
    if (controller == null || controller.isClosed) {
      return false;
    }
    controller.add(event);
    return true;
  }

  void publishAppEvent(String bundleId, AppEventDto event) {
    final dto = EventDto(
      id: event.id,
      event: 'appEvent',
      data: jsonEncode(event.toJson()),
    );
    if (pushEvent(bundleId, dto)) {
      return;
    }
    final pending = _pendingEvents.putIfAbsent(bundleId, () => []);
    pending.add(dto);
    if (pending.length > _maxPendingEventsPerBundle) {
      pending.removeAt(0);
    }
  }

  /// Tells [bundleId] that the user activated one of its NotifyKit
  /// notifications in the shell.
  ///
  /// The event is delivered like any other `appEvent`: immediately when the App
  /// is subscribed, otherwise queued (bounded) and replayed right after
  /// `welcome` once the App connects. That makes "click notification -> shell
  /// launches the App -> App receives the activation" work for an App that was
  /// not running when the user clicked.
  ///
  /// `subject` is the App-provided `subjectId` when present, otherwise the
  /// notification id. Only identifiers the App itself supplied (or the opaque
  /// notification id) are forwarded; no other App's content is exposed.
  AppEventDto publishNotificationActivated(
    String bundleId, {
    required String notificationId,
    required String eventType,
    String? subjectId,
  }) {
    final event = createAppEvent(
      type: AppEventType.notificationActivated,
      source: 'notifykit',
      subject: subjectId ?? notificationId,
      data: <String, dynamic>{
        'notificationId': notificationId,
        'eventType': eventType,
        'subjectId': ?subjectId,
      },
    );
    publishAppEvent(bundleId, event);
    return event;
  }

  /// Broadcasts daemon lifecycle changes only to apps that opted in and only
  /// to the tool IDs allowed by their subscription filter.
  void publishToolLifecycleEvent({
    required String type,
    required String toolId,
    required String status,
    required String reason,
    required Map<String, Object?> tool,
    bool localOnly = false,
    bool internalOnly = false,
  }) {
    for (final subscription in _toolEventSubscriptions.values) {
      if (!subscription.matches(toolId)) continue;
      if (localOnly &&
          !_localToolEventSubscribers.contains(subscription.bundleId)) {
        continue;
      }
      if (internalOnly &&
          !_internalToolEventSubscribers.contains(subscription.bundleId)) {
        continue;
      }
      final event = createAppEvent(
        type: type,
        source: 'toolkit',
        subject: toolId,
        data: <String, dynamic>{
          ...tool,
          'id': toolId,
          'status': status,
          'reason': reason,
        },
      );
      pushEvent(
        subscription.bundleId,
        EventDto(
          id: event.id,
          event: 'appEvent',
          data: jsonEncode(event.toJson()),
        ),
      );
    }
  }

  AppEventDto createAppEvent({
    required String type,
    required String source,
    required String subject,
    required Map<String, dynamic> data,
  }) {
    return AppEventDto(
      id: 'evt-${uniqueId(shorter: true)}',
      type: type,
      source: source,
      time: DateTime.now().toUtc(),
      subject: subject,
      data: data,
    );
  }

  String _issueToken({required bool internal}) {
    final random = Random.secure();
    late String token;
    do {
      final bytes = List<int>.generate(32, (_) => random.nextInt(256));
      final prefix = internal ? 'sk-internal-' : 'sk-';
      token = '$prefix${base64UrlEncode(bytes).replaceAll('=', '')}';
    } while (_tokenRegistry.containsKey(token));
    return token;
  }

  _RegisteredApp? _registeredAppForToken(String token) {
    return _tokenRegistry[token];
  }
}

/// Opaque identity of one particular AppKit SSE connection.
final class AppKitSubscription {
  const AppKitSubscription._(this.bundleId, this._token, this.localConnection);

  final String bundleId;
  final String _token;
  final bool localConnection;
}

/// A native-verified backend's claim on an AppKit subscription.
final class AppKitOpenToolBinding {
  const AppKitOpenToolBinding._(this._subscription);
  final AppKitSubscription _subscription;
}

final class AppKitToolEventSubscription {
  final String bundleId;
  final bool all;
  final Set<String> toolIds;

  AppKitToolEventSubscription({
    required this.bundleId,
    required this.all,
    Set<String> toolIds = const {},
  }) : toolIds = Set.unmodifiable(toolIds);

  bool matches(String toolId) => all || toolIds.contains(toolId);

  AppKitToolEventSubscription withBundleId(String value) =>
      AppKitToolEventSubscription(bundleId: value, all: all, toolIds: toolIds);
}

final class AppKitToolEventSubscriptionChange {
  final String bundleId;
  final AppKitToolEventSubscription? subscription;

  const AppKitToolEventSubscriptionChange({
    required this.bundleId,
    this.subscription,
  });
}

class _RegisteredApp {
  const _RegisteredApp({
    required this.token,
    required this.bundleId,
    this.appGroupId,
    this.internalToolAccess = false,
    this.hostIssued = false,
  });

  final String token;
  final String bundleId;
  final String? appGroupId;
  final bool internalToolAccess;
  final bool hostIssued;

  String get effectiveAppGroupId => appGroupId ?? bundleId;
}
