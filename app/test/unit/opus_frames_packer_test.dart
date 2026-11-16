import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/sockets/arm_stt_backoff.dart';
import 'package:omi/services/sockets/opus_frames_packer.dart';

void main() {
  group('OpusFramesPacker', () {
    test('packs uint16-le length prefixes and round-trips', () {
      final frames = [
        Uint8List.fromList([1, 2, 3]),
        Uint8List.fromList([4, 5]),
        Uint8List.fromList([6]),
      ];
      final packed = OpusFramesPacker.pack(frames);
      expect(packed.length, 12);
      expect(packed[0], 3);
      expect(packed[1], 0);
      expect(packed.sublist(2, 5), [1, 2, 3]);
      expect(packed[5], 2);
      expect(packed[6], 0);
      expect(packed.sublist(7, 9), [4, 5]);
      expect(OpusFramesPacker.unpack(packed).map((f) => f.toList()).toList(), [
        [1, 2, 3],
        [4, 5],
        [6],
      ]);
    });

    test('rejects frames larger than uint16', () {
      final huge = Uint8List(0x10000);
      expect(() => OpusFramesPacker.pack([huge]), throwsArgumentError);
    });
  });

  group('ArmSttBackoff', () {
    test('doubles until max and resets on success', () {
      final backoff = ArmSttBackoff(
        initial: const Duration(seconds: 2),
        max: const Duration(seconds: 60),
        random: _FixedRandom(0.5), // jitter factor = 1.0
      );
      expect(backoff.nextDelay(), const Duration(seconds: 2));
      expect(backoff.nextDelay(), const Duration(seconds: 4));
      expect(backoff.nextDelay(), const Duration(seconds: 8));
      Duration last = Duration.zero;
      for (var i = 0; i < 10; i++) {
        last = backoff.nextDelay();
      }
      expect(last.inSeconds, lessThanOrEqualTo(60));
      expect(last.inSeconds, greaterThanOrEqualTo(45));
      backoff.reset();
      expect(backoff.failures, 0);
      expect(backoff.nextDelay(), const Duration(seconds: 2));
    });
  });
}

/// nextDouble() always 0.5 → jitter multiplier = 0.75 + 0.5 * 0.5 = 1.0
class _FixedRandom implements Random {
  _FixedRandom(this.value);
  final double value;
  @override
  double nextDouble() => value;
  @override
  int nextInt(int max) => 0;
  @override
  bool nextBool() => false;
}
