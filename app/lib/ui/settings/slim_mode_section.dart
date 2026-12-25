// 设置 › 界面 › 精简模式: 家人极简模式一键预设与各模块独立开关
// (lib/state/slim_mode_state.dart).

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../l10n/l10n.dart';
import '../../state/slim_mode_state.dart';
import '../theme/app_icons.dart';
import 'settings_widgets.dart';

extension SlimFeatureText on SlimFeature {
  IconData get icon => switch (this) {
    SlimFeature.companion => AppIcons.companionRoom,
    SlimFeature.porch => AppIcons.porch,
    SlimFeature.tavern => AppIcons.tavern,
    SlimFeature.pets => AppIcons.pet,
    SlimFeature.whaleIsland => AppIcons.whaleIsland,
    SlimFeature.community => AppIcons.community,
    SlimFeature.workshop => AppIcons.workshop,
  };

  String title(L10n l10n) => switch (this) {
    SlimFeature.companion => l10n.companionTitle,
    SlimFeature.porch => l10n.slimPorch,
    SlimFeature.tavern => l10n.tavernTitle,
    SlimFeature.pets => l10n.slimPets,
    SlimFeature.whaleIsland => l10n.slimWhaleIsland,
    SlimFeature.community => l10n.hubSettingsCommunity,
    SlimFeature.workshop => l10n.slimWorkshop,
  };

  /// One line on what goes with it.
  String detail(L10n l10n) => switch (this) {
    SlimFeature.companion => l10n.slimCompanionDetail,
    SlimFeature.porch => l10n.slimPorchDetail,
    SlimFeature.tavern => l10n.slimTavernDetail,
    SlimFeature.pets => l10n.slimPetsDetail,
    SlimFeature.whaleIsland => l10n.slimWhaleIslandDetail,
    SlimFeature.community => l10n.slimCommunityDetail,
    SlimFeature.workshop => l10n.slimWorkshopDetail,
  };
}

class SlimModeSection extends ConsumerWidget {
  const SlimModeSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final slim = ref.watch(slimModeProvider);
    return SettingsSection(
      title: l10n.slimTitle,
      spot: Spots.slimMode,
      footer: Text(l10n.slimFooter),
      children: [
        SettingsSwitchTile(
          key: const ValueKey('slim-family-simple'),
          icon: AppIcons.home,
          tinted: false,
          title: l10n.slimFamilySimple,
          subtitle: l10n.slimFamilySimpleDetail,
          value: slim.familySimpleMode,
          onChanged: slim.loaded
              ? (enabled) => unawaited(ref.read(slimModeProvider.notifier).setFamilySimpleMode(enabled))
              : null,
        ),
        for (final feature in SlimFeature.values)
          SettingsSwitchTile(
            key: ValueKey('slim-${feature.name}'),
            icon: feature.icon,
            tinted: false,
            title: feature.title(l10n),
            subtitle: feature.detail(l10n),
            value: slim.shows(feature),
            onChanged: slim.loaded
                ? (shown) => unawaited(ref.read(slimModeProvider.notifier).show(feature, shown))
                : null,
          ),
      ],
    );
  }
}
