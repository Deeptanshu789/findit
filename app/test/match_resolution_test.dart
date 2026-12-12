import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:findit/features/matches/match_detail_screen.dart';
import 'package:findit/features/matches/matches_providers.dart';
import 'package:findit/features/profile/profile_providers.dart';

class _RecordingMatchActions implements MatchActions {
  _RecordingMatchActions(this._handler);

  final Future<MatchResolutionResult> Function(
    String matchId,
    MatchResolutionDecision decision,
  )
  _handler;

  final List<({String matchId, MatchResolutionDecision decision})> calls = [];

  @override
  Future<MatchResolutionResult> resolveMatch({
    required String matchId,
    required MatchResolutionDecision decision,
  }) {
    calls.add((matchId: matchId, decision: decision));
    return _handler(matchId, decision);
  }
}

ItemModel _sampleItem({
  required String id,
  required String ownerId,
  required ItemType type,
  ItemStatus status = ItemStatus.active,
  String title = 'Blue HydroFlask Bottle',
}) {
  return ItemModel(
    id: id,
    ownerId: ownerId,
    type: type,
    title: title,
    note: 'Near Science Library',
    locationText: 'Science Library',
    imagePath: '$ownerId/$id.jpg',
    status: status,
    createdAt: DateTime.utc(2026, 12, 11, 10),
    updatedAt: DateTime.utc(2026, 12, 11, 10),
    ai: const ItemAiData(
      isValidItem: true,
      category: ItemCategory.bottle,
      colors: ['blue'],
      features: ['Water bottle'],
      description: 'Blue water bottle',
    ),
  );
}

MatchModel _sampleMatch({
  String id = 'match-1',
  MatchStatus status = MatchStatus.pending,
  ItemStatus lostStatus = ItemStatus.active,
  ItemStatus foundStatus = ItemStatus.active,
}) {
  return MatchModel(
    id: id,
    lostItemId: 'lost-1',
    foundItemId: 'found-1',
    score: 0.87,
    reason: 'Strong title, category, and color match.',
    status: status,
    participants: const ['user-1', 'user-2'],
    createdAt: DateTime.utc(2026, 12, 11, 12),
    lostItem: _sampleItem(
      id: 'lost-1',
      ownerId: 'user-1',
      type: ItemType.lost,
      status: lostStatus,
      title: 'Lost Blue HydroFlask',
    ),
    foundItem: _sampleItem(
      id: 'found-1',
      ownerId: 'user-2',
      type: ItemType.found,
      status: foundStatus,
      title: 'Found Blue HydroFlask',
    ),
  );
}

Widget _buildMatchDetailHarness({
  required MatchModel match,
  required MatchActions actions,
}) {
  return ProviderScope(
    overrides: [
      matchesRealtimeSyncProvider.overrideWithValue(null),
      matchDetailProvider(match.id).overrideWith((_) async => match),
      signedItemImageUrlProvider(match.lostItem!.imagePath)
          .overrideWith((_) async => null),
      signedItemImageUrlProvider(match.foundItem!.imagePath)
          .overrideWith((_) async => null),
      matchActionsProvider.overrideWithValue(actions),
    ],
    child: MaterialApp(home: MatchDetailScreen(matchId: match.id)),
  );
}

void main() {
  group('Step 7 match resolution models and error classification', () {
    test('MatchResolutionResult and MatchModel parse RPC & audit fields', () {
      final result = MatchResolutionResult.fromJson({
        'match_id': 'm-1',
        'status': 'confirmed',
        'already_resolved': false,
        'lost_item_id': 'l-1',
        'found_item_id': 'f-1',
        'lost_item_status': 'resolved',
        'found_item_status': 'resolved',
        'superseded_match_ids': ['m-2', 'm-3'],
      });

      expect(result.matchId, 'm-1');
      expect(result.status, MatchStatus.confirmed);
      expect(result.alreadyResolved, isFalse);
      expect(result.lostItemStatus, ItemStatus.resolved);
      expect(result.foundItemStatus, ItemStatus.resolved);
      expect(result.supersededMatchIds, ['m-2', 'm-3']);

      final match = MatchModel.fromJson({
        'id': 'm-1',
        'lost_item_id': 'l-1',
        'found_item_id': 'f-1',
        'score': 0.9,
        'reason': 'Exact bottle match',
        'status': 'confirmed',
        'participants': ['u-1', 'u-2'],
        'created_at': '2026-12-11T10:00:00Z',
        'resolved_by': 'u-1',
        'resolved_at': '2026-12-12T00:00:00Z',
      });

      expect(match.resolvedBy, 'u-1');
      expect(match.resolvedAt, DateTime.utc(2026, 12, 12));
    });

    test('classifyMatchResolutionError maps RPC and network failures', () {
      expect(
        classifyMatchResolutionError(
          const PostgrestException(
            message: 'MATCH_FORBIDDEN: Not allowed',
            code: '42501',
          ),
        ).kind,
        MatchResolutionErrorKind.unauthorized,
      );

      final stale = classifyMatchResolutionError(
        const PostgrestException(
          message: 'MATCH_STALE: Item expired',
          code: 'P0001',
        ),
      );
      expect(stale.kind, MatchResolutionErrorKind.stale);
      expect(stale.shouldRefresh, isTrue);

      final alreadyConfirmed = classifyMatchResolutionError(
        const PostgrestException(
          message: 'MATCH_ALREADY_CONFIRMED: Already confirmed',
          code: 'P0001',
        ),
      );
      expect(alreadyConfirmed.kind, MatchResolutionErrorKind.alreadyConfirmed);
      expect(alreadyConfirmed.shouldRefresh, isTrue);

      final alreadyRejected = classifyMatchResolutionError(
        const PostgrestException(
          message: 'MATCH_ALREADY_REJECTED: Already rejected',
          code: 'P0001',
        ),
      );
      expect(alreadyRejected.kind, MatchResolutionErrorKind.alreadyRejected);
      expect(alreadyRejected.shouldRefresh, isTrue);

      final itemResolved = classifyMatchResolutionError(
        const PostgrestException(
          message: 'MATCH_ITEM_ALREADY_RESOLVED: Item resolved',
          code: 'P0001',
        ),
      );
      expect(itemResolved.kind, MatchResolutionErrorKind.itemAlreadyResolved);
      expect(itemResolved.shouldRefresh, isTrue);

      final notFound = classifyMatchResolutionError(
        const PostgrestException(message: 'MATCH_NOT_FOUND', code: 'P0002'),
      );
      expect(notFound.kind, MatchResolutionErrorKind.notFound);
      expect(notFound.shouldRefresh, isTrue);

      expect(
        classifyMatchResolutionError(const SocketException('Offline')).kind,
        MatchResolutionErrorKind.network,
      );
      expect(
        classifyMatchResolutionError(TimeoutException('Timed out')).kind,
        MatchResolutionErrorKind.network,
      );
    });
  });

  group('MatchDetailScreen Step 7 confirmation and error UI', () {
    testWidgets(
      'shows loading state, blocks repeated taps, and transitions to confirmed',
      (tester) async {
        final completer = Completer<MatchResolutionResult>();
        final actions = _RecordingMatchActions((matchId, decision) {
          return completer.future;
        });

        await tester.pumpWidget(
          _buildMatchDetailHarness(match: _sampleMatch(), actions: actions),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('Confirm Match'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        await tester.tap(find.text('Confirm Match'));
        await tester.pump();

        // In-flight loading indicators and disabled buttons prevent repeated taps.
        expect(find.text('Confirming...'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsOneWidget);

        await tester.tap(find.text('Confirming...'), warnIfMissed: false);
        await tester.tap(find.text('Not a Match'), warnIfMissed: false);
        await tester.pump();

        expect(actions.calls.length, 1);
        expect(actions.calls.first.matchId, 'match-1');
        expect(actions.calls.first.decision, MatchResolutionDecision.confirmed);

        completer.complete(
          const MatchResolutionResult(
            matchId: 'match-1',
            status: MatchStatus.confirmed,
            alreadyResolved: false,
            lostItemId: 'lost-1',
            foundItemId: 'found-1',
            lostItemStatus: ItemStatus.resolved,
            foundItemStatus: ItemStatus.resolved,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Match Confirmed'), findsOneWidget);
        expect(find.text('Resolved'), findsNWidgets(2));
        expect(find.text('Confirm Match'), findsNothing);
        expect(find.text('Not a Match'), findsNothing);
        expect(
          find.text('Match confirmed! Both items are now marked as resolved.'),
          findsNWidgets(2), // status banner + SnackBar
        );

        await tester.drag(find.byType(ListView), const Offset(0, 400));
        await tester.pumpAndSettle();
        expect(find.text('Confirmed'), findsOneWidget);
      },
    );

    testWidgets('handles Not a Match rejection cleanly', (tester) async {
      final actions = _RecordingMatchActions((_, _) async {
        return const MatchResolutionResult(
          matchId: 'match-1',
          status: MatchStatus.rejected,
          alreadyResolved: false,
          lostItemId: 'lost-1',
          foundItemId: 'found-1',
          lostItemStatus: ItemStatus.active,
          foundItemStatus: ItemStatus.active,
        );
      });

      await tester.pumpWidget(
        _buildMatchDetailHarness(match: _sampleMatch(), actions: actions),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Not a Match'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Not a Match'));
      await tester.pumpAndSettle();

      expect(actions.calls.length, 1);
      expect(actions.calls.first.decision, MatchResolutionDecision.rejected);
      expect(find.text('Not a Match'), findsOneWidget); // banner title only
      expect(find.text('Active'), findsNWidgets(2));
      expect(find.text('Confirm Match'), findsNothing);

      await tester.drag(find.byType(ListView), const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(find.text('Rejected'), findsOneWidget);
    });

    testWidgets('handles idempotent already-confirmed response gracefully', (
      tester,
    ) async {
      final actions = _RecordingMatchActions((_, _) async {
        return const MatchResolutionResult(
          matchId: 'match-1',
          status: MatchStatus.confirmed,
          alreadyResolved: true,
          lostItemId: 'lost-1',
          foundItemId: 'found-1',
          lostItemStatus: ItemStatus.resolved,
          foundItemStatus: ItemStatus.resolved,
        );
      });

      await tester.pumpWidget(
        _buildMatchDetailHarness(match: _sampleMatch(), actions: actions),
      );
      await tester.pumpAndSettle();

      await tester.scrollUntilVisible(
        find.text('Confirm Match'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Confirm Match'));
      await tester.pumpAndSettle();

      expect(find.text('This match was already confirmed.'), findsNWidgets(2));
      expect(find.text('Confirm Match'), findsNothing);
    });

    testWidgets(
      'shows clear errors for unauthorized, stale, already-resolved, and network failures',
      (tester) async {
        var attempt = 0;
        final actions = _RecordingMatchActions((_, _) async {
          attempt++;
          if (attempt == 1) {
            throw const PostgrestException(
              message: 'MATCH_FORBIDDEN: Not authorized',
              code: '42501',
            );
          }
          if (attempt == 2) {
            throw const PostgrestException(
              message: 'MATCH_STALE: Item expired',
              code: 'P0001',
            );
          }
          if (attempt == 3) {
            throw const PostgrestException(
              message: 'MATCH_ALREADY_REJECTED: Already rejected',
              code: 'P0001',
            );
          }
          throw const SocketException('Network unreachable');
        });

        await tester.pumpWidget(
          _buildMatchDetailHarness(match: _sampleMatch(), actions: actions),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('Confirm Match'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // 1. Unauthorized
        await tester.tap(find.text('Confirm Match'));
        await tester.pumpAndSettle();
        expect(
          find.text('You are not authorized to resolve this match.'),
          findsNWidgets(2),
        );

        // Scroll past the newly inserted error card and dismiss SnackBar before next tap.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Confirm Match'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // 2. Stale match
        await tester.tap(find.text('Confirm Match'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'This match is no longer eligible because one of the items is no longer active.',
          ),
          findsNWidgets(2),
        );

        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Confirm Match'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // 3. Already resolved
        await tester.tap(find.text('Confirm Match'));
        await tester.pumpAndSettle();
        expect(
          find.text('This match has already been rejected.'),
          findsNWidgets(2),
        );

        await tester.pump(const Duration(seconds: 5));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Confirm Match'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        // 4. Network error
        await tester.tap(find.text('Confirm Match'));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Network error while updating match. Please check your connection and try again.',
          ),
          findsNWidgets(2),
        );
      },
    );

    testWidgets(
      'hides resolution buttons when match is already confirmed on load',
      (tester) async {
        final actions = _RecordingMatchActions(
          (_, _) => throw StateError('Should not be called'),
        );

        await tester.pumpWidget(
          _buildMatchDetailHarness(
            match: _sampleMatch(
              status: MatchStatus.confirmed,
              lostStatus: ItemStatus.resolved,
              foundStatus: ItemStatus.resolved,
            ),
            actions: actions,
          ),
        );
        await tester.pumpAndSettle();

        await tester.scrollUntilVisible(
          find.text('Match Confirmed'),
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(find.text('Match Confirmed'), findsOneWidget);
        expect(find.text('Confirm Match'), findsNothing);
        expect(find.text('Not a Match'), findsNothing);
      },
    );
  });

  group('MatchActions.resolveMatch direct unit tests', () {
    User fakeUser(String id) => User(
      id: id,
      appMetadata: const {},
      userMetadata: const {},
      aud: 'authenticated',
      createdAt: '2026-12-10T10:00:00Z',
    );

    Future<void> runWithRpcHarness({
      required User? user,
      required FutureOr<({int statusCode, Object? body})> Function(
        String path,
        Map<String, dynamic> body,
      )
      onRequest,
      required Future<void> Function(
        ProviderContainer container,
        Map<String, int> loadCounts,
        List<({String path, Map<String, dynamic> body})> requests,
      )
      body,
    }) {
      final requests = <({String path, Map<String, dynamic> body})>[];
      return HttpOverrides.runZoned(
        () async {
          final client = SupabaseClient(
            'https://mock.supabase.local',
            'sb_publishable_test_key',
            authOptions: const FlutterAuthClientOptions(
              autoRefreshToken: false,
              localStorage: EmptyLocalStorage(),
            ),
          );

          final loadCounts = <String, int>{
            'matchDetail:m-1': 0,
            'matchDetail:other': 0,
            'matchesList': 0,
            'feedItems': 0,
            'impactCounters': 0,
            'myItems': 0,
            'notifications': 0,
            'itemDetail:l-1': 0,
            'itemDetail:f-1': 0,
            'itemDetail:other': 0,
          };

          final container = ProviderContainer(
            overrides: [
              supabaseClientProvider.overrideWithValue(client),
              currentUserProvider.overrideWithValue(user),
              matchDetailProvider('m-1').overrideWith((_) async {
                loadCounts['matchDetail:m-1'] =
                    loadCounts['matchDetail:m-1']! + 1;
                return null;
              }),
              matchDetailProvider('other').overrideWith((_) async {
                loadCounts['matchDetail:other'] =
                    loadCounts['matchDetail:other']! + 1;
                return null;
              }),
              matchesListProvider.overrideWith((_) async {
                loadCounts['matchesList'] = loadCounts['matchesList']! + 1;
                return const [];
              }),
              feedItemsProvider.overrideWith((_) async {
                loadCounts['feedItems'] = loadCounts['feedItems']! + 1;
                return const [];
              }),
              impactCountersProvider.overrideWith((_) async {
                loadCounts['impactCounters'] =
                    loadCounts['impactCounters']! + 1;
                return const ImpactCounters(
                  activeLost: 0,
                  activeFound: 0,
                  resolvedTotal: 0,
                );
              }),
              myItemsProvider.overrideWith((_) async {
                loadCounts['myItems'] = loadCounts['myItems']! + 1;
                return const [];
              }),
              notificationsStreamProvider.overrideWith((_) {
                loadCounts['notifications'] = loadCounts['notifications']! + 1;
                return Stream.value(const <AppNotification>[]);
              }),
              itemDetailProvider('l-1').overrideWith((_) async {
                loadCounts['itemDetail:l-1'] =
                    loadCounts['itemDetail:l-1']! + 1;
                return null;
              }),
              itemDetailProvider('f-1').overrideWith((_) async {
                loadCounts['itemDetail:f-1'] =
                    loadCounts['itemDetail:f-1']! + 1;
                return null;
              }),
              itemDetailProvider('other').overrideWith((_) async {
                loadCounts['itemDetail:other'] =
                    loadCounts['itemDetail:other']! + 1;
                return null;
              }),
            ],
          );

          final subs = [
            container.listen(
              matchDetailProvider('m-1'),
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              matchDetailProvider('other'),
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              matchesListProvider,
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              feedItemsProvider,
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              impactCountersProvider,
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(myItemsProvider, (_, _) {}, fireImmediately: true),
            container.listen(
              notificationsStreamProvider,
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              itemDetailProvider('l-1'),
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              itemDetailProvider('f-1'),
              (_, _) {},
              fireImmediately: true,
            ),
            container.listen(
              itemDetailProvider('other'),
              (_, _) {},
              fireImmediately: true,
            ),
          ];

          try {
            await Future<void>.delayed(Duration.zero);
            loadCounts.updateAll((_, _) => 0);
            await body(container, loadCounts, requests);
          } finally {
            for (final sub in subs) {
              sub.close();
            }
            container.dispose();
            await client.dispose();
          }
        },
        createHttpClient: (_) => _MockRpcHttpClient(
          onRequest: (uri, rawBody) async {
            final decoded = rawBody.isNotEmpty
                ? jsonDecode(rawBody) as Map<String, dynamic>
                : <String, dynamic>{};
            requests.add((path: uri.path, body: decoded));
            return onRequest(uri.path, decoded);
          },
        ),
      );
    }

    test('calls resolve_match RPC with exact params, parses success, and invalidates affected providers', () async {
      await runWithRpcHarness(
        user: fakeUser('user-1'),
        onRequest: (path, decoded) async => (
          statusCode: HttpStatus.ok,
          body: {
            'match_id': 'm-1',
            'status': 'confirmed',
            'already_resolved': false,
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'lost_item_status': 'resolved',
            'found_item_status': 'resolved',
            'superseded_match_ids': ['m-2'],
          },
        ),
        body: (container, loadCounts, requests) async {
          final result = await container
              .read(matchActionsProvider)
              .resolveMatch(
                matchId: 'm-1',
                decision: MatchResolutionDecision.confirmed,
              );
          await Future<void>.delayed(Duration.zero);

          expect(requests.length, 1);
          expect(requests.first.path, '/rest/v1/rpc/resolve_match');
          expect(requests.first.body, {
            'p_match_id': 'm-1',
            'p_decision': 'confirmed',
          });

          expect(result.matchId, 'm-1');
          expect(result.status, MatchStatus.confirmed);
          expect(result.alreadyResolved, isFalse);
          expect(result.lostItemId, 'l-1');
          expect(result.foundItemId, 'f-1');
          expect(result.lostItemStatus, ItemStatus.resolved);
          expect(result.foundItemStatus, ItemStatus.resolved);
          expect(result.supersededMatchIds, ['m-2']);

          expect(loadCounts['matchDetail:m-1'], 1);
          expect(loadCounts['matchesList'], 1);
          expect(loadCounts['feedItems'], 1);
          expect(loadCounts['impactCounters'], 1);
          expect(loadCounts['myItems'], 1);
          expect(loadCounts['notifications'], 1);
          expect(loadCounts['itemDetail:l-1'], 1);
          expect(loadCounts['itemDetail:f-1'], 1);
          expect(loadCounts['matchDetail:other'], 0);
          expect(loadCounts['itemDetail:other'], 0);
        },
      );
    });

    test('passes rejected decision and parses idempotent already_resolved response', () async {
      await runWithRpcHarness(
        user: fakeUser('user-1'),
        onRequest: (path, decoded) async => (
          statusCode: HttpStatus.ok,
          body: {
            'match_id': 'm-1',
            'status': 'rejected',
            'already_resolved': true,
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'lost_item_status': 'active',
            'found_item_status': 'active',
            'superseded_match_ids': <String>[],
          },
        ),
        body: (container, loadCounts, requests) async {
          final result = await container
              .read(matchActionsProvider)
              .resolveMatch(
                matchId: 'm-1',
                decision: MatchResolutionDecision.rejected,
              );
          await Future<void>.delayed(Duration.zero);

          expect(requests.single.body, {
            'p_match_id': 'm-1',
            'p_decision': 'rejected',
          });
          expect(result.status, MatchStatus.rejected);
          expect(result.alreadyResolved, isTrue);
          expect(result.lostItemStatus, ItemStatus.active);
          expect(loadCounts['matchDetail:m-1'], 1);
        },
      );
    });

    test(
      'rejects null currentUser without calling RPC or invalidating providers',
      () async {
        await runWithRpcHarness(
          user: null,
          onRequest: (_, _) => (statusCode: HttpStatus.ok, body: const {}),
          body: (container, loadCounts, requests) async {
            await expectLater(
              () => container
                  .read(matchActionsProvider)
                  .resolveMatch(
                    matchId: 'm-1',
                    decision: MatchResolutionDecision.confirmed,
                  ),
              throwsA(
                isA<MatchResolutionException>().having(
                  (e) => e.kind,
                  'kind',
                  MatchResolutionErrorKind.unauthorized,
                ),
              ),
            );
            await Future<void>.delayed(Duration.zero);

            expect(requests, isEmpty);
            expect(loadCounts.values.every((count) => count == 0), isTrue);
          },
        );
      },
    );

    test(
      'rejects malformed non-map RPC response without invalidating providers',
      () async {
        await runWithRpcHarness(
          user: fakeUser('user-1'),
          onRequest: (_, _) =>
              (statusCode: HttpStatus.ok, body: const ['unexpected', 'list']),
          body: (container, loadCounts, requests) async {
            await expectLater(
              () => container
                  .read(matchActionsProvider)
                  .resolveMatch(
                    matchId: 'm-1',
                    decision: MatchResolutionDecision.confirmed,
                  ),
              throwsA(
                isA<MatchResolutionException>().having(
                  (e) => e.kind,
                  'kind',
                  MatchResolutionErrorKind.unknown,
                ),
              ),
            );
            await Future<void>.delayed(Duration.zero);

            expect(requests.length, 1);
            expect(loadCounts.values.every((count) => count == 0), isTrue);
          },
        );
      },
    );

    test('maps Postgrest 42501 unauthorized error without unnecessary invalidation', () async {
      await runWithRpcHarness(
        user: fakeUser('user-1'),
        onRequest: (_, _) => (
          statusCode: HttpStatus.forbidden,
          body: const {
            'code': '42501',
            'message': 'MATCH_FORBIDDEN: You are not authorized to resolve this match.',
          },
        ),
        body: (container, loadCounts, requests) async {
          await expectLater(
            () => container
                .read(matchActionsProvider)
                .resolveMatch(
                  matchId: 'm-1',
                  decision: MatchResolutionDecision.confirmed,
                ),
            throwsA(
              isA<MatchResolutionException>().having(
                (e) => e.kind,
                'kind',
                MatchResolutionErrorKind.unauthorized,
              ),
            ),
          );
          await Future<void>.delayed(Duration.zero);

          expect(loadCounts.values.every((count) => count == 0), isTrue);
        },
      );
    });

    test(
      'maps Postgrest MATCH_STALE error and refreshes match/list providers',
      () async {
        await runWithRpcHarness(
          user: fakeUser('user-1'),
          onRequest: (_, _) => (
            statusCode: HttpStatus.badRequest,
            body: const {
              'code': 'P0001',
              'message': 'MATCH_STALE: Item is no longer active.',
            },
          ),
          body: (container, loadCounts, requests) async {
            await expectLater(
              () => container
                  .read(matchActionsProvider)
                  .resolveMatch(
                    matchId: 'm-1',
                    decision: MatchResolutionDecision.confirmed,
                  ),
              throwsA(
                isA<MatchResolutionException>()
                    .having(
                      (e) => e.kind,
                      'kind',
                      MatchResolutionErrorKind.stale,
                    )
                    .having((e) => e.shouldRefresh, 'shouldRefresh', isTrue),
              ),
            );
            await Future<void>.delayed(Duration.zero);

            expect(loadCounts['matchDetail:m-1'], 1);
            expect(loadCounts['matchesList'], 1);
            expect(loadCounts['feedItems'], 1);
            expect(loadCounts['impactCounters'], 1);
            expect(loadCounts['myItems'], 1);
            expect(loadCounts['notifications'], 1);
            expect(loadCounts['itemDetail:other'], 0);
          },
        );
      },
    );

    test(
      'maps network transport failure without invalidating providers',
      () async {
        await runWithRpcHarness(
          user: fakeUser('user-1'),
          onRequest: (_, _) =>
              throw const SocketException('Simulated connection failure'),
          body: (container, loadCounts, requests) async {
            await expectLater(
              () => container
                  .read(matchActionsProvider)
                  .resolveMatch(
                    matchId: 'm-1',
                    decision: MatchResolutionDecision.confirmed,
                  ),
              throwsA(
                isA<MatchResolutionException>().having(
                  (e) => e.kind,
                  'kind',
                  MatchResolutionErrorKind.network,
                ),
              ),
            );
            await Future<void>.delayed(Duration.zero);

            expect(loadCounts.values.every((count) => count == 0), isTrue);
          },
        );
      },
    );
  });

  group('matchesRealtimeSyncProvider payload invalidation', () {
    test('invalidates itemDetailProvider for lost_item_id and found_item_id only when match status changes', () async {
      final loadCounts = <String, int>{
        'matchDetail:m-1': 0,
        'matchesList': 0,
        'feedItems': 0,
        'impactCounters': 0,
        'myItems': 0,
        'itemDetail:l-1': 0,
        'itemDetail:f-1': 0,
        'itemDetail:other': 0,
      };

      final triggerProvider = Provider<void Function(PostgresChangePayload)>((
        ref,
      ) {
        return (payload) =>
            invalidateProvidersOnMatchRealtimeChange(ref, payload);
      });

      final container = ProviderContainer(
        overrides: [
          matchDetailProvider('m-1').overrideWith((_) async {
            loadCounts['matchDetail:m-1'] = loadCounts['matchDetail:m-1']! + 1;
            return null;
          }),
          matchesListProvider.overrideWith((_) async {
            loadCounts['matchesList'] = loadCounts['matchesList']! + 1;
            return const [];
          }),
          feedItemsProvider.overrideWith((_) async {
            loadCounts['feedItems'] = loadCounts['feedItems']! + 1;
            return const [];
          }),
          impactCountersProvider.overrideWith((_) async {
            loadCounts['impactCounters'] = loadCounts['impactCounters']! + 1;
            return const ImpactCounters(
              activeLost: 0,
              activeFound: 0,
              resolvedTotal: 0,
            );
          }),
          myItemsProvider.overrideWith((_) async {
            loadCounts['myItems'] = loadCounts['myItems']! + 1;
            return const [];
          }),
          itemDetailProvider('l-1').overrideWith((_) async {
            loadCounts['itemDetail:l-1'] = loadCounts['itemDetail:l-1']! + 1;
            return null;
          }),
          itemDetailProvider('f-1').overrideWith((_) async {
            loadCounts['itemDetail:f-1'] = loadCounts['itemDetail:f-1']! + 1;
            return null;
          }),
          itemDetailProvider('other').overrideWith((_) async {
            loadCounts['itemDetail:other'] =
                loadCounts['itemDetail:other']! + 1;
            return null;
          }),
        ],
      );
      addTearDown(container.dispose);

      final subs = [
        container.listen(
          matchDetailProvider('m-1'),
          (_, _) {},
          fireImmediately: true,
        ),
        container.listen(matchesListProvider, (_, _) {}, fireImmediately: true),
        container.listen(feedItemsProvider, (_, _) {}, fireImmediately: true),
        container.listen(
          impactCountersProvider,
          (_, _) {},
          fireImmediately: true,
        ),
        container.listen(myItemsProvider, (_, _) {}, fireImmediately: true),
        container.listen(
          itemDetailProvider('l-1'),
          (_, _) {},
          fireImmediately: true,
        ),
        container.listen(
          itemDetailProvider('f-1'),
          (_, _) {},
          fireImmediately: true,
        ),
        container.listen(
          itemDetailProvider('other'),
          (_, _) {},
          fireImmediately: true,
        ),
      ];
      for (final sub in subs) {
        addTearDown(sub.close);
      }

      await Future<void>.delayed(Duration.zero);
      loadCounts.updateAll((_, _) => 0);

      final dispatch = container.read(triggerProvider);

      // 1. Insert event: refreshes match/feed lists, does NOT invalidate itemDetailProvider
      dispatch(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.insert,
          schema: 'public',
          table: 'matches',
          commitTimestamp: DateTime.utc(2026, 12, 12),
          newRecord: const {
            'id': 'm-1',
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'status': 'pending',
          },
          oldRecord: const {},
          errors: null,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(loadCounts['matchDetail:m-1'], 1);
      expect(loadCounts['matchesList'], 1);
      expect(loadCounts['itemDetail:l-1'], 0);
      expect(loadCounts['itemDetail:f-1'], 0);
      expect(loadCounts['itemDetail:other'], 0);

      // 2. Update with status change (pending -> confirmed): invalidates both itemDetailProviders
      dispatch(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.update,
          schema: 'public',
          table: 'matches',
          commitTimestamp: DateTime.utc(2026, 12, 12),
          newRecord: const {
            'id': 'm-1',
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'status': 'confirmed',
          },
          oldRecord: const {
            'id': 'm-1',
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'status': 'pending',
          },
          errors: null,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(loadCounts['matchDetail:m-1'], 2);
      expect(loadCounts['matchesList'], 2);
      expect(loadCounts['feedItems'], 2);
      expect(loadCounts['impactCounters'], 2);
      expect(loadCounts['myItems'], 2);
      expect(loadCounts['itemDetail:l-1'], 1);
      expect(loadCounts['itemDetail:f-1'], 1);
      expect(loadCounts['itemDetail:other'], 0);

      // 3. Update without status change: does NOT invalidate itemDetailProvider again
      dispatch(
        PostgresChangePayload(
          eventType: PostgresChangeEvent.update,
          schema: 'public',
          table: 'matches',
          commitTimestamp: DateTime.utc(2026, 12, 12),
          newRecord: const {
            'id': 'm-1',
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'status': 'confirmed',
          },
          oldRecord: const {
            'id': 'm-1',
            'lost_item_id': 'l-1',
            'found_item_id': 'f-1',
            'status': 'confirmed',
          },
          errors: null,
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(loadCounts['matchDetail:m-1'], 3);
      expect(loadCounts['itemDetail:l-1'], 1);
      expect(loadCounts['itemDetail:f-1'], 1);
      expect(loadCounts['itemDetail:other'], 0);
    });
  });
}

class _MockRpcHttpClient implements HttpClient {
  _MockRpcHttpClient({required this.onRequest});

  final FutureOr<({int statusCode, Object? body})> Function(
    Uri uri,
    String body,
  )
  onRequest;

  @override
  bool autoUncompress = true;

  @override
  Duration? connectionTimeout;

  @override
  Duration idleTimeout = const Duration(seconds: 15);

  @override
  int? maxConnectionsPerHost;

  @override
  String? userAgent;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async =>
      _MockRpcHttpRequest(method: method, uri: url, onRequest: onRequest);

  @override
  void close({bool force = false}) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockRpcHttpRequest implements HttpClientRequest {
  _MockRpcHttpRequest({
    required this.method,
    required this.uri,
    required this.onRequest,
  });

  @override
  final String method;

  @override
  final Uri uri;

  final FutureOr<({int statusCode, Object? body})> Function(
    Uri uri,
    String body,
  )
  onRequest;

  @override
  final HttpHeaders headers = _MockHttpHeaders();

  @override
  bool bufferOutput = true;

  @override
  int contentLength = -1;

  @override
  Encoding encoding = utf8;

  @override
  bool followRedirects = true;

  @override
  int maxRedirects = 5;

  @override
  bool persistentConnection = true;

  final List<int> _bodyBytes = [];

  @override
  void add(List<int> data) => _bodyBytes.addAll(data);

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final chunk in stream) {
      _bodyBytes.addAll(chunk);
    }
  }

  @override
  Future<HttpClientResponse> close() async {
    final result = await onRequest(uri, utf8.decode(_bodyBytes));
    final responseHeaders = _MockHttpHeaders()
      ..contentType = ContentType.json
      ..set(HttpHeaders.contentTypeHeader, 'application/json; charset=utf-8');
    final bytes = result.body == null
        ? const <int>[]
        : utf8.encode(jsonEncode(result.body));
    return _MockRpcHttpResponse(
      statusCode: result.statusCode,
      headers: responseHeaders,
      bytes: bytes,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockRpcHttpResponse extends Stream<List<int>>
    implements HttpClientResponse {
  _MockRpcHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bytes,
  });

  @override
  final int statusCode;

  @override
  final HttpHeaders headers;

  final List<int> bytes;

  @override
  int get contentLength => bytes.length;

  @override
  String get reasonPhrase => '';

  @override
  bool get isRedirect => false;

  @override
  List<RedirectInfo> get redirects => const [];

  @override
  bool get persistentConnection => false;

  @override
  HttpClientResponseCompressionState get compressionState =>
      HttpClientResponseCompressionState.notCompressed;

  @override
  StreamSubscription<List<int>> listen(
    void Function(List<int> event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    final stream = bytes.isEmpty
        ? const Stream<List<int>>.empty()
        : Stream<List<int>>.fromIterable([bytes]);
    return stream.listen(
      onData,
      onError: onError,
      onDone: onDone,
      cancelOnError: cancelOnError,
    );
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _MockHttpHeaders implements HttpHeaders {
  final Map<String, List<String>> _values = {};

  @override
  ContentType? contentType;

  @override
  int contentLength = -1;

  @override
  bool chunkedTransferEncoding = false;

  @override
  DateTime? date;

  @override
  DateTime? expires;

  @override
  String? host;

  @override
  DateTime? ifModifiedSince;

  @override
  bool persistentConnection = true;

  @override
  int? port;

  @override
  List<String>? operator [](String name) => _values[name.toLowerCase()];

  @override
  String? value(String name) {
    final list = _values[name.toLowerCase()];
    if (list == null || list.isEmpty) {
      return null;
    }
    return list.first;
  }

  @override
  void add(String name, Object value, {bool preserveHeaderCase = false}) {
    _values.putIfAbsent(name.toLowerCase(), () => []).add(value.toString());
  }

  @override
  void set(String name, Object value, {bool preserveHeaderCase = false}) {
    _values[name.toLowerCase()] = [value.toString()];
  }

  @override
  void remove(String name, Object value) {
    _values[name.toLowerCase()]?.remove(value.toString());
  }

  @override
  void removeAll(String name) {
    _values.remove(name.toLowerCase());
  }

  @override
  void clear() => _values.clear();

  @override
  void forEach(void Function(String name, List<String> values) action) {
    _values.forEach(action);
  }

  @override
  void noFolding(String name) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
