// Switching 模式 (lib/state/app_mode_state.dart): the 模式 sheet, its key in
// the drawer, and opening the startup mode on launch.
//
// 工作 is the home. 伙伴 and 酒馆 are full pages pushed over it, one at a
// time: switching pops back to the home first, so back from a mode always
// lands in 工作.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../feel/feel.dart';
import '../../l10n/l10n.dart';
import '../../runtime/runtime_state.dart';
import '../../state/app_mode_state.dart';
import '../../state/slim_mode_state.dart';
import '../../state/ui_mode_state.dart';
import '../common/app_sheet.dart';
import '../common/sheet_title_bar.dart';
import '../companion/companion_page.dart';
import '../settings/settings_widgets.dart';
import '../shell/page_frame.dart';
import '../tavern/tavern_home_page.dart';
import '../fx/waves/distortion_wave.dart';
import '../theme/app_icons.dart';
import '../theme/theme.dart';

/// The page of a mode other than 工作.
Widget appModePage(AppMode mode) => _ModePageTracker(
  mode: mode,
  child: switch (mode) {
    AppMode.companion => const CompanionPage(sections: true),
    AppMode.tavern => const TavernHomePage(),
    AppMode.work => throw ArgumentError.value(mode, 'mode', '工作 is the home, not a page'),
  },
);

/// Keeps [currentAppModeProvider] in step with the live mode page, including
/// system back navigation, so the MLX slot arbiter sees entering/leaving 酒馆.
class _ModePageTracker extends ConsumerStatefulWidget {
  const _ModePageTracker({required this.mode, required this.child});

  final AppMode mode;
  final Widget child;

  @override
  ConsumerState<_ModePageTracker> createState() => _ModePageTrackerState();
}

class _ModePageTrackerState extends ConsumerState<_ModePageTracker> {
  CurrentAppModeController? _currentMode;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_currentMode != null) return;
    // Save the notifier now: `ref` is unsafe once the page is being disposed.
    final controller = ref.read(currentAppModeProvider.notifier);
    _currentMode = controller;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) controller.setCurrent(widget.mode);
    });
  }

  @override
  void dispose() {
    final controller = _currentMode;
    final mode = widget.mode;
    if (controller != null) {
      // Provider writes are not allowed inside the unmount pass.
      scheduleMicrotask(() => controller.restoreWorkFrom(mode));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

const _modeRoutePrefix = 'mode:';

/// Shows [mode]: back to the home, then that mode's page carried in over it on a
/// soft wave of the theme's colour (Libraries.dev Distortion waves).
void openAppMode(BuildContext context, AppMode mode) {
  final navigator = Navigator.of(context);
  final container = ProviderScope.containerOf(context, listen: false);
  final closing = navigator.canPop();
  navigator.popUntil((route) => route.isFirst);
  container.read(currentAppModeProvider.notifier).setCurrent(mode);
  if (mode == AppMode.work) {
    feelAppMode(mode);
    return;
  }
  // The wave pictures the page under it as it starts: let the sheet and any page leave first.
  final settle = closing ? AppMotion.of(context, AppMotion.emphasized) : Duration.zero;
  unawaited(
    Future<void>.delayed(settle, () {
      if (!navigator.mounted) return;
      // The swell under the wave's wind-up, the beat as it sets off.
      feelAppMode(mode);
      unawaited(
        navigator.push(
          DistortionWaveRoute<void>(
            settings: RouteSettings(name: '$_modeRoutePrefix${mode.name}'),
            // Quieter colour fringes than the author's 0.78: the words behind the front stay legible.
            style: DistortionWaveStyle.vertical.copyWith(aberration: 0.35),
            builder: (_) => appModePage(mode),
          ),
        ),
      );
    }),
  );
}

/// 声音与触感 for arriving in [mode]: a swell over the switch's wind-up, then each mode its own
/// beat — 工作 crisp, 伙伴小屋 a heartbeat, 酒馆 a mug set down on wood (lib/feel/feel_patterns.dart).
void feelAppMode(AppMode mode) => switch (mode) {
  AppMode.work => Feel.moment(Haptic.modeWork, Cue.modeWork),
  AppMode.companion => Feel.moment(Haptic.modeCompanion, Cue.modeCompanion),
  AppMode.tavern => Feel.moment(Haptic.modeTavern, Cue.modeTavern),
};

String appModeLabel(L10n l10n, AppMode mode) => switch (mode) {
  AppMode.work => l10n.modeWork,
  AppMode.companion => l10n.companionTitle,
  AppMode.tavern => l10n.tavernTitle,
};

IconData appModeIcon(AppMode mode) => switch (mode) {
  AppMode.work => AppIcons.chat,
  AppMode.companion => AppIcons.pet,
  AppMode.tavern => AppIcons.tavern,
};

/// 模式: the three modes, [current] marked, and which one a launch opens in.
Future<void> showModeSheet(BuildContext context, {required AppMode current}) => showAppSheet<void>(
  context,
  isScrollControlled: true,
  builder: (_) => ModeSheet(current: current, onOpen: (mode) => openAppMode(context, mode)),
);

class ModeSheet extends ConsumerWidget {
  const ModeSheet({super.key, required this.current, required this.onOpen});

  final AppMode current;
  final ValueChanged<AppMode> onOpen;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    final scheme = Theme.of(context).colorScheme;
    final startup = ref.watch(appModeProvider.select((s) => s.startup));
    // 精简模式 leaves out the modes put away; a launch into one of them opens 工作.
    final modes = ref.watch(slimModeProvider.select((s) => s.modes));
    String subtitle(AppMode mode) => switch (mode) {
      AppMode.work => l10n.modeWorkSubtitle,
      AppMode.companion => l10n.companionEntrySubtitle,
      AppMode.tavern => l10n.modeTavernSubtitle,
    };
    return SafeArea(
      top: false,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetTitleBar(l10n.modeSheetTitle),
          // A short landscape window: the groups scroll under the title.
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SheetGroup(
                    margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                    children: [
                      for (final mode in modes)
                        Semantics(
                          key: ValueKey('mode-row-${mode.name}'),
                          selected: mode == current,
                          inMutuallyExclusiveGroup: true,
                          child: SettingsTile(
                            icon: appModeIcon(mode),
                            tinted: false,
                            title: appModeLabel(l10n, mode),
                            subtitle: subtitle(mode),
                            onTap: () => mode == current ? Navigator.of(context).pop() : onOpen(mode),
                            trailing: mode == current
                                ? Icon(AppIcons.selected, size: 20, color: scheme.primary)
                                : const SizedBox(width: 20),
                          ),
                        ),
                    ],
                  ),
                  // 网页界面 is how the home looks rather than a fourth mode: one row
                  // under them, so the drawer needs no key of its own for it.
                  SheetGroup(
                    margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                    children: [
                      SettingsTile(
                        key: const ValueKey('mode-web'),
                        icon: AppIcons.web,
                        tinted: false,
                        title: l10n.webSwitchToWeb,
                        subtitle: l10n.hubInterfaceWebHint,
                        onTap: () {
                          Navigator.of(context).popUntil((route) => route.isFirst);
                          unawaited(ref.read(uiModeProvider.notifier).set(UiMode.web));
                        },
                      ),
                    ],
                  ),
                  SheetGroup(
                    margin: const EdgeInsets.fromLTRB(SheetTitleBar.inset, 0, SheetTitleBar.inset, 12),
                    children: [
                      SettingsSegmentTile<AppMode>(
                        key: const ValueKey('mode-startup'),
                        title: l10n.modeStartup,
                        tinted: false,
                        segments: [for (final mode in modes) PillSegment(mode, appModeShortLabel(l10n, mode))],
                        selected: modes.contains(startup) ? startup : AppMode.work,
                        // 工作 stands in for a mode put away: tapping it makes it the choice.
                        onReselect: modes.contains(startup)
                            ? null
                            : (m) => unawaited(ref.read(appModeProvider.notifier).setStartup(m)),
                        onChanged: (mode) => unawaited(ref.read(appModeProvider.notifier).setStartup(mode)),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// One word per mode, for the startup switch.
String appModeShortLabel(L10n l10n, AppMode mode) => switch (mode) {
  AppMode.work => l10n.modeWork,
  AppMode.companion => l10n.modeCompanionShort,
  AppMode.tavern => l10n.tavernTitle,
};

/// The drawer's key to 模式 (and from there to 网页界面).
class ModeKey extends StatelessWidget {
  const ModeKey({super.key, this.current = AppMode.work, this.size = 36, this.tier = GlassTier.pill});

  final AppMode current;
  final double size;
  final GlassTier tier;

  @override
  Widget build(BuildContext context) => GlassIconButton(
    key: const ValueKey('mode-key'),
    icon: AppIcons.modes,
    tooltip: context.l10n.modeKeyTooltip,
    size: size,
    tier: tier,
    onPressed: () => unawaited(showModeSheet(context, current: current)),
  );
}

/// Opens the startup mode once per launch, before the home shows: until then
/// it draws the backdrop, so a launch into 酒馆 doesn't flash 工作 first.
class ModeLaunch extends ConsumerStatefulWidget {
  const ModeLaunch({super.key, required this.child});

  final Widget child;

  @override
  ConsumerState<ModeLaunch> createState() => _ModeLaunchState();
}

class _ModeLaunchState extends ConsumerState<ModeLaunch> {
  @override
  Widget build(BuildContext context) {
    final mode = ref.watch(appModeProvider);
    final launched = ref.watch(appModeLaunchedProvider);
    if (launched) return widget.child;
    // 精简模式 too, so nothing put away shows for a frame.
    final slim = ref.watch(slimModeProvider);
    if (!mode.loaded || !slim.loaded) return const AppBackdrop(child: SizedBox.expand());
    // A mode put away opens the default home instead (the choice stays for when it is back).
    // On standalone FamilyPocket (no bundled DSH runtime), legacy `companion` startup also
    // lands on the text-first FamilyAssistantHome so users never hit the Live2D ZIP gate.
    final resolvedStartup = (!ref.watch(localRuntimeProvider).available && mode.startup == AppMode.companion)
        ? AppMode.work
        : mode.startup;
    final startup = slim.showsMode(resolvedStartup) ? resolvedStartup : AppMode.work;
    if (startup == AppMode.work) {
      WidgetsBinding.instance.addPostFrameCallback((_) => ref.read(appModeLaunchedProvider.notifier).mark());
      return widget.child;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || ref.read(appModeLaunchedProvider)) return;
      ref.read(currentAppModeProvider.notifier).setCurrent(startup);
      unawaited(
        Navigator.of(context).push(
          _InstantRoute<void>(
            settings: RouteSettings(name: '$_modeRoutePrefix${startup.name}'),
            builder: (_) => appModePage(startup),
          ),
        ),
      );
      ref.read(appModeLaunchedProvider.notifier).mark();
    });
    return const AppBackdrop(child: SizedBox.expand());
  }
}

/// Appears at once (the launch), leaves like any page.
class _InstantRoute<T> extends MaterialPageRoute<T> {
  _InstantRoute({required super.builder, super.settings});

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Duration get reverseTransitionDuration => AppMotion.page;
}
