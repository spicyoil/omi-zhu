import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/capture/capture_mute_haptic.dart';

void main() {
  test('mute plays three short pulses with a countable gap', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                return true;
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isFalse);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [
        kCaptureMuteHapticLevel,
        kCaptureMuteHapticLevel,
        kCaptureMuteHapticLevel,
      ]);
      expect(done, isTrue);
    });
  });

  test('unmute plays a single short pulse', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: false,
              playPulse: (level) async {
                levels.add(level);
                return true;
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isTrue);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(1));
    });
  });

  test('a later play cancels an in-flight mute pattern', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();

      haptic.play(
          muted: true,
          playPulse: (level) async {
            levels.add(level);
            return true;
          });
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);

      haptic.play(
          muted: false,
          playPulse: (level) async {
            levels.add(level);
            return true;
          });
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);
    });
  });

  test('stops the pattern when a pulse write fails', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                return levels.length < 2;
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);
      expect(done, isTrue);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(2));
    });
  });
}
