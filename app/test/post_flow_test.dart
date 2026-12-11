import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'package:findit/core/constants/categories.dart';
import 'package:findit/core/models/item_model.dart';
import 'package:findit/core/utils/image_compression.dart';
import 'package:findit/core/utils/image_labeling.dart';
import 'package:findit/core/utils/ocr_masking.dart';
import 'package:findit/features/post/post_controller.dart';
import 'package:findit/features/post/post_screen.dart';

class _FakePostController extends PostController {
  _FakePostController(this._initial);
  final PostFlowState _initial;

  @override
  PostFlowState build() => _initial;
}

Uint8List _rgbaPixels(List<List<int>> pixels) {
  final out = Uint8List(pixels.length * 4);
  for (var i = 0; i < pixels.length; i++) {
    out[i * 4] = pixels[i][0];
    out[i * 4 + 1] = pixels[i][1];
    out[i * 4 + 2] = pixels[i][2];
    out[i * 4 + 3] = pixels[i][3];
  }
  return out;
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

  group('On-device ML Kit image labeling & dominant color extraction', () {
    test(
      'filterAndCapLabels filters below threshold, dedupes, and caps at 10',
      () {
        final raw = [
          const ImageLabelResult(label: 'Bottle', confidence: 0.92),
          const ImageLabelResult(label: 'bottle', confidence: 0.80),
          const ImageLabelResult(label: 'Drinkware', confidence: 0.88),
          const ImageLabelResult(label: 'LowConf', confidence: 0.49),
          for (var i = 1; i <= 10; i++)
            ImageLabelResult(label: 'Extra $i', confidence: 0.55 + i * 0.01),
        ];

        final filtered = filterAndCapLabels(raw, confidenceThreshold: 0.50);
        expect(filtered.length, 10);
        expect(filtered.first.label, 'Bottle');
        expect(filtered.any((l) => l.label == 'LowConf'), isFalse);
        expect(
          filtered.where((l) => l.label.toLowerCase() == 'bottle').length,
          1,
        );
      },
    );

    test(
      'mapLabelsToCategory resolves from user category, labels, and fallback',
      () {
        expect(
          mapLabelsToCategory(
            labels: const [ImageLabelResult(label: 'Plastic', confidence: 0.7)],
            title: 'Found item',
            note: '',
            userCategory: ItemCategory.wallet,
          ),
          ItemCategory.wallet,
        );

        expect(
          mapLabelsToCategory(
            labels: const [
              ImageLabelResult(label: 'Water bottle', confidence: 0.85),
            ],
            title: 'Matte flask',
            note: 'Left near stairs',
          ),
          ItemCategory.bottle,
        );

        expect(
          mapLabelsToCategory(
            labels: const [],
            title: 'Unrecognized object',
            note: '',
          ),
          ItemCategory.other,
        );
      },
    );

    test('extractDominantColorsFromRgba classifies dominant opaque colors', () {
      final rgba = _rgbaPixels([
        for (var i = 0; i < 6; i++) [20, 90, 220, 255], // blue
        for (var i = 0; i < 3; i++) [25, 25, 25, 255], // black
        for (var i = 0; i < 5; i++) [220, 20, 20, 0], // transparent (ignored)
      ]);

      final colors = extractDominantColorsFromRgba(rgba, maxColors: 3);
      expect(colors, ['blue', 'black']);
      expect(colors.every(kAllowedDominantColors.contains), isTrue);
    });

    test('analyzeImageOnDevice degrades cleanly when ML Kit throws or returns empty', () async {
      final result = await analyzeImageOnDevice(
        'missing.jpg',
        title: 'Blue Backpack',
        note: '2nd floor library',
        detectLabels: (_, _) async => throw Exception('Platform error'),
        extractColors: (_) async => ['blue', 'invalid_color', 'black'],
      );

      expect(result.labels, isEmpty);
      expect(result.dominantColors, ['blue', 'black']);
      expect(result.suggestedCategory, ItemCategory.bag);

      final payload = result.toClientAnalysisPayload();
      expect(payload['suggestedCategory'], 'bag');
      expect(payload['dominantColors'], ['blue', 'black']);
    });
  });

  group('PostScreen UI states', () {
    testWidgets('shows analyzing state while scanning with OCR.space', (
      tester,
    ) async {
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

      expect(find.text('Scanning text with OCR.space...'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
    });

    testWidgets('shows analyzed ML Kit labels, colors, and masked OCR text', (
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
          features: ['Identity document'],
          labels: [
            ImageLabelResult(label: 'Identity document', confidence: 0.91),
          ],
          description: 'On-device labels: Identity document',
          ocrText: 'ID 2023123456',
          containsId: true,
          ocrProvider: 'ocr_space',
          visionProvider: 'mlkit_on_device',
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
      expect(find.text('blue'), findsOneWidget);
      expect(find.text('Identity document (91%)'), findsOneWidget);
      expect(find.text('On-device labels: Identity document'), findsOneWidget);
      expect(find.text('ID ••••••••56'), findsOneWidget);
      expect(find.text('2023123456'), findsNothing);
    });

    testWidgets('shows retry button on failed analysis invocation', (
      tester,
    ) async {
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

      expect(find.text('Analysis Unavailable'), findsOneWidget);
      expect(find.text('Retry Analysis'), findsOneWidget);
    });

    testWidgets(
      'displays OCR.space disclosure banner and optional category selector',
      (tester) async {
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
        expect(find.text('Auto-detect (On-Device ML Kit)'), findsOneWidget);
      },
    );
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

  group('ItemAiData metadata parsing', () {
    test('parses OCR.space and on-device ML Kit metadata compatibly', () {
      final ai = ItemAiData.fromJson({
        'isValidItem': true,
        'category': 'bottle',
        'colors': ['black'],
        'features': ['Water bottle'],
        'labels': [
          {'label': 'Water bottle', 'confidence': 0.87},
        ],
        'description': 'On-device labels: Water bottle',
        'ocrText': 'HydroFlask',
        'containsId': false,
        'ocrProvider': 'ocr_space',
        'ocrStatus': 'success',
        'ocrOutcomeCode': 'OCR_OK',
        'visionProvider': 'mlkit_on_device',
      });

      expect(ai.ocrProvider, 'ocr_space');
      expect(ai.ocrStatus, 'success');
      expect(ai.ocrOutcomeCode, 'OCR_OK');
      expect(ai.visionProvider, 'mlkit_on_device');
      expect(ai.labels.length, 1);
      expect(ai.labels.first.label, 'Water bottle');
      expect(ai.labels.first.confidence, 0.87);
    });
  });
}
