import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../core/constants/categories.dart';
import '../../core/models/item_model.dart';
import '../../core/supabase/supabase_providers.dart';
import '../../core/utils/image_compression.dart';
import '../../core/utils/image_labeling.dart';
import '../feed/feed_providers.dart';
import '../matches/matches_providers.dart';
import '../profile/profile_providers.dart';

typedef ImageCompressor = Future<Uint8List> Function(String filePath);

typedef LocalImageAnalyzer = Future<LocalImageAnalysis> Function(
  String filePath, {
  required String title,
  required String note,
  String locationText,
  ItemCategory? userCategory,
});

final imageCompressorProvider = Provider<ImageCompressor>((ref) {
  return (String filePath) => compressImageForOcrUpload(filePath);
});

final localImageAnalyzerProvider = Provider<LocalImageAnalyzer>((ref) {
  return (
    String filePath, {
    required String title,
    required String note,
    String locationText = '',
    ItemCategory? userCategory,
  }) => analyzeImageOnDevice(
    filePath,
    title: title,
    note: note,
    locationText: locationText,
    userCategory: userCategory,
  );
});

class OcrPrivacyConsentNotifier extends Notifier<bool> {
  @override
  bool build() => false;

  void acknowledge() {
    state = true;
  }
}

final ocrPrivacyConsentProvider =
    NotifierProvider<OcrPrivacyConsentNotifier, bool>(
      OcrPrivacyConsentNotifier.new,
    );

enum PostStage {
  idle,
  compressing,
  uploading,
  analyzing,
  analyzed,
  rejected,
  failed,
}

class PostFlowState {
  const PostFlowState({
    this.stage = PostStage.idle,
    this.itemId,
    this.item,
    this.clientAnalysis,
    this.errorMessage,
    this.invocationFailed = false,
  });

  final PostStage stage;
  final String? itemId;
  final ItemModel? item;
  final LocalImageAnalysis? clientAnalysis;
  final String? errorMessage;
  final bool invocationFailed;

  bool get isBusy =>
      stage == PostStage.compressing ||
      stage == PostStage.uploading ||
      stage == PostStage.analyzing;

  PostFlowState copyWith({
    PostStage? stage,
    String? itemId,
    ItemModel? item,
    LocalImageAnalysis? clientAnalysis,
    String? errorMessage,
    bool? invocationFailed,
    bool clearError = false,
  }) {
    return PostFlowState(
      stage: stage ?? this.stage,
      itemId: itemId ?? this.itemId,
      item: item ?? this.item,
      clientAnalysis: clientAnalysis ?? this.clientAnalysis,
      errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
      invocationFailed: invocationFailed ?? this.invocationFailed,
    );
  }
}

final postControllerProvider = NotifierProvider<PostController, PostFlowState>(
  PostController.new,
);

class PostController extends Notifier<PostFlowState> {
  static const _uuid = Uuid();
  static const int _maxUploadBytes = kMaxOcrImageBytes;
  StreamSubscription<List<Map<String, dynamic>>>? _itemSubscription;

  @override
  PostFlowState build() {
    ref.onDispose(_cancelSubscription);
    return const PostFlowState();
  }

  void _cancelSubscription() {
    _itemSubscription?.cancel();
    _itemSubscription = null;
  }

  void reset() {
    _cancelSubscription();
    state = const PostFlowState();
  }

  Future<void> submitItem({
    required ItemType type,
    required String title,
    required String locationText,
    required String note,
    required String imagePathOnDevice,
    ItemCategory? userCategory,
  }) async {
    final client = ref.read(supabaseClientProvider);
    final user = client.auth.currentUser;
    if (user == null) {
      state = state.copyWith(
        stage: PostStage.failed,
        errorMessage: 'You must be signed in to post an item.',
      );
      return;
    }

    _cancelSubscription();
    final itemId = _uuid.v4();
    final storagePath = '${user.id}/$itemId.jpg';
    var uploadedToStorage = false;

    try {
      state = PostFlowState(stage: PostStage.compressing, itemId: itemId);

      final localAnalyze = ref.read(localImageAnalyzerProvider);
      final clientAnalysis = await localAnalyze(
        imagePathOnDevice,
        title: title.trim(),
        note: note.trim(),
        locationText: locationText.trim(),
        userCategory: userCategory,
      );

      final compress = ref.read(imageCompressorProvider);
      final bytes = await compress(imagePathOnDevice);
      if (bytes.length > _maxUploadBytes) {
        throw const ImageSizeLimitException(
          'Compressed photo exceeds the 900 KB OCR limit. Please crop closer or pick another photo.',
        );
      }

      state = state.copyWith(
        stage: PostStage.uploading,
        clientAnalysis: clientAnalysis,
        clearError: true,
      );

      await client.storage
          .from('item-images')
          .uploadBinary(
            storagePath,
            bytes,
            fileOptions: const FileOptions(
              contentType: 'image/jpeg',
              upsert: false,
            ),
          );
      uploadedToStorage = true;

      final inserted = await client
          .from('items')
          .insert({
            'id': itemId,
            'owner_id': user.id,
            'type': type.value,
            'title': title.trim(),
            'note': note.trim(),
            'location_text': locationText.trim(),
            'image_path': storagePath,
            'status': 'processing',
          })
          .select()
          .single();

      final initialItem = ItemModel.fromJson(inserted);
      state = state.copyWith(
        stage: PostStage.analyzing,
        item: initialItem,
        clientAnalysis: clientAnalysis,
        invocationFailed: false,
        clearError: true,
      );

      ref.invalidate(myItemsProvider);
      _subscribeToItem(itemId);
      await _invokeAnalyzeItem(itemId, clientAnalysis: clientAnalysis);
    } catch (e) {
      if (uploadedToStorage && state.item == null) {
        try {
          await client.storage.from('item-images').remove([storagePath]);
        } catch (_) {
          // Best-effort cleanup of orphan image if DB insert fails.
        }
      }
      state = state.copyWith(
        stage: PostStage.failed,
        errorMessage: e.toString(),
      );
    }
  }

  Future<void> retryAnalyze() async {
    final itemId = state.itemId;
    if (itemId == null) return;

    state = state.copyWith(
      stage: PostStage.analyzing,
      invocationFailed: false,
      clearError: true,
    );
    _subscribeToItem(itemId);
    await _invokeAnalyzeItem(itemId, clientAnalysis: state.clientAnalysis);
  }

  Future<void> _invokeAnalyzeItem(
    String itemId, {
    LocalImageAnalysis? clientAnalysis,
  }) async {
    final client = ref.read(supabaseClientProvider);
    try {
      final response = await client.functions.invoke(
        'analyze-item',
        body: {
          'itemId': itemId,
          if (clientAnalysis != null)
            'clientAnalysis': clientAnalysis.toClientAnalysisPayload(),
        },
      );
      if (response.status >= 400) {
        await _refreshItemSnapshot(itemId, preserveErrorOnProcessing: true);
        if (state.stage == PostStage.analyzing) {
          state = state.copyWith(
            stage: PostStage.failed,
            invocationFailed: true,
            errorMessage:
                'Analysis service returned HTTP ${response.status}. You can retry safely.',
          );
        }
        return;
      }
      await _refreshItemSnapshot(itemId);
    } catch (e) {
      await _refreshItemSnapshot(itemId, preserveErrorOnProcessing: true);
      if (state.stage == PostStage.analyzing) {
        state = state.copyWith(
          stage: PostStage.failed,
          invocationFailed: true,
          errorMessage:
              'Analysis service could not be reached yet ($e). Tap Retry Analysis.',
        );
      }
    }
  }

  Future<void> _refreshItemSnapshot(
    String itemId, {
    bool preserveErrorOnProcessing = false,
  }) async {
    try {
      final client = ref.read(supabaseClientProvider);
      final row = await client
          .from('items')
          .select()
          .eq('id', itemId)
          .maybeSingle();
      if (row != null) {
        final item = ItemModel.fromJson(row);
        if (preserveErrorOnProcessing && item.status == ItemStatus.processing) {
          return;
        }
        _applyItemUpdate(item);
      }
    } catch (_) {
      // Snapshot refresh is best-effort alongside Realtime stream.
    }
  }

  void _subscribeToItem(String itemId) {
    _cancelSubscription();
    final client = ref.read(supabaseClientProvider);
    _itemSubscription = client
        .from('items')
        .stream(primaryKey: ['id'])
        .eq('id', itemId)
        .listen(
          (rows) {
            if (rows.isEmpty) return;
            _applyItemUpdate(ItemModel.fromJson(rows.first));
          },
          onError: (_) {
            // Keep UI functional even if stream drops temporarily.
          },
        );
  }

  void _applyItemUpdate(ItemModel updated) {
    PostStage nextStage;
    switch (updated.status) {
      case ItemStatus.processing:
        nextStage = PostStage.analyzing;
      case ItemStatus.analyzed:
      case ItemStatus.active:
      case ItemStatus.resolved:
        nextStage = PostStage.analyzed;
      case ItemStatus.rejected:
        nextStage = PostStage.rejected;
      case ItemStatus.failed:
      case ItemStatus.expired:
        nextStage = PostStage.failed;
    }

    state = state.copyWith(
      stage: nextStage,
      item: updated,
      invocationFailed: false,
      errorMessage: updated.status == ItemStatus.failed
          ? _formatFailureMessage(updated.errorCode)
          : null,
      clearError: updated.status != ItemStatus.failed,
    );

    if (nextStage == PostStage.analyzed || nextStage == PostStage.rejected) {
      ref.invalidate(feedItemsProvider);
      ref.invalidate(myItemsProvider);
      ref.invalidate(impactCountersProvider);
      if (updated.status == ItemStatus.active ||
          updated.status == ItemStatus.resolved) {
        ref.invalidate(matchesListProvider);
      }
    }
  }

  String _formatFailureMessage(String? errorCode) {
    switch (errorCode) {
      case 'OCR_IMAGE_TOO_LARGE':
        return 'Photo exceeds the 900 KB OCR size limit. Please attach a smaller or cropped photo.';
      case 'OCR_SPACE_QUOTA_EXCEEDED':
        return 'Daily/monthly OCR limit reached. Please try again later.';
      case 'OCR_SPACE_RATE_LIMITED':
      case 'OCR_SPACE_TIMEOUT':
      case 'OCR_SPACE_NETWORK':
        return 'OCR service is temporarily busy ($errorCode). Tap Retry Analysis.';
      case 'OCR_SPACE_NOT_CONFIGURED':
      case 'OCR_SPACE_INVALID_KEY':
        return 'OCR service configuration error ($errorCode). Contact support.';
      default:
        return 'Item analysis failed (${errorCode ?? 'UNKNOWN_ERROR'}). You can retry.';
    }
  }
}
