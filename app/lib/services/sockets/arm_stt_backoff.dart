import 'dart:math';

/// Exponential backoff for ARM realtime polling uploads.
/// Starts at [initial], doubles each failure, caps at [max], with ±25% jitter.
class ArmSttBackoff {
  ArmSttBackoff({this.initial = const Duration(seconds: 2), this.max = const Duration(seconds: 60), Random? random})
    : _random = random ?? Random();

  final Duration initial;
  final Duration max;
  final Random _random;

  Duration _current = Duration.zero;
  int _failures = 0;

  int get failures => _failures;
  Duration get current => _current;

  void reset() {
    _failures = 0;
    _current = Duration.zero;
  }

  /// Advances the failure counter and returns the delay before the next attempt.
  Duration nextDelay() {
    _failures++;
    final baseMs = initial.inMilliseconds * (1 << (_failures - 1).clamp(0, 16));
    final capped = baseMs > max.inMilliseconds ? max.inMilliseconds : baseMs;
    // ±25% jitter so concurrent clients do not retry in lockstep.
    final jitter = 0.75 + _random.nextDouble() * 0.5;
    _current = Duration(milliseconds: (capped * jitter).round());
    return _current;
  }
}
