import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// Omi Zhu: reads the owner's own conversations back from the ARM server for Home
/// (`GET /omi-conversations/days`, `/omi-conversations?day=…`, `/omi-conversations/{id}`,
/// `/omi-conversations/search?q=…`). The server groups its useful/review transcript segments into
/// conversations with a locally generated title, emoji, summary and todos.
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

  Uri conversationDaysUri() => origin.replace(path: '/omi-conversations/days');

  Uri conversationsDayUri(String day) => origin.replace(path: '/omi-conversations', queryParameters: {'day': day});

  /// `/omi-conversations/{id}`; the id (`2026-12-03:45-56`) is one percent-encoded path segment.
  Uri conversationUri(String id) => origin.replace(pathSegments: ['omi-conversations', id]);

  Uri conversationSearchUri(String query, {int limit = 30}) => origin.replace(
        path: '/omi-conversations/search',
        queryParameters: {'q': query.trim(), 'limit': '$limit'},
      );
}

/// Strips the path (`/omi-offline`), query and fragment from [uploadUrl].
Uri? armTranscriptsOrigin(String uploadUrl) {
  final u = Uri.tryParse(uploadUrl.trim());
  if (u == null || u.host.isEmpty || (u.scheme != 'https' && u.scheme != 'http')) return null;
  return Uri(scheme: u.scheme, host: u.host, port: u.hasPort ? u.port : null);
}

/// One day on the server that has generated conversations.
@immutable
class ArmConversationDay {
  const ArmConversationDay({required this.day, required this.conversations});

  /// `YYYY-MM-DD` (JST).
  final String day;
  final int conversations;

  static List<ArmConversationDay> parseList(Object? json) {
    final days = json is Map ? json['days'] : null;
    if (days is! List) throw const FormatException('days: expected a list');
    final out = <ArmConversationDay>[];
    for (final d in days) {
      if (d is! Map) continue;
      final day = d['day'];
      if (day is! String || !_dayPattern.hasMatch(day)) continue;
      out.add(ArmConversationDay(day: day, conversations: _int(d['conversations'])));
    }
    out.sort((a, b) => b.day.compareTo(a.day));
    return out;
  }
}

/// One transcript segment inside an ARM conversation (useful or review; skip is never parsed).
@immutable
class ArmConversationSegment {
  const ArmConversationSegment({
    required this.index,
    required this.dedupKey,
    required this.start,
    this.end,
    this.duration,
    required this.label,
    this.reason,
    required this.text,
    this.lang,
  });

  final int index;

  /// The Notion import's Dedup Key (`start_jst|file|file…`).
  final String dedupKey;
  final DateTime start;
  final DateTime? end;

  /// Seconds.
  final double? duration;
  final String label;
  final String? reason;
  final String text;
  final String? lang;

  bool get isReview => label == 'review';

  static ArmConversationSegment? fromJson(Object? j) {
    if (j is! Map) return null;
    final label = j['label'];
    if (label != 'useful' && label != 'review') return null;
    final start = j['start_jst'] is String ? DateTime.tryParse(j['start_jst'] as String) : null;
    if (start == null) return null;
    return ArmConversationSegment(
      index: _int(j['index']),
      dedupKey: _str(j['dedup_key']) ?? '',
      start: start,
      end: j['end_jst'] is String ? DateTime.tryParse(j['end_jst'] as String) : null,
      duration: _double(j['duration']),
      label: label as String,
      reason: _str(j['reason']),
      text: _str(j['text']) ?? '',
      lang: _str(j['lang']),
    );
  }
}

/// One conversation the ARM server grouped from useful/review segments: a Home card, and (when read
/// with [ArmTranscriptsClient.conversation]) its full text.
@immutable
class ArmConversation {
  const ArmConversation({
    required this.id,
    required this.startJst,
    required this.start,
    this.end,
    this.durationSec,
    required this.emoji,
    required this.title,
    this.summary = '',
    this.actionItems = const [],
    this.keywords = const [],
    required this.labels,
    this.segmentCount = 0,
    this.segments,
  });

  /// `{day}:{first_index}-{last_index}`, stable while the members are unchanged.
  final String id;

  /// The server's `start_jst` string; its date part is the day the card is listed under.
  final String startJst;
  final DateTime start;
  final DateTime? end;

  /// Wall-clock span in seconds (first start to last end).
  final double? durationSec;
  final String emoji;
  final String title;
  final String summary;
  final List<String> actionItems;
  final List<String> keywords;

  /// The member labels present: `useful` and/or `review`.
  final List<String> labels;
  final int segmentCount;

  /// Null in day lists; the full text once the conversation itself was read.
  final List<ArmConversationSegment>? segments;

  /// Some member segment is `review` (the labeler was unsure).
  bool get hasReview => labels.contains('review');

  /// The JST calendar day of [startJst], as a local date (same shape as Home's day keys).
  DateTime get jstDay {
    final m = _dayPrefix.firstMatch(startJst)!;
    return DateTime(int.parse(m[1]!), int.parse(m[2]!), int.parse(m[3]!));
  }

  /// Null for anything Home must not show: no useful/review member, or no parsable start or id.
  static ArmConversation? fromJson(Object? j) {
    if (j is! Map) return null;
    final id = _str(j['id']);
    final startJst = _str(j['start_jst']);
    if (id == null || id.isEmpty || startJst == null || !_dayPrefix.hasMatch(startJst)) return null;
    final start = DateTime.tryParse(startJst);
    if (start == null) return null;
    final labels = _strings(j['labels']).where((l) => l == 'useful' || l == 'review').toList();
    final segs = j['segments'] is List
        ? [for (final s in j['segments'] as List) ArmConversationSegment.fromJson(s)]
            .whereType<ArmConversationSegment>()
            .toList()
        : null;
    if (segs != null) {
      for (final s in segs) {
        if (!labels.contains(s.label)) labels.add(s.label);
      }
    }
    if (labels.isEmpty) return null;
    final title = (_str(j['title']) ?? '').trim();
    final emoji = (_str(j['emoji']) ?? '').trim();
    return ArmConversation(
      id: id,
      startJst: startJst,
      start: start,
      end: j['end_jst'] is String ? DateTime.tryParse(j['end_jst'] as String) : null,
      durationSec: _double(j['duration_sec']),
      emoji: emoji.isEmpty ? '💬' : emoji,
      title: title.isNotEmpty ? title : armTranscriptTitle(segs?.map((s) => s.text).join(' ') ?? ''),
      summary: (_str(j['summary']) ?? '').trim(),
      actionItems: _strings(j['action_items']),
      keywords: _strings(j['keywords']),
      labels: labels,
      segmentCount: j['segment_count'] is num ? _int(j['segment_count']) : (segs?.length ?? 0),
      segments: segs,
    );
  }

  static List<ArmConversation> parseDay(Object? json) {
    final list = json is Map ? json['conversations'] : null;
    if (list is! List) throw const FormatException('conversations: expected a list');
    final out = [for (final c in list) ArmConversation.fromJson(c)].whereType<ArmConversation>().toList();
    out.sort((a, b) => a.start.compareTo(b.start));
    return out;
  }
}

/// One search hit: enough for a result row; the detail page reads the conversation by [id].
@immutable
class ArmConversationSearchHit {
  const ArmConversationSearchHit({
    required this.id,
    required this.start,
    required this.startJst,
    this.durationSec,
    required this.emoji,
    required this.title,
    required this.snippet,
  });

  final String id;
  final String startJst;
  final DateTime start;
  final double? durationSec;
  final String emoji;
  final String title;
  final String snippet;

  static List<ArmConversationSearchHit> parseList(Object? json) {
    final list = json is Map ? json['results'] : null;
    if (list is! List) throw const FormatException('results: expected a list');
    final out = <ArmConversationSearchHit>[];
    for (final r in list) {
      if (r is! Map) continue;
      final id = _str(r['id']);
      final startJst = _str(r['start_jst']);
      final start = startJst == null ? null : DateTime.tryParse(startJst);
      if (id == null || start == null) continue;
      final emoji = (_str(r['emoji']) ?? '').trim();
      out.add(ArmConversationSearchHit(
        id: id,
        startJst: startJst!,
        start: start,
        durationSec: _double(r['duration_sec']),
        emoji: emoji.isEmpty ? '💬' : emoji,
        title: (_str(r['title']) ?? '').trim(),
        snippet: (_str(r['snippet']) ?? '').trim(),
      ));
    }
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

double? _double(Object? v) => v is num ? v.toDouble() : null;

String? _str(Object? v) => v is String ? v : null;

List<String> _strings(Object? v) => [
      if (v is List)
        for (final x in v)
          if (x is String && x.trim().isNotEmpty) x.trim(),
    ];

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

  Future<List<ArmConversationDay>> conversationDays() async =>
      ArmConversationDay.parseList(await _get(config.conversationDaysUri()));

  Future<List<ArmConversation>> conversationsForDay(String day) async =>
      ArmConversation.parseDay(await _get(config.conversationsDayUri(day)));

  /// One conversation with its segments.
  Future<ArmConversation> conversation(String id) async {
    final c = ArmConversation.fromJson(await _get(config.conversationUri(id)));
    if (c == null) throw const ArmTranscriptsException('bad conversation');
    return c;
  }

  Future<List<ArmConversationSearchHit>> searchConversations(String query, {int limit = 30}) async {
    if (query.trim().isEmpty) return const [];
    return ArmConversationSearchHit.parseList(await _get(config.conversationSearchUri(query, limit: limit)));
  }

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
