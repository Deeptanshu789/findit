import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/models/item_model.dart';
import '../../core/models/match_model.dart';
import '../../core/widgets/async_state_view.dart';
import '../../core/widgets/signed_item_image.dart';
import 'matches_providers.dart';

class MatchDetailScreen extends ConsumerStatefulWidget {
  const MatchDetailScreen({super.key, required this.matchId});

  final String matchId;

  @override
  ConsumerState<MatchDetailScreen> createState() => _MatchDetailScreenState();
}

class _MatchDetailScreenState extends ConsumerState<MatchDetailScreen> {
  MatchResolutionDecision? _submittingDecision;
  MatchResolutionResult? _resolvedResult;
  String? _errorMessage;
  String? _successMessage;

  Future<void> _resolveMatch(MatchResolutionDecision decision) async {
    if (_submittingDecision != null) return;

    setState(() {
      _submittingDecision = decision;
      _errorMessage = null;
      _successMessage = null;
    });

    try {
      final result = await ref
          .read(matchActionsProvider)
          .resolveMatch(matchId: widget.matchId, decision: decision);
      if (!mounted) return;

      final successText = switch ((result.status, result.alreadyResolved)) {
        (MatchStatus.confirmed, true) => 'This match was already confirmed.',
        (MatchStatus.confirmed, false) =>
          'Match confirmed! Both items are now marked as resolved.',
        (MatchStatus.rejected, true) => 'This match was already dismissed.',
        (MatchStatus.rejected, false) => 'Match marked as not a match.',
        _ => 'Match updated.',
      };

      setState(() {
        _submittingDecision = null;
        _resolvedResult = result;
        _successMessage = successText;
      });

      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(successText)));
    } catch (error) {
      if (!mounted) return;
      final classified = classifyMatchResolutionError(error);

      setState(() {
        _submittingDecision = null;
        _errorMessage = classified.message;
      });

      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(classified.message)));
    }
  }

  MatchModel _applyLocalResolution(MatchModel match) {
    final res = _resolvedResult;
    if (res == null || res.matchId != match.id) return match;

    ItemModel? updateItemStatus(ItemModel? item, ItemStatus status) {
      if (item == null) return null;
      return ItemModel(
        id: item.id,
        ownerId: item.ownerId,
        type: item.type,
        title: item.title,
        note: item.note,
        locationText: item.locationText,
        imagePath: item.imagePath,
        status: status,
        createdAt: item.createdAt,
        updatedAt: item.updatedAt,
        ai: item.ai,
        errorCode: item.errorCode,
        matchStatus: item.matchStatus,
        matchErrorCode: item.matchErrorCode,
      );
    }

    return match.copyWith(
      status: res.status,
      lostItem: updateItemStatus(match.lostItem, res.lostItemStatus),
      foundItem: updateItemStatus(match.foundItem, res.foundItemStatus),
    );
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(matchesRealtimeSyncProvider);
    final matchAsync = ref.watch(matchDetailProvider(widget.matchId));

    return Scaffold(
      appBar: AppBar(title: const Text('Match Details')),
      body: matchAsync.when(
        data: (rawMatch) {
          if (rawMatch == null) {
            return const EmptyStateView(
              icon: Icons.compare_arrows_rounded,
              title: 'Match not found',
              subtitle: 'This match is unavailable or you do not have access.',
            );
          }

          final match = _applyLocalResolution(rawMatch);
          final theme = Theme.of(context);
          final colorScheme = theme.colorScheme;
          final isSubmitting = _submittingDecision != null;

          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 88),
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
              if (_errorMessage != null) ...[
                const SizedBox(height: 16),
                Card(
                  color: colorScheme.errorContainer,
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.error_outline,
                          color: colorScheme.onErrorContainer,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(
                            _errorMessage!,
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colorScheme.onErrorContainer,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              if (match.status == MatchStatus.pending) ...[
                const SizedBox(height: 20),
                if (isSubmitting) ...[
                  const LinearProgressIndicator(),
                  const SizedBox(height: 12),
                ],
                Row(
                  children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: isSubmitting
                            ? null
                            : () => _resolveMatch(
                                MatchResolutionDecision.rejected,
                              ),
                        icon:
                            _submittingDecision ==
                                MatchResolutionDecision.rejected
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.close),
                        label: Text(
                          _submittingDecision ==
                                  MatchResolutionDecision.rejected
                              ? 'Updating...'
                              : 'Not a Match',
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: FilledButton.icon(
                        onPressed: isSubmitting
                            ? null
                            : () => _resolveMatch(
                                MatchResolutionDecision.confirmed,
                              ),
                        icon:
                            _submittingDecision ==
                                MatchResolutionDecision.confirmed
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.check),
                        label: Text(
                          _submittingDecision ==
                                  MatchResolutionDecision.confirmed
                              ? 'Confirming...'
                              : 'Confirm Match',
                        ),
                      ),
                    ),
                  ],
                ),
              ] else ...[
                const SizedBox(height: 20),
                _ResolutionStatusBanner(
                  status: match.status,
                  customMessage: _successMessage,
                ),
              ],
            ],
          );
        },
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (error, _) => ErrorStateView(
          message: error.toString(),
          onRetry: () => ref.invalidate(matchDetailProvider(widget.matchId)),
        ),
      ),
    );
  }
}

class _ResolutionStatusBanner extends StatelessWidget {
  const _ResolutionStatusBanner({required this.status, this.customMessage});

  final MatchStatus status;
  final String? customMessage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isConfirmed = status == MatchStatus.confirmed;

    final title = isConfirmed ? 'Match Confirmed' : 'Not a Match';
    final subtitle =
        customMessage ??
        (isConfirmed
            ? 'Both lost and found items have been marked as resolved.'
            : 'This suggested match has been dismissed.');

    return Card(
      color: isConfirmed
          ? colorScheme.primaryContainer.withValues(alpha: 0.65)
          : colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Row(
          children: [
            Icon(
              isConfirmed ? Icons.check_circle_outline : Icons.block_outlined,
              color: isConfirmed
                  ? colorScheme.primary
                  : colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(subtitle, style: theme.textTheme.bodySmall),
                ],
              ),
            ),
          ],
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
                  Row(
                    children: [
                      Text(
                        heading,
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: theme.colorScheme.primary,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      Chip(
                        label: Text(item.status.label),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ],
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
