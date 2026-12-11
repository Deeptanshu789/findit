import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/match_model.dart';
import '../../core/models/notification_model.dart';
import '../../core/widgets/async_state_view.dart';
import 'matches_providers.dart';

class MatchesScreen extends ConsumerWidget {
  const MatchesScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    ref.watch(matchesRealtimeSyncProvider);
    final matchesAsync = ref.watch(matchesListProvider);
    final unreadCount = ref.watch(unreadNotificationsCountProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('Matches'),
        actions: [
          IconButton(
            tooltip: 'Notifications',
            onPressed: () => _showNotificationsSheet(context),
            icon: Badge.count(
              count: unreadCount,
              isLabelVisible: unreadCount > 0,
              child: const Icon(Icons.notifications_outlined),
            ),
          ),
          IconButton(
            tooltip: 'Refresh matches',
            onPressed: () {
              ref.invalidate(matchesListProvider);
              ref.invalidate(notificationsStreamProvider);
            },
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(matchesListProvider);
          ref.invalidate(notificationsStreamProvider);
          await ref.read(matchesListProvider.future);
        },
        child: matchesAsync.when(
          data: (matches) {
            if (matches.isEmpty) {
              return ListView(
                physics: const AlwaysScrollableScrollPhysics(),
                padding: const EdgeInsets.all(16),
                children: [
                  if (unreadCount > 0) ...[
                    _UnreadNotificationsBanner(
                      unreadCount: unreadCount,
                      onTap: () => _showNotificationsSheet(context),
                    ),
                    const SizedBox(height: 16),
                  ] else
                    const SizedBox(height: 100),
                  const EmptyStateView(
                    icon: Icons.compare_arrows_rounded,
                    title: 'No matches yet',
                    subtitle: 'When FindIt finds a likely lost & found pair, it will appear here automatically.',
                  ),
                ],
              );
            }

            return ListView.separated(
              padding: const EdgeInsets.all(16),
              itemCount: matches.length + (unreadCount > 0 ? 1 : 0),
              separatorBuilder: (_, _) => const SizedBox(height: 12),
              itemBuilder: (context, index) {
                if (unreadCount > 0 && index == 0) {
                  return _UnreadNotificationsBanner(
                    unreadCount: unreadCount,
                    onTap: () => _showNotificationsSheet(context),
                  );
                }
                final match = matches[unreadCount > 0 ? index - 1 : index];
                return _MatchCard(
                  match: match,
                  onTap: () => context.push('/match/${match.id}'),
                );
              },
            );
          },
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => ErrorStateView(
            message: error.toString(),
            onRetry: () => ref.invalidate(matchesListProvider),
          ),
        ),
      ),
    );
  }

  Future<void> _showNotificationsSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => const _NotificationsSheet(),
    );
  }
}

class _UnreadNotificationsBanner extends StatelessWidget {
  const _UnreadNotificationsBanner({
    required this.unreadCount,
    required this.onTap,
  });

  final int unreadCount;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final label = unreadCount == 1
        ? '1 unread match notification'
        : '$unreadCount unread match notifications';

    return Card(
      color: colorScheme.secondaryContainer,
      child: ListTile(
        onTap: onTap,
        leading: Icon(
          Icons.notifications_active_outlined,
          color: colorScheme.onSecondaryContainer,
        ),
        title: Text(
          label,
          style: theme.textTheme.titleSmall?.copyWith(
            color: colorScheme.onSecondaryContainer,
            fontWeight: FontWeight.w600,
          ),
        ),
        subtitle: Text(
          'Tap to review and mark as read',
          style: theme.textTheme.bodySmall?.copyWith(
            color: colorScheme.onSecondaryContainer,
          ),
        ),
        trailing: Icon(
          Icons.chevron_right,
          color: colorScheme.onSecondaryContainer,
        ),
      ),
    );
  }
}

class _NotificationsSheet extends ConsumerWidget {
  const _NotificationsSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final notificationsAsync = ref.watch(notificationsStreamProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.65,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 12, 8),
              child: Row(
                children: [
                  Text(
                    'Notifications',
                    style: theme.textTheme.titleLarge?.copyWith(
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const Spacer(),
                  if ((notificationsAsync.value ?? const []).any(
                    (n) => !n.read,
                  ))
                    TextButton.icon(
                      onPressed: () async {
                        final items =
                            notificationsAsync.value ??
                            const <AppNotification>[];
                        try {
                          await ref
                              .read(notificationActionsProvider)
                              .markAllAsRead(items);
                        } catch (e) {
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  'Failed to mark notifications read: $e',
                                ),
                              ),
                            );
                          }
                        }
                      },
                      icon: const Icon(Icons.done_all, size: 18),
                      label: const Text('Mark all read'),
                    ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: notificationsAsync.when(
                data: (notifications) {
                  if (notifications.isEmpty) {
                    return const EmptyStateView(
                      icon: Icons.notifications_none_outlined,
                      title: 'No notifications yet',
                      subtitle: 'You will be notified here whenever a new potential match is created.',
                    );
                  }

                  return ListView.separated(
                    padding: const EdgeInsets.all(12),
                    itemCount: notifications.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final notification = notifications[index];
                      return Card(
                        color: notification.read
                            ? null
                            : colorScheme.primaryContainer.withValues(
                                alpha: 0.35,
                              ),
                        child: ListTile(
                          leading: Icon(
                            notification.read
                                ? Icons.notifications_none
                                : Icons.notifications_active,
                            color: notification.read
                                ? colorScheme.onSurfaceVariant
                                : colorScheme.primary,
                          ),
                          title: Text(
                            notification.title,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: notification.read
                                  ? FontWeight.w500
                                  : FontWeight.bold,
                            ),
                          ),
                          subtitle: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              if (notification.body.isNotEmpty) ...[
                                const SizedBox(height: 2),
                                Text(notification.body),
                              ],
                              const SizedBox(height: 4),
                              Text(
                                DateFormat.MMMd().add_jm().format(
                                  notification.createdAt.toLocal(),
                                ),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colorScheme.outline,
                                ),
                              ),
                            ],
                          ),
                          trailing: notification.read
                              ? null
                              : Container(
                                  width: 10,
                                  height: 10,
                                  decoration: BoxDecoration(
                                    color: colorScheme.primary,
                                    shape: BoxShape.circle,
                                  ),
                                ),
                          onTap: () async {
                            final matchId = notification.matchId;
                            if (!notification.read) {
                              try {
                                await ref
                                    .read(notificationActionsProvider)
                                    .markAsRead(notification.id);
                              } catch (_) {
                                // Best-effort read state update before navigation.
                              }
                            }
                            if (context.mounted) {
                              Navigator.of(context).pop();
                              if (matchId != null && matchId.isNotEmpty) {
                                context.push('/match/$matchId');
                              }
                            }
                          },
                        ),
                      );
                    },
                  );
                },
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (error, _) => ErrorStateView(
                  message: error.toString(),
                  onRetry: () => ref.invalidate(notificationsStreamProvider),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MatchCard extends StatelessWidget {
  const _MatchCard({required this.match, required this.onTap});

  final MatchModel match;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final lostTitle = match.lostItem?.title ?? 'Lost item';
    final foundTitle = match.foundItem?.title ?? 'Found item';

    return Card(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(20),
                    ),
                    child: Text(
                      '${match.scorePercent}% Match',
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: colorScheme.onPrimaryContainer,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Chip(
                    label: Text(match.status.label),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  const Spacer(),
                  const Icon(Icons.chevron_right),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                '$lostTitle  ↔  $foundTitle',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (match.reason.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  match.reason,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
              const SizedBox(height: 8),
              Text(
                DateFormat.MMMd().add_jm().format(match.createdAt.toLocal()),
                style: theme.textTheme.labelSmall?.copyWith(
                  color: colorScheme.outline,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
