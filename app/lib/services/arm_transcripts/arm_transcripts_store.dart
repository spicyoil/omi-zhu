import 'dart:async';

import 'package:flutter/foundation.dart';

import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';
import 'package:omi/utils/logger.dart';

/// Omi Zhu: the ARM conversations Home has read so far. The day list is read on load and refresh;
/// a day's conversation cards are read only once Home reaches that day (see [ensureDaysFrom]), so
/// opening Home does not pull every day. Full text is read by the detail page ([client]).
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

  /// For the detail and search pages (same read-only bearer GETs).
  ArmTranscriptsClient get client => _client;

  /// Days with at least one conversation, newest first.
  List<ArmConversationDay> _days = const [];
  final Map<String, List<ArmConversation>> _byDay = {};
  final Set<String> _inFlight = {};
  final Set<String> _failed = {};
  Future<void>? _daysLoad;
  int _generation = 0;
  bool _disposed = false;

  /// Newest days always read, whatever the official list has reached.
  static const int minDays = 3;

  List<ArmConversationDay> get days => _days;

  /// Every conversation card read so far.
  List<ArmConversation> get conversations => [for (final c in _byDay.values) ...c];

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
      final days = await _client.conversationDays();
      if (_disposed || generation != _generation) return;
      _days = days.where((d) => d.conversations > 0).toList();
      _notify();
    } catch (e) {
      Logger.debug('ARM conversations: day list failed (${e is ArmTranscriptsException ? e.message : e.runtimeType})');
    }
  }

  /// Reads every listed day on or after [oldest] (JST `YYYY-MM-DD`; null reads all), plus the
  /// newest [minDays], that is not already read, being read, or failed.
  void ensureDaysFrom(String? oldest) {
    final want = armDaysToFetch([for (final d in _days) d.day], oldest: oldest, minDays: minDays);
    for (final day in want) {
      if (_byDay.containsKey(day) || _inFlight.contains(day) || _failed.contains(day)) continue;
      _inFlight.add(day);
      unawaited(_loadDay(day, _generation));
    }
  }

  Future<void> _loadDay(String day, int generation) async {
    try {
      final convs = await _client.conversationsForDay(day);
      if (_disposed || generation != _generation) return;
      _byDay[day] = convs;
      _notify();
    } catch (e) {
      if (_disposed || generation != _generation) return;
      _failed.add(day);
      Logger.debug('ARM conversations: $day failed (${e is ArmTranscriptsException ? e.message : e.runtimeType})');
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
/// [oldest] is null). [days] (`YYYY-MM-DD`) is newest first.
List<String> armDaysToFetch(List<String> days, {String? oldest, int minDays = 3}) => [
      for (final (i, d) in days.indexed)
        if (i < minDays || oldest == null || d.compareTo(oldest) >= 0) d,
    ];
