import '../../locator.dart';

/// DiscoveryKit service for discovering nearby AgentOS devices.
///
/// Discovery is device-level only: apps can query the devices in the local
/// network and obtain information about this device, but they never register
/// themselves and are never advertised to peers.
class DiscoveryKitService {
  DiscoveryKitService({required AgentOSServiceLocator serviceLocator})
    : _serviceLocator = serviceLocator;

  final AgentOSServiceLocator _serviceLocator;

  NearbyServiceLocator? get _nearby =>
      _serviceLocator is NearbyServiceLocator
          ? _serviceLocator as NearbyServiceLocator
          : null;

  /// Get the nearby peer devices (this device itself is never included).
  List<PeerDevice> getPeers() {
    final nearby = _nearby;
    if (nearby == null || !nearby.nearbyTransferEnabled) {
      return const [];
    }

    final selfDeviceId = nearby.deviceFingerprint;
    return nearby.discoveredPeers
        .where((peer) => peer.deviceId != selfDeviceId)
        .toList();
  }

  /// Get peer device event stream for SSE.
  Stream<PeerDeviceEvent>? getPeerEventStream() {
    final nearby = _nearby;
    if (nearby == null || !nearby.nearbyTransferEnabled) {
      return null;
    }
    return nearby.peerEventStream;
  }

  /// Get self device info in the same structure as a PeerDevice,
  /// plus the nearby transfer switch state.
  Map<String, dynamic>? getSelfInfo() {
    final nearby = _nearby;
    if (nearby == null) return null;

    return {
      ...nearby.selfDeviceAsPeer().toJson(),
      'nearbyTransferEnabled': nearby.nearbyTransferEnabled,
    };
  }

  bool get isAvailable => _nearby != null && _nearby!.nearbyTransferEnabled;
}
