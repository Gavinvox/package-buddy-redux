// Secure auth token storage on Android and Linux, with automatic migration
// from legacy shared_preferences and locked-keyring detection on Linux autostart.
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _kSecureKey = 'auth_token';
const _kLegacyPrefKey = 'token';
const _kHasSecureToken = 'has_secure_token';
const _kCachedUser = 'cached_user';

enum TokenReadStatus { ok, empty, locked }

class TokenReadResult {
  const TokenReadResult({this.token, required this.status, this.error});
  final String? token;
  final TokenReadStatus status;
  final String? error;
}

bool get _useSecureStorage =>
    !kIsWeb && (defaultTargetPlatform == TargetPlatform.android || defaultTargetPlatform == TargetPlatform.linux);

const _storage = FlutterSecureStorage();

/// Read the saved token with bounded retries when Linux gnome-keyring / Secret Service
/// is still unlocking at login. Distinguishes a locked keyring from a missing token.
Future<TokenReadResult> readSavedTokenStatus(
  SharedPreferences prefs, {
  int retries = 3,
  Duration retryDelay = const Duration(milliseconds: 1200),
}) async {
  if (!_useSecureStorage) {
    final t = prefs.getString(_kLegacyPrefKey);
    return (t != null && t.isNotEmpty)
        ? TokenReadResult(token: t, status: TokenReadStatus.ok)
        : const TokenReadResult(status: TokenReadStatus.empty);
  }
  Object? lastError;
  for (var attempt = 0; attempt < retries; attempt++) {
    try {
      final secure = await _storage.read(key: _kSecureKey);
      if (secure != null && secure.isNotEmpty) {
        await prefs.setBool(_kHasSecureToken, true);
        if (prefs.containsKey(_kLegacyPrefKey)) {
          await prefs.remove(_kLegacyPrefKey);
        }
        return TokenReadResult(token: secure, status: TokenReadStatus.ok);
      }
      final legacy = prefs.getString(_kLegacyPrefKey);
      if (legacy != null && legacy.isNotEmpty) {
        // Migrate existing v0.4.x token into secure storage so the user stays logged in.
        await _storage.write(key: _kSecureKey, value: legacy);
        await prefs.setBool(_kHasSecureToken, true);
        await prefs.remove(_kLegacyPrefKey);
        return TokenReadResult(token: legacy, status: TokenReadStatus.ok);
      }
      return const TokenReadResult(status: TokenReadStatus.empty);
    } catch (e) {
      lastError = e;
      if (attempt + 1 < retries) {
        await Future<void>.delayed(retryDelay);
      }
    }
  }
  // All secure-storage attempts failed. Check for a plaintext fallback first.
  final fallback = prefs.getString(_kLegacyPrefKey);
  if (fallback != null && fallback.isNotEmpty) {
    return TokenReadResult(token: fallback, status: TokenReadStatus.ok);
  }
  // If we previously stored a secure token (or have a cached user profile from v0.5.0),
  // report the keyring as locked instead of silently dropping the user to LoginScreen.
  final hadSession = (prefs.getBool(_kHasSecureToken) ?? false) ||
      ((prefs.getString(_kCachedUser) ?? '').isNotEmpty);
  if (hadSession) {
    return TokenReadResult(
      status: TokenReadStatus.locked,
      error: lastError?.toString() ?? 'System keyring is locked or unavailable.',
    );
  }
  return const TokenReadResult(status: TokenReadStatus.empty);
}

/// Convenience helper for background checks (returns the token or null).
Future<String?> readSavedToken(SharedPreferences prefs) async {
  final res = await readSavedTokenStatus(prefs, retries: 1, retryDelay: Duration.zero);
  return res.token;
}

Future<void> writeSavedToken(SharedPreferences prefs, String token) async {
  if (!_useSecureStorage) {
    await prefs.setString(_kLegacyPrefKey, token);
    return;
  }
  try {
    await _storage.write(key: _kSecureKey, value: token);
    await prefs.setBool(_kHasSecureToken, true);
    await prefs.remove(_kLegacyPrefKey);
  } catch (_) {
    await prefs.setString(_kLegacyPrefKey, token);
  }
}

Future<void> deleteSavedToken(SharedPreferences prefs) async {
  await prefs.remove(_kLegacyPrefKey);
  await prefs.remove(_kHasSecureToken);
  if (!_useSecureStorage) return;
  try {
    await _storage.delete(key: _kSecureKey);
  } catch (_) {}
}
