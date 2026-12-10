import 'dart:convert';

import 'package:flutter/services.dart';

class AppConfig {
  const AppConfig({required this.supabaseUrl, required this.supabaseAnonKey});

  final String supabaseUrl;
  final String supabaseAnonKey;

  static const String _envUrl = String.fromEnvironment('SUPABASE_URL');
  static const String _envAnonKey = String.fromEnvironment('SUPABASE_ANON_KEY');

  static Future<AppConfig> load({AssetBundle? bundle}) async {
    if (_envUrl.isNotEmpty && _envAnonKey.isNotEmpty) {
      return AppConfig(
        supabaseUrl: _envUrl.trim(),
        supabaseAnonKey: _envAnonKey.trim(),
      );
    }

    final assetBundle = bundle ?? rootBundle;
    try {
      final raw = await assetBundle.loadString('assets/config/app_config.json');
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final url = (decoded['SUPABASE_URL'] as String? ?? '').trim();
      final key = (decoded['SUPABASE_ANON_KEY'] as String? ?? '').trim();
      if (url.isNotEmpty &&
          key.isNotEmpty &&
          !url.contains('your-project-ref') &&
          !key.contains('your-supabase')) {
        return AppConfig(supabaseUrl: url, supabaseAnonKey: key);
      }
    } catch (_) {
      // Missing local git-ignored file falls through to explicit config error.
    }

    throw const AppConfigException(
      'Missing Supabase configuration. Copy assets/config/app_config.example.json '
      'to assets/config/app_config.json (git-ignored) or pass '
      '--dart-define=SUPABASE_URL=... and --dart-define=SUPABASE_ANON_KEY=....',
    );
  }
}

class AppConfigException implements Exception {
  const AppConfigException(this.message);
  final String message;

  @override
  String toString() => message;
}
