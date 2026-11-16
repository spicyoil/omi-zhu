import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/on_device/phone_power_source.dart';
import 'package:omi/services/wals/bulk_offline_sync_gate.dart';

void main() {
  test('wifi or charging allows automatic transfer; cellular unplugged does not', () {
    final wifi = BulkOfflineSyncGate.forTest(onWifiOrEthernet: true, isCharging: false);
    expect(wifi.allowsAutomaticTransfer, isTrue);

    final cellular = BulkOfflineSyncGate.forTest(onWifiOrEthernet: false, isCharging: false);
    expect(cellular.allowsAutomaticTransfer, isFalse);

    cellular.debugSetState(onWifiOrEthernet: false, isCharging: true);
    expect(cellular.allowsAutomaticTransfer, isTrue);
  });

  test('a connectivity failure fails open and a power failure does not claim charging', () async {
    final gate = BulkOfflineSyncGate.forTest();
    gate.readConnectivity = () async => throw StateError('plugin missing');
    gate.powerSource = _ThrowingPower();
    await gate.refresh(force: true);
    expect(gate.onWifiOrEthernet, isTrue);
    expect(gate.isCharging, isFalse);
    expect(gate.allowsAutomaticTransfer, isTrue);
  });

  test('ethernet counts as a non-cellular link and mobile does not', () async {
    final gate = BulkOfflineSyncGate.forTest(onWifiOrEthernet: false, isCharging: false);
    gate.readConnectivity = () async => [ConnectivityResult.ethernet];
    gate.powerSource = const _FixedPower(false);
    await gate.refresh(force: true);
    expect(gate.allowsAutomaticTransfer, isTrue);

    gate.readConnectivity = () async => [ConnectivityResult.mobile];
    await gate.refresh(force: true);
    expect(gate.allowsAutomaticTransfer, isFalse);
  });
}

class _FixedPower implements PhonePowerSource {
  const _FixedPower(this.charging);
  final bool charging;
  @override
  Future<PhonePowerState> read() async => PhonePowerState(isCharging: charging);
}

class _ThrowingPower implements PhonePowerSource {
  @override
  Future<PhonePowerState> read() async => throw StateError('no battery');
}
