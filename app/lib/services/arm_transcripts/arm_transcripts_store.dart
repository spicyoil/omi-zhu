import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';
import 'package:omi/utils/logger.dart';

/// Omi Zhu: the ARM transcripts Home has read so far. The day list is read on load and refresh;
/// a day's segments are read only once Home reaches that day (see [ensureDaysFrom]), so opening
/// Home does not pull every day's full text.
///
/// Failures are kept here and never reach the official list: a day that failed is retried on the
/// next [refresh].
class ArmTranscriptsStore extends ChangeNotifier {
  ArmTranscriptsStore(this._client);

  /// The build's store, or null when the ARM defines are missing (Home then shows no ARM rows).
  static ArmTranscriptsStore? fromEnvironment() {
    final config = ArmTranscriptsConfig.fromEnvironment();
    return config == null ? null : ArmTranscriptsStore(ArmTranscriptsClient(config));
  }

  final ArmTranscriptsClient _client;

  /// Days with at least one useful or review segment, newest first.
  List<ArmTranscriptDay> _days = const [];
  final Map<String, List<ArmTranscriptGroup>> _byDay = {};
  final Set<String> _inFlight = {};
  final Set<String> _failed = {};
  Future<void>? _daysLoad;
  int _generation = 0;
  bool _disposed = false;

  /// Newest days always read, whatever the official list has reached.
  static const int minDays = 3;

  List<ArmTranscriptDay> get days => _days;

  /// Every group read so far.
  List<ArmTranscriptGroup> get groups => [for (final g in _byDay.values) ...g];

  /// Re-reads the day list and drops what was read, so the next build reads days again.
  Future<void> refresh() {
    _generation++;
    _byDay.clear();
    _failed.clear();
    _inFlight.clear();
    return _daysLoad = _loadDays(_generation);
  }

  /// Reads the day list once.
  Future<void> load() => _daysLoad ??= _loadDays(_generation);

  Future<void> _loadDays(int generation) async {
    try {
      final days = await _client.days();
      if (_disposed || generation != _generation) return;
      _days = days.where((d) => d.shown > 0).toList();
      _notify();
    } catch (e) {
      Logger.debug('ARM transcripts: day list failed (${e is ArmTranscriptsException ? e.message : e.runtimeType})');
    }
  }

  /// Reads every listed day on or after [oldest] (JST `YYYY-MM-DD`; null reads all), plus the
  /// newest [minDays], that is not already read, being read, or failed.
  void ensureDaysFrom(String? oldest) {
    final want = armDaysToFetch(_days, oldest: oldest, minDays: minDays);
    for (final day in want) {
      if (_byDay.containsKey(day) || _inFlight.contains(day) || _failed.contains(day)) continue;
      _inFlight.add(day);
      unawaited(_loadDay(day, _generation));
    }
  }

  Future<void> _loadDay(String day, int generation) async {
    try {
      final groups = await _client.day(day);
      if (_disposed || generation != _generation) return;
      _byDay[day] = groups;
      _notify();
    } catch (e) {
      if (_disposed || generation != _generation) return;
      _failed.add(day);
      Logger.debug('ARM transcripts: $day failed (${e is ArmTranscriptsException ? e.message : e.runtimeType})');
    } finally {
      if (generation == _generation) _inFlight.remove(day);
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The days Home should read: the newest [minDays], and every day on or after [oldest] (all when
/// [oldest] is null). [days] is newest first.
List<String> armDaysToFetch(List<ArmTranscriptDay> days, {String? oldest, int minDays = 3}) => [
      for (final (i, d) in days.indexed)
        if (i < minDays || oldest == null || d.day.compareTo(oldest) >= 0) d.day,
    ];
