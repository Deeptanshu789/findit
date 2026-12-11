import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../core/models/item_model.dart';
import '../../core/supabase/supabase_providers.dart';
import '../../core/utils/ocr_masking.dart';
import '../../core/widgets/async_state_view.dart';
import '../../core/widgets/signed_item_image.dart';
import '../matches/matches_providers.dart';
import '../profile/profile_providers.dart';
import 'feed_providers.dart';

class ItemDetailScreen extends ConsumerWidget {
  const ItemDetailScreen({super.key, required this.itemId});

  final String itemId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final itemAsync = ref.watch(itemDetailProvider(itemId));
    final currentUser = ref.watch(currentUserProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('Item Details')),
      body: itemAsync.when(
        data: (item) {
          if (item == null) {
            return const EmptyStateView(
              icon: Icons.search_off,
              title: 'Item not found',
              subtitle: 'This item may have been removed or is unavailable.',
            );
          }

          final isOwner = currentUser?.id == item.ownerId;
          final theme = Theme.of(context);
          final colorScheme = theme.colorScheme;
          final ai = item.ai;

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(16),
                child: SignedItemImage(imagePath: item.imagePath, height: 260),
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(
                    label: Text(item.type.label.toUpperCase()),
                    backgroundColor: item.type == ItemType.lost
                        ? colorScheme.errorContainer
                        : colorScheme.primaryContainer,
                  ),
                  Chip(label: Text(item.status.label)),
                  Chip(
                    avatar: Icon(item.category.icon, size: 16),
                    label: Text(item.category.label),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                item.title,
                style: theme.textTheme.headlineSmall?.copyWith(
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),
              if (item.locationText.isNotEmpty)
                Row(
                  children: [
                    const Icon(Icons.place_outlined, size: 18),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        item.locationText,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
              const SizedBox(height: 4),
              Text(
                'Posted ${DateFormat.yMMMd().add_jm().format(item.createdAt.toLocal())}',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: colorScheme.onSurfaceVariant,
                ),
              ),
              if (item.note.isNotEmpty) ...[
                const SizedBox(height: 16),
                Text(
                  'Owner Note',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(item.note, style: theme.textTheme.bodyMedium),
              ],
              if (ai != null) ...[
                const SizedBox(height: 20),
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Icon(
                              Icons.auto_awesome,
                              size: 18,
                              color: colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Text(
                              'Item Analysis',
                              style: theme.textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        if (ai.description.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Text(
                            ai.description,
                            style: theme.textTheme.bodyMedium,
                          ),
                        ],
                        if (ai.brand != null) ...[
                          const SizedBox(height: 10),
                          Text(
                            'Brand: ${ai.brand}',
                            style: theme.textTheme.bodyMedium,
                          ),
                        ],
                        if (ai.colors.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: ai.colors
                                .map((c) => Chip(label: Text(c)))
                                .toList(),
                          ),
                        ],
                        if (ai.labels.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: ai.labels
                                .map(
                                  (l) => Chip(
                                    label: Text(
                                      '${l.label} (${(l.confidence * 100).round()}%)',
                                    ),
                                  ),
                                )
                                .toList(),
                          ),
                        ] else if (ai.features.isNotEmpty) ...[
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: ai.features
                                .map((f) => Chip(label: Text(f)))
                                .toList(),
                          ),
                        ],
                        if (ai.ocrText != null) ...[
                          const SizedBox(height: 12),
                          Text(
                            ai.containsId
                                ? 'Detected Label (Masked for Privacy)'
                                : 'Detected Text',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                          ),
                          const SizedBox(height: 4),
                          SelectableText(
                            formatSafeOcrText(
                              ai.ocrText!,
                              containsId: ai.containsId,
                            ),
                            style: theme.textTheme.bodySmall,
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              ],
              if (isOwner &&
                  (item.status == ItemStatus.failed ||
                      item.status == ItemStatus.processing)) ...[
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: () => _retryAnalysis(context, ref, item),
                  icon: const Icon(Icons.auto_awesome),
                  label: Text(
                    item.status == ItemStatus.failed
                        ? 'Retry Analysis'
                        : 'Run Analysis',
                  ),
                ),
              ],
              if (isOwner && item.status == ItemStatus.analyzed) ...[
                const SizedBox(height: 16),
                Card(
                  color: item.isMatchingFailed
                      ? colorScheme.errorContainer.withValues(alpha: 0.45)
                      : colorScheme.secondaryContainer.withValues(alpha: 0.5),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            Icon(
                              item.isMatchingFailed
                                  ? Icons.warning_amber_rounded
                                  : Icons.sync,
                              color: item.isMatchingFailed
                                  ? colorScheme.error
                                  : colorScheme.primary,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                item.isMatchingFailed
                                    ? 'Matching Needs Retry'
                                    : 'Matching in Progress',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        Text(
                          item.isMatchingFailed
                              ? 'Automatic matching failed (${item.matchErrorCode ?? 'MATCH_FAILED'}). Retry matching to activate this item in the feed.'
                              : 'This item has been analyzed and is queued for automatic matching before going live.',
                          style: theme.textTheme.bodySmall,
                        ),
                        const SizedBox(height: 10),
                        FilledButton.icon(
                          onPressed: () => _retryMatching(context, ref, item),
                          icon: const Icon(Icons.compare_arrows),
                          label: Text(
                            item.isMatchingFailed
                                ? 'Retry Matching'
                                : 'Run Matching Now',
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (isOwner) ...[
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _showEditDialog(context, ref, item),
                        icon: const Icon(Icons.edit_outlined),
                        label: const Text('Edit Details'),
                      ),
                    ),
                    if (item.status != ItemStatus.resolved) ...[
                      const SizedBox(width: 12),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => _deleteItem(context, ref, item),
                          icon: Icon(
                            Icons.delete_outline,
                            color: colorScheme.error,
                          ),
                          label: Text(
                            'Delete',
                            style: TextStyle(color: colorScheme.error),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => ErrorStateView(
          message: error.toString(),
          onRetry: () => ref.invalidate(itemDetailProvider(itemId)),
        ),
      ),
    );
  }

  Future<void> _showEditDialog(
    BuildContext context,
    WidgetRef ref,
    ItemModel item,
  ) async {
    final titleCtrl = TextEditingController(text: item.title);
    final locationCtrl = TextEditingController(text: item.locationText);
    final noteCtrl = TextEditingController(text: item.note);

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Edit Item'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              TextField(
                controller: titleCtrl,
                decoration: const InputDecoration(labelText: 'Title'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: locationCtrl,
                decoration: const InputDecoration(labelText: 'Location'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: noteCtrl,
                maxLines: 3,
                decoration: const InputDecoration(labelText: 'Note'),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Save'),
          ),
        ],
      ),
    );

    if (saved == true) {
      try {
        final client = ref.read(supabaseClientProvider);
        await client
            .from('items')
            .update({
              'title': titleCtrl.text.trim(),
              'location_text': locationCtrl.text.trim(),
              'note': noteCtrl.text.trim(),
            })
            .eq('id', item.id);
        ref.invalidate(itemDetailProvider(item.id));
        ref.invalidate(feedItemsProvider);
        ref.invalidate(myItemsProvider);
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Failed to update item: $e')));
        }
      }
    }
  }

  Future<void> _deleteItem(
    BuildContext context,
    WidgetRef ref,
    ItemModel item,
  ) async {
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete item?'),
        content: const Text('This removes your posted item permanently.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirm == true) {
      try {
        final client = ref.read(supabaseClientProvider);
        await client.from('items').delete().eq('id', item.id);
        ref.invalidate(feedItemsProvider);
        ref.invalidate(myItemsProvider);
        ref.invalidate(impactCountersProvider);
        if (context.mounted) context.pop();
      } catch (e) {
        if (context.mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('Failed to delete item: $e')));
        }
      }
    }
  }

  Future<void> _retryAnalysis(
    BuildContext context,
    WidgetRef ref,
    ItemModel item,
  ) async {
    try {
      final client = ref.read(supabaseClientProvider);
      final response = await client.functions.invoke(
        'analyze-item',
        body: {'itemId': item.id},
      );
      ref.invalidate(itemDetailProvider(item.id));
      ref.invalidate(feedItemsProvider);
      ref.invalidate(myItemsProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              response.status >= 400
                  ? 'Analysis service returned HTTP ${response.status}. Try again later.'
                  : 'Item analysis requested.',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not reach analysis service: $e')),
        );
      }
    }
  }

  Future<void> _retryMatching(
    BuildContext context,
    WidgetRef ref,
    ItemModel item,
  ) async {
    try {
      final response = await ref
          .read(notificationActionsProvider)
          .retryItemMatching(item.id);
      ref.invalidate(itemDetailProvider(item.id));
      ref.invalidate(feedItemsProvider);
      ref.invalidate(myItemsProvider);
      ref.invalidate(matchesListProvider);
      ref.invalidate(impactCountersProvider);
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              response.status >= 400
                  ? 'Matching service returned HTTP ${response.status}. Try again later.'
                  : 'Matching completed and item status updated.',
            ),
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Could not reach matching service: $e')),
        );
      }
    }
  }
}
