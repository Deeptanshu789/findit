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

  int get scorePercent => (score * 100).round().clamp(0, 100);

  factory MatchModel.fromJson(Map<String, dynamic> json) {
    final lostRaw = json['lost_item'];
    final foundRaw = json['found_item'];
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
    );
  }
}
