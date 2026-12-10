import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:findit/core/constants/categories.dart';
import 'package:findit/core/models/item_model.dart';
import 'package:findit/core/utils/image_compression.dart';
import 'package:findit/core/utils/ocr_masking.dart';
import 'package:findit/features/post/post_controller.dart';
import 'package:findit/features/post/post_screen.dart';

class _FakePostController extends PostController {
  _FakePostController(this._initial);
  final PostFlowState _initial;

  @override
  PostFlowState build() => _initial;
}

void main() {
  group('formatSafeOcrText', () {
    test('leaves text unchanged when containsId is false', () {
      expect(
        formatSafeOcrText('Room 204 HydroFlask', containsId: false),
        'Room 204 HydroFlask',
      );
    });

    test(
      'masks sequences of 4+ digits leaving last 2 when containsId is true',
      () {
        expect(
          formatSafeOcrText('Student ID 2024012345 CS Dept', containsId: true),
          'Student ID ••••••••45 CS Dept',
        );
      },
    );
  });

  group('PostScreen UI states', () {
    testWidgets('shows analyzing state while processing', (tester) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            postControllerProvider.overrideWith(
              () => _FakePostController(
                const PostFlowState(
                  stage: PostStage.analyzing,
                  itemId: 'item-1',
                ),
              ),
            ),
          ],
          child: const MaterialApp(home: PostScreen()),
        ),
      );

      expect(find.text('AI is reading your photo...'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });

    testWidgets('shows analyzed AI metadata and masked OCR text', (
      tester,
    ) async {
      final item = ItemModel(
        id: 'item-1',
        ownerId: 'user-1',
        type: ItemType.found,
        title: 'Campus ID Card',
        note: 'Near library',
        locationText: 'Main Library',
        imagePath: 'user-1/item-1.jpg',
        status: ItemStatus.active,
        createdAt: DateTime.utc(2026, 12, 10),
        updatedAt: DateTime.utc(2026, 12, 10),
        ai: const ItemAiData(
          isValidItem: true,
          category: ItemCategory.idCard,
          colors: ['blue', 'white'],
          brand: 'CampusCard',
          features: ['lanyard hole'],
          description: 'Blue and white student identity card.',
          ocrText: 'ID 2023123456',
          containsId: true,
        ),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            postControllerProvider.overrideWith(
              () => _FakePostController(
                PostFlowState(
                  stage: PostStage.analyzed,
                  itemId: 'item-1',
                  item: item,
                ),
              ),
            ),
          ],
          child: const MaterialApp(home: PostScreen()),
        ),
      );

      expect(find.text('Analyzed & Active'), findsOneWidget);
      expect(find.text('ID Card'), findsOneWidget);
      expect(find.text('Brand: CampusCard'), findsOneWidget);
      expect(find.text('blue'), findsOneWidget);
      expect(find.text('lanyard hole'), findsOneWidget);
      expect(
        find.text('Blue and white student identity card.'),
        findsOneWidget,
      );
      expect(find.text('ID ••••••••56'), findsOneWidget);
      expect(find.text('2023123456'), findsNothing);
    });

    testWidgets('shows retry button on failed AI invocation', (tester) async {
      final item = ItemModel(
        id: 'item-2',
        ownerId: 'user-1',
        type: ItemType.lost,
        title: 'Black Bottle',
        note: '',
        locationText: 'Cafeteria',
        imagePath: 'user-1/item-2.jpg',
        status: ItemStatus.processing,
        createdAt: DateTime.utc(2026, 12, 10),
        updatedAt: DateTime.utc(2026, 12, 10),
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            postControllerProvider.overrideWith(
              () => _FakePostController(
                PostFlowState(
                  stage: PostStage.failed,
                  itemId: 'item-2',
                  item: item,
                  invocationFailed: true,
                  errorMessage: 'Edge function not deployed yet.',
                ),
              ),
            ),
          ],
          child: const MaterialApp(home: PostScreen()),
        ),
      );

      expect(find.text('AI Analysis Unavailable'), findsOneWidget);
      expect(find.text('Retry AI Analysis'), findsOneWidget);
    });

    testWidgets('displays external OCR.space privacy disclosure banner', (
      tester,
    ) async {
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            postControllerProvider.overrideWith(
              () => _FakePostController(const PostFlowState()),
            ),
          ],
          child: const MaterialApp(home: PostScreen()),
        ),
      );

      expect(
        find.textContaining('Original photos are sent to OCR.space servers'),
        findsOneWidget,
      );
      expect(
        find.text('Compressed to <= 900 KB JPEG (max 1280px) before upload'),
        findsOneWidget,
      );
    });
  });

  group('compressImageForOcrUpload', () {
    test('avoids recompressing an already compliant JPEG <= 900 KB', () async {
      final compliantJpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 1, 2]);
      var compressCalls = 0;

      final result = await compressImageForOcrUpload(
        'compliant.jpg',
        readOriginalBytes: (_) async => compliantJpeg,
        runCompressionStep: (_, _, _) async {
          compressCalls++;
          return compliantJpeg;
        },
      );

      expect(result, compliantJpeg);
      expect(compressCalls, 0);
    });

    test(
      'progressively compresses from original until <= 900 KB and stops',
      () async {
        final oversizedSource = Uint8List(kMaxOcrImageBytes + 50000);
        final recordedQualities = <int>[];

        final result = await compressImageForOcrUpload(
          'large.png',
          readOriginalBytes: (_) async => oversizedSource,
          runCompressionStep: (_, maxDim, quality) async {
            recordedQualities.add(quality);
            if (quality > 65) {
              return Uint8List(kMaxOcrImageBytes + 100);
            }
            return Uint8List(400 * 1024);
          },
        );

        expect(result.length, 400 * 1024);
        expect(recordedQualities, [85, 75, 65]);
      },
    );

    test(
      'throws ImageSizeLimitException when photo stays over 900 KB',
      () async {
        final oversizedSource = Uint8List(kMaxOcrImageBytes + 50000);

        await expectLater(
          () => compressImageForOcrUpload(
            'huge.jpg',
            readOriginalBytes: (_) async => oversizedSource,
            runCompressionStep: (_, _, _) async =>
                Uint8List(kMaxOcrImageBytes + 1),
          ),
          throwsA(isA<ImageSizeLimitException>()),
        );
      },
    );
  });

  group('ItemAiData OCR metadata', () {
    test('parses optional OCR.space metadata compatibly', () {
      final ai = ItemAiData.fromJson({
        'isValidItem': true,
        'category': 'bottle',
        'colors': ['black'],
        'features': ['matte'],
        'description': 'Black water bottle.',
        'ocrText': 'HydroFlask',
        'containsId': false,
        'ocrProvider': 'ocr_space',
        'ocrStatus': 'success',
        'ocrOutcomeCode': 'OCR_OK',
      });

      expect(ai.ocrProvider, 'ocr_space');
      expect(ai.ocrStatus, 'success');
      expect(ai.ocrOutcomeCode, 'OCR_OK');
    });
  });
}
