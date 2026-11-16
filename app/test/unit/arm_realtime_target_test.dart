import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/sockets/arm_realtime_target.dart';

void main() {
  test('empty define never selects the ARM realtime path', () {
    expect(isArmRealtimeSttUrl('https://stt.example/v1'), isFalse);
    expect(isArmRealtimeSttUrl('https://stt.example/v1', armUploadUrl: '  '), isFalse);
    expect(isArmRealtimeSttUrl(null, armUploadUrl: 'https://arm.example/upload'), isFalse);
  });

  test('host match ignores scheme, port, and path', () {
    expect(
      isArmRealtimeSttUrl('https://ARM.Example:8443/stt/live', armUploadUrl: 'http://arm.example/offline'),
      isTrue,
    );
    expect(isArmRealtimeSttUrl('https://other.example/stt', armUploadUrl: 'https://arm.example/offline'), isFalse);
  });

  test('dart-define token replaces Authorization and is the only added secret', () {
    final headers = armRealtimeHeaders({
      'Authorization': 'Bearer stale',
      'Accept': 'application/json',
    }, token: 'test-token');
    expect(headers['Authorization'], 'Bearer test-token');
    expect(headers['Accept'], 'application/json');
    expect(headers.length, 2);

    final unchanged = armRealtimeHeaders({'X-Api-Key': 'kept'});
    expect(unchanged, {'X-Api-Key': 'kept'});
  });
}
