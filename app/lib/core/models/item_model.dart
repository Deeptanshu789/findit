import '../constants/categories.dart';
import '../utils/image_labeling.dart';

enum ItemType {
  lost('lost', 'Lost'),
  found('found', 'Found');

  const ItemType(this.value, this.label);
  final String value;
  final String label;

  static ItemType fromValue(String raw) {
    return raw == 'found' ? ItemType.found : ItemType.lost;
  }
}

enum ItemStatus {
  processing('processing', 'Processing'),
  analyzed('analyzed', 'Analyzed'),
  active('active', 'Active'),
  resolved('resolved', 'Resolved'),
  expired('expired', 'Expired'),
  rejected('rejected', 'Rejected'),
  failed('failed', 'Failed');

  const ItemStatus(this.value, this.label);
  final String value;
  final String label;

  static ItemStatus fromValue(String raw) {
    for (final status in ItemStatus.values) {
      if (status.value == raw) return status;
    }
    return ItemStatus.processing;
  }
}

class ItemAiData {
  const ItemAiData({
    required this.isValidItem,
    required this.category,
    required this.colors,
    this.brand,
    required this.features,
    this.labels = const [],
    required this.description,
    this.ocrText,
    this.containsId = false,
    this.ocrProvider,
    this.ocrStatus,
    this.ocrOutcomeCode,
    this.visionProvider,
  });

  final bool isValidItem;
  final ItemCategory category;
  final List<String> colors;
  final String? brand;
  final List<String> features;
  final List<ImageLabelResult> labels;
  final String description;
  final String? ocrText;
  final bool containsId;
  final String? ocrProvider;
  final String? ocrStatus;
  final String? ocrOutcomeCode;
  final String? visionProvider;

  factory ItemAiData.fromJson(Map<String, dynamic> json) {
    final rawLabels = json['labels'] as List<dynamic>? ?? const [];
    final parsedLabels = rawLabels
        .whereType<Map<dynamic, dynamic>>()
        .map(
          (entry) => ImageLabelResult.fromJson(
            entry.map((k, v) => MapEntry(k.toString(), v)),
          ),
        )
        .where((l) => l.label.isNotEmpty)
        .toList();

    return ItemAiData(
      isValidItem: json['isValidItem'] as bool? ?? true,
      category: ItemCategory.fromValue(json['category'] as String?),
      colors: (json['colors'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toList(),
      brand: (json['brand'] as String?)?.trim().isEmpty == true
          ? null
          : (json['brand'] as String?),
      features: (json['features'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .where((e) => e.isNotEmpty)
          .toList(),
      labels: parsedLabels,
      description: (json['description'] as String? ?? '').trim(),
      ocrText: (json['ocrText'] as String?)?.trim().isEmpty == true
          ? null
          : (json['ocrText'] as String?),
      containsId: json['containsId'] as bool? ?? false,
      ocrProvider: (json['ocrProvider'] as String?)?.trim().isEmpty == true
          ? null
          : (json['ocrProvider'] as String?),
      ocrStatus: (json['ocrStatus'] as String?)?.trim().isEmpty == true
          ? null
          : (json['ocrStatus'] as String?),
      ocrOutcomeCode:
          (json['ocrOutcomeCode'] as String?)?.trim().isEmpty == true
          ? null
          : (json['ocrOutcomeCode'] as String?),
      visionProvider:
          (json['visionProvider'] as String?)?.trim().isEmpty == true
          ? null
          : (json['visionProvider'] as String?),
    );
  }
}

class ItemModel {
  const ItemModel({
    required this.id,
    required this.ownerId,
    required this.type,
    required this.title,
    required this.note,
    required this.locationText,
    required this.imagePath,
    required this.status,
    required this.createdAt,
    required this.updatedAt,
    this.ai,
    this.errorCode,
    this.matchStatus,
    this.matchErrorCode,
  });

  final String id;
  final String ownerId;
  final ItemType type;
  final String title;
  final String note;
  final String locationText;
  final String imagePath;
  final ItemStatus status;
  final DateTime createdAt;
  final DateTime updatedAt;
  final ItemAiData? ai;
  final String? errorCode;
  final String? matchStatus;
  final String? matchErrorCode;

  ItemCategory get category => ai?.category ?? ItemCategory.other;

  bool get isMatchingFailed =>
      status == ItemStatus.analyzed && matchStatus == 'failed';

  factory ItemModel.fromJson(Map<String, dynamic> json) {
    final aiRaw = json['ai'];
    final rawMatchStatus = (json['match_status'] as String?)?.trim();
    final rawMatchError = (json['match_error_code'] as String?)?.trim();
    return ItemModel(
      id: json['id'] as String,
      ownerId: json['owner_id'] as String,
      type: ItemType.fromValue(json['type'] as String? ?? 'lost'),
      title: json['title'] as String? ?? '',
      note: json['note'] as String? ?? '',
      locationText: json['location_text'] as String? ?? '',
      imagePath: json['image_path'] as String? ?? '',
      status: ItemStatus.fromValue(json['status'] as String? ?? 'processing'),
      createdAt: DateTime.parse(json['created_at'] as String),
      updatedAt: DateTime.parse(
        (json['updated_at'] as String?) ?? (json['created_at'] as String),
      ),
      ai: aiRaw is Map<String, dynamic> ? ItemAiData.fromJson(aiRaw) : null,
      errorCode: json['error_code'] as String?,
      matchStatus: rawMatchStatus?.isEmpty == true ? null : rawMatchStatus,
      matchErrorCode: rawMatchError?.isEmpty == true ? null : rawMatchError,
    );
  }
}
