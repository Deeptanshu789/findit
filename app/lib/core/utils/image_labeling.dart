import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:google_mlkit_image_labeling/google_mlkit_image_labeling.dart';

import '../constants/categories.dart';

const double kDefaultLabelConfidenceThreshold = 0.50;
const int kMaxDetectedLabels = 10;
const int kMaxDominantColors = 3;

/// Allowlisted dominant color vocabulary matching `ALLOWED_DOMINANT_COLORS`
/// in `supabase/functions/_shared/item_metadata.ts`.
const Set<String> kAllowedDominantColors = {
  'black',
  'white',
  'gray',
  'silver',
  'red',
  'orange',
  'yellow',
  'green',
  'blue',
  'navy',
  'purple',
  'pink',
  'brown',
  'gold',
  'beige',
};

class ImageLabelResult {
  const ImageLabelResult({required this.label, required this.confidence});

  final String label;
  final double confidence;

  Map<String, dynamic> toJson() => {
    'label': label,
    'confidence': double.parse(confidence.toStringAsFixed(3)),
  };

  factory ImageLabelResult.fromJson(Map<String, dynamic> json) {
    return ImageLabelResult(
      label: (json['label'] as String? ?? '').trim(),
      confidence: (json['confidence'] as num?)?.toDouble() ?? 0.0,
    );
  }
}

class LocalImageAnalysis {
  const LocalImageAnalysis({
    required this.labels,
    required this.dominantColors,
    required this.suggestedCategory,
    this.userCategory,
    this.confidenceThreshold = kDefaultLabelConfidenceThreshold,
  });

  final List<ImageLabelResult> labels;
  final List<String> dominantColors;
  final ItemCategory suggestedCategory;
  final ItemCategory? userCategory;
  final double confidenceThreshold;

  Map<String, dynamic> toClientAnalysisPayload() => {
    'labels': labels.map((l) => l.toJson()).toList(),
    'dominantColors': dominantColors,
    'suggestedCategory': suggestedCategory.value,
    if (userCategory != null) 'userCategory': userCategory!.value,
    'confidenceThreshold': confidenceThreshold,
  };
}

typedef ImageLabelDetector = Future<List<ImageLabelResult>> Function(
  String filePath,
  double confidenceThreshold,
);

typedef ImageColorExtractor = Future<List<String>> Function(String filePath);

/// Filters, deduplicates, sorts by confidence descending, and caps labels.
List<ImageLabelResult> filterAndCapLabels(
  List<ImageLabelResult> raw, {
  double confidenceThreshold = kDefaultLabelConfidenceThreshold,
  int maxLabels = kMaxDetectedLabels,
}) {
  final threshold = confidenceThreshold.clamp(0.0, 1.0);
  final sorted =
      raw
          .map(
            (e) => ImageLabelResult(
              label: e.label.replaceAll(RegExp(r'\s+'), ' ').trim(),
              confidence: e.confidence.clamp(0.0, 1.0),
            ),
          )
          .where((e) => e.label.isNotEmpty && e.confidence >= threshold)
          .toList()
        ..sort((a, b) => b.confidence.compareTo(a.confidence));

  final seen = <String>{};
  final result = <ImageLabelResult>[];
  for (final item in sorted) {
    final key = item.label.toLowerCase();
    if (seen.add(key)) {
      result.add(item);
      if (result.length >= maxLabels) break;
    }
  }
  return result;
}

class _CategoryRule {
  const _CategoryRule(this.category, this.keywords);
  final ItemCategory category;
  final List<String> keywords;
}

const List<_CategoryRule> _categoryRules = [
  _CategoryRule(ItemCategory.idCard, [
    'id card',
    'student id',
    'identity card',
    'identity document',
    'badge',
    'campus card',
    'lanyard',
  ]),
  _CategoryRule(ItemCategory.phone, [
    'mobile phone',
    'cellphone',
    'smartphone',
    'iphone',
    'phone',
    'telephone',
    'telephony',
  ]),
  _CategoryRule(ItemCategory.laptop, [
    'laptop',
    'notebook computer',
    'macbook',
    'chromebook',
    'computer',
    'tablet',
    'ipad',
    'keyboard',
  ]),
  _CategoryRule(ItemCategory.wallet, [
    'wallet',
    'purse',
    'cardholder',
    'coin purse',
    'billfold',
  ]),
  _CategoryRule(ItemCategory.keys, [
    'key',
    'keys',
    'keychain',
    'keyring',
    'car key',
    'padlock',
    'fob',
  ]),
  _CategoryRule(ItemCategory.bottle, [
    'water bottle',
    'bottle',
    'flask',
    'hydroflask',
    'thermos',
    'tumbler',
    'drinkware',
    'canteen',
  ]),
  _CategoryRule(ItemCategory.bag, [
    'backpack',
    'handbag',
    'luggage',
    'luggage and bags',
    'bag',
    'duffel',
    'tote',
    'satchel',
    'briefcase',
  ]),
  _CategoryRule(ItemCategory.book, [
    'book',
    'textbook',
    'notebook',
    'binder',
    'journal',
    'novel',
    'publication',
    'paperback',
    'hardcover',
  ]),
  _CategoryRule(ItemCategory.headphones, [
    'headphones',
    'earphones',
    'earbuds',
    'airpods',
    'headset',
    'audio equipment',
  ]),
  _CategoryRule(ItemCategory.clothing, [
    'clothing',
    'jacket',
    'hoodie',
    'sweater',
    'shirt',
    'coat',
    'cap',
    'hat',
    'scarf',
    'glove',
    'outerwear',
    'footwear',
    'shoe',
    'glasses',
    'sunglasses',
  ]),
];

/// Maps ML Kit labels + user-supplied text/category into a FindIt [ItemCategory].
ItemCategory mapLabelsToCategory({
  required List<ImageLabelResult> labels,
  required String title,
  required String note,
  String locationText = '',
  ItemCategory? userCategory,
}) {
  if (userCategory != null && userCategory != ItemCategory.other) {
    return userCategory;
  }

  final haystack = [
    title,
    note,
    locationText,
    ...labels.map((l) => l.label),
  ].join(' ').toLowerCase();

  for (final rule in _categoryRules) {
    for (final keyword in rule.keywords) {
      if (haystack.contains(keyword)) {
        return rule.category;
      }
    }
  }

  return ItemCategory.other;
}

/// Classifies a single RGB pixel into [kAllowedDominantColors].
String classifyRgbColor(int r, int g, int b) {
  final rf = r / 255.0;
  final gf = g / 255.0;
  final bf = b / 255.0;

  final maxC = math.max(rf, math.max(gf, bf));
  final minC = math.min(rf, math.min(gf, bf));
  final delta = maxC - minC;

  final v = maxC;
  final s = maxC == 0.0 ? 0.0 : delta / maxC;

  double h = 0.0;
  if (delta > 1e-6) {
    if (maxC == rf) {
      h = 60.0 * (((gf - bf) / delta) % 6.0);
    } else if (maxC == gf) {
      h = 60.0 * (((bf - rf) / delta) + 2.0);
    } else {
      h = 60.0 * (((rf - gf) / delta) + 4.0);
    }
    if (h < 0) h += 360.0;
  }

  if (s < 0.14) {
    if (v < 0.22) return 'black';
    if (v > 0.85) return 'white';
    if (v >= 0.58) return 'silver';
    return 'gray';
  }

  if (s < 0.28) {
    if (v < 0.20) return 'black';
    if (v > 0.72 && h >= 20 && h < 65) return 'beige';
    if (v > 0.78) return 'white';
    if (h >= 15 && h < 50 && v < 0.55) return 'brown';
    if (h >= 200 && h < 250 && v < 0.42) return 'navy';
    if (v >= 0.52) return 'silver';
    return 'gray';
  }

  if (v < 0.16) return 'black';

  if (h < 15 || h >= 335) {
    if ((s < 0.55 && v > 0.65) || (h >= 325 && v > 0.60)) return 'pink';
    if (v < 0.36 && h < 25) return 'brown';
    return 'red';
  }

  if (h >= 15 && h < 42) {
    if (v < 0.50) return 'brown';
    if (v > 0.78 && s < 0.50) return 'beige';
    return 'orange';
  }

  if (h >= 42 && h < 65) {
    if (v < 0.48) return 'brown';
    if (v < 0.75 && s >= 0.45) return 'gold';
    return 'yellow';
  }

  if (h >= 65 && h < 165) return 'green';

  if (h >= 165 && h < 255) {
    if (v < 0.40 && h >= 195) return 'navy';
    return 'blue';
  }

  if (h >= 255 && h < 295) return 'purple';

  return v >= 0.55 ? 'pink' : 'purple';
}

/// Extracts up to [maxColors] dominant colors from raw RGBA8888 pixel bytes.
List<String> extractDominantColorsFromRgba(
  Uint8List rgbaBytes, {
  int maxColors = kMaxDominantColors,
}) {
  if (rgbaBytes.length < 4 || maxColors <= 0) return const [];

  final counts = <String, int>{};
  var totalOpaque = 0;

  for (var i = 0; i + 3 < rgbaBytes.length; i += 4) {
    final alpha = rgbaBytes[i + 3];
    if (alpha < 128) continue;

    final color = classifyRgbColor(
      rgbaBytes[i],
      rgbaBytes[i + 1],
      rgbaBytes[i + 2],
    );
    counts[color] = (counts[color] ?? 0) + 1;
    totalOpaque++;
  }

  if (totalOpaque == 0 || counts.isEmpty) return const [];

  final sorted = counts.entries.toList()
    ..sort((a, b) => b.value.compareTo(a.value));

  final minCount = math.max(1, (totalOpaque * 0.05).floor());
  final filtered = sorted
      .where((entry) => entry.value >= minCount)
      .map((entry) => entry.key)
      .take(maxColors)
      .toList();

  if (filtered.isNotEmpty) return filtered;
  return [sorted.first.key];
}

Future<List<String>> extractDominantColorsFromImageBytes(
  Uint8List imageBytes, {
  int maxColors = kMaxDominantColors,
}) async {
  if (imageBytes.isEmpty) return const [];
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(
      imageBytes,
      targetWidth: 64,
      targetHeight: 64,
    );
    final frame = await codec.getNextFrame();
    image = frame.image;
    final byteData = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (byteData == null) return const [];
    return extractDominantColorsFromRgba(
      byteData.buffer.asUint8List(),
      maxColors: maxColors,
    );
  } catch (_) {
    return const [];
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

Future<List<ImageLabelResult>> defaultMlKitLabelDetector(
  String filePath,
  double confidenceThreshold,
) async {
  final options = ImageLabelerOptions(confidenceThreshold: confidenceThreshold);
  final labeler = ImageLabeler(options: options);
  try {
    final inputImage = InputImage.fromFilePath(filePath);
    final detected = await labeler.processImage(inputImage);
    return detected
        .map((l) => ImageLabelResult(label: l.label, confidence: l.confidence))
        .toList();
  } on MissingPluginException {
    return const [];
  } on PlatformException {
    return const [];
  } finally {
    await labeler.close();
  }
}

Future<List<String>> defaultImageColorExtractor(String filePath) async {
  try {
    final bytes = await File(filePath).readAsBytes();
    return await extractDominantColorsFromImageBytes(bytes);
  } catch (_) {
    return const [];
  }
}

/// Runs on-device ML Kit Image Labeling + local dominant color extraction.
///
/// Falls back cleanly to user-supplied title/note/category if ML Kit returns no
/// labels or runs in an environment without the native plugin.
Future<LocalImageAnalysis> analyzeImageOnDevice(
  String filePath, {
  required String title,
  required String note,
  String locationText = '',
  ItemCategory? userCategory,
  double confidenceThreshold = kDefaultLabelConfidenceThreshold,
  int maxLabels = kMaxDetectedLabels,
  ImageLabelDetector detectLabels = defaultMlKitLabelDetector,
  ImageColorExtractor extractColors = defaultImageColorExtractor,
}) async {
  List<ImageLabelResult> rawLabels = const [];
  try {
    rawLabels = await detectLabels(filePath, confidenceThreshold);
  } catch (_) {
    rawLabels = const [];
  }

  final labels = filterAndCapLabels(
    rawLabels,
    confidenceThreshold: confidenceThreshold,
    maxLabels: maxLabels,
  );

  List<String> dominantColors = const [];
  try {
    dominantColors = (await extractColors(filePath))
        .map((c) => c.trim().toLowerCase())
        .where((c) => kAllowedDominantColors.contains(c))
        .toSet()
        .take(kMaxDominantColors)
        .toList();
  } catch (_) {
    dominantColors = const [];
  }

  final suggestedCategory = mapLabelsToCategory(
    labels: labels,
    title: title,
    note: note,
    locationText: locationText,
    userCategory: userCategory,
  );

  return LocalImageAnalysis(
    labels: labels,
    dominantColors: dominantColors,
    suggestedCategory: suggestedCategory,
    userCategory: userCategory,
    confidenceThreshold: confidenceThreshold,
  );
}
