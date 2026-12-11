import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/models/match_model.dart';
import '../../core/models/notification_model.dart';
import '../../core/supabase/supabase_providers.dart';

int countUnreadNotifications(List<AppNotification> notifications) {
  return notifications.where((n) => !n.read).length;
}

final Provider<void> matchesRealtimeSyncProvider = Provider<void>((ref) {
  final user = ref.watch(currentUserProvider);
  if (user == null) return;

  final client = ref.watch(supabaseClientProvider);
  final channel = client.channel('matches-live-${user.id}');

  channel
      .onPostgresChanges(
        event: PostgresChangeEvent.all,
        schema: 'public',
        table: 'matches',
        callback: (payload) {
          ref.invalidate(matchesListProvider);
          final rawId = payload.newRecord['id'] ?? payload.oldRecord['id'];
          if (rawId is String && rawId.isNotEmpty) {
            ref.invalidate(matchDetailProvider(rawId));
          }
        },
      )
      .subscribe();

  ref.onDispose(() {
    client.removeChannel(channel);
  });
});

final FutureProvider<List<MatchModel>> matchesListProvider =
    FutureProvider<List<MatchModel>>((ref) async {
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
  final user = ref.watch(currentUserProvider);
  if (user == null) return null;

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

final notificationsStreamProvider = StreamProvider<List<AppNotification>>((
  ref,
) {
  final user = ref.watch(currentUserProvider);
  if (user == null) {
    return Stream.value(const <AppNotification>[]);
  }

  final client = ref.watch(supabaseClientProvider);
  return client
      .from('notifications')
      .stream(primaryKey: ['id'])
      .eq('user_id', user.id)
      .order('created_at', ascending: false)
      .map(
        (rows) => rows.map((json) => AppNotification.fromJson(json)).toList(),
      );
});

final unreadNotificationsCountProvider = Provider<int>((ref) {
  final notifications =
      ref.watch(notificationsStreamProvider).value ?? const <AppNotification>[];
  return countUnreadNotifications(notifications);
});

class NotificationActions {
  const NotificationActions(this._ref);
  final Ref _ref;

  Future<void> markAsRead(String notificationId) async {
    final user = _ref.read(currentUserProvider);
    if (user == null) return;
    final client = _ref.read(supabaseClientProvider);
    await client
        .from('notifications')
        .update({'read': true})
        .eq('id', notificationId)
        .eq('user_id', user.id);
    _ref.invalidate(notificationsStreamProvider);
  }

  Future<void> markAllAsRead(List<AppNotification> notifications) async {
    final user = _ref.read(currentUserProvider);
    if (user == null) return;
    final unreadIds = notifications
        .where((n) => !n.read)
        .map((n) => n.id)
        .toList();
    if (unreadIds.isEmpty) return;

    final client = _ref.read(supabaseClientProvider);
    await client
        .from('notifications')
        .update({'read': true})
        .inFilter('id', unreadIds)
        .eq('user_id', user.id);
    _ref.invalidate(notificationsStreamProvider);
  }

  Future<FunctionResponse> retryItemMatching(String itemId) async {
    final client = _ref.read(supabaseClientProvider);
    return client.functions.invoke(
      'match-item',
      body: {'itemId': itemId, 'source': 'flutter_owner_retry'},
    );
  }
}

final notificationActionsProvider = Provider<NotificationActions>((ref) {
  return NotificationActions(ref);
});
