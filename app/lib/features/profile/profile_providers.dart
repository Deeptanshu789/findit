import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/models/item_model.dart';
import '../../core/supabase/supabase_providers.dart';

final myProfileProvider = FutureProvider<Map<String, dynamic>?>((ref) async {
  final user = ref.watch(currentUserProvider);
  if (user == null) return null;
  final client = ref.watch(supabaseClientProvider);
  return client.from('profiles').select().eq('id', user.id).maybeSingle();
});

final myItemsProvider = FutureProvider<List<ItemModel>>((ref) async {
  final user = ref.watch(currentUserProvider);
  if (user == null) return const [];
  final client = ref.watch(supabaseClientProvider);

  final rows = await client
      .from('items')
      .select()
      .eq('owner_id', user.id)
      .order('created_at', ascending: false);

  return rows.map((json) => ItemModel.fromJson(json)).toList();
});
