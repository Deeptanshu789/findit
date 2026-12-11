import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'package:findit/core/constants/categories.dart';
import 'package:findit/core/models/item_model.dart';
import 'package:findit/core/models/match_model.dart';
import 'package:findit/core/models/notification_model.dart';
import 'package:findit/core/supabase/supabase_providers.dart';
import 'package:findit/features/feed/feed_providers.dart';
import 'package:findit/features/feed/item_detail_screen.dart';
import 'package:findit/features/matches/matches_providers.dart';
import 'package:findit/features/matches/matches_screen.dart';
import 'package:findit/features/post/post_controller.dart';
import 'package:findit/features/post/post_screen.dart';

class _FakePostController extends PostController {
  _FakePostController(this._initial);
  final PostFlowState _initial;

  @override
  PostFlowState build() => _initial;
}

class _FakeNotificationActions implements NotificationActions {
  final List<String> markedReadIds = [];
  bool markAllCalled = false;
  final List<String> retriedItemIds = [];

  @override
  Future<void> markAsRead(String notificationId) async {
    markedReadIds.add(notificationId);
  }

  @override
  Future<void> markAllAsRead(List<AppNotification> notifications) async {
    markAllCalled = true;
  }

  @override
  Future<FunctionResponse> retryItemMatching(String itemId) async {
    retriedItemIds.add(itemId);
    return FunctionResponse(
      status: 200,
      data: {'ok': true, 'status': 'active'},
    );
  }
}

User _fakeUser(String id) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: '2026-12-10T10:00:00Z',
  );
}

ItemModel _sampleItem({
  String id = 'item-1',
  String ownerId = 'user-1',
  ItemType type = ItemType.lost,
  ItemStatus status = ItemStatus.analyzed,
  String? matchStatus,
  String? matchErrorCode,
}) {
  return ItemModel(
    id: id,
    ownerId: ownerId,
    type: type,
    title: 'Black HydroFlask Bottle',
    note: 'Left near 2nd floor desk',
    locationText: 'Central Library',
    imagePath: '$ownerId/$id.jpg',
    status: status,
    createdAt: DateTime.utc(2026, 12, 11, 10),
    updatedAt: DateTime.utc(2026, 12, 11, 10),
    matchStatus: matchStatus,
    matchErrorCode: matchErrorCode,
    ai: const ItemAiData(
      isValidItem: true,
      category: ItemCategory.bottle,
      colors: ['black'],
      features: ['Water bottle'],
      description: 'On-device labels: Water bottle',
      ocrProvider: 'ocr_space',
      visionProvider: 'mlkit_on_device',
    ),
  );
}

void main() {
  group('Step 5 domain models and notification counters', () {
    test('ItemModel parses matchStatus and matchErrorCode safely', () {
      final failed = ItemModel.fromJson({
        'id': 'item-1',
        'owner_id': 'user-1',
        'type': 'lost',
        'title': 'Wallet',
        'note': '',
        'location_text': 'Cafe',
        'image_path': 'user-1/item-1.jpg',
        'status': 'analyzed',
        'match_status': 'failed',
        'match_error_code': 'MATCH_RPC_FAILED',
        'created_at': '2026-12-11T10:00:00Z',
        'updated_at': '2026-12-11T10:01:00Z',
      });

      expect(failed.status, ItemStatus.analyzed);
      expect(failed.matchStatus, 'failed');
      expect(failed.matchErrorCode, 'MATCH_RPC_FAILED');
      expect(failed.isMatchingFailed, isTrue);

      final defaultItem = ItemModel.fromJson({
        'id': 'item-2',
        'owner_id': 'user-1',
        'type': 'found',
        'title': 'Keys',
        'created_at': '2026-12-11T10:00:00Z',
      });

      expect(defaultItem.matchStatus, isNull);
      expect(defaultItem.matchErrorCode, isNull);
      expect(defaultItem.isMatchingFailed, isFalse);
    });

    test(
      'MatchModel clamps scorePercent and AppNotification copyWith works',
      () {
        final match = MatchModel.fromJson({
          'id': 'match-1',
          'lost_item_id': 'l-1',
          'found_item_id': 'f-1',
          'score': 1.25,
          'reason': 'Strong text, category, and color similarity',
          'status': 'pending',
          'participants': ['u1', 'u2'],
          'created_at': '2026-12-11T10:00:00Z',
        });

        expect(match.scorePercent, 100);

        final notification = AppNotification.fromJson({
          'id': 'notif-1',
          'user_id': 'u1',
          'match_id': 'match-1',
          'title': 'Possible match found',
          'body': 'Black HydroFlask (86% similarity).',
          'read': false,
          'created_at': '2026-12-11T10:05:00Z',
        });

        expect(notification.read, isFalse);
        expect(notification.copyWith(read: true).read, isTrue);
        expect(
          countUnreadNotifications([
            notification,
            notification.copyWith(read: true),
          ]),
          1,
        );
      },
    );

    test(
      'unreadNotificationsCountProvider updates from live notification stream',
      () async {
        final controller = StreamController<List<AppNotification>>();
        addTearDown(controller.close);

        final container = ProviderContainer(
          overrides: [
            notificationsStreamProvider.overrideWith((_) => controller.stream),
          ],
        );
        addTearDown(container.dispose);

        final sub = container.listen(
          unreadNotificationsCountProvider,
          (_, _) {},
          fireImmediately: true,
        );
        addTearDown(sub.close);

        expect(sub.read(), 0);

        final n1 = AppNotification(
          id: 'n1',
          userId: 'u1',
          matchId: 'm1',
          title: 'Possible match found',
          body: 'Black bottle (80% similarity).',
          read: false,
          createdAt: DateTime.utc(2026, 12, 11, 10),
        );
        final n2 = AppNotification(
          id: 'n2',
          userId: 'u1',
          matchId: 'm2',
          title: 'Possible match found',
          body: 'Blue wallet (72% similarity).',
          read: false,
          createdAt: DateTime.utc(2026, 12, 11, 11),
        );

        controller.add([n1, n2]);
        await Future<void>.delayed(Duration.zero);
        expect(sub.read(), 2);

        controller.add([n1.copyWith(read: true), n2]);
        await Future<void>.delayed(Duration.zero);
        expect(sub.read(), 1);
      },
    );
  });

  group('MatchesScreen and Notifications UI', () {
    testWidgets(
      'shows unread badge, match cards, and marks all notifications read',
      (tester) async {
        final fakeActions = _FakeNotificationActions();
        final match = MatchModel(
          id: 'match-1',
          lostItemId: 'l-1',
          foundItemId: 'f-1',
          score: 0.85,
          reason: 'Strong title, category, and color similarity',
          status: MatchStatus.pending,
          participants: const ['user-1', 'user-2'],
          createdAt: DateTime.utc(2026, 12, 11, 12),
          lostItem: _sampleItem(
            id: 'l-1',
            ownerId: 'user-1',
            status: ItemStatus.active,
          ),
          foundItem: _sampleItem(
            id: 'f-1',
            ownerId: 'user-2',
            type: ItemType.found,
            status: ItemStatus.active,
          ),
        );

        final notifications = [
          AppNotification(
            id: 'n-1',
            userId: 'user-1',
            matchId: 'match-1',
            title: 'Possible match found',
            body: 'Black HydroFlask Bottle (85% similarity).',
            read: false,
            createdAt: DateTime.utc(2026, 12, 11, 12, 1),
          ),
        ];

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              matchesRealtimeSyncProvider.overrideWithValue(null),
              matchesListProvider.overrideWith((_) async => [match]),
              notificationsStreamProvider.overrideWith(
                (_) => Stream.value(notifications),
              ),
              notificationActionsProvider.overrideWithValue(fakeActions),
            ],
            child: const MaterialApp(home: MatchesScreen()),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('85% Match'), findsOneWidget);
        expect(find.text('1 unread match notification'), findsOneWidget);
        expect(find.text('1'), findsOneWidget);

        await tester.tap(find.byTooltip('Notifications'));
        await tester.pumpAndSettle();

        expect(find.text('Notifications'), findsOneWidget);
        expect(find.text('Possible match found'), findsOneWidget);

        await tester.tap(find.text('Mark all read'));
        await tester.pumpAndSettle();
        expect(fakeActions.markAllCalled, isTrue);
      },
    );

    testWidgets('shows empty state cleanly when no matches exist', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            matchesRealtimeSyncProvider.overrideWithValue(null),
            matchesListProvider.overrideWith((_) async => const []),
            notificationsStreamProvider.overrideWith(
              (_) => Stream.value(const <AppNotification>[]),
            ),
          ],
          child: const MaterialApp(home: MatchesScreen()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('No matches yet'), findsOneWidget);
    });
  });

  group('Analyzed status & matching retry UI', () {
    testWidgets(
      'PostScreen shows Matching in Progress for ItemStatus.analyzed',
      (tester) async {
        final analyzedItem = _sampleItem(
          status: ItemStatus.analyzed,
          matchStatus: 'queued',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              postControllerProvider.overrideWith(
                () => _FakePostController(
                  PostFlowState(
                    stage: PostStage.analyzed,
                    itemId: analyzedItem.id,
                    item: analyzedItem,
                  ),
                ),
              ),
            ],
            child: const MaterialApp(home: PostScreen()),
          ),
        );

        expect(find.text('Analyzed — Matching in Progress'), findsOneWidget);
      },
    );

    testWidgets(
      'PostScreen shows Match Retry Needed when analyzed item failed matching',
      (tester) async {
        final failedItem = _sampleItem(
          status: ItemStatus.analyzed,
          matchStatus: 'failed',
          matchErrorCode: 'MATCH_RPC_FAILED',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              postControllerProvider.overrideWith(
                () => _FakePostController(
                  PostFlowState(
                    stage: PostStage.analyzed,
                    itemId: failedItem.id,
                    item: failedItem,
                  ),
                ),
              ),
            ],
            child: const MaterialApp(home: PostScreen()),
          ),
        );

        expect(find.text('Analyzed — Match Retry Needed'), findsOneWidget);
        expect(find.textContaining('MATCH_RPC_FAILED'), findsOneWidget);
      },
    );

    testWidgets(
      'ItemDetailScreen invokes retryItemMatching for owner on analyzed item',
      (tester) async {
        final fakeActions = _FakeNotificationActions();
        final item = _sampleItem(
          id: 'item-retry-1',
          ownerId: 'user-1',
          status: ItemStatus.analyzed,
          matchStatus: 'failed',
          matchErrorCode: 'MATCH_RPC_FAILED',
        );

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              currentUserProvider.overrideWithValue(_fakeUser('user-1')),
              itemDetailProvider(item.id).overrideWith((_) async => item),
              signedItemImageUrlProvider(item.imagePath)
                  .overrideWith((_) async => null),
              notificationActionsProvider.overrideWithValue(fakeActions),
            ],
            child: MaterialApp(home: ItemDetailScreen(itemId: item.id)),
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('Retry Matching'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.text('Matching Needs Retry'), findsOneWidget);
        expect(find.text('Retry Matching'), findsOneWidget);

        await tester.tap(find.text('Retry Matching'));
        await tester.pumpAndSettle();

        expect(fakeActions.retriedItemIds, [item.id]);
      },
    );
  });
}
