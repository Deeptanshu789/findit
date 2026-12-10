import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/match_model.dart';
import '../../core/supabase/supabase_providers.dart';

final matchesListProvider = FutureProvider<List<MatchModel>>((ref) async {
  final client = ref.watch(supabaseClientProvider);
  final user = ref.watch(currentUserProvider);
  if (user == null) return const [];

  final rows = await client
      .from('matches')
      .select(
        '*, lost_item:items!matches_lost_item_id_fkey(*), '
        'found_item:items!matches_found_item_id_fkey(*)',
      )
      .order('created_at', ascending: false);

  return rows.map((json) => MatchModel.fromJson(json)).toList();
});

final matchDetailProvider = FutureProvider.family<MatchModel?, String>((
  ref,
  matchId,
) async {
  final client = ref.watch(supabaseClientProvider);
  final row = await client
      .from('matches')
      .select(
        '*, lost_item:items!matches_lost_item_id_fkey(*), '
        'found_item:items!matches_found_item_id_fkey(*)',
      )
      .eq('id', matchId)
      .maybeSingle();
  if (row == null) return null;
  return MatchModel.fromJson(row);
});
