import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/constants/categories.dart';
import '../../core/models/item_model.dart';
import '../../core/utils/ocr_masking.dart';
import 'post_controller.dart';

class PostScreen extends ConsumerStatefulWidget {
  const PostScreen({super.key});

  @override
  ConsumerState<PostScreen> createState() => _PostScreenState();
}

class _PostScreenState extends ConsumerState<PostScreen> {
  final _formKey = GlobalKey<FormState>();
  final _titleController = TextEditingController();
  final _locationController = TextEditingController();
  final _noteController = TextEditingController();
  final _picker = ImagePicker();

  ItemType _selectedType = ItemType.lost;
  ItemCategory? _selectedCategory;
  XFile? _pickedImage;

  @override
  void dispose() {
    _titleController.dispose();
    _locationController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _pickImage(ImageSource source) async {
    try {
      final file = await _picker.pickImage(
        source: source,
        maxWidth: 1600,
        maxHeight: 1600,
      );
      if (file != null && mounted) {
        setState(() => _pickedImage = file);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not select photo: $e')));
      }
    }
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_pickedImage == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please attach a photo of the item.')),
      );
      return;
    }

    final consented = ref.read(ocrPrivacyConsentProvider);
    if (!consented) {
      final accepted = await _showOcrPrivacyDisclosureDialog();
      if (!accepted || !mounted) return;
      ref.read(ocrPrivacyConsentProvider.notifier).acknowledge();
    }

    await ref
        .read(postControllerProvider.notifier)
        .submitItem(
          type: _selectedType,
          title: _titleController.text,
          locationText: _locationController.text,
          note: _noteController.text,
          imagePathOnDevice: _pickedImage!.path,
          userCategory: _selectedCategory,
        );
  }

  Future<bool> _showOcrPrivacyDisclosureDialog() async {
    final result = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('External Text Recognition Notice'),
        content: const Text(
          'To read printed labels, your original photo is sent to OCR.space '
          '(an external OCR service) before FindIt masks student IDs or long '
          'numbers on its server.\n\n'
          'Visual object labeling and dominant color extraction run locally '
          'on your device.\n\n'
          'If your photo includes sensitive identification numbers you do not '
          'want processed externally, please cover them before submitting.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('I Understand & Continue'),
          ),
        ],
      ),
    );
    return result == true;
  }

  void _resetForm() {
    ref.read(postControllerProvider.notifier).reset();
    _titleController.clear();
    _locationController.clear();
    _noteController.clear();
    setState(() {
      _pickedImage = null;
      _selectedType = ItemType.lost;
      _selectedCategory = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final postState = ref.watch(postControllerProvider);
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final isLocked = postState.isBusy || postState.stage == PostStage.analyzed;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Post Item'),
        actions: [
          if (postState.stage != PostStage.idle && !postState.isBusy)
            TextButton(onPressed: _resetForm, child: const Text('New Post')),
        ],
      ),
      body: SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Form(
          key: _formKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SegmentedButton<ItemType>(
                segments: const [
                  ButtonSegment<ItemType>(
                    value: ItemType.lost,
                    label: Text('I Lost Something'),
                    icon: Icon(Icons.search_off),
                  ),
                  ButtonSegment<ItemType>(
                    value: ItemType.found,
                    label: Text('I Found Something'),
                    icon: Icon(Icons.volunteer_activism_outlined),
                  ),
                ],
                selected: {_selectedType},
                onSelectionChanged: isLocked
                    ? null
                    : (val) => setState(() => _selectedType = val.first),
              ),
              const SizedBox(height: 16),
              GestureDetector(
                onTap: isLocked ? null : _showPhotoSourceSheet,
                child: Container(
                  height: 200,
                  decoration: BoxDecoration(
                    color: colorScheme.surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: colorScheme.outlineVariant),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: _pickedImage != null
                      ? Stack(
                          fit: StackFit.expand,
                          children: [
                            Image.file(
                              File(_pickedImage!.path),
                              fit: BoxFit.cover,
                            ),
                            if (!isLocked)
                              Positioned(
                                right: 8,
                                bottom: 8,
                                child: FilledButton.tonalIcon(
                                  onPressed: _showPhotoSourceSheet,
                                  icon: const Icon(Icons.edit),
                                  label: const Text('Change'),
                                ),
                              ),
                          ],
                        )
                      : Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.add_a_photo_outlined,
                              size: 42,
                              color: colorScheme.primary,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              'Tap to take or pick a photo',
                              style: theme.textTheme.titleSmall,
                            ),
                            const SizedBox(height: 4),
                            Text(
                              'Compressed to <= 900 KB JPEG (max 1280px) before upload',
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: colorScheme.onSurfaceVariant,
                              ),
                            ),
                          ],
                        ),
                ),
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _titleController,
                enabled: !isLocked,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Title',
                  hintText: 'e.g. Black HydroFlask Bottle',
                ),
                validator: (val) {
                  if (val == null || val.trim().isEmpty) {
                    return 'Enter a short title';
                  }
                  if (val.trim().length > 120) {
                    return 'Title must be 120 characters or less';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<ItemCategory?>(
                initialValue: _selectedCategory,
                decoration: const InputDecoration(
                  labelText: 'Category (Optional)',
                  prefixIcon: Icon(Icons.category_outlined),
                ),
                items: [
                  const DropdownMenuItem<ItemCategory?>(
                    value: null,
                    child: Text('Auto-detect (On-Device ML Kit)'),
                  ),
                  ...ItemCategory.values.map(
                    (cat) => DropdownMenuItem<ItemCategory?>(
                      value: cat,
                      child: Text(cat.label),
                    ),
                  ),
                ],
                onChanged: isLocked
                    ? null
                    : (val) => setState(() => _selectedCategory = val),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _locationController,
                enabled: !isLocked,
                textInputAction: TextInputAction.next,
                decoration: const InputDecoration(
                  labelText: 'Campus Location',
                  hintText: 'e.g. Central Library 2nd Floor',
                  prefixIcon: Icon(Icons.place_outlined),
                ),
              ),
              const SizedBox(height: 12),
              TextFormField(
                controller: _noteController,
                enabled: !isLocked,
                maxLines: 3,
                decoration: const InputDecoration(
                  labelText: 'Additional Notes',
                  hintText: 'Any distinguishing marks or time seen',
                ),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: colorScheme.surfaceContainerLow,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(color: colorScheme.outlineVariant),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.privacy_tip_outlined,
                      size: 18,
                      color: colorScheme.primary,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Text scan notice: Original photos are sent to OCR.space '
                        'servers before FindIt masks ID digits on the backend. '
                        'Object labels and colors are extracted on-device. '
                        'Cover sensitive ID digits if needed before uploading.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              if (postState.stage == PostStage.idle)
                FilledButton.icon(
                  onPressed: _submit,
                  icon: const Icon(Icons.cloud_upload_outlined),
                  label: const Text('Submit Item'),
                ),
              if (postState.stage != PostStage.idle) ...[
                _PostStatusCard(
                  postState: postState,
                  onRetryAnalyze: () =>
                      ref.read(postControllerProvider.notifier).retryAnalyze(),
                  onRetryUpload: _submit,
                  onViewItem: postState.item != null
                      ? () => context.push('/item/${postState.item!.id}')
                      : null,
                  onReset: _resetForm,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _showPhotoSourceSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.camera_alt_outlined),
              title: const Text('Take Photo'),
              onTap: () {
                Navigator.of(ctx).pop();
                _pickImage(ImageSource.camera);
              },
            ),
            ListTile(
              leading: const Icon(Icons.photo_library_outlined),
              title: const Text('Choose from Gallery'),
              onTap: () {
                Navigator.of(ctx).pop();
                _pickImage(ImageSource.gallery);
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _PostStatusCard extends StatelessWidget {
  const _PostStatusCard({
    required this.postState,
    required this.onRetryAnalyze,
    required this.onRetryUpload,
    required this.onReset,
    this.onViewItem,
  });

  final PostFlowState postState;
  final VoidCallback onRetryAnalyze;
  final VoidCallback onRetryUpload;
  final VoidCallback onReset;
  final VoidCallback? onViewItem;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final item = postState.item;
    final ai = item?.ai;

    String statusTitle;
    String statusSubtitle;
    IconData statusIcon;
    Color accentColor;

    switch (postState.stage) {
      case PostStage.idle:
        return const SizedBox.shrink();
      case PostStage.compressing:
        statusTitle = 'Preparing photo...';
        statusSubtitle = 'Labeling on-device with ML Kit and optimizing JPEG (<= 900 KB, max 1280px).';
        statusIcon = Icons.photo_size_select_large;
        accentColor = colorScheme.primary;
      case PostStage.uploading:
        statusTitle = 'Uploading...';
        statusSubtitle = 'Saving photo securely to private storage.';
        statusIcon = Icons.cloud_upload_outlined;
        accentColor = colorScheme.primary;
      case PostStage.analyzing:
        statusTitle = 'Scanning text with OCR.space...';
        statusSubtitle =
            'Extracting label text (with ID masking) and validating metadata.';
        statusIcon = Icons.document_scanner_outlined;
        accentColor = colorScheme.primary;
      case PostStage.analyzed:
        if (item?.status == ItemStatus.analyzed) {
          if (item?.isMatchingFailed == true) {
            statusTitle = 'Analyzed — Match Retry Needed';
            statusSubtitle =
                'Analysis succeeded, but automatic matching failed (${item?.matchErrorCode ?? 'MATCH_FAILED'}). Open item details to retry matching.';
            statusIcon = Icons.warning_amber_rounded;
            accentColor = colorScheme.error;
          } else {
            statusTitle = 'Analyzed — Matching in Progress';
            statusSubtitle = 'Your item is analyzed and queued for automatic matching. It goes live in the campus feed once matching completes.';
            statusIcon = Icons.sync;
            accentColor = colorScheme.primary;
          }
        } else {
          statusTitle = 'Analyzed & Active';
          statusSubtitle =
              'Your item is live and indexed for campus lexical matching.';
          statusIcon = Icons.check_circle_outline;
          accentColor = colorScheme.primary;
        }
      case PostStage.rejected:
        statusTitle = 'Photo Rejected';
        statusSubtitle =
            'Please upload a clear photo showing a single lost or found item.';
        statusIcon = Icons.block;
        accentColor = colorScheme.error;
      case PostStage.failed:
        statusTitle = postState.item != null
            ? 'Analysis Unavailable'
            : 'Upload Failed';
        statusSubtitle =
            postState.errorMessage ?? 'Something went wrong while posting.';
        statusIcon = Icons.error_outline;
        accentColor = colorScheme.error;
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(statusIcon, color: accentColor),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    statusTitle,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: accentColor,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              statusSubtitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colorScheme.onSurfaceVariant,
              ),
            ),
            if (postState.isBusy) ...[
              const SizedBox(height: 12),
              const LinearProgressIndicator(),
            ],
            if (ai != null) ...[
              const Divider(height: 24),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  Chip(
                    avatar: Icon(ai.category.icon, size: 16),
                    label: Text(ai.category.label),
                  ),
                  if (ai.brand != null) Chip(label: Text('Brand: ${ai.brand}')),
                  ...ai.colors.map((c) => Chip(label: Text(c))),
                ],
              ),
              if (ai.description.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(ai.description, style: theme.textTheme.bodyMedium),
              ],
              if (ai.labels.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: ai.labels
                      .map(
                        (l) => Chip(
                          label: Text(
                            '${l.label} (${(l.confidence * 100).round()}%)',
                          ),
                        ),
                      )
                      .toList(),
                ),
              ] else if (ai.features.isNotEmpty) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: ai.features
                      .map((f) => Chip(label: Text(f)))
                      .toList(),
                ),
              ],
              if (ai.ocrText != null) ...[
                const SizedBox(height: 10),
                Text(
                  ai.containsId
                      ? 'Detected Text (Masked for Privacy)'
                      : 'Detected Text',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  formatSafeOcrText(ai.ocrText!, containsId: ai.containsId),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
            if (postState.stage == PostStage.failed) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: item != null ? onRetryAnalyze : onRetryUpload,
                      icon: const Icon(Icons.refresh),
                      label: Text(
                        item != null ? 'Retry Analysis' : 'Retry Upload',
                      ),
                    ),
                  ),
                ],
              ),
            ],
            if (postState.stage == PostStage.analyzed &&
                onViewItem != null) ...[
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton(
                      onPressed: onReset,
                      child: const Text('Post Another'),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: FilledButton(
                      onPressed: onViewItem,
                      child: const Text('View Item'),
                    ),
                  ),
                ],
              ),
            ],
            if (postState.stage == PostStage.rejected) ...[
              const SizedBox(height: 14),
              OutlinedButton.icon(
                onPressed: onReset,
                icon: const Icon(Icons.restart_alt),
                label: const Text('Try Another Photo'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
