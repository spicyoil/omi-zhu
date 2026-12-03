/// User-requested pendant mute/unmute feedback over the existing BLE haptic
/// characteristic (`cab1ab96-2ea5-4f4d-bb56-874b72cfc984`).
///
/// Firmware maps value 1 to a 100 ms pulse (`omi/firmware/omi/src/haptic.c`).
/// The 350 ms start-to-start interval leaves about 250 ms of silence so three
/// short pulses can be counted distinctly.
const int kCaptureMuteHapticLevel = 1;
const Duration kCaptureMuteHapticInterval = Duration(milliseconds: 350);
const int kCaptureMuteHapticMuteCount = 3;
const int kCaptureMuteHapticUnmuteCount = 1;

class CaptureMuteHaptic {
  int _generation = 0;

  /// Plays [kCaptureMuteHapticMuteCount] short pulses when [muted] is true,
  /// otherwise one pulse. A later [play] call cancels an in-flight pattern.
  Future<void> play({
    required bool muted,
    required Future<bool> Function(int level) playPulse,
  }) async {
    final gen = ++_generation;
    final count = muted ? kCaptureMuteHapticMuteCount : kCaptureMuteHapticUnmuteCount;
    for (var i = 0; i < count; i++) {
      if (gen != _generation) return;
      final ok = await playPulse(kCaptureMuteHapticLevel);
      if (!ok || gen != _generation) return;
      if (i < count - 1) {
        await Future<void>.delayed(kCaptureMuteHapticInterval);
      }
    }
  }
}
