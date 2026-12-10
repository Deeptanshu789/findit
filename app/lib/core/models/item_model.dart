import '../constants/categories.dart';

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
    required this.description,
    this.ocrText,
    this.containsId = false,
    this.ocrProvider,
    this.ocrStatus,
    this.ocrOutcomeCode,
  });

  final bool isValidItem;
  final ItemCategory category;
  final List<String> colors;
  final String? brand;
  final List<String> features;
  final String description;
  final String? ocrText;
  final bool containsId;
  final String? ocrProvider;
  final String? ocrStatus;
  final String? ocrOutcomeCode;

  factory ItemAiData.fromJson(Map<String, dynamic> json) {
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

  ItemCategory get category => ai?.category ?? ItemCategory.other;

  factory ItemModel.fromJson(Map<String, dynamic> json) {
    final aiRaw = json['ai'];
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
    );
  }
}
