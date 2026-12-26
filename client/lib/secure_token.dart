// Secure auth token storage on Android and Linux, with automatic migration
// from legacy shared_preferences and a safe fallback if Linux keyring is unavailable.
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kSecureKey = 'auth_token';
const _kLegacyPrefKey = 'token';

bool get _useSecureStorage =>
    !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.linux);

const _storage = FlutterSecureStorage();

/// Read the saved token, transparently migrating any legacy shared_preferences token
/// into secure storage on Android and Linux.
Future<String?> readSavedToken(SharedPreferences prefs) async {
  if (!_useSecureStorage) {
    return prefs.getString(_kLegacyPrefKey);
  }
  try {
    final secure = await _storage.read(key: _kSecureKey);
    if (secure != null && secure.isNotEmpty) {
      // Ensure any stale plaintext copy is removed.
      if (prefs.containsKey(_kLegacyPrefKey)) {
        await prefs.remove(_kLegacyPrefKey);
      }
      return secure;
    }
    final legacy = prefs.getString(_kLegacyPrefKey);
    if (legacy != null && legacy.isNotEmpty) {
      // Migrate existing v0.4.x token into secure storage so the user stays logged in.
      await _storage.write(key: _kSecureKey, value: legacy);
      await prefs.remove(_kLegacyPrefKey);
      return legacy;
    }
    return null;
  } catch (_) {
    // Keyring / libsecret unavailable (e.g. headless or minimal Linux session): safe fallback.
    return prefs.getString(_kLegacyPrefKey);
  }
}

Future<void> writeSavedToken(SharedPreferences prefs, String token) async {
  if (!_useSecureStorage) {
    await prefs.setString(_kLegacyPrefKey, token);
    return;
  }
  try {
    await _storage.write(key: _kSecureKey, value: token);
    await prefs.remove(_kLegacyPrefKey);
  } catch (_) {
    await prefs.setString(_kLegacyPrefKey, token);
  }
}

Future<void> deleteSavedToken(SharedPreferences prefs) async {
  await prefs.remove(_kLegacyPrefKey);
  if (!_useSecureStorage) return;
  try {
    await _storage.delete(key: _kSecureKey);
  } catch (_) {}
}
