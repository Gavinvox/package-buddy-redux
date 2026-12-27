import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../api.dart';
import '../state.dart';
import '../theme.dart';
import '../widgets/common.dart';
import 'settings.dart' show editServerUrl;

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _user = TextEditingController();
  final _pass = TextEditingController();
  bool _busy = false;
  String? _error;
  bool _hide = true;

  Future<void> _login() async {
    if (app.serverUrl.isEmpty) {
      setState(() => _error = 'Set the server address first.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await app.login(_user.text.trim(), _pass.text);
    } on ApiException catch (e) {
      setState(() => _error = e.message);
    } catch (e) {
      setState(() => _error = 'Could not reach the server at ${app.serverUrl}.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recover() async {
    if (app.serverUrl.isEmpty) {
      setState(() => _error = 'Set the server address first.');
      return;
    }
    final userCtrl = TextEditingController(text: _user.text.trim());
    final codeCtrl = TextEditingController();
    final passCtrl = TextEditingController();
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Reset password'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Enter your username and your one-time recovery code from Settings. Resetting your password will sign out all existing sessions and revoke all API tokens.'),
            const SizedBox(height: 12),
            TextField(controller: userCtrl, decoration: const InputDecoration(labelText: 'Username')),
            const SizedBox(height: 10),
            TextField(
              controller: codeCtrl,
              textCapitalization: TextCapitalization.characters,
              decoration: const InputDecoration(labelText: 'Recovery code', hintText: 'XXXX-XXXX-XXXX-XXXX'),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: passCtrl,
              obscureText: true,
              decoration: const InputDecoration(labelText: 'New password', helperText: 'At least 8 characters'),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: const Text('Reset password')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    try {
      await app.api.recoverPassword(userCtrl.text.trim(), codeCtrl.text.trim(), passCtrl.text);
      if (!mounted) return;
      _user.text = userCtrl.text.trim();
      _pass.text = passCtrl.text;
      toast(context, 'Password reset! You can now sign in.');
    } catch (e) {
      if (mounted) showError(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      body: Column(children: [
        Container(height: MediaQuery.paddingOf(context).top + 6, color: theme.appBarTheme.backgroundColor),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 400),
                child: AutofillGroup(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const Center(child: AppLogo(size: 150)),
                    const SizedBox(height: 16),
                    const Text('Package Buddy Redux',
                        textAlign: TextAlign.center, style: TextStyle(fontSize: 34, fontWeight: FontWeight.w300)),
                    Text('Sign in to your server',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontWeight: FontWeight.w300, color: theme.colorScheme.onSurface.withValues(alpha: 0.7))),
                    const SizedBox(height: 28),
                    if (!kIsWeb) ...[
                      OutlinedButton.icon(
                        onPressed: () async {
                          await editServerUrl(context);
                          setState(() {});
                        },
                        icon: const Icon(Icons.dns_outlined),
                        label: Text(app.serverUrl.isEmpty ? 'Set server address' : app.serverUrl),
                      ),
                      const SizedBox(height: 16),
                    ],
                    TextField(
                      controller: _user,
                      autofillHints: const [AutofillHints.username],
                      decoration: const InputDecoration(labelText: 'Username', prefixIcon: Icon(Icons.person_outline)),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _pass,
                      obscureText: _hide,
                      autofillHints: const [AutofillHints.password],
                      onSubmitted: (_) => _login(),
                      decoration: InputDecoration(
                        labelText: 'Password',
                        prefixIcon: const Icon(Icons.lock_outline),
                        suffixIcon: IconButton(
                            tooltip: _hide ? 'Show password' : 'Hide password',
                            icon: Icon(_hide ? Icons.visibility : Icons.visibility_off),
                            onPressed: () => setState(() => _hide = !_hide)),
                      ),
                    ),
                    if (_error != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 12),
                        child: Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
                      ),
                    const SizedBox(height: 20),
                    FilledButton(
                      style: FilledButton.styleFrom(
                          backgroundColor: theme.brightness == Brightness.dark ? const Color(0xFF1976D2) : brandBlue,
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.all(16)),
                      onPressed: _busy ? null : _login,
                      child: _busy
                          ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2.5))
                          : const Text('Sign in', style: TextStyle(fontSize: 16)),
                    ),
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _busy ? null : _recover,
                      child: const Text('Forgot password? Use recovery code'),
                    ),
                    const SizedBox(height: 8),
                    Text('Ask the person who runs the server for an account.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, color: theme.colorScheme.onSurface.withValues(alpha: 0.6))),
                  ]),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }
}
