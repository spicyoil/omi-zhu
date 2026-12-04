import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:omi/pages/conversations/home/home_row_shell.dart';
import 'package:omi/services/arm_transcripts/arm_transcripts_client.dart';
import 'package:omi/ui/ui.dart';
import 'package:omi/utils/other/temp.dart';

// Omi Zhu: Home's row and detail page for a transcript from the owner's own ARM server. Both are
// local only: they never open an official conversation or call Omi's API.

/// The badge every ARM row and its detail page carry, so they never read as official conversations.
const String armSourceBadge = '自己的服务器';

/// The review annotation (the server's labeler was unsure).
const String armReviewBadge = '待确认';

String _two(int n) => n.toString().padLeft(2, '0');

/// `HH:mm` in JST, whatever the phone's zone.
String armJstClock(DateTime t) {
  final j = t.toUtc().add(const Duration(hours: 9));
  return '${_two(j.hour)}:${_two(j.minute)}';
}

/// `m:ss` / `h:mm:ss` for a duration in seconds.
String armDurationLabel(double? seconds) {
  if (seconds == null || seconds.isNaN || seconds < 0) return '';
  final s = seconds.round();
  final h = s ~/ 3600, m = (s % 3600) ~/ 60, r = s % 60;
  return h > 0 ? '$h:${_two(m)}:${_two(r)}' : '$m:${_two(r)}';
}

String armTimeRange(ArmTranscriptGroup g) =>
    g.end == null ? armJstClock(g.start) : '${armJstClock(g.start)}–${armJstClock(g.end!)}';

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

/// One ARM transcript on Home: an outlined card with a server tile and the 自己的服务器 badge.
class HomeArmTranscriptRowView extends StatelessWidget {
  const HomeArmTranscriptRowView({super.key, required this.group});

  final ArmTranscriptGroup group;

  @override
  Widget build(BuildContext context) {
    final g = group;
    final meta = [armTimeRange(g), armDurationLabel(g.duration)].where((s) => s.isNotEmpty).join(' · ');
    return HomeRowShell(
      key: Key('home_arm_${g.id}'),
      border: BorderSide(color: OmiColors.success.withValues(alpha: 0.45)),
      tile: HomeRowTile(child: Icon(Icons.dns_outlined, size: 20, color: OmiColors.success)),
      title: g.title.isEmpty ? '（无文字）' : g.title,
      semanticsLabel: [armSourceBadge, if (g.isReview) armReviewBadge, g.title, meta].join(', '),
      subtitleWidget: Row(
        children: [
          const ArmBadge(armSourceBadge),
          if (g.isReview) ...[const SizedBox(width: 4), ArmBadge(armReviewBadge, color: OmiColors.warning)],
          const SizedBox(width: 6),
          Flexible(
            child: Text(meta, style: HomeRowShell.subtitleStyle, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        ],
      ),
      onTap: () => routeToPage(context, ArmTranscriptDetailPage(group: g)),
    );
  }
}

/// The full text of one ARM transcript, read from what Home already holds (no further request).
class ArmTranscriptDetailPage extends StatelessWidget {
  const ArmTranscriptDetailPage({super.key, required this.group});

  final ArmTranscriptGroup group;

  @override
  Widget build(BuildContext context) {
    final g = group;
    final date = g.startJst.length >= 10 ? g.startJst.substring(0, 10) : '';
    final label = g.isReview ? '$armReviewBadge (review)' : 'useful';
    return Scaffold(
      backgroundColor: OmiColors.surface0,
      appBar: AppBar(
        backgroundColor: OmiColors.surface0,
        title: const Text(armSourceBadge),
        actions: [
          IconButton(
            tooltip: 'Copy',
            icon: const Icon(Icons.copy_rounded),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: g.text));
              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('已复制')));
            },
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          key: const Key('arm_transcript_detail'),
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            Text(g.title.isEmpty ? '（无文字）' : g.title, style: OmiType.title3),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                const ArmBadge(armSourceBadge),
                ArmBadge(label, color: g.isReview ? OmiColors.warning : OmiColors.success),
                Text(
                  [
                    '$date ${armTimeRange(g)} JST',
                    armDurationLabel(g.duration),
                    if (g.lang != null) g.lang!,
                  ].where((s) => s.trim().isNotEmpty).join(' · '),
                  style: HomeRowShell.subtitleStyle,
                ),
              ],
            ),
            if (g.reason != null && g.reason!.trim().isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(g.reason!, style: OmiType.footnote.copyWith(color: OmiColors.textTertiary)),
            ],
            const SizedBox(height: 16),
            SelectableText(g.text, style: OmiType.body.copyWith(height: 1.5)),
          ],
        ),
      ),
    );
  }
}
