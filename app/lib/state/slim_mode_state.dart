// 精简模式与家人极简预设: social/gamified modules (porch, pets, whaleIsland,
// community, workshop) default off in FamilyPocket so background polling and
// external worker traffic never start unless opted into; familySimpleMode
// further hides Tavern, tech feeds, model parameter tuning, and image workshop.

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../companion/companion_residency.dart';
import '../companion/social/social_models.dart' show companionSocialProvider;
import 'app_mode_state.dart';

/// Optional modules controlled by 精简模式.
enum SlimFeature {
  /// 伙伴小屋: personal companion & memories.
  companion,

  /// 门廊盲信箱社交: blind mailbox & ocean pulse polling.
  porch,

  /// 酒馆: character cards and stories.
  tavern,

  /// 桌宠与悬浮 PiP.
  pets,

  /// 鲸屿 3D 盒庭.
  whaleIsland,

  /// 社区论坛与交流群.
  community,

  /// 创意工坊.
  workshop,
}

class SlimModeState {
  const SlimModeState({
    this.hidden = defaultHidden,
    this.familySimpleMode = false,
    this.loaded = false,
  });

  /// Modules hard-disabled by default in FamilyPocket.
  static const defaultHidden = <SlimFeature>{
    SlimFeature.porch,
    SlimFeature.pets,
    SlimFeature.whaleIsland,
    SlimFeature.community,
    SlimFeature.workshop,
  };

  /// Additional preset hidden when 家人极简模式 is turned on.
  static const familySimpleHidden = <SlimFeature>{
    ...defaultHidden,
    SlimFeature.tavern,
  };

  final Set<SlimFeature> hidden;
  final bool familySimpleMode;
  final bool loaded;

  bool get on => hidden.isNotEmpty || familySimpleMode;

  bool get hidesTechFeed => familySimpleMode;
  bool get hidesModelDebug => familySimpleMode;
  bool get hidesImageWorkshop => familySimpleMode;

  bool shows(SlimFeature feature) {
    if (familySimpleMode && familySimpleHidden.contains(feature)) return false;
    return !hidden.contains(feature);
  }

  /// 工作 always; 伙伴 and 酒馆 while they show.
  bool showsMode(AppMode mode) => switch (mode) {
    AppMode.work => true,
    AppMode.companion => shows(SlimFeature.companion),
    AppMode.tavern => shows(SlimFeature.tavern),
  };

  List<AppMode> get modes => [
    for (final mode in AppMode.values)
      if (showsMode(mode)) mode,
  ];
}

class SlimModeController extends Notifier<SlimModeState> {
  static const key = 'slim_mode.hidden';
  static const familySimpleKey = 'slim_mode.family_simple';

  late Future<void> _loaded;

  /// Done once the stored choice is read (or found unreadable).
  Future<void> get ready => _loaded;

  @override
  SlimModeState build() {
    _loaded = _load();
    return const SlimModeState();
  }

  Future<void> _load() async {
    var hidden = SlimModeState.defaultHidden;
    var familySimple = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      familySimple = prefs.getBool(familySimpleKey) ?? false;
      final stored = prefs.getStringList(key);
      if (stored != null) {
        final names = SlimFeature.values.asNameMap();
        hidden = {for (final name in stored) ?names[name]};
      } else if (familySimple) {
        hidden = SlimModeState.familySimpleHidden;
      }
    } catch (_) {
      // Unreadable store falls back to FamilyPocket's safe defaultHidden.
    }
    if (ref.mounted && !state.loaded) {
      state = SlimModeState(hidden: hidden, familySimpleMode: familySimple, loaded: true);
    }
  }

  /// Puts [hidden] away and brings back everything else.
  Future<void> set(Set<SlimFeature> hidden, {bool? familySimpleMode}) async {
    final nextSimple = familySimpleMode ?? state.familySimpleMode;
    final prevPorchShown = state.shows(SlimFeature.companion) && state.shows(SlimFeature.porch);
    final prevCompanionShown = state.shows(SlimFeature.companion);
    state = SlimModeState(
      hidden: Set.unmodifiable(hidden),
      familySimpleMode: nextSimple,
      loaded: true,
    );
    final nextCompanionShown = state.shows(SlimFeature.companion);
    final nextPorchShown = nextCompanionShown && state.shows(SlimFeature.porch);
    if (prevCompanionShown && !nextCompanionShown) {
      _companionAway();
    } else if (prevPorchShown && !nextPorchShown) {
      ref.invalidate(companionSocialProvider);
    }
    if (!prevPorchShown && nextPorchShown) _porchBack();
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(familySimpleKey, nextSimple);
      await prefs.setStringList(key, [
        for (final feature in SlimFeature.values)
          if (hidden.contains(feature)) feature.name,
      ]);
    } catch (_) {}
  }

  /// One-tap switch for 家人极简模式 (wife's iPhone 16 Pro preset).
  Future<void> setFamilySimpleMode(bool enabled) {
    final nextHidden = enabled
        ? {...state.hidden, ...SlimModeState.familySimpleHidden}
        : state.hidden.difference({SlimFeature.tavern});
    return set(nextHidden, familySimpleMode: enabled);
  }

  /// [feature] shown or put away, the rest as they are.
  Future<void> show(SlimFeature feature, bool shown) {
    final nextHidden = shown ? state.hidden.difference({feature}) : {...state.hidden, feature};
    final nextSimple = shown && SlimModeState.familySimpleHidden.contains(feature)
        ? false
        : state.familySimpleMode;
    return set(nextHidden, familySimpleMode: nextSimple);
  }

  void _companionAway() {
    final residency = ref.read(companionResidencyProvider);
    if (residency.enabled) unawaited(ref.read(companionResidencyProvider.notifier).setEnabled(false));
    ref.invalidate(companionSocialProvider);
  }

  void _porchBack() {
    if (ref.exists(companionSocialProvider)) {
      unawaited(ref.read(companionSocialProvider.notifier).sync().catchError((Object _) {}));
    }
  }
}

final slimModeProvider = NotifierProvider<SlimModeController, SlimModeState>(SlimModeController.new);
