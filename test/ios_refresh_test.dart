// scripts/juno-ios-refresh, the service that puts each new build on the iPhone
// when it's plugged in: when it (re)installs, and that an install that fails
// because the phone is locked is retried until it lands.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

final _script = File('scripts/juno-ios-refresh').absolute.path;

/// A folder laid out like ~/.local/share/juno-ios, removed after the test.
Directory _layout(Map<String, String> files) {
  final dir = Directory.systemTemp.createTempSync('juno-ios-');
  addTearDown(() => dir.deleteSync(recursive: true));
  files.forEach((name, text) => File('${dir.path}/$name').writeAsStringSync(text));
  return dir;
}

/// Runs bash [code] with the script's functions loaded, against [dir].
String _bash(Directory dir, String code, {Map<String, String> env = const {}}) {
  final r = Process.runSync(
    'bash',
    ['-c', 'source "\$1" && $code', 'bash', _script],
    environment: {'JUNO_IOS_DIR': dir.path, ...env},
  );
  expect(r.exitCode, 0, reason: '${r.stderr}');
  return (r.stdout as String).trim();
}

String _read(Directory dir, String name) {
  final f = File('${dir.path}/$name');
  return f.existsSync() ? f.readAsStringSync().trim() : '';
}

String _secondsAgo(Duration ago) => '${DateTime.now().subtract(ago).millisecondsSinceEpoch ~/ 1000}';

final _now = _secondsAgo(Duration.zero);

/// Plugs a phone into the service, against [dir], until its third pause. GitHub's
/// newest build is run [newest] (none when empty), and xtool fails its first
/// [failures] installs, as it does while the phone is locked. Returns what the
/// service told the user.
List<String> _plugIn(
  Directory dir, {
  required String newest,
  int failures = 0,
  Map<String, String> devices = const {'PHONE': 'iPhone'},
}) {
  final bin = Directory('${dir.path}/bin')..createSync();
  void stub(String name, String body) {
    File('${bin.path}/$name').writeAsStringSync('#!/usr/bin/env bash\n$body\n');
    Process.runSync('chmod', ['+x', '${bin.path}/$name']);
  }

  stub('timeout', r'shift; exec "$@"');
  stub('idevice_id', devices.keys.map((u) => 'echo $u').join('\n'));
  stub('ideviceinfo', devices.entries.map((d) => '[ "\$2" = ${d.key} ] && echo ${d.value}').join('\n'));
  stub('gh', r'''
case "$2" in
  list) echo "$NEWEST" ;;
  download) echo "build $3" >"${@: -1}/Juno.ipa" ;;
esac''');
  stub('xtool', r'''
n=$(($(cat "$JUNO_IOS_DIR/xtool-calls" 2>/dev/null || echo 0) + 1))
echo $n >"$JUNO_IOS_DIR/xtool-calls"
[ $n -gt "$FAILURES" ]''');

  _bash(
    dir,
    r'''
notify() { echo "$1" >>"$JUNO_IOS_DIR/told"; }
pauses=0
sleep() { pauses=$((pauses + 1)); [ $pauses -lt 3 ] || exit 0; }
main''',
    env: {'PATH': '${bin.path}:${Platform.environment['PATH']}', 'NEWEST': newest, 'FAILURES': '$failures'},
  );
  return _read(dir, 'told').split('\n').where((l) => l.isNotEmpty).toList();
}

void main() {
  test('an install that fails because the phone is locked is retried until the new build is on', () {
    // The old script only installed a build downloaded on that very plug-in, so
    // the retry a minute later found nothing new and left the old build on.
    final dir = _layout({
      'Juno.ipa': 'build 200',
      'run-id': '200\n',
      'installed-run-id': '200\n',
      'last-install': _now,
    });
    final told = _plugIn(dir, newest: '300', failures: 1);
    expect(told, [
      'Phone connected, installing the new version…',
      "Couldn't install. Unlock the phone; retrying in a minute.",
      'Phone connected, installing the new version…',
      'Done. Juno is good for another 7 days.',
    ]);
    expect(_read(dir, 'xtool-calls'), '2');
    expect(_read(dir, 'Juno.ipa'), 'build 300');
    expect(_read(dir, 'installed-run-id'), '300');
  });

  test('without any build, the user is told once per plug-in and nothing is installed', () {
    final dir = _layout({});
    expect(_plugIn(dir, newest: ''), ['No app build found to install.']);
    expect(_read(dir, 'xtool-calls'), '');
  });

  test('a build fetched by hand, or one whose install failed, is installed on the next plug-in', () {
    final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '100\n', 'last-install': _now});
    expect(_bash(dir, 'install_reason'), 'update');
  });

  test('the installed build is left alone until its signature needs renewing', () {
    final fresh = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n', 'last-install': _now});
    expect(_bash(fresh, 'install_reason'), '');
    final old = _secondsAgo(const Duration(days: 6));
    final due = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n', 'last-install': old});
    expect(_bash(due, 'install_reason'), 'renew');
  });

  test("before the first record of what's installed, the cached build is installed once", () {
    final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'last-install': _now});
    expect(_bash(dir, 'install_reason'), 'update');
    _bash(dir, 'installed');
    expect(_read(dir, 'installed-run-id'), '200');
    expect(_bash(dir, 'install_reason'), '');
  });

  test('nothing to install without a build', () {
    expect(_bash(_layout({}), 'install_reason'), '');
  });

  test('an iPad plugged in is left alone: the app goes to the iPhone', () {
    // It used to take the first device idevice_id listed, so it tried to install on the iPad.
    final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'last-install': _now});
    expect(_plugIn(dir, newest: '200', devices: {'IPAD': 'iPad'}), isEmpty);
    expect(_read(dir, 'xtool-calls'), '');
    expect(_bash(dir, 'pick_device', env: {'PATH': '${dir.path}/bin:${Platform.environment['PATH']}'}), '');
  });

  test('a devices file picks the devices by UDID, so the iPad can be added', () {
    final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'last-install': _now, 'devices': 'IPAD  # the iPad\n'});
    expect(_plugIn(dir, newest: '200', devices: {'IPAD': 'iPad', 'PHONE': 'iPhone'}), [
      'Phone connected, installing the new version…',
      'Done. Juno is good for another 7 days.',
    ]);
  });
}
