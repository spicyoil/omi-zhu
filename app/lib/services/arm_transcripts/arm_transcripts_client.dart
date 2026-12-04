import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Omi Zhu: reads the owner's own transcripts back from the ARM server
/// (`GET /omi-transcripts/days`, `GET /omi-transcripts?day=…`) for Home.
///
/// Privacy contract:
/// - Read-only GETs to the origin of the `ARM_UPLOAD_URL` dart-define, with
///   only the `ARM_UPLOAD_TOKEN` bearer. No Omi/Firebase auth header, nothing
///   is sent to Omi's API.
/// - When either define is empty the client is unconfigured and Home shows no
///   ARM rows.
/// - The token is never logged or put in exception messages.
class ArmTranscriptsConfig {
  const ArmTranscriptsConfig({required this.origin, required this.token});

  /// `scheme://host[:port]` of the ARM server, without a trailing slash.
  final Uri origin;
  final String token;

  static const String _uploadUrl = String.fromEnvironment('ARM_UPLOAD_URL');
  static const String _token = String.fromEnvironment('ARM_UPLOAD_TOKEN');

  /// The build's config, or null when a define is missing.
  static ArmTranscriptsConfig? fromEnvironment() => fromValues(uploadUrl: _uploadUrl, token: _token);

  /// The API origin from the upload URL (`https://host/omi-offline` → `https://host`), or null
  /// when the URL or token is empty or the URL has no http(s) host.
  @visibleForTesting
  static ArmTranscriptsConfig? fromValues({required String uploadUrl, required String token}) {
    final origin = armTranscriptsOrigin(uploadUrl);
    final t = token.trim();
    if (origin == null || t.isEmpty) return null;
    return ArmTranscriptsConfig(origin: origin, token: t);
  }

  Uri daysUri() => origin.replace(path: '/omi-transcripts/days');

  Uri dayUri(String day, {String labels = 'useful,review'}) =>
      origin.replace(path: '/omi-transcripts', queryParameters: {'day': day, 'labels': labels});
}

/// Strips the path (`/omi-offline`), query and fragment from [uploadUrl].
Uri? armTranscriptsOrigin(String uploadUrl) {
  final u = Uri.tryParse(uploadUrl.trim());
  if (u == null || u.host.isEmpty || (u.scheme != 'https' && u.scheme != 'http')) return null;
  return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null);
}

/// One labeled day on the server: how many useful and review segments it holds.
@immutable
class ArmTranscriptDay {
  const ArmTranscriptDay({required this.day, required this.useful, required this.review});

  /// `YYYY-MM-DD` (JST).
  final String day;
  final int useful;
  final int review;

  int get shown => useful + review;

  static List<ArmTranscriptDay> parseList(Object? json) {
    final days = json is Map ? json['days'] : null;
    if (days is! List) throw const FormatException('days: expected a list');
    final out = <ArmTranscriptDay>[];
    for (final d in days) {
      if (d is! Map) continue;
      final day = d['day'];
      if (day is! String || !_dayPattern.hasMatch(day)) continue;
      out.add(ArmTranscriptDay(day: day, useful: _int(d['useful']), review: _int(d['review'])));
    }
    out.sort((a, b) => b.day.compareTo(a.day));
    return out;
  }
}

/// One transcript segment the server labeled `useful` or `review`.
@immutable
class ArmTranscriptGroup {
  const ArmTranscriptGroup({
    required this.id,
    required this.index,
    required this.startJst,
    required this.start,
    this.end,
    this.duration,
    required this.label,
    this.reason,
    required this.title,
    required this.text,
    this.lang,
  });

  /// `{day}:{index}`, stable across reads.
  final String id;
  final int index;

  /// The server's `start_jst` string; its date part is the day the row is listed under.
  final String startJst;
  final DateTime start;
  final DateTime? end;

  /// Seconds.
  final double? duration;

  /// `useful` or `review` (skip is never parsed).
  final String label;
  final String? reason;
  final String title;
  final String text;
  final String? lang;

  bool get isReview => label == 'review';

  /// The JST calendar day of [startJst], as a local date (same shape as Home's day keys).
  DateTime get jstDay {
    final m = _dayPrefix.firstMatch(startJst)!;
    return DateTime(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  }

  /// Null for anything Home must not show: a skip (or unknown) label, or no parsable start.
  static ArmTranscriptGroup? fromJson(Object? j) {
    if (j is! Map) return null;
    final label = j['label'];
    if (label != 'useful' && label != 'review') return null;
    final startJst = j['start_jst'];
    if (startJst is! String || !_dayPrefix.hasMatch(startJst)) return null;
    final start = DateTime.tryParse(startJst);
    if (start == null) return null;
    final index = _int(j['index']);
    final text = j['text'] is String ? j['text'] as String : '';
    final serverTitle = j['title'] is String ? (j['title'] as String).trim() : '';
    final id = j['id'] is String ? j['id'] as String : '${startJst.substring(0, 10)}:$index';
    return ArmTranscriptGroup(
      id: id,
      index: index,
      startJst: startJst,
      start: start,
      end: j['end_jst'] is String ? DateTime.tryParse(j['end_jst'] as String) : null,
      duration: j['duration'] is num ? (j['duration'] as num).toDouble() : null,
      label: label as String,
      reason: j['reason'] is String ? j['reason'] as String : null,
      title: serverTitle.isNotEmpty ? serverTitle : armTranscriptTitle(text),
      text: text,
      lang: j['lang'] is String ? j['lang'] as String : null,
    );
  }

  static List<ArmTranscriptGroup> parseDay(Object? json) {
    final groups = json is Map ? json['groups'] : null;
    if (groups is! List) throw const FormatException('groups: expected a list');
    final out = [for (final g in groups) ArmTranscriptGroup.fromJson(g)].whereType<ArmTranscriptGroup>().toList();
    out.sort((a, b) => a.start.compareTo(b.start));
    return out;
  }
}

final _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
final _dayPrefix = RegExp(r'^(\d{4})-(\d{2})-(\d{2})');
final _sentenceEnd = RegExp(r'[。！？!?…]|\.(?=\s|$)');

/// `YYYY-MM-DD` of a calendar date, the server's day key.
String armDayKey(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

int _int(Object? v) => v is int ? v : (v is num ? v.toInt() : 0);

/// The first sentence of [text], or its first [limit] characters with an ellipsis.
String armTranscriptTitle(String text, {int limit = 40}) {
  final t = text.trim().split(RegExp(r'\s+')).where((s) => s.isNotEmpty).join(' ');
  final m = _sentenceEnd.firstMatch(t);
  var s = m == null ? t : t.substring(0, m.end).trim();
  if (s.runes.length > limit) s = '${String.fromCharCodes(s.runes.take(limit)).trimRight()}…';
  return s;
}

class ArmTranscriptsException implements Exception {
  const ArmTranscriptsException(this.message);
  final String message;
  @override
  String toString() => 'ArmTranscriptsException: $message';
}

/// Bearer GETs against [ArmTranscriptsConfig]. Never writes.
class ArmTranscriptsClient {
  ArmTranscriptsClient(this.config, {http.Client? httpClient, this.timeout = const Duration(seconds: 20)})
      : _http = httpClient;

  final ArmTranscriptsConfig config;
  final http.Client? _http;
  final Duration timeout;

  Future<List<ArmTranscriptDay>> days() async => ArmTranscriptDay.parseList(await _get(config.daysUri()));

  Future<List<ArmTranscriptGroup>> day(String day) async => ArmTranscriptGroup.parseDay(await _get(config.dayUri(day)));

  Future<Object?> _get(Uri uri) async {
    final client = _http ?? http.Client();
    http.Response r;
    try {
      r = await client.get(uri, headers: {
        'Authorization': 'Bearer ${config.token}',
        'Accept': 'application/json',
      }).timeout(timeout);
    } on TimeoutException {
      throw const ArmTranscriptsException('timed out');
    } catch (e) {
      throw ArmTranscriptsException('network error: ${e.runtimeType}');
    } finally {
      if (_http == null) client.close();
    }
    if (r.statusCode != 200) throw ArmTranscriptsException('HTTP ${r.statusCode}');
    try {
      return jsonDecode(utf8.decode(r.bodyBytes));
    } on FormatException {
      throw const ArmTranscriptsException('bad JSON');
    }
  }
}
