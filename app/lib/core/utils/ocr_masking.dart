/// Defensively masks long digit sequences (4+ digits) in OCR text when an item
/// is flagged as containing ID-like information, preserving only the last 2
/// digits per sequence.
String formatSafeOcrText(String rawText, {required bool containsId}) {
  final trimmed = rawText.trim();
  if (trimmed.isEmpty) return '';
  if (!containsId) return trimmed;

  return trimmed.replaceAllMapped(RegExp(r'\d{4,}'), (match) {
    final digits = match.group(0)!;
    final maskedLen = digits.length - 2;
    return '${'•' * maskedLen}${digits.substring(digits.length - 2)}';
  });
}
