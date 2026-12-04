// Omi Zhu: the ARM conversations client (URL, parsing, titles, search) and its place on Home (JST
// days, review annotation, skip never shown). Fixtures only; no live server or token.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:omi/backend/schema/conversation.dart';
import 'package:omi/backend/schema/structured.dart';
import 'package:omi/pages/conversations/home/home_model.dart';
import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';
import 'package:omi/services/arm_transcripts/arm_transcripts_store.dart';

const _fakeToken = 'test-token-not-a-secret';

Map<String, Object?> _seg(int index, String startJst, {String label = 'useful', String? text}) => {
      'index': index,
      'dedup_key': '$startJst|20261203T0${index}0000_000000Z.opus',
      'start_jst': startJst,
      'end_jst': startJst,
      'duration': 12.5,
      'label': label,
      'reason': label == 'review' ? '不确定' : null,
      'text': text ?? '第$index段。后面还有。',
      'lang': 'Chinese',
      'files': ['20261203T0${index}0000_000000Z.opus'],
    };

Map<String, Object?> _conv(int first, int last, String startJst,
        {List<String> labels = const ['useful'], String? title = '超市购物清单', String emoji = '🛒', bool full = false}) =>
    {
      'id': '${startJst.substring(0, 10)}:$first-$last',
      'day': startJst.substring(0, 10),
      'start_jst': startJst,
      'end_jst': startJst,
      'start_utc': DateTime.parse(startJst).toUtc().toIso8601String(),
      'duration_sec': 754.0,
      'emoji': emoji,
      if (title != null) 'title': title,
      'summary': '讨论了要买的东西。',
      'action_items': ['买牛奶', ' ', 3],
      'keywords': ['超市', '牛奶'],
      'labels': labels,
      'segment_count': last - first + 1,
      if (full)
        'segments': [
          _seg(first, startJst),
          _seg(last, startJst, label: labels.contains('review') ? 'review' : 'useful'),
          _seg(99, startJst, label: 'skip'),
        ],
    };

ArmConversation _c(int first, String startJst, {List<String> labels = const ['useful']}) =>
    ArmConversation.fromJson(_conv(first, first + 1, startJst, labels: labels))!;

void main() {
  group('URL derivation', () {
    test('strips /omi-offline to the origin', () {
      final c = ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      expect(c.origin.toString(), 'https://arm.example.test');
      expect(c.conversationDaysUri().toString(), 'https://arm.example.test/omi-conversations/days');
      expect(
          c.conversationsDayUri('2026-12-03').toString(), 'https://arm.example.test/omi-conversations?day=2026-12-03');
      expect(c.conversationUri('2026-12-03:45-56').toString(),
          'https://arm.example.test/omi-conversations/2026-12-03:45-56');
    });

    test('keeps a port and drops query and fragment', () {
      expect(armTranscriptsOrigin(' http://10.0.0.2:8443/omi-offline?x=1#f ').toString(), 'http://10.0.0.2:8443');
    });

    test('empty URL or token is unconfigured', () {
      expect(ArmTranscriptsConfig.fromValues(uploadUrl: '', token: _fakeToken), isNull);
      expect(ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: '  '), isNull);
      expect(ArmTranscriptsConfig.fromValues(uploadUrl: 'not a url', token: _fakeToken), isNull);
      expect(ArmTranscriptsConfig.fromValues(uploadUrl: 'ftp://h/omi-offline', token: _fakeToken), isNull);
    });

    test('this test build has no ARM defines', () {
      expect(ArmTranscriptsConfig.fromEnvironment(), isNull);
      expect(ArmTranscriptsStore.fromEnvironment(), isNull);
    });
  });

  group('titles', () {
    test('first sentence', () {
      expect(armTranscriptTitle('今天去超市。买了牛奶。'), '今天去超市。');
      expect(armTranscriptTitle('Hello there. How are you?'), 'Hello there.');
      expect(armTranscriptTitle('本当？そうだね'), '本当？');
      expect(armTranscriptTitle('version 1.5 is out! yes'), 'version 1.5 is out!');
    });

    test('short truncation without punctuation', () {
      final long = 'あ' * 60;
      final t = armTranscriptTitle(long);
      expect(t, '${'あ' * 40}…');
      expect(armTranscriptTitle('  no   punctuation  here '), 'no punctuation here');
      expect(armTranscriptTitle(''), '');
    });

    test('server title wins; empty server title falls back to the first segment', () {
      expect(_c(0, '2026-12-03T10:00:00+09:00').title, '超市购物清单');
      final c = ArmConversation.fromJson(_conv(1, 2, '2026-12-03T10:00:00+09:00', title: '  ', full: true))!;
      expect(c.title, '第1段。');
    });
  });

  group('parsing', () {
    test('days: newest first, malformed rows dropped', () {
      final days = ArmConversationDay.parseList({
        'days': [
          {'day': '2026-12-01', 'conversations': 2},
          {'day': '2026-12-03', 'conversations': 10, 'with_review': 4},
          {'day': 'bad', 'conversations': 1},
          'junk',
        ],
      });
      expect(days.map((d) => d.day), ['2026-12-03', '2026-12-01']);
      expect(days.first.conversations, 10);
      expect(() => ArmConversationDay.parseList({'nope': 1}), throwsFormatException);
    });

    test('day list: card fields, time order, malformed and skip-only dropped', () {
      final list = ArmConversation.parseDay({
        'day': '2026-12-03',
        'conversations': [
          _conv(5, 9, '2026-12-03T12:00:00+09:00', labels: ['useful', 'review']),
          _conv(1, 2, '2026-12-03T10:00:00+09:00'),
          _conv(3, 3, '2026-12-03T11:00:00+09:00', labels: ['skip']),
          {
            'id': 'x',
            'labels': ['useful']
          },
          'junk',
        ],
      });
      expect(list.map((c) => c.id), ['2026-12-03:1-2', '2026-12-03:5-9']);
      final r = list.last;
      expect(r.emoji, '🛒');
      expect(r.summary, '讨论了要买的东西。');
      expect(r.actionItems, ['买牛奶']);
      expect(r.keywords, ['超市', '牛奶']);
      expect(r.labels, ['useful', 'review']);
      expect(r.hasReview, isTrue);
      expect(list.first.hasReview, isFalse);
      expect(r.segmentCount, 5);
      expect(r.durationSec, 754.0);
      expect(r.segments, isNull);
      expect(r.start, DateTime.utc(2026, 12, 3, 3));
      expect(() => ArmConversation.parseDay({'day': 'x'}), throwsFormatException);
    });

    test('detail: segments in order with dedup keys; skip segments dropped; review annotated', () {
      final c = ArmConversation.fromJson(
          _conv(4, 7, '2026-12-03T10:00:00+09:00', labels: ['useful', 'review'], emoji: '', full: true))!;
      expect(c.emoji, '💬');
      expect(c.segments!.map((s) => s.index), [4, 7]);
      expect(c.segments!.first.dedupKey, '2026-12-03T10:00:00+09:00|20261203T040000_000000Z.opus');
      expect(c.segments!.last.isReview, isTrue);
      expect(c.segments!.last.reason, '不确定');
      // A review segment marks the card even when the server's labels list omits it.
      final c2 = ArmConversation.fromJson({
        ..._conv(4, 7, '2026-12-03T10:00:00+09:00', full: true),
        'labels': ['useful']
      }..['segments'] = [_seg(4, '2026-12-03T10:00:00+09:00', label: 'review')])!;
      expect(c2.hasReview, isTrue);
    });

    test('search hits', () {
      final hits = ArmConversationSearchHit.parseList({
        'q': '牛奶',
        'results': [
          {
            'id': '2026-12-03:1-2',
            'day': '2026-12-03',
            'title': '超市购物清单',
            'emoji': '🛒',
            'start_jst': '2026-12-03T10:00:00+09:00',
            'duration_sec': 60,
            'snippet': '…买牛奶…',
          },
          {'id': 'no-start'},
        ],
      });
      expect(hits.single.title, '超市购物清单');
      expect(hits.single.durationSec, 60.0);
      expect(hits.single.snippet, '…买牛奶…');
      expect(() => ArmConversationSearchHit.parseList({}), throwsFormatException);
    });

    test('JST day comes from start_jst, not the phone zone', () {
      // 00:30 JST on Dec 4 is still Dec 3 in UTC.
      expect(_c(0, '2026-12-04T00:30:00+09:00').jstDay, DateTime(2026, 12, 4));
    });
  });

  group('search query', () {
    final config =
        ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
    test('query is trimmed and percent-encoded', () {
      final u = config.conversationSearchUri('  牛奶 & 面接?#  ', limit: 5);
      expect(u.path, '/omi-conversations/search');
      expect(u.queryParameters, {'q': '牛奶 & 面接?#', 'limit': '5'});
      expect(u.toString(), startsWith('https://arm.example.test/omi-conversations/search?q=%E7%89%9B%E5%A5%B6+%26+'));
      expect(u.toString(), isNot(contains('#')));
    });
    test('empty query sends nothing', () async {
      var calls = 0;
      final client = ArmTranscriptsClient(config, httpClient: MockClient((_) async {
        calls++;
        return http.Response('{}', 200);
      }));
      expect(await client.searchConversations('   '), isEmpty);
      expect(calls, 0);
    });
  });

  group('client', () {
    test('GETs with only the bearer, parses every endpoint', () async {
      final seen = <http.Request>[];
      final mock = MockClient((req) async {
        seen.add(req);
        final Object body = switch (req.url.path) {
          '/omi-conversations/days' => {
              'days': [
                {'day': '2026-12-03', 'conversations': 1}
              ]
            },
          '/omi-conversations' => {
              'day': '2026-12-03',
              'conversations': [_conv(0, 1, '2026-12-03T10:00:00+09:00')]
            },
          '/omi-conversations/search' => {
              'q': req.url.queryParameters['q'],
              'results': [
                {
                  'id': '2026-12-03:0-1',
                  'title': 't',
                  'emoji': '🛒',
                  'start_jst': '2026-12-03T10:00:00+09:00',
                  'snippet': 's'
                }
              ]
            },
          _ => _conv(0, 1, '2026-12-03T10:00:00+09:00', full: true),
        };
        return http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      });
      final config =
          ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      final client = ArmTranscriptsClient(config, httpClient: mock);
      expect((await client.conversationDays()).single.day, '2026-12-03');
      expect((await client.conversationsForDay('2026-12-03')).single.title, '超市购物清单');
      expect((await client.conversation('2026-12-03:0-1')).segments!.length, 2);
      expect((await client.searchConversations('牛奶')).single.id, '2026-12-03:0-1');
      expect(seen.map((r) => r.url.path), [
        '/omi-conversations/days',
        '/omi-conversations',
        '/omi-conversations/2026-12-03:0-1',
        '/omi-conversations/search'
      ]);
      expect(seen.every((r) => r.method == 'GET'), isTrue);
      expect(seen.every((r) => r.url.host == 'arm.example.test'), isTrue);
      expect(seen.every((r) => r.headers['Authorization'] == 'Bearer $_fakeToken'), isTrue);
    });

    test('a non-200 throws without the token in the message', () async {
      final config =
          ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      final client = ArmTranscriptsClient(config, httpClient: MockClient((_) async => http.Response('{}', 401)));
      await expectLater(
        client.conversationDays(),
        throwsA(isA<ArmTranscriptsException>().having((e) => e.toString(), 'message', isNot(contains(_fakeToken)))),
      );
      await expectLater(client.conversation('2026-12-03:0-1'), throwsA(isA<ArmTranscriptsException>()));
    });
  });

  group('which days to read', () {
    final days = ['2026-12-03', '2026-12-01', '2026-11-30', '2026-11-20', '2026-11-10'];
    test('newest few plus everything the official list reached', () {
      expect(armDaysToFetch(days, oldest: '2026-12-02'), ['2026-12-03', '2026-12-01', '2026-11-30']);
      expect(armDaysToFetch(days, oldest: '2026-11-15'), ['2026-12-03', '2026-12-01', '2026-11-30', '2026-11-20']);
      expect(armDaysToFetch(days, oldest: null).length, 5);
    });
    test('day key', () => expect(armDayKey(DateTime(2026, 1, 5)), '2026-01-05'));
  });

  group('Home', () {
    final now = DateTime(2026, 12, 4, 14);
    ServerConversation convo(String id, DateTime at) => ServerConversation(
          id: id,
          createdAt: at,
          startedAt: at,
          finishedAt: at.add(const Duration(minutes: 5)),
          structured: Structured('Title $id', ''),
        );

    test('ARM cards join the official day sections, newest first, official rows unchanged', () {
      final official = convo('a', DateTime.parse('2026-12-03T11:00:00+09:00').toLocal());
      final model = buildHome(HomeInputs(
        now: now,
        listed: [official],
        armConversations: [
          _c(1, '2026-12-03T10:00:00+09:00'),
          _c(3, '2026-12-03T12:00:00+09:00', labels: ['useful', 'review']),
          _c(5, '2026-12-01T09:00:00+09:00'),
        ],
      ));
      final dec3 = model.days.firstWhere((d) => d.date == homeDay(official.startedAt!));
      expect(dec3.rows.map((r) => r.key), ['arm_2026-12-03:3-4', 'a', 'arm_2026-12-03:1-2']);
      expect(dec3.rows[1], isA<HomeConversationRow>());
      expect((dec3.rows.first as HomeArmConversationRow).conversation.hasReview, isTrue);
      expect((dec3.rows.last as HomeArmConversationRow).conversation.hasReview, isFalse);
      expect(model.days.any((d) => d.date == DateTime(2026, 12, 1)), isTrue);
    },
        skip: homeDay(DateTime.parse('2026-12-03T11:00:00+09:00')) != DateTime(2026, 12, 3)
            ? 'official day keys follow the phone zone'
            : null);

    test('ARM cards are grouped by their JST day', () {
      final model = buildHome(HomeInputs(
        now: now,
        listed: const [],
        armConversations: [_c(1, '2026-12-03T23:50:00+09:00'), _c(3, '2026-12-04T00:10:00+09:00')],
      ));
      expect(model.days.map((d) => d.date), [DateTime(2026, 12, 4), DateTime(2026, 12, 3)]);
      expect(model.rows.every((r) => r is HomeArmConversationRow), isTrue);
    });

    test('skip-only is never shown, duplicates once, and a filtered view shows no ARM cards', () {
      final skipOnly = ArmConversation(
        id: '2026-12-03:9-9',
        startJst: '2026-12-03T10:00:00+09:00',
        start: DateTime.parse('2026-12-03T10:00:00+09:00'),
        emoji: '💬',
        title: 's',
        labels: const ['skip'],
      );
      expect(ArmConversation.fromJson(_conv(9, 9, '2026-12-03T10:00:00+09:00', labels: ['skip'])), isNull);
      expect(buildHome(HomeInputs(now: now, listed: const [], armConversations: [skipOnly])).isEmpty, isTrue);
      final one = _c(1, '2026-12-03T10:00:00+09:00');
      expect(buildHome(HomeInputs(now: now, listed: const [], armConversations: [one, one])).rows.length, 1);
      expect(
        buildHome(HomeInputs(
          now: now,
          listed: const [],
          defaultView: false,
          armConversations: [one],
        )).isEmpty,
        isTrue,
      );
    });
  });
}
