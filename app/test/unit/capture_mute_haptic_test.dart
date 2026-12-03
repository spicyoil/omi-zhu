import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/services/capture/capture_mute_haptic.dart';

CaptureMuteHapticPulseResult okPulse(int level) => const CaptureMuteHapticPulseResult.ok();

void main() {
  test('mute plays three short pulses with a countable gap after each pulse duration', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                return okPulse(level);
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isFalse);

      // Silence alone is not enough; the motor-off window must also elapse.
      async.elapse(kCaptureMuteHapticSilence);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isFalse);

      async.elapse(const Duration(milliseconds: kCaptureMuteHapticPulseMs));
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
                return okPulse(level);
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
            return okPulse(level);
          });
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);

      haptic.play(
          muted: false,
          playPulse: (level) async {
            levels.add(level);
            return okPulse(level);
          });
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);
    });
  });

  test('cancel() stops an in-flight pattern', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                return okPulse(level);
              })
          .then((_) => done = true);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);

      haptic.cancel();
      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(1));
      expect(done, isTrue);
    });
  });

  test('retries a not-sent pulse once and continues the pattern', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                if (levels.length == 1) {
                  return const CaptureMuteHapticPulseResult.notSent('busy');
                }
                return okPulse(level);
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isFalse);

      async.elapse(kCaptureMuteHapticRetryDelay);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [
        kCaptureMuteHapticLevel,
        kCaptureMuteHapticLevel,
        kCaptureMuteHapticLevel,
      ]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(4));
      expect(done, isTrue);
    });
  });

  test('does not retry an ack-timeout failure', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                return const CaptureMuteHapticPulseResult.failed('timeout');
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);
      expect(done, isTrue);

      async.elapse(kCaptureMuteHapticRetryDelay);
      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(1));
    });
  });

  test('stops the pattern when a retryable pulse fails twice', () {
    fakeAsync((async) {
      final levels = <int>[];
      final haptic = CaptureMuteHaptic();
      bool done = false;

      haptic
          .play(
              muted: true,
              playPulse: (level) async {
                levels.add(level);
                if (levels.length == 1) return okPulse(level);
                return const CaptureMuteHapticPulseResult.notSent('missing-characteristic');
              })
          .then((_) => done = true);

      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel]);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);
      expect(done, isFalse);

      async.elapse(kCaptureMuteHapticRetryDelay);
      async.flushMicrotasks();
      expect(levels, [kCaptureMuteHapticLevel, kCaptureMuteHapticLevel, kCaptureMuteHapticLevel]);
      expect(done, isTrue);

      async.elapse(kCaptureMuteHapticInterval);
      async.flushMicrotasks();
      expect(levels, hasLength(3));
    });
  });
}
