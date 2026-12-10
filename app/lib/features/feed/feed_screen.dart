import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/constants/categories.dart';
import '../../core/models/item_model.dart';
import '../../core/widgets/async_state_view.dart';
import 'feed_providers.dart';
import 'item_card.dart';

class FeedScreen extends ConsumerStatefulWidget {
  const FeedScreen({super.key});

  @override
  ConsumerState<FeedScreen> createState() => _FeedScreenState();
}

class _FeedScreenState extends ConsumerState<FeedScreen> {
  final _searchController = TextEditingController();

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _refresh() async {
    ref.invalidate(impactCountersProvider);
    ref.invalidate(feedItemsProvider);
    await Future.wait([
      ref.read(impactCountersProvider.future),
      ref.read(feedItemsProvider.future),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final selectedType = ref.watch(feedTypeProvider);
    final selectedCategory = ref.watch(feedCategoryFilterProvider);
    final countersAsync = ref.watch(impactCountersProvider);
    final itemsAsync = ref.watch(feedItemsProvider);
    final theme = Theme.of(context);

    return Scaffold(
      appBar: AppBar(
        title: const Text('FindIt Campus'),
        actions: [
          IconButton(
            tooltip: 'Refresh feed',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: _refresh,
        child: CustomScrollView(
          physics: const AlwaysScrollableScrollPhysics(),
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    countersAsync.when(
                      data: (counters) => _ImpactCounterRow(counters: counters),
                      loading: () => const SizedBox(height: 64),
                      error: (_, _) => const SizedBox.shrink(),
                    ),
                    const SizedBox(height: 12),
                    SegmentedButton<ItemType>(
                      segments: const [
                        ButtonSegment<ItemType>(
                          value: ItemType.lost,
                          label: Text('Lost Items'),
                          icon: Icon(Icons.search_off),
                        ),
                        ButtonSegment<ItemType>(
                          value: ItemType.found,
                          label: Text('Found Items'),
                          icon: Icon(Icons.volunteer_activism_outlined),
                        ),
                      ],
                      selected: {selectedType},
                      onSelectionChanged: (selection) {
                        ref
                            .read(feedTypeProvider.notifier)
                            .setType(selection.first);
                      },
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _searchController,
                      onChanged: (value) {
                        ref
                            .read(feedSearchQueryProvider.notifier)
                            .setQuery(value);
                      },
                      decoration: InputDecoration(
                        hintText: 'Search by item, color, brand, location...',
                        prefixIcon: const Icon(Icons.search),
                        suffixIcon: _searchController.text.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear),
                                onPressed: () {
                                  _searchController.clear();
                                  ref
                                      .read(feedSearchQueryProvider.notifier)
                                      .setQuery('');
                                  setState(() {});
                                },
                              )
                            : null,
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      height: 40,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: ItemCategory.values.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (context, index) {
                          final category = ItemCategory.values[index];
                          final isSelected = selectedCategory == category;
                          return FilterChip(
                            selected: isSelected,
                            avatar: Icon(category.icon, size: 16),
                            label: Text(category.label),
                            onSelected: (_) {
                              ref
                                  .read(feedCategoryFilterProvider.notifier)
                                  .toggleCategory(category);
                            },
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
            itemsAsync.when(
              data: (items) {
                if (items.isEmpty) {
                  return SliverFillRemaining(
                    hasScrollBody: false,
                    child: EmptyStateView(
                      icon: selectedType == ItemType.lost
                          ? Icons.inventory_2_outlined
                          : Icons.check_circle_outline,
                      title: 'No ${selectedType.label.toLowerCase()} items yet',
                      subtitle: 'Try clearing filters or post an item from the Post tab.',
                      actionLabel: 'Post an Item',
                      onAction: () => context.go('/post'),
                    ),
                  );
                }

                return SliverPadding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                  sliver: SliverList.separated(
                    itemCount: items.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, index) {
                      final item = items[index];
                      return ItemCard(
                        item: item,
                        onTap: () => context.push('/item/${item.id}'),
                      );
                    },
                  ),
                );
              },
              loading: () => const SliverFillRemaining(
                hasScrollBody: false,
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (error, _) => SliverFillRemaining(
                hasScrollBody: false,
                child: ErrorStateView(
                  message: error.toString(),
                  onRetry: _refresh,
                ),
              ),
            ),
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 16),
                child: Center(
                  child: Text(
                    'Pull down to refresh',
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ImpactCounterRow extends StatelessWidget {
  const _ImpactCounterRow({required this.counters});
  final ImpactCounters counters;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Expanded(
          child: _CounterTile(
            label: 'Active Lost',
            value: counters.activeLost.toString(),
            icon: Icons.search,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _CounterTile(
            label: 'Active Found',
            value: counters.activeFound.toString(),
            icon: Icons.campaign_outlined,
          ),
        ),
        const SizedBox(width: 8),
        Expanded(
          child: _CounterTile(
            label: 'Reunited',
            value: counters.resolvedTotal.toString(),
            icon: Icons.handshake_outlined,
          ),
        ),
      ],
    );
  }
}

class _CounterTile extends StatelessWidget {
  const _CounterTile({
    required this.label,
    required this.value,
    required this.icon,
  });

  final String label;
  final String value;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
      decoration: BoxDecoration(
        color: colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 15, color: colorScheme.primary),
              const SizedBox(width: 4),
              Text(
                value,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
