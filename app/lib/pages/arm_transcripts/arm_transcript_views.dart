import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:omi/pages/conversations/home/home_row_shell.dart';
import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';
import 'package:omi/ui/ui.dart';
import 'package:omi/utils/l10n_extensions.dart';
import 'package:omi/utils/other/temp.dart';

// Omi Zhu: Home's card, detail page and search for conversations from the owner's own ARM server.
// All local: they never open an official conversation or call Omi's API; reads go only to the ARM
// server with its own bearer (ArmTranscriptsClient).

/// The badge every ARM card and page carries, so they never read as official conversations.
const String armSourceBadge = '自己的服务器';

/// The review annotation (the server's labeler was unsure about a segment).
const String armReviewBadge = '待确认';

/// A card whose conversation includes at least one review segment.
const String armHasReviewBadge = '含待确认';

String _two(int n) => n.toString().padLeft(2, '0');

/// `HH:mm` in JST, whatever the phone's zone (ARM days are JST days).
String armJstClock(DateTime t) {
  final j = t.toUtc().add(const Duration(hours: 9));
  return '${_two(j.hour)}:${_two(j.minute)}';
}

/// `YYYY-MM-DD` of [t] in JST.
String armJstDate(DateTime t) => armDayKey(t.toUtc().add(const Duration(hours: 9)));

/// The conversation's length in the official list/detail style (`8s`, `4m 10s`, `42m`, `1h 5m`).
String armDurationLabel(double? seconds, BuildContext context) {
  if (seconds == null || seconds.isNaN || seconds < 0) return '';
  return OmiDuration.compact(seconds.round(), context.l10n);
}

String armConversationTimeRange(ArmConversation c) =>
    c.end == null ? armJstClock(c.start) : '${armJstClock(c.start)}–${armJstClock(c.end!)}';

class ArmBadge extends StatelessWidget {
  const ArmBadge(this.label, {super.key, this.color});

  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final c = color ?? OmiColors.success;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: c.withValues(alpha: 0.14),
        borderRadius: OmiRadius.smAll,
        border: Border.all(color: c.withValues(alpha: 0.6), width: 0.8),
      ),
      child: Text(label, style: OmiType.caption.copyWith(color: c, fontWeight: FontWeight.w600)),
    );
  }
}

class _EmojiTile extends StatelessWidget {
  const _EmojiTile(this.emoji);

  final String emoji;

  @override
  Widget build(BuildContext context) => HomeRowTile(child: Text(emoji, style: const TextStyle(fontSize: 20)));
}

/// One ARM conversation on Home: the official card shape (emoji, title, start time · length) with an
/// outline and the 自己的服务器 badge; 含待确认 when a member segment is review.
class HomeArmConversationRowView extends StatelessWidget {
  const HomeArmConversationRowView({super.key, required this.conversation, this.client});

  final ArmConversation conversation;

  /// Reads the full text on the detail page; null shows the card's own fields only.
  final ArmTranscriptsClient? client;

  @override
  Widget build(BuildContext context) {
    final c = conversation;
    final meta =
        [armJstClock(c.start), armDurationLabel(c.durationSec, context)].where((s) => s.isNotEmpty).join(' · ');
    return HomeRowShell(
      key: Key('home_arm_${c.id}'),
      border: BorderSide(color: OmiColors.success.withValues(alpha: 0.45)),
      tile: _EmojiTile(c.emoji),
      title: c.title.isEmpty ? '（无文字）' : c.title,
      semanticsLabel: [armSourceBadge, if (c.hasReview) armHasReviewBadge, c.title, meta].join(', '),
      subtitleWidget: Row(
        children: [
          Flexible(
            child: Text(meta, style: HomeRowShell.subtitleStyle, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
          const SizedBox(width: 6),
          const ArmBadge(armSourceBadge),
          if (c.hasReview) ...[const SizedBox(width: 4), ArmBadge(armHasReviewBadge, color: OmiColors.warning)],
        ],
      ),
      onTap: () => routeToPage(context, ArmConversationDetailPage(id: c.id, card: c, client: client)),
    );
  }
}

/// One ARM conversation: header, summary, todos, keywords, then the full text of its segments in
/// order. Shows the card's fields at once and reads `/omi-conversations/{id}` for the rest.
class ArmConversationDetailPage extends StatefulWidget {
  const ArmConversationDetailPage({super.key, required this.id, this.card, this.client});

  final String id;
  final ArmConversation? card;
  final ArmTranscriptsClient? client;

  @override
  State<ArmConversationDetailPage> createState() => _ArmConversationDetailPageState();
}

class _ArmConversationDetailPageState extends State<ArmConversationDetailPage> {
  ArmConversation? _full;
  bool _loading = false;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    if (widget.client != null) {
      _loading = true;
      unawaited(_fetch());
    }
  }

  void _retry() {
    setState(() {
      _loading = true;
      _failed = false;
    });
    unawaited(_fetch());
  }

  Future<void> _fetch() async {
    try {
      final c = await widget.client!.conversation(widget.id);
      if (mounted) setState(() => _full = c);
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  String _plainText(ArmConversation c) => [
        '${c.emoji} ${c.title}',
        if (c.summary.isNotEmpty) c.summary,
        if (c.actionItems.isNotEmpty) c.actionItems.map((a) => '- $a').join('\n'),
        if (c.segments != null) c.segments!.map((s) => '[${armJstClock(s.start)}] ${s.text}').join('\n'),
      ].join('\n\n');

  Widget _section(String title) => Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 8),
        child: Text(title, style: OmiType.headline),
      );

  @override
  Widget build(BuildContext context) {
    final c = _full ?? widget.card;
    final children = <Widget>[];
    if (c != null) {
      children.addAll([
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(c.emoji, style: const TextStyle(fontSize: 28)),
            const SizedBox(width: 10),
            Expanded(child: Text(c.title.isEmpty ? '（无文字）' : c.title, style: OmiType.title3)),
          ],
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            const ArmBadge(armSourceBadge),
            if (c.hasReview) ArmBadge(armHasReviewBadge, color: OmiColors.warning),
            Text(
              [
                '${armJstDate(c.start)} ${armConversationTimeRange(c)} JST',
                armDurationLabel(c.durationSec, context),
                if (c.segmentCount > 0) '${c.segmentCount} 段',
              ].where((s) => s.trim().isNotEmpty).join(' · '),
              style: HomeRowShell.subtitleStyle,
            ),
          ],
        ),
      ]);
      if (c.summary.isNotEmpty) {
        children.addAll([_section('概要'), SelectableText(c.summary, style: OmiType.body.copyWith(height: 1.5))]);
      }
      if (c.actionItems.isNotEmpty) {
        children.add(_section('待办'));
        for (final a in c.actionItems) {
          children.add(Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(Icons.check_box_outline_blank_rounded, size: 18, color: OmiColors.textSecondary),
                ),
                const SizedBox(width: 8),
                Expanded(child: SelectableText(a, style: OmiType.body)),
              ],
            ),
          ));
        }
      }
      if (c.keywords.isNotEmpty) {
        children.addAll([
          _section('关键词'),
          Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [for (final k in c.keywords) ArmBadge(k, color: OmiColors.textSecondary)]),
        ]);
      }
    }
    children.add(_section('全文'));
    final segs = _full?.segments;
    if (segs != null) {
      for (final s in segs) {
        children.add(Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Text(armJstClock(s.start), style: HomeRowShell.subtitleStyle),
                if (s.isReview) ...[const SizedBox(width: 6), ArmBadge(armReviewBadge, color: OmiColors.warning)],
              ]),
              const SizedBox(height: 2),
              SelectableText(s.text.isEmpty ? '（无文字）' : s.text, style: OmiType.body.copyWith(height: 1.5)),
            ],
          ),
        ));
      }
    } else if (_loading) {
      children.add(const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())));
    } else if (_failed || widget.client == null) {
      children.add(Row(children: [
        Expanded(child: Text('全文读取失败', style: OmiType.footnote.copyWith(color: OmiColors.textTertiary))),
        if (widget.client != null) TextButton(onPressed: _retry, child: const Text('重试')),
      ]));
    }
    return Scaffold(
      backgroundColor: OmiColors.surface0,
      appBar: AppBar(
        backgroundColor: OmiColors.surface0,
        title: const Text(armSourceBadge),
        actions: [
          if (c != null)
            IconButton(
              tooltip: 'Copy',
              icon: const Icon(Icons.copy_rounded),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: _plainText(c)));
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制')));
              },
            ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('arm_conversation_detail'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: children,
        ),
      ),
    );
  }
}

/// Home's slim entry to [ArmConversationSearchPage].
class ArmSearchEntry extends StatelessWidget {
  const ArmSearchEntry({super.key, required this.client});

  final ArmTranscriptsClient client;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 8, left: 16, right: 16),
        child: Material(
          color: OmiColors.surface1,
          shape: RoundedRectangleBorder(
            borderRadius: OmiRadius.xlAll,
            side: BorderSide(color: OmiColors.success.withValues(alpha: 0.35)),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            key: const Key('arm_search_entry'),
            onTap: () => routeToPage(context, ArmConversationSearchPage(client: client)),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              child: Row(children: [
                Icon(Icons.search_rounded, size: 20, color: OmiColors.success),
                const SizedBox(width: 8),
                Expanded(child: Text('搜索$armSourceBadge的会话', style: HomeRowShell.subtitleStyle)),
              ]),
            ),
          ),
        ),
      );
}

/// Keyword search over the ARM conversations (`/omi-conversations/search`); a hit opens the same
/// detail page.
class ArmConversationSearchPage extends StatefulWidget {
  const ArmConversationSearchPage({super.key, required this.client});

  final ArmTranscriptsClient client;

  @override
  State<ArmConversationSearchPage> createState() => _ArmConversationSearchPageState();
}

class _ArmConversationSearchPageState extends State<ArmConversationSearchPage> {
  final _controller = TextEditingController();
  List<ArmConversationSearchHit>? _hits;
  bool _loading = false;
  bool _failed = false;
  int _seq = 0;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _search(String q) async {
    final query = q.trim();
    final seq = ++_seq;
    if (query.isEmpty) {
      setState(() {
        _hits = null;
        _failed = false;
      });
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final hits = await widget.client.searchConversations(query);
      if (!mounted || seq != _seq) return;
      setState(() => _hits = hits);
    } catch (_) {
      if (mounted && seq == _seq) setState(() => _failed = true);
    } finally {
      if (mounted && seq == _seq) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final hits = _hits;
    Widget body;
    if (_loading) {
      body = const Center(child: CircularProgressIndicator());
    } else if (_failed) {
      body = Center(child: Text('搜索失败', style: HomeRowShell.subtitleStyle));
    } else if (hits == null) {
      body = const SizedBox.shrink();
    } else if (hits.isEmpty) {
      body = Center(child: Text('没有结果', style: HomeRowShell.subtitleStyle));
    } else {
      body = ListView.builder(
        key: const Key('arm_search_results'),
        padding: const EdgeInsets.only(bottom: 32),
        itemCount: hits.length,
        itemBuilder: (context, i) {
          final h = hits[i];
          final meta = [
            '${armJstDate(h.start)} ${armJstClock(h.start)}',
            armDurationLabel(h.durationSec, context),
            if (h.snippet.isNotEmpty) h.snippet,
          ].where((s) => s.isNotEmpty).join(' · ');
          return HomeRowShell(
            key: Key('arm_search_${h.id}'),
            tile: _EmojiTile(h.emoji),
            title: h.title.isEmpty ? '（无文字）' : h.title,
            subtitle: meta,
            onTap: () => routeToPage(context, ArmConversationDetailPage(id: h.id, client: widget.client)),
          );
        },
      );
    }
    return Scaffold(
      backgroundColor: OmiColors.surface0,
      appBar: AppBar(
        backgroundColor: OmiColors.surface0,
        title: TextField(
          key: const Key('arm_search_field'),
          controller: _controller,
          autofocus: true,
          textInputAction: TextInputAction.search,
          decoration: const InputDecoration(hintText: '搜索$armSourceBadge的会话', border: InputBorder.none),
          onSubmitted: _search,
        ),
        actions: [
          IconButton(
            tooltip: 'Search',
            icon: const Icon(Icons.search_rounded),
            onPressed: () => unawaited(_search(_controller.text)),
          ),
        ],
      ),
      body: SafeArea(child: body),
    );
  }
}
