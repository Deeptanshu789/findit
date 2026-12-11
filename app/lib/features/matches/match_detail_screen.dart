import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models/item_model.dart';
import '../../core/models/match_model.dart';
import '../../core/widgets/async_state_view.dart';
import '../../core/widgets/signed_item_image.dart';
import 'matches_providers.dart';

class MatchDetailScreen extends ConsumerWidget {
  const MatchDetailScreen({super.key, required this.matchId});

  final String matchId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(matchesRealtimeSyncProvider);
    final matchAsync = ref.watch(matchDetailProvider(matchId));

    return Scaffold(
      appBar: AppBar(title: const Text('Match Details')),
      body: matchAsync.when(
        data: (match) {
          if (match == null) {
            return const EmptyStateView(
              icon: Icons.compare_arrows_rounded,
              title: 'Match not found',
              subtitle: 'This match is unavailable or you do not have access.',
            );
          }

          final theme = Theme.of(context);
          final colorScheme = theme.colorScheme;

          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                color: colorScheme.primaryContainer.withValues(alpha: 0.45),
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Text(
                            '${match.scorePercent}% Match',
                            style: theme.textTheme.headlineSmall?.copyWith(
                              fontWeight: FontWeight.bold,
                              color: colorScheme.primary,
                            ),
                          ),
                          const Spacer(),
                          Chip(label: Text(match.status.label)),
                        ],
                      ),
                      if (match.reason.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(match.reason, style: theme.textTheme.bodyMedium),
                      ],
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
              if (match.lostItem != null)
                _MatchedItemSection(
                  heading: 'Lost Item',
                  item: match.lostItem!,
                  onTap: () => context.push('/item/${match.lostItem!.id}'),
                ),
              const SizedBox(height: 12),
              if (match.foundItem != null)
                _MatchedItemSection(
                  heading: 'Found Item',
                  item: match.foundItem!,
                  onTap: () => context.push('/item/${match.foundItem!.id}'),
                ),
              if (match.status == MatchStatus.pending) ...[
                const SizedBox(height: 20),
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Match resolution RPC will be wired in Step 7.',
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.close),
                        label: const Text('Not a Match'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: () {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Match resolution RPC will be wired in Step 7.',
                              ),
                            ),
                          );
                        },
                        icon: const Icon(Icons.check),
                        label: const Text('Confirm Match'),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => ErrorStateView(
          message: error.toString(),
          onRetry: () => ref.invalidate(matchDetailProvider(matchId)),
        ),
      ),
    );
  }
}

class _MatchedItemSection extends StatelessWidget {
  const _MatchedItemSection({
    required this.heading,
    required this.item,
    required this.onTap,
  });

  final String heading;
  final ItemModel item;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Card(
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SignedItemImage(imagePath: item.imagePath, height: 150),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    heading,
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.primary,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    item.title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (item.locationText.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      item.locationText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
