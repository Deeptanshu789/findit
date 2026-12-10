import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/constants/categories.dart';
import '../../core/models/item_model.dart';
import '../../core/supabase/supabase_providers.dart';

class FeedTypeNotifier extends Notifier<ItemType> {
  @override
  ItemType build() => ItemType.lost;

  void setType(ItemType type) => state = type;
}

final feedTypeProvider = NotifierProvider<FeedTypeNotifier, ItemType>(
  FeedTypeNotifier.new,
);

class FeedSearchQueryNotifier extends Notifier<String> {
  @override
  String build() => '';

  void setQuery(String query) => state = query;
}

final feedSearchQueryProvider =
    NotifierProvider<FeedSearchQueryNotifier, String>(
      FeedSearchQueryNotifier.new,
    );

class FeedCategoryFilterNotifier extends Notifier<ItemCategory?> {
  @override
  ItemCategory? build() => null;

  void toggleCategory(ItemCategory? category) {
    state = state == category ? null : category;
  }
}

final feedCategoryFilterProvider =
    NotifierProvider<FeedCategoryFilterNotifier, ItemCategory?>(
      FeedCategoryFilterNotifier.new,
    );

class ImpactCounters {
  const ImpactCounters({
    required this.activeLost,
    required this.activeFound,
    required this.resolvedTotal,
  });

  final int activeLost;
  final int activeFound;
  final int resolvedTotal;
}

final impactCountersProvider = FutureProvider<ImpactCounters>((ref) async {
  final client = ref.watch(supabaseClientProvider);
  final user = ref.watch(currentUserProvider);
  if (user == null) {
    return const ImpactCounters(
      activeLost: 0,
      activeFound: 0,
      resolvedTotal: 0,
    );
  }

  final rows = await client.from('items').select('type, status').inFilter(
    'status',
    ['active', 'resolved'],
  );

  var activeLost = 0;
  var activeFound = 0;
  var resolvedTotal = 0;
  for (final row in rows) {
    final status = row['status'] as String?;
    final type = row['type'] as String?;
    if (status == 'resolved') {
      resolvedTotal++;
    } else if (status == 'active') {
      if (type == 'lost') activeLost++;
      if (type == 'found') activeFound++;
    }
  }

  return ImpactCounters(
    activeLost: activeLost,
    activeFound: activeFound,
    resolvedTotal: resolvedTotal,
  );
});

final feedItemsProvider = FutureProvider<List<ItemModel>>((ref) async {
  final client = ref.watch(supabaseClientProvider);
  final user = ref.watch(currentUserProvider);
  if (user == null) return const [];

  final type = ref.watch(feedTypeProvider);
  final query = ref.watch(feedSearchQueryProvider).trim().toLowerCase();
  final category = ref.watch(feedCategoryFilterProvider);

  final response = await client
      .from('items')
      .select()
      .eq('type', type.value)
      .eq('status', 'active')
      .order('created_at', ascending: false)
      .limit(100);

  final items = response.map((json) => ItemModel.fromJson(json)).where((item) {
    if (category != null && item.category != category) {
      return false;
    }
    if (query.isNotEmpty) {
      final haystack = [
        item.title,
        item.note,
        item.locationText,
        item.ai?.description ?? '',
        item.ai?.brand ?? '',
        ...item.ai?.colors ?? const [],
      ].join(' ').toLowerCase();
      if (!haystack.contains(query)) return false;
    }
    return true;
  }).toList();

  return items;
});

final itemDetailProvider = FutureProvider.family<ItemModel?, String>((
  ref,
  itemId,
) async {
  final client = ref.watch(supabaseClientProvider);
  final row = await client
      .from('items')
      .select()
      .eq('id', itemId)
      .maybeSingle();
  if (row == null) return null;
  return ItemModel.fromJson(row);
});
