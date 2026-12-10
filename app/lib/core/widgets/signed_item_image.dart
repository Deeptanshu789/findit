import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../supabase/supabase_providers.dart';

class SignedItemImage extends ConsumerWidget {
  const SignedItemImage({
    super.key,
    required this.imagePath,
    this.height = 180,
    this.width = double.infinity,
    this.fit = BoxFit.cover,
  });

  final String imagePath;
  final double height;
  final double width;
  final BoxFit fit;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final urlAsync = ref.watch(signedItemImageUrlProvider(imagePath));
    final colorScheme = Theme.of(context).colorScheme;

    return SizedBox(
      height: height,
      width: width,
      child: urlAsync.when(
        data: (url) {
          if (url == null || url.isEmpty) {
            return _placeholder(
              colorScheme,
              Icons.image_not_supported_outlined,
            );
          }
          return Image.network(
            url,
            fit: fit,
            loadingBuilder: (context, child, loadingProgress) {
              if (loadingProgress == null) return child;
              return _placeholder(colorScheme, Icons.image_outlined);
            },
            errorBuilder: (_, _, _) =>
                _placeholder(colorScheme, Icons.broken_image_outlined),
          );
        },
        loading: () => Container(
          color: colorScheme.surfaceContainerHighest,
          child: const Center(child: CircularProgressIndicator(strokeWidth: 2)),
        ),
        error: (_, _) => _placeholder(colorScheme, Icons.broken_image_outlined),
      ),
    );
  }

  Widget _placeholder(ColorScheme colorScheme, IconData icon) {
    return Container(
      color: colorScheme.surfaceContainerHighest,
      child: Center(
        child: Icon(icon, size: 36, color: colorScheme.onSurfaceVariant),
      ),
    );
  }
}
