import 'package:flutter_test/flutter_test.dart';
import 'package:packagebuddy/updater.dart';
import 'package:packagebuddy/updater_install.dart';

void main() {
  test('isNewerVersion compares dotted versions', () {
    expect(isNewerVersion('0.5.0', '0.4.1'), isTrue);
    expect(isNewerVersion('v0.5.0', '0.5.0'), isFalse);
    expect(isNewerVersion('0.4.1', '0.5.0'), isFalse);
    expect(isNewerVersion('1.0.0', '0.9.9'), isTrue);
  });

  test('parseSha256ForAsset matches filenames cleanly', () {
    const sums = '''
aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  packagebuddy-redux-arm64.apk
bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb *packagebuddy-redux_0.5.0_amd64.deb
''';
    expect(parseSha256ForAsset(sums, 'packagebuddy-redux-arm64.apk'), 'a' * 64);
    expect(parseSha256ForAsset(sums, 'packagebuddy-redux_0.5.0_amd64.deb'), 'b' * 64);
    expect(parseSha256ForAsset(sums, 'missing.deb'), isNull);
  });
}
