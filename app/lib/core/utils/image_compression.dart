import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_image_compress/flutter_image_compress.dart';

/// OCR.space Free tier caps image payloads at 1 MB (1,048,576 bytes).
/// Use 900 KB as a safe ceiling so multipart overhead remains comfortably under 1 MB.
const int kMaxOcrImageBytes = 900 * 1024;
const int kPreferredMaxImageDimension = 1280;

class ImageCompressionAttempt {
  const ImageCompressionAttempt({
    required this.maxDimension,
    required this.quality,
  });

  final int maxDimension;
  final int quality;
}

const List<ImageCompressionAttempt> kProgressiveCompressionSteps = [
  ImageCompressionAttempt(maxDimension: 1280, quality: 85),
  ImageCompressionAttempt(maxDimension: 1280, quality: 75),
  ImageCompressionAttempt(maxDimension: 1280, quality: 65),
  ImageCompressionAttempt(maxDimension: 1280, quality: 55),
  ImageCompressionAttempt(maxDimension: 1024, quality: 65),
  ImageCompressionAttempt(maxDimension: 1024, quality: 55),
];

class ImageSizeLimitException implements Exception {
  const ImageSizeLimitException(this.message);
  final String message;

  @override
  String toString() => message;
}

typedef OriginalBytesReader = Future<Uint8List> Function(String filePath);
typedef CompressionStepRunner = Future<Uint8List?> Function(
  String filePath,
  int maxDimension,
  int quality,
);

bool isJpegBytes(Uint8List bytes) {
  return bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF;
}

Future<Uint8List> defaultOriginalBytesReader(String filePath) {
  return File(filePath).readAsBytes();
}

Future<Uint8List?> defaultCompressionStepRunner(
  String filePath,
  int maxDimension,
  int quality,
) {
  return FlutterImageCompress.compressWithFile(
    filePath,
    minWidth: maxDimension,
    minHeight: maxDimension,
    quality: quality,
    format: CompressFormat.jpeg,
  );
}

/// Ensures the image is a JPEG no larger than [maxBytes] (default 900 KB).
///
/// - If the original file is already a JPEG within [maxBytes], returns it
///   without recompressing to avoid generational text quality loss.
/// - Otherwise compresses progressively from the original source file and
///   stops immediately on the first compliant result.
Future<Uint8List> compressImageForOcrUpload(
  String filePath, {
  int maxBytes = kMaxOcrImageBytes,
  OriginalBytesReader readOriginalBytes = defaultOriginalBytesReader,
  CompressionStepRunner runCompressionStep = defaultCompressionStepRunner,
  List<ImageCompressionAttempt> steps = kProgressiveCompressionSteps,
}) async {
  final originalBytes = await readOriginalBytes(filePath);
  if (originalBytes.isEmpty) {
    throw const ImageCompressionException('Selected image file is empty.');
  }

  if (isJpegBytes(originalBytes) && originalBytes.length <= maxBytes) {
    return originalBytes;
  }

  for (final step in steps) {
    final candidate = await runCompressionStep(
      filePath,
      step.maxDimension,
      step.quality,
    );
    if (candidate != null &&
        candidate.isNotEmpty &&
        candidate.length <= maxBytes) {
      return candidate;
    }
  }

  throw ImageSizeLimitException(
    'Photo exceeds the ${(maxBytes / 1024).round()} KB OCR limit even after compression. '
    'Please crop closer to the item or choose a smaller photo.',
  );
}

class ImageCompressionException implements Exception {
  const ImageCompressionException(this.message);
  final String message;

  @override
  String toString() => message;
}
