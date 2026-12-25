import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'mlx_channel.dart';

/// Shared live iOS MLX runtime snapshot. FamilyPocket and Tavern both read and
/// invalidate this single provider after `switchBrainSlot`.
final mlxStatusProvider = FutureProvider<MlxStatus?>((ref) => MlxChannel.getStatus());
