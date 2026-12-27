import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'desktop.dart';
import 'version.dart';

enum InstallResult { okRestart, openedInstaller, needInstallPermission, openedPage, failed }

const _install = MethodChannel('packagebuddy/install');

/// Parse a standard SHA256SUMS.txt file and return the expected hex digest for [fileName].
String? parseSha256ForAsset(String sumsText, String fileName) {
  for (final rawLine in sumsText.split(RegExp(r'\r?\n'))) {
    final line = rawLine.trim();
    if (line.isEmpty || line.startsWith('#')) continue;
    final m = RegExp(r'^([0-9a-fA-F]{64})\s+\*?(.+)$').firstMatch(line);
    if (m == null) continue;
    final hash = m.group(1)!.toLowerCase();
    final name = p.basename(m.group(2)!.trim());
    if (name == fileName) return hash;
  }
  return null;
}

Future<void> _verifySha256(http.Client client, AppRelease release, String fileName, File file) async {
  final sumsUrl = release.sha256Url;
  if (sumsUrl == null || sumsUrl.isEmpty) {
    throw Exception('SHA-256 verification failed: release is missing $kSha256AssetName.');
  }
  final r = await client.get(Uri.parse(sumsUrl), headers: {
    'User-Agent': 'PackageBuddyRedux/$kClientVersion',
  }).timeout(const Duration(seconds: 30));
  if (r.statusCode != 200) {
    throw Exception('SHA-256 verification failed: could not download $kSha256AssetName (HTTP ${r.statusCode}).');
  }
  final expected = parseSha256ForAsset(r.body, fileName);
  if (expected == null) {
    throw Exception('SHA-256 verification failed: $fileName not found in $kSha256AssetName.');
  }
  final bytes = await file.readAsBytes();
  final actual = sha256.convert(bytes).toString().toLowerCase();
  if (actual != expected) {
    try { await file.delete(); } catch (_) {}
    throw Exception('SHA-256 checksum mismatch for $fileName. Aborting install.');
  }
}

Future<InstallResult> downloadAndInstall(AppRelease release, {required void Function(double? p) onProgress}) async {
  final url = Platform.isAndroid ? release.apkUrl : release.debUrl;
  final name = Platform.isAndroid ? release.apkName : release.debName;
  if (url == null || name == null) return InstallResult.openedPage;
  final dir = await getTemporaryDirectory();
  final file = File(p.join(dir.path, name));
  final client = http.Client();
  try {
    final req = http.Request('GET', Uri.parse(url));
    req.headers['User-Agent'] = 'PackageBuddyRedux/$kClientVersion';
    final res = await client.send(req);
    if (res.statusCode != 200) return InstallResult.failed;
    final total = res.contentLength ?? 0;
    final sink = file.openWrite();
    var got = 0;
    await for (final chunk in res.stream) {
      sink.add(chunk);
      got += chunk.length;
      if (total > 0) onProgress(got / total);
    }
    await sink.close();
    onProgress(null);
    // Verify SHA-256 checksum against SHA256SUMS.txt before launching OS installer.
    await _verifySha256(client, release, name, file);
    if (Platform.isAndroid) return await _installApk(file.path);
    if (Platform.isLinux) return await _installDeb(file.path);
    return InstallResult.openedPage;
  } finally {
    client.close();
  }
}

Future<InstallResult> _installApk(String path) async {
  try {
    final can = await _install.invokeMethod<bool>('canInstall') ?? false;
    if (!can) {
      await _install.invokeMethod('requestInstallPermission');
      return InstallResult.needInstallPermission;
    }
    await _install.invokeMethod('installApk', path);
    return InstallResult.openedInstaller;
  } catch (_) {
    return InstallResult.failed;
  }
}

Future<InstallResult> _installDeb(String path) async {
  final pkexec = await _which('pkexec');
  if (pkexec == null) return InstallResult.openedPage;
  final r = await Process.run(pkexec, ['apt-get', 'install', '-y', path], runInShell: false);
  if (r.exitCode == 0) return InstallResult.okRestart;
  return InstallResult.failed;
}

Future<String?> _which(String name) async {
  final r = await Process.run('which', [name]);
  if (r.exitCode != 0) return null;
  final s = (r.stdout as String).trim();
  return s.isEmpty ? null : s;
}

Future<void> restartApp() async {
  final exe = Platform.resolvedExecutable;
  final env = Map.of(Platform.environment);
  if (Platform.isLinux) {
    // Release the tray icon and delay relaunch briefly so GTK single-instance
    // releases its D-Bus name before the updated process starts.
    await destroyDesktopTray();
    await Process.start(
      'sh',
      ['-c', r'sleep 1; exec "$1"', '_', exe],
      mode: ProcessStartMode.detached,
      environment: env,
    );
  } else {
    await Process.start(exe, const [], mode: ProcessStartMode.detached, environment: env);
  }
  exit(0);
}
