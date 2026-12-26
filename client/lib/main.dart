// Package Buddy Redux client: one code base for web, Android and Linux desktop.
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'desktop.dart';
import 'notify.dart';
import 'screens/add.dart';
import 'screens/detail.dart';
import 'screens/home.dart';
import 'screens/login.dart';
import 'state.dart';
import 'theme.dart';
import 'updater.dart';
import 'widgets/common.dart';

const _shareChannel = MethodChannel('packagebuddy/share');

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await app.init();
  onOpenPackage = _openPackage;
  await initNotifications();
  await initDesktop();
  final id = pendingOpenPackage;
  pendingOpenPackage = null;
  runApp(const PackageBuddyApp());
  if (id != null) _openPackage(id);
  _initShareListener();
}

void _initShareListener() {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  _shareChannel.setMethodCallHandler((call) async {
    if (call.method == 'onSharedText' && call.arguments is String) {
      _openAddWithSharedText(call.arguments as String);
    }
  });
  _shareChannel.invokeMethod<String>('getInitialSharedText').then((text) {
    if (text != null && text.trim().isNotEmpty) {
      _openAddWithSharedText(text.trim());
    }
  }).catchError((_) {});
}

void _openAddWithSharedText(String raw) {
  void go() {
    final nav = navigatorKey.currentState;
    if (nav == null || !app.ready || app.user == null) {
      Future.delayed(const Duration(milliseconds: 300), go);
      return;
    }
    nav.push(MaterialPageRoute(builder: (_) => AddScreen(initialNumber: raw)));
  }
  go();
}

void _openPackage(int id) {
  showDesktopWindow();
  void go() {
    final nav = navigatorKey.currentState;
    if (nav == null || !app.ready || app.user == null) {
      Future.delayed(const Duration(milliseconds: 300), go);
      return;
    }
    nav.push(MaterialPageRoute(builder: (_) => DetailScreen(packageId: id)));
  }
  go();
}

class PackageBuddyApp extends StatelessWidget {
  const PackageBuddyApp({super.key});
  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) => MaterialApp(
        title: 'Package Buddy Redux',
        navigatorKey: navigatorKey,
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light),
        darkTheme: buildTheme(Brightness.dark),
        themeMode: app.themeMode,
        home: !app.ready
            ? const Scaffold(body: Center(child: AppLogo(size: 150)))
            : app.user != null
                ? StartupHooks(child: HomeScreen(key: ValueKey(app.user!.id), initialTab: _initialTab()))
                : (app.offline && app.api.token != null)
                    ? const _OfflineRetryScreen()
                    : const LoginScreen(),
      ),
    );
  }

  /// '#history' or '#sending' in the address opens that tab (handy for bookmarks).
  int _initialTab() {
    final f = Uri.base.fragment;
    return f.contains('history') ? 2 : (f.contains('sending') ? 1 : 0);
  }
}

class _OfflineRetryScreen extends StatefulWidget {
  const _OfflineRetryScreen();
  @override
  State<_OfflineRetryScreen> createState() => _OfflineRetryScreenState();
}

class _OfflineRetryScreenState extends State<_OfflineRetryScreen> {
  bool _retrying = false;

  Future<void> _retry() async {
    setState(() => _retrying = true);
    await app.retryConnection();
    if (mounted) setState(() => _retrying = false);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 400),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const AppLogo(size: 120),
              const SizedBox(height: 16),
              const Text('Server unreachable', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w400)),
              const SizedBox(height: 8),
              Text(
                app.offlineError ?? 'Could not reach ${app.serverUrl}. Your session is still saved.',
                textAlign: TextAlign.center,
                style: TextStyle(color: theme.colorScheme.onSurface.withValues(alpha: 0.7)),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _retrying ? null : _retry,
                icon: _retrying
                    ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.refresh),
                label: const Text('Retry'),
              ),
              const SizedBox(height: 12),
              TextButton(
                onPressed: () => app.logout(),
                child: const Text('Sign out'),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Runs once after a successful login or when a saved session is restored:
/// notification / battery prompts, then the daily update check.
class StartupHooks extends StatefulWidget {
  const StartupHooks({super.key, required this.child});
  final Widget child;
  @override
  State<StartupHooks> createState() => _StartupHooksState();
}

class _StartupHooksState extends State<StartupHooks> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    await runNotificationOnboarding(context);
    if (!mounted) return;
    await Future<void>.delayed(const Duration(seconds: 1));
    if (!mounted) return;
    await maybeCheckForAppUpdates(context);
    startDesktopUpdateTimer(() => navigatorKey.currentContext);
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
