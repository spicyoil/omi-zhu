import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

import 'package:omi/services/on_device/phone_power_source.dart';
import 'package:omi/utils/logger.dart';

/// Defers bulk offline transfer (device pull + sealed-file ARM upload) when the
/// phone is on cellular and not charging. Realtime STT requests stay on their
/// own path and are not gated here.
///
/// Caches the last snapshot so [allowsAutomaticTransfer] can be checked
/// synchronously from the recording transfer coordinator.
class BulkOfflineSyncGate {
  BulkOfflineSyncGate._();
  static final BulkOfflineSyncGate instance = BulkOfflineSyncGate._();

  /// Isolated gate for unit tests (does not touch [instance]).
  factory BulkOfflineSyncGate.forTest({bool onWifiOrEthernet = true, bool isCharging = false}) {
    final gate = BulkOfflineSyncGate._();
    gate.debugSetState(onWifiOrEthernet: onWifiOrEthernet, isCharging: isCharging);
    return gate;
  }

  /// Sync override used by tests to avoid platform channels.
  @visibleForTesting
  void debugSetState({required bool onWifiOrEthernet, required bool isCharging}) {
    _onWifiOrEthernet = onWifiOrEthernet;
    _isCharging = isCharging;
    _lastRefresh = DateTime.now();
    readConnectivity = () async => [if (onWifiOrEthernet) ConnectivityResult.wifi else ConnectivityResult.mobile];
    powerSource = _FixedPhonePowerSource(isCharging);
  }

  PhonePowerSource powerSource = const NativePhonePowerSource();
  Future<List<ConnectivityResult>> Function() readConnectivity = () => Connectivity().checkConnectivity();

  bool _onWifiOrEthernet = true;
  bool _isCharging = false;
  DateTime? _lastRefresh;

  /// True when automatic bulk transfer may run (Wi-Fi/Ethernet OR charging).
  bool get allowsAutomaticTransfer => _onWifiOrEthernet || _isCharging;

  bool get onWifiOrEthernet => _onWifiOrEthernet;
  bool get isCharging => _isCharging;

  /// Refresh cached network + charging state. Safe to call often; coalesces to
  /// at most one probe every few seconds unless [force] is set.
  Future<void> refresh({bool force = false}) async {
    final now = DateTime.now();
    if (!force && _lastRefresh != null && now.difference(_lastRefresh!) < const Duration(seconds: 5)) {
      return;
    }
    _lastRefresh = now;
    try {
      final results = await readConnectivity();
      _onWifiOrEthernet = results.contains(ConnectivityResult.wifi) || results.contains(ConnectivityResult.ethernet);
    } catch (e) {
      Logger.debug('BulkOfflineSyncGate: connectivity read failed: $e');
      // Fail open so a plugin error cannot strand sealed files forever.
      _onWifiOrEthernet = true;
    }
    try {
      final power = await powerSource.read();
      _isCharging = power.isCharging;
    } catch (e) {
      Logger.debug('BulkOfflineSyncGate: power read failed: $e');
      _isCharging = false;
    }
  }
}

class _FixedPhonePowerSource implements PhonePowerSource {
  const _FixedPhonePowerSource(this._charging);
  final bool _charging;
  @override
  Future<PhonePowerState> read() async => PhonePowerState(isCharging: _charging);
}
