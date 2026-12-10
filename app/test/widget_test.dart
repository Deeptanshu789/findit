import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:findit/core/constants/categories.dart';
import 'package:findit/core/models/item_model.dart';
import 'package:findit/core/models/match_model.dart';
import 'package:findit/core/widgets/async_state_view.dart';

void main() {
  group('Domain models', () {
    test('ItemModel parses AI JSON safely', () {
      final item = ItemModel.fromJson({
        'id': '11111111-1111-1111-1111-111111111111',
        'owner_id': '22222222-2222-2222-2222-222222222222',
        'type': 'lost',
        'title': 'Black HydroFlask',
        'note': 'Left in library',
        'location_text': 'Central Library',
        'image_path': '22222222-2222-2222-2222-222222222222/item.jpg',
        'status': 'active',
        'created_at': '2026-12-10T12:00:00Z',
        'updated_at': '2026-12-10T12:05:00Z',
        'ai': {
          'isValidItem': true,
          'category': 'bottle',
          'colors': ['black'],
          'brand': 'HydroFlask',
          'features': ['matte finish'],
          'description': 'Black insulated water bottle',
          'ocrText': 'ID ••••89',
          'containsId': true,
        },
      });

      expect(item.type, ItemType.lost);
      expect(item.status, ItemStatus.active);
      expect(item.category, ItemCategory.bottle);
      expect(item.ai?.containsId, isTrue);
      expect(item.ai?.brand, 'HydroFlask');
    });

    test('MatchModel computes score percentage cleanly', () {
      final match = MatchModel.fromJson({
        'id': '33333333-3333-3333-3333-333333333333',
        'lost_item_id': '11111111-1111-1111-1111-111111111111',
        'found_item_id': '44444444-4444-4444-4444-444444444444',
        'score': 0.846,
        'reason': 'Both are matte black HydroFlask bottles.',
        'status': 'pending',
        'participants': [
          '22222222-2222-2222-2222-222222222222',
          '55555555-5555-5555-5555-555555555555',
        ],
        'created_at': '2026-12-10T12:10:00Z',
      });

      expect(match.scorePercent, 85);
      expect(match.status, MatchStatus.pending);
      expect(match.participants.length, 2);
    });
  });

  testWidgets('EmptyStateView renders title, subtitle, and optional action', (
    tester,
  ) async {
    var tapped = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: EmptyStateView(
            icon: Icons.inbox_outlined,
            title: 'Nothing here',
            subtitle: 'Try posting an item.',
            actionLabel: 'Post',
            onAction: () => tapped = true,
          ),
        ),
      ),
    );

    expect(find.text('Nothing here'), findsOneWidget);
    expect(find.text('Try posting an item.'), findsOneWidget);
    await tester.tap(find.text('Post'));
    expect(tapped, isTrue);
  });
}
