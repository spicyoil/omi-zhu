// Omi Zhu: the ARM conversation card and detail page render from fixtures (mock client, no token).
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:omi/l10n/app_localizations.dart';
import 'package:omi/pages/arm_transcripts/arm_transcript_views.dart';
import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';

Map<String, Object?> _conv({bool full = false}) => {
      'id': '2026-12-03:45-56',
      'start_jst': '2026-12-03T11:19:00+09:00',
      'end_jst': '2026-12-03T11:47:18+09:00',
      'duration_sec': 1698.0,
      'emoji': '🛒',
      'title': '超市购物清单',
      'summary': '讨论了要买的东西。',
      'action_items': ['买牛奶'],
      'keywords': ['超市'],
      'labels': ['useful', 'review'],
      'segment_count': 2,
      if (full)
        'segments': [
          {
            'index': 45,
            'dedup_key': 'k1',
            'start_jst': '2026-12-03T11:19:00+09:00',
            'label': 'useful',
            'text': '第一段文字'
          },
          {
            'index': 56,
            'dedup_key': 'k2',
            'start_jst': '2026-12-03T11:47:00+09:00',
            'label': 'review',
            'text': '第二段文字'
          },
        ],
    };

Widget _app(Widget child) => MaterialApp(
      localizationsDelegates: const [
        AppLocalizations.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    );

void main() {
  final card = ArmConversation.fromJson(_conv())!;

  testWidgets('card: emoji, title, JST start, badges', (tester) async {
    await tester.pumpWidget(_app(Scaffold(body: ListView(children: [HomeArmConversationRowView(conversation: card)]))));
    expect(find.text('🛒'), findsOneWidget);
    expect(find.text('超市购物清单'), findsOneWidget);
    expect(find.textContaining('11:19'), findsOneWidget);
    expect(find.text(armSourceBadge), findsOneWidget);
    expect(find.text(armHasReviewBadge), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('detail: summary, todos, keywords, then full text read by id', (tester) async {
    final paths = <String>[];
    final client = ArmTranscriptsClient(
      ArmTranscriptsConfig.fromValues(uploadUrl: 'https://arm.example.test/omi-offline', token: 'fake-test-token')!,
      httpClient: MockClient((req) async {
        paths.add(req.url.path);
        return http.Response.bytes(utf8.encode(jsonEncode(_conv(full: true))), 200);
      }),
    );
    await tester.pumpWidget(_app(ArmConversationDetailPage(id: card.id, card: card, client: client)));
    await tester.pumpAndSettle();
    expect(paths, ['/omi-conversations/2026-12-03:45-56']);
    for (final t in ['概要', '讨论了要买的东西。', '待办', '买牛奶', '关键词', '超市', '全文', '第一段文字', '第二段文字', armReviewBadge]) {
      expect(find.text(t), findsWidgets, reason: t);
    }
    expect(tester.takeException(), isNull);
  });
}
