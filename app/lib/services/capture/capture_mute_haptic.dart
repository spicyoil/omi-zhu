/// User-requested pendant mute/unmute feedback over the existing BLE haptic
/// characteristic (`cab1ab96-2ea5-4f4d-bb56-874b72cfc984`).
///
/// Firmware maps 1/2/3 → 100/300/500 ms (`omi/firmware/omi/src/haptic.c`) and
/// cancels an in-flight pulse when a new write arrives. Level 1 (100 ms) sits
/// at or below typical coin-ERM spin-up, so mute/unmute uses level 2 (300 ms)
/// — still short compared with Find Device's 500 ms pulses.
///
/// After each successful write ack, wait pulse duration plus silence so the
/// next write cannot pre-empt the firmware off-work. Silence is 300 ms because
/// a coin ERM coasts after GPIO-off and a tighter gap can feel like one buzz.
const int kCaptureMuteHapticLevel = 2;
const int kCaptureMuteHapticPulseMs = 300;
const Duration kCaptureMuteHapticSilence = Duration(milliseconds: 300);
const Duration kCaptureMuteHapticRetryDelay = Duration(milliseconds: 200);
const int kCaptureMuteHapticMaxAttempts = 2;
const int kCaptureMuteHapticMuteCount = 3;
const int kCaptureMuteHapticUnmuteCount = 1;
const Duration kCaptureMuteHapticFeedbackTimeout = Duration(milliseconds: 2500);

/// Time to wait after a successful write before issuing the next pulse.
Duration get kCaptureMuteHapticInterval =>
    const Duration(milliseconds: kCaptureMuteHapticPulseMs) + kCaptureMuteHapticSilence;

/// Result of one haptic write attempt. [retryable] is true only when the write
/// was definitely not sent (missing characteristic, GATT busy, no connection).
/// Ack timeouts are [failed] so a late firmware pulse is not doubled.
class CaptureMuteHapticPulseResult {
  final bool ok;
  final bool retryable;
  final String reason;
  final int? ackMs;

  const CaptureMuteHapticPulseResult.ok({this.ackMs})
      : ok = true,
        retryable = false,
        reason = 'ok';

  const CaptureMuteHapticPulseResult.notSent(this.reason, {this.ackMs})
      : ok = false,
        retryable = true;

  const CaptureMuteHapticPulseResult.failed(this.reason, {this.ackMs})
      : ok = false,
        retryable = false;
}

class CaptureMuteHaptic {
  int _generation = 0;

  /// Cancels an in-flight pattern, if any. Used when the feedback timeout
  /// expires so remaining pulses do not race Pause/Resume tail GATT.
  void cancel() {
    _generation++;
  }

  /// Plays [kCaptureMuteHapticMuteCount] short pulses when [muted] is true,
  /// otherwise one pulse. A later [play] or [cancel] call cancels an in-flight
  /// pattern. A [retryable] failure is retried once; a non-retryable failure
  /// stops the pattern immediately.
  Future<void> play({
    required bool muted,
    required Future<CaptureMuteHapticPulseResult> Function(int level) playPulse,
    void Function(String message, {Map<String, Object?> extra})? log,
  }) async {
    final gen = ++_generation;
    final count = muted ? kCaptureMuteHapticMuteCount : kCaptureMuteHapticUnmuteCount;
    log?.call('start', extra: {
      'muted': muted,
      'count': count,
      'level': kCaptureMuteHapticLevel,
      'pulseMs': kCaptureMuteHapticPulseMs,
    });
    var played = 0;
    for (var i = 0; i < count; i++) {
      if (gen != _generation) {
        log?.call('cancelled', extra: {'muted': muted, 'played': played, 'next': i});
        return;
      }
      CaptureMuteHapticPulseResult result = const CaptureMuteHapticPulseResult.failed('not-attempted');
      var attempts = 0;
      while (attempts < kCaptureMuteHapticMaxAttempts) {
        if (gen != _generation) {
          log?.call('cancelled', extra: {'muted': muted, 'played': played, 'next': i});
          return;
        }
        attempts++;
        result = await playPulse(kCaptureMuteHapticLevel);
        if (result.ok || !result.retryable || attempts >= kCaptureMuteHapticMaxAttempts) {
          break;
        }
        log?.call('retry', extra: {
          'muted': muted,
          'index': i,
          'attempt': attempts,
          'reason': result.reason,
          'ackMs': result.ackMs,
        });
        await Future<void>.delayed(kCaptureMuteHapticRetryDelay);
      }
      log?.call('pulse', extra: {
        'muted': muted,
        'index': i,
        'ok': result.ok,
        'attempts': attempts,
        'reason': result.reason,
        'retryable': result.retryable,
        'ackMs': result.ackMs,
      });
      if (!result.ok || gen != _generation) {
        if (!result.ok) {
          log?.call('stop-failed', extra: {
            'muted': muted,
            'index': i,
            'played': played,
            'reason': result.reason,
          });
        }
        return;
      }
      played++;
      if (i < count - 1) {
        await Future<void>.delayed(kCaptureMuteHapticInterval);
      }
    }
    log?.call('done', extra: {'muted': muted, 'played': played});
  }
}
