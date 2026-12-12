import 'item_model.dart';

enum MatchStatus {
  pending('pending', 'Pending Review'),
  confirmed('confirmed', 'Confirmed'),
  rejected('rejected', 'Rejected');

  const MatchStatus(this.value, this.label);
  final String value;
  final String label;

  static MatchStatus fromValue(String raw) {
    for (final status in MatchStatus.values) {
      if (status.value == raw) return status;
    }
    return MatchStatus.pending;
  }
}

enum MatchResolutionDecision {
  confirmed('confirmed'),
  rejected('rejected');

  const MatchResolutionDecision(this.value);
  final String value;
}

class MatchResolutionResult {
  const MatchResolutionResult({
    required this.matchId,
    required this.status,
    required this.alreadyResolved,
    required this.lostItemId,
    required this.foundItemId,
    required this.lostItemStatus,
    required this.foundItemStatus,
    this.supersededMatchIds = const [],
  });

  final String matchId;
  final MatchStatus status;
  final bool alreadyResolved;
  final String lostItemId;
  final String foundItemId;
  final ItemStatus lostItemStatus;
  final ItemStatus foundItemStatus;
  final List<String> supersededMatchIds;

  factory MatchResolutionResult.fromJson(Map<String, dynamic> json) {
    return MatchResolutionResult(
      matchId: json['match_id'] as String? ?? '',
      status: MatchStatus.fromValue(json['status'] as String? ?? 'pending'),
      alreadyResolved: json['already_resolved'] as bool? ?? false,
      lostItemId: json['lost_item_id'] as String? ?? '',
      foundItemId: json['found_item_id'] as String? ?? '',
      lostItemStatus: ItemStatus.fromValue(
        json['lost_item_status'] as String? ?? 'active',
      ),
      foundItemStatus: ItemStatus.fromValue(
        json['found_item_status'] as String? ?? 'active',
      ),
      supersededMatchIds:
          (json['superseded_match_ids'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .where((e) => e.isNotEmpty)
              .toList(),
    );
  }
}

class MatchModel {
  const MatchModel({
    required this.id,
    required this.lostItemId,
    required this.foundItemId,
    required this.score,
    required this.reason,
    required this.status,
    required this.participants,
    required this.createdAt,
    this.lostItem,
    this.foundItem,
    this.resolvedBy,
    this.resolvedAt,
  });

  final String id;
  final String lostItemId;
  final String foundItemId;
  final double score;
  final String reason;
  final MatchStatus status;
  final List<String> participants;
  final DateTime createdAt;
  final ItemModel? lostItem;
  final ItemModel? foundItem;
  final String? resolvedBy;
  final DateTime? resolvedAt;

  int get scorePercent => (score * 100).round().clamp(0, 100);

  MatchModel copyWith({
    MatchStatus? status,
    ItemModel? lostItem,
    ItemModel? foundItem,
    String? resolvedBy,
    DateTime? resolvedAt,
  }) {
    return MatchModel(
      id: id,
      lostItemId: lostItemId,
      foundItemId: foundItemId,
      score: score,
      reason: reason,
      status: status ?? this.status,
      participants: participants,
      createdAt: createdAt,
      lostItem: lostItem ?? this.lostItem,
      foundItem: foundItem ?? this.foundItem,
      resolvedBy: resolvedBy ?? this.resolvedBy,
      resolvedAt: resolvedAt ?? this.resolvedAt,
    );
  }

  factory MatchModel.fromJson(Map<String, dynamic> json) {
    final lostRaw = json['lost_item'];
    final foundRaw = json['found_item'];
    final rawResolvedAt = json['resolved_at'] as String?;
    return MatchModel(
      id: json['id'] as String,
      lostItemId: json['lost_item_id'] as String,
      foundItemId: json['found_item_id'] as String,
      score: (json['score'] as num?)?.toDouble() ?? 0.0,
      reason: json['reason'] as String? ?? '',
      status: MatchStatus.fromValue(json['status'] as String? ?? 'pending'),
      participants: (json['participants'] as List<dynamic>? ?? const [])
          .map((e) => e.toString())
          .toList(),
      createdAt: DateTime.parse(json['created_at'] as String),
      lostItem: lostRaw is Map<String, dynamic>
          ? ItemModel.fromJson(lostRaw)
          : null,
      foundItem: foundRaw is Map<String, dynamic>
          ? ItemModel.fromJson(foundRaw)
          : null,
      resolvedBy: json['resolved_by'] as String?,
      resolvedAt: rawResolvedAt != null && rawResolvedAt.isNotEmpty
          ? DateTime.tryParse(rawResolvedAt)
          : null,
    );
  }
}
