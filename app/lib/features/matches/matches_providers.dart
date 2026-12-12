import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../core/models/match_model.dart';
import '../../core/models/notification_model.dart';
import '../../core/supabase/supabase_providers.dart';
import '../feed/feed_providers.dart';
import '../profile/profile_providers.dart';

int countUnreadNotifications(List<AppNotification> notifications) {
  return notifications.where((n) => !n.read).length;
}

enum MatchResolutionErrorKind {
  unauthorized,
  notFound,
  alreadyConfirmed,
  alreadyRejected,
  itemAlreadyResolved,
  stale,
  network,
  unknown,
}

class MatchResolutionException implements Exception {
  const MatchResolutionException({
    required this.kind,
    required this.message,
    this.shouldRefresh = false,
  });

  final MatchResolutionErrorKind kind;
  final String message;
  final bool shouldRefresh;

  @override
  String toString() => message;
}

MatchResolutionException classifyMatchResolutionError(Object error) {
  if (error is MatchResolutionException) return error;

  if (error is AuthException) {
    return const MatchResolutionException(
      kind: MatchResolutionErrorKind.unauthorized,
      message: 'Your session expired. Please sign in again to resolve matches.',
    );
  }

  if (error is PostgrestException) {
    final msg = error.message;
    final upper = msg.toUpperCase();
    final code = (error.code ?? '').toUpperCase();

    if (upper.contains('MATCH_UNAUTHORIZED') ||
        upper.contains('MATCH_FORBIDDEN') ||
        code == '42501') {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.unauthorized,
        message: 'You are not authorized to resolve this match.',
      );
    }
    if (upper.contains('MATCH_NOT_FOUND') || code == 'P0002') {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.notFound,
        message: 'This match is no longer available.',
        shouldRefresh: true,
      );
    }
    if (upper.contains('MATCH_ALREADY_CONFIRMED')) {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.alreadyConfirmed,
        message: 'This match has already been confirmed.',
        shouldRefresh: true,
      );
    }
    if (upper.contains('MATCH_ALREADY_REJECTED')) {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.alreadyRejected,
        message: 'This match has already been rejected.',
        shouldRefresh: true,
      );
    }
    if (upper.contains('MATCH_ITEM_ALREADY_RESOLVED')) {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.itemAlreadyResolved,
        message: 'One of the items in this match has already been resolved.',
        shouldRefresh: true,
      );
    }
    if (upper.contains('MATCH_STALE')) {
      return const MatchResolutionException(
        kind: MatchResolutionErrorKind.stale,
        message: 'This match is no longer eligible because one of the items is no longer active.',
        shouldRefresh: true,
      );
    }

    return MatchResolutionException(
      kind: MatchResolutionErrorKind.unknown,
      message: msg.isNotEmpty
          ? 'Could not update match: $msg'
          : 'Could not update match. Please try again.',
    );
  }

  if (error is SocketException || error is TimeoutException) {
    return const MatchResolutionException(
      kind: MatchResolutionErrorKind.network,
      message: 'Network error while updating match. Please check your connection and try again.',
    );
  }

  final raw = error.toString().toLowerCase();
  if (raw.contains('socketexception') ||
      raw.contains('clientexception') ||
      raw.contains('failed host lookup') ||
      raw.contains('connection') ||
      raw.contains('timed out') ||
      raw.contains('network')) {
    return const MatchResolutionException(
      kind: MatchResolutionErrorKind.network,
      message: 'Network error while updating match. Please check your connection and try again.',
    );
  }

  return const MatchResolutionException(
    kind: MatchResolutionErrorKind.unknown,
    message: 'Could not update match. Please try again.',
  );
}

void invalidateProvidersOnMatchRealtimeChange(
  Ref ref,
  PostgresChangePayload payload,
) {
  ref.invalidate(matchesListProvider);
  ref.invalidate(feedItemsProvider);
  ref.invalidate(impactCountersProvider);
  ref.invalidate(myItemsProvider);

  final rawId = payload.newRecord['id'] ?? payload.oldRecord['id'];
  if (rawId is String && rawId.isNotEmpty) {
    ref.invalidate(matchDetailProvider(rawId));
  }

  final newStatus = payload.newRecord['status'];
  final oldStatus = payload.oldRecord['status'];
  final isStatusChange =
      payload.eventType == PostgresChangeEvent.update &&
      newStatus is String &&
      newStatus != oldStatus;
  if (isStatusChange) {
    final lostItemId =
        payload.newRecord['lost_item_id'] ?? payload.oldRecord['lost_item_id'];
    if (lostItemId is String && lostItemId.isNotEmpty) {
      ref.invalidate(itemDetailProvider(lostItemId));
    }
    final foundItemId =
        payload.newRecord['found_item_id'] ??
        payload.oldRecord['found_item_id'];
    if (foundItemId is String && foundItemId.isNotEmpty) {
      ref.invalidate(itemDetailProvider(foundItemId));
    }
  }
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
        callback: (payload) =>
            invalidateProvidersOnMatchRealtimeChange(ref, payload),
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

class MatchActions {
  const MatchActions(this._ref);
  final Ref _ref;

  Future<MatchResolutionResult> resolveMatch({
    required String matchId,
    required MatchResolutionDecision decision,
  }) async {
    final user = _ref.read(currentUserProvider);
    if (user == null) {
      throw const MatchResolutionException(
        kind: MatchResolutionErrorKind.unauthorized,
        message: 'You must be signed in to resolve this match.',
      );
    }

    final client = _ref.read(supabaseClientProvider);
    try {
      final raw = await client.rpc<dynamic>(
        'resolve_match',
        params: {'p_match_id': matchId, 'p_decision': decision.value},
      );

      if (raw is! Map) {
        throw const MatchResolutionException(
          kind: MatchResolutionErrorKind.unknown,
          message: 'Unexpected response from match resolution service.',
        );
      }

      final payload = raw.map((k, v) => MapEntry(k.toString(), v));
      final result = MatchResolutionResult.fromJson(payload);

      _invalidateAfterResolution(
        matchId: matchId,
        lostItemId: result.lostItemId,
        foundItemId: result.foundItemId,
      );

      return result;
    } catch (error) {
      final classified = classifyMatchResolutionError(error);
      if (classified.shouldRefresh) {
        _invalidateAfterResolution(matchId: matchId);
      }
      throw classified;
    }
  }

  void _invalidateAfterResolution({
    required String matchId,
    String? lostItemId,
    String? foundItemId,
  }) {
    _ref.invalidate(matchDetailProvider(matchId));
    _ref.invalidate(matchesListProvider);
    _ref.invalidate(feedItemsProvider);
    _ref.invalidate(impactCountersProvider);
    _ref.invalidate(myItemsProvider);
    _ref.invalidate(notificationsStreamProvider);
    if (lostItemId != null && lostItemId.isNotEmpty) {
      _ref.invalidate(itemDetailProvider(lostItemId));
    }
    if (foundItemId != null && foundItemId.isNotEmpty) {
      _ref.invalidate(itemDetailProvider(foundItemId));
    }
  }
}

final matchActionsProvider = Provider<MatchActions>((ref) {
  return MatchActions(ref);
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
