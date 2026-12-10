import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final supabaseClientProvider = Provider<SupabaseClient>((ref) {
  return Supabase.instance.client;
});

final authStateChangesProvider = StreamProvider<AuthState>((ref) {
  final client = ref.watch(supabaseClientProvider);
  return client.auth.onAuthStateChange;
});

final currentUserProvider = Provider<User?>((ref) {
  ref.watch(authStateChangesProvider);
  return ref.watch(supabaseClientProvider).auth.currentUser;
});

final signedItemImageUrlProvider = FutureProvider.family<String?, String>((
  ref,
  imagePath,
) async {
  if (imagePath.isEmpty) return null;
  final client = ref.watch(supabaseClientProvider);
  return client.storage.from('item-images').createSignedUrl(imagePath, 300);
});
