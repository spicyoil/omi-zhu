// Omi Zhu: the ARM transcripts client (URL, parsing, titles) and its place on Home (JST days,
// skip never shown). Fixtures only; no live server or token.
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

Map<String, Object?> _group(int index, String startJst, {String label = 'useful', String? title, String? text}) => {
      'id': '${startJst.substring(0, 10)}:$index',
      'index': index,
      'start_jst': startJst,
      'end_jst': startJst,
      'start_utc': DateTime.parse(startJst).toUtc().toIso8601String(),
      'duration': 12.5,
      'label': label,
      'reason': label == 'review' ? '不确定' : null,
      if (title != null) 'title': title,
      'text': text ?? '第$index段。后面还有。',
      'lang': 'Chinese',
      'source': 'omi-offline',
    };

ArmTranscriptGroup _g(int index, String startJst, {String label = 'useful'}) =>
    ArmTranscriptGroup.fromJson(_group(index, startJst, label: label))!;

void main() {
  group('URL derivation', () {
    test('strips /omi-offline to the origin', () {
      final c = ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      expect(c.origin.toString(), 'https://arm.example.test');
      expect(c.daysUri().toString(), 'https://arm.example.test/omi-transcripts/days');
      expect(
        c.dayUri('2026-12-03').toString(),
        'https://arm.example.test/omi-transcripts?day=2026-12-03&labels=useful%2Creview',
      );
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

    test('server title wins; empty server title falls back to the text', () {
      expect(_g(0, '2026-12-03T10:00:00+09:00').title, '第0段。');
      final g = ArmTranscriptGroup.fromJson(_group(1, '2026-12-03T10:00:00+09:00', title: '服务器标题', text: 'x。y'))!;
      expect(g.title, '服务器标题');
    });
  });

  group('parsing', () {
    test('days: newest first, malformed rows dropped', () {
      final days = ArmTranscriptDay.parseList({
        'days': [
          {'day': '2026-12-01', 'useful': 2, 'review': 1},
          {'day': '2026-12-03', 'useful': 293, 'review': 7},
          {'day': 'bad', 'useful': 1, 'review': 0},
          'junk',
        ],
      });
      expect(days.map((d) => d.day), ['2026-12-03', '2026-12-01']);
      expect(days.first.shown, 300);
      expect(() => ArmTranscriptDay.parseList({'nope': 1}), throwsFormatException);
    });

    test('day: fields, time order, skip and unknown labels dropped', () {
      final groups = ArmTranscriptGroup.parseDay({
        'day': '2026-12-03',
        'groups': [
          _group(5, '2026-12-03T12:00:00+09:00', label: 'review'),
          _group(1, '2026-12-03T10:00:00+09:00'),
          _group(2, '2026-12-03T11:00:00+09:00', label: 'skip'),
          _group(3, '2026-12-03T11:30:00+09:00', label: 'other'),
          {'label': 'useful'},
        ],
      });
      expect(groups.map((g) => g.index), [1, 5]);
      final r = groups.last;
      expect(r.id, '2026-12-03:5');
      expect(r.isReview, isTrue);
      expect(r.reason, '不确定');
      expect(r.duration, 12.5);
      expect(r.lang, 'Chinese');
      expect(r.start, DateTime.utc(2026, 12, 3, 3));
      expect(() => ArmTranscriptGroup.parseDay({'day': 'x'}), throwsFormatException);
    });

    test('JST day comes from start_jst, not the phone zone', () {
      // 00:30 JST on Dec 4 is still Dec 3 in UTC.
      expect(_g(0, '2026-12-04T00:30:00+09:00').jstDay, DateTime(2026, 12, 4));
    });
  });

  group('client', () {
    test('GETs with only the bearer, parses both endpoints', () async {
      final seen = <http.Request>[];
      final mock = MockClient((req) async {
        seen.add(req);
        if (req.url.path == '/omi-transcripts/days') {
          return http.Response(
              jsonEncode({
                'days': [
                  {'day': '2026-12-03', 'useful': 1, 'review': 0}
                ]
              }),
              200);
        }
        return http.Response.bytes(
          utf8.encode(jsonEncode({
            'day': '2026-12-03',
            'groups': [_group(0, '2026-12-03T10:00:00+09:00')]
          })),
          200,
        );
      });
      final config =
          ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      final client = ArmTranscriptsClient(config, httpClient: mock);
      expect((await client.days()).single.day, '2026-12-03');
      expect((await client.day('2026-12-03')).single.title, '第0段。');
      expect(seen.every((r) => r.method == 'GET'), isTrue);
      expect(seen.every((r) => r.url.host == 'arm.example.test'), isTrue);
      expect(seen.first.headers['Authorization'], 'Bearer $_fakeToken');
    });

    test('a non-200 throws without the token in the message', () async {
      final config =
          ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: _fakeToken)!;
      final client = ArmTranscriptsClient(config, httpClient: MockClient((_) async => http.Response('{}', 401)));
      await expectLater(
        client.days(),
        throwsA(isA<ArmTranscriptsException>().having((e) => e.toString(), 'message', isNot(contains(_fakeToken)))),
      );
    });
  });

  group('which days to read', () {
    final days = [
      for (final d in ['2026-12-03', '2026-12-01', '2026-11-30', '2026-11-20', '2026-11-10'])
        ArmTranscriptDay(day: d, useful: 1, review: 0),
    ];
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

    test('ARM rows join the official day sections, newest first, official rows unchanged', () {
      final official = convo('a', DateTime.parse('2026-12-03T11:00:00+09:00').toLocal());
      final model = buildHome(HomeInputs(
        now: now,
        listed: [official],
        armTranscripts: [
          _g(1, '2026-12-03T10:00:00+09:00'),
          _g(2, '2026-12-03T12:00:00+09:00', label: 'review'),
          _g(3, '2026-12-01T09:00:00+09:00'),
        ],
      ));
      final dec3 = model.days.firstWhere((d) => d.date == homeDay(official.startedAt!));
      expect(dec3.rows.map((r) => r.key), ['arm_2026-12-03:2', 'a', 'arm_2026-12-03:1']);
      expect(dec3.rows[1], isA<HomeConversationRow>());
      expect((dec3.rows.first as HomeArmTranscriptRow).group.isReview, isTrue);
      expect(model.days.any((d) => d.date == DateTime(2026, 12, 1)), isTrue);
    },
        skip: homeDay(DateTime.parse('2026-12-03T11:00:00+09:00')) != DateTime(2026, 12, 3)
            ? 'official day keys follow the phone zone'
            : null);

    test('ARM rows are grouped by their JST day', () {
      final model = buildHome(HomeInputs(
        now: now,
        listed: const [],
        armTranscripts: [_g(1, '2026-12-03T23:50:00+09:00'), _g(2, '2026-12-04T00:10:00+09:00')],
      ));
      expect(model.days.map((d) => d.date), [DateTime(2026, 12, 4), DateTime(2026, 12, 3)]);
      expect(model.rows.every((r) => r is HomeArmTranscriptRow), isTrue);
    });

    test('skip is never shown, and a filtered view shows no ARM rows', () {
      final skip = ArmTranscriptGroup(
        id: '2026-12-03:9',
        index: 9,
        startJst: '2026-12-03T10:00:00+09:00',
        start: DateTime.parse('2026-12-03T10:00:00+09:00'),
        label: 'skip',
        title: 's',
        text: 's',
      );
      expect(ArmTranscriptGroup.fromJson(_group(9, '2026-12-03T10:00:00+09:00', label: 'skip')), isNull);
      expect(buildHome(HomeInputs(now: now, listed: const [], armTranscripts: [skip])).isEmpty, isTrue);
      expect(
        buildHome(HomeInputs(
          now: now,
          listed: const [],
          defaultView: false,
          armTranscripts: [_g(1, '2026-12-03T10:00:00+09:00')],
        )).isEmpty,
        isTrue,
      );
    });
  });
}
