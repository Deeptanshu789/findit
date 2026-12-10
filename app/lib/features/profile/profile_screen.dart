import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../core/supabase/supabase_providers.dart';
import '../../core/widgets/async_state_view.dart';
import '../auth/auth_controller.dart';
import '../feed/item_card.dart';
import 'profile_providers.dart';

class ProfileScreen extends ConsumerWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final user = ref.watch(currentUserProvider);
    final profileAsync = ref.watch(myProfileProvider);
    final myItemsAsync = ref.watch(myItemsProvider);
    final authLoading = ref.watch(authControllerProvider).isLoading;
    final theme = Theme.of(context);

    final displayName =
        profileAsync.value?['display_name'] as String? ??
        user?.email?.split('@').first ??
        'Campus User';

    return Scaffold(
      appBar: AppBar(
        title: const Text('Profile'),
        actions: [
          IconButton(
            tooltip: 'Sign out',
            onPressed: authLoading
                ? null
                : () => ref.read(authControllerProvider.notifier).signOut(),
            icon: const Icon(Icons.logout),
          ),
        ],
      ),
      body: RefreshIndicator(
        onRefresh: () async {
          ref.invalidate(myProfileProvider);
          ref.invalidate(myItemsProvider);
          await Future.wait([
            ref.read(myProfileProvider.future),
            ref.read(myItemsProvider.future),
          ]);
        },
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            Card(
              child: ListTile(
                leading: CircleAvatar(
                  child: Text(
                    displayName.isNotEmpty ? displayName[0].toUpperCase() : '?',
                  ),
                ),
                title: Text(
                  displayName,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                subtitle: Text(user?.email ?? ''),
                trailing: TextButton(
                  onPressed: authLoading
                      ? null
                      : () =>
                            ref.read(authControllerProvider.notifier).signOut(),
                  child: const Text('Sign Out'),
                ),
              ),
            ),
            const SizedBox(height: 20),
            Text(
              'My Posted Items',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 12),
            myItemsAsync.when(
              data: (items) {
                if (items.isEmpty) {
                  return EmptyStateView(
                    icon: Icons.inbox_outlined,
                    title: 'No posted items',
                    subtitle: 'Items you report as lost or found appear here.',
                    actionLabel: 'Post an Item',
                    onAction: () => context.go('/post'),
                  );
                }
                return Column(
                  children: [
                    for (final item in items) ...[
                      ItemCard(
                        item: item,
                        showStatusBadge: true,
                        onTap: () => context.push('/item/${item.id}'),
                      ),
                      const SizedBox(height: 12),
                    ],
                  ],
                );
              },
              loading: () => const Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              ),
              error: (error, _) => ErrorStateView(
                message: error.toString(),
                onRetry: () => ref.invalidate(myItemsProvider),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
