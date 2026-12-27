// App-wide state: server URL, secure login token, offline cache, theme.
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'models.dart';
import 'notify.dart';
import 'secure_token.dart';

const _kCachedUser = 'cached_user';
const _kCachedPkgPrefix = 'cached_pkgs_';

class AppState extends ChangeNotifier {
  late SharedPreferences _prefs;
  late Api api;
  bool ready = false;
  UserInfo? user;
  bool offline = false;
  String? offlineError;
  bool keyringLocked = false;
  String? keyringError;
  ThemeMode themeMode = ThemeMode.dark; // dark by default
  String serverUrl = '';

  /// Bumped whenever packages change, so every list reloads.
  final ValueNotifier<int> revision = ValueNotifier(0);
  void packagesChanged() => revision.value++;

  /// On the web the app is served by the server itself, so it talks to its own origin.
  static String get sameOrigin {
    final u = Uri.base.removeFragment().replace(query: '');
    var s = u.resolve('.').toString();
    if (s.endsWith('?')) s = s.substring(0, s.length - 1);
    return s.endsWith('/') ? s.substring(0, s.length - 1) : s;
  }

  bool get needsServerUrl => !kIsWeb;

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    themeMode = switch (_prefs.getString('theme')) {
      'light' => ThemeMode.light,
      'system' => ThemeMode.system,
      _ => ThemeMode.dark,
    };
    serverUrl = _prefs.getString('server_url') ?? (kIsWeb ? sameOrigin : '');
    final tokRes = await readSavedTokenStatus(_prefs);
    if (tokRes.status == TokenReadStatus.locked) {
      keyringLocked = true;
      keyringError = tokRes.error;
      api = Api(baseUrl: serverUrl, token: null);
    } else {
      keyringLocked = false;
      keyringError = null;
      api = Api(baseUrl: serverUrl, token: tokRes.token);
      if (api.token != null && serverUrl.isNotEmpty) {
        await _loadSession();
      }
    }
    ready = true;
    notifyListeners();
  }

  Future<bool> _loadSession() async {
    try {
      user = await api.me();
      offline = false;
      offlineError = null;
      await _prefs.setString(_kCachedUser, jsonEncode(user!.j));
      return true;
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await _clearToken();
        return false;
      }
      // 5xx or non-auth server error: keep token and use cached profile if available.
      offline = true;
      offlineError = e.message;
      user ??= _readCachedUser();
      return false;
    } catch (e) {
      // Network/timeout error: keep token and show cached profile + offline banner.
      offline = true;
      offlineError = 'Could not reach server';
      user ??= _readCachedUser();
      return false;
    }
  }

  UserInfo? _readCachedUser() {
    final raw = _prefs.getString(_kCachedUser);
    if (raw == null || raw.isEmpty) return null;
    try {
      return UserInfo.fromJson(jsonDecode(raw));
    } catch (_) {
      return null;
    }
  }

  void markOffline([String? reason]) {
    if (!offline || (reason != null && reason != offlineError)) {
      offline = true;
      offlineError = reason ?? 'Could not reach server';
      notifyListeners();
    }
  }

  void markOnline() {
    if (offline) {
      offline = false;
      offlineError = null;
      notifyListeners();
    }
  }

  Future<bool> retryConnection() async {
    if (api.token == null || serverUrl.isEmpty) return false;
    final ok = await _loadSession();
    if (ok) packagesChanged();
    notifyListeners();
    return ok;
  }

  Future<bool> retryKeyringUnlock() async {
    final tokRes = await readSavedTokenStatus(_prefs, retries: 2, retryDelay: const Duration(milliseconds: 600));
    if (tokRes.status == TokenReadStatus.locked) {
      keyringLocked = true;
      keyringError = tokRes.error;
      notifyListeners();
      return false;
    }
    keyringLocked = false;
    keyringError = null;
    api = Api(baseUrl: serverUrl, token: tokRes.token);
    var ok = false;
    if (api.token != null && serverUrl.isNotEmpty) {
      ok = await _loadSession();
      if (ok) packagesChanged();
    }
    notifyListeners();
    return ok;
  }

  Future<void> refreshUser() async {
    if (api.token == null) return;
    try {
      user = await api.me();
      await _prefs.setString(_kCachedUser, jsonEncode(user!.j));
      markOnline();
      notifyListeners();
    } catch (_) {}
  }

  Future<void> cachePackages(String key, List<Pkg> items) async {
    try {
      await _prefs.setString('$_kCachedPkgPrefix$key', jsonEncode(items.map((p) => p.j).toList()));
    } catch (_) {}
  }

  List<Pkg>? readCachedPackages(String key) {
    final raw = _prefs.getString('$_kCachedPkgPrefix$key');
    if (raw == null || raw.isEmpty) return null;
    try {
      final list = jsonDecode(raw) as List;
      return list.map((e) => Pkg.fromJson(e)).toList();
    } catch (_) {
      return null;
    }
  }

  Future<void> _clearCache() async {
    await _prefs.remove(_kCachedUser);
    for (final k in _prefs.getKeys().where((k) => k.startsWith(_kCachedPkgPrefix)).toList()) {
      await _prefs.remove(k);
    }
  }

  Future<void> setTheme(ThemeMode m) async {
    themeMode = m;
    await _prefs.setString('theme', m.name);
    notifyListeners();
  }

  Future<void> setServerUrl(String url) async {
    var u = url.trim();
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    if (u.isNotEmpty && !u.startsWith('http')) u = 'http://$u';
    serverUrl = u;
    api.baseUrl = u;
    await _prefs.setString('server_url', u);
    notifyListeners();
  }

  Future<void> login(String username, String password) async {
    final device = kIsWeb ? 'Web browser' : 'Package Buddy Redux app (${defaultTargetPlatform.name})';
    final token = await api.login(username, password, device);
    await writeSavedToken(_prefs, token);
    user = await api.me();
    offline = false;
    offlineError = null;
    keyringLocked = false;
    keyringError = null;
    await _prefs.setString(_kCachedUser, jsonEncode(user!.j));
    await _prefs.remove(kNotifyCursor); // new session: start notifications from now
    if (notificationsSupported) {
      await afterLogin();
      checkForUpdates(refreshFirst: false);
    }
    notifyListeners();
  }

  Future<void> logout() async {
    await api.logout();
    await _clearToken();
    notifyListeners();
  }

  Future<void> _clearToken() async {
    api.token = null;
    user = null;
    offline = false;
    offlineError = null;
    keyringLocked = false;
    keyringError = null;
    await deleteSavedToken(_prefs);
    await _clearCache();
  }

  /// Called when any request comes back 401 (token expired or revoked).
  Future<void> sessionExpired() async {
    await _clearToken();
    notifyListeners();
  }
}

final app = AppState();
