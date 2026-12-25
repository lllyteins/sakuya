import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../family_kb/family_providers.dart';
import '../../../feel/feel.dart';
import '../../../l10n/l10n.dart';
import '../../theme/app_icons.dart';
import '../../theme/theme.dart';
import 'dock_pill.dart';

/// Dock slot showing offline `mcp_outbox` jobs waiting for home Wi-Fi sync.
class FamilyOutboxDockSlot extends ConsumerWidget {
  const FamilyOutboxDockSlot({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(familyOutboxProvider);
    return DockSlot(
      key: const ValueKey('family-outbox'),
      child: jobs.isEmpty ? null : FamilyOutboxBar(jobs: jobs),
    );
  }
}

/// 「待回家同步执行 (N)」 bar; tap runs `familySyncController.syncNow()`.
class FamilyOutboxBar extends ConsumerWidget {
  const FamilyOutboxBar({super.key, required this.jobs});

  final List<Map<String, Object?>> jobs;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final syncing = ref.watch(familySyncControllerProvider.select((s) => s.syncing));
    final colors = Theme.of(context).colorScheme;
    final zh = AppLocale.isChinese;
    final label = zh ? '待回家同步执行 (${jobs.length})' : 'Waiting to sync at home (${jobs.length})';
    final firstTool = '${jobs.first['tool_name'] ?? ''}';
    final detail = zh
        ? (syncing ? '正在同步…' : (firstTool.isEmpty ? '点击立即同步' : '$firstTool · 点击同步'))
        : (syncing ? 'Syncing…' : (firstTool.isEmpty ? 'Tap to sync now' : '$firstTool · tap to sync'));
    return GlassSurface(
      tier: GlassTier.chrome,
      borderRadius: DockMetrics.shape,
      grouped: true,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: syncing
              ? null
              : () {
                  Feel.tick();
                  unawaited(ref.read(familySyncControllerProvider.notifier).syncNow());
                },
          customBorder: const RoundedSuperellipseBorder(borderRadius: DockMetrics.shape),
          child: Semantics(
            button: true,
            label: label,
            child: DockRow(
              leading: DockGlyph.icon(AppIcons.queued, color: colors.onSurfaceVariant),
              content: Row(
                children: [
                  Flexible(
                    child: Text(label, style: DockText.title(context), overflow: TextOverflow.ellipsis),
                  ),
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(detail, style: DockText.detail(context), overflow: TextOverflow.ellipsis),
                  ),
                ],
              ),
              trailing: syncing
                  ? const SizedBox.square(
                      dimension: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : DockGlyph.icon(AppIcons.refresh, color: colors.onSurfaceVariant),
            ),
          ),
        ),
      ),
    );
  }
}
