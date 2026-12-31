// scripts/juno-ios-refresh, the service that puts each new build on the iPhone
// when it's plugged in: when it (re)installs, how it backs off and what it says
// when an install fails, the daily warning before the signature runs out, and
// the files it keeps (state written whole, the two builds before the newest).
import 'dart:convert';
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

List<String> _lines(Directory dir, String name) => _read(dir, name).split('\n').where((l) => l.isNotEmpty).toList();

String _secondsAgo(Duration ago) => '${DateTime.now().subtract(ago).millisecondsSinceEpoch ~/ 1000}';

final _now = _secondsAgo(Duration.zero);

const _locked =
    "Couldn't install: Device is locked. Retrying while the phone stays plugged in. "
    'Unlock it, and tap Trust if it asks.';

/// Fake idevice_id, ideviceinfo, gh and xtool in [dir]/bin; returns a PATH with them first.
///
/// [devices] maps the UDIDs connected to their DeviceClass. GitHub's newest build is
/// the run in $NEWEST. xtool fails its first $FAILURES installs with "Error: $ERROR",
/// as it does while the phone is locked, and notes the fake clock at each call in
/// xtool-at. While $AWAY ("from-to", seconds after the start) the phone is unplugged.
String _stubs(Directory dir, {Map<String, String> devices = const {'PHONE': 'iPhone'}}) {
  final bin = Directory('${dir.path}/bin')..createSync(recursive: true);
  void stub(String name, String body) {
    File('${bin.path}/$name').writeAsStringSync('#!/usr/bin/env bash\n$body\n');
    Process.runSync('chmod', ['+x', '${bin.path}/$name']);
  }

  stub('timeout', r'shift; exec "$@"');
  stub('idevice_id', '''
if [ -n "\${AWAY:-}" ]; then
  t=\$((\$(cat "\$JUNO_IOS_DIR/clock") - \$(cat "\$JUNO_IOS_DIR/start")))
  [ \$t -ge \${AWAY%-*} ] && [ \$t -lt \${AWAY#*-} ] && exit 0
fi
${devices.keys.map((u) => 'echo $u').join('\n')}''');
  stub('ideviceinfo', devices.entries.map((d) => '[ "\$2" = ${d.key} ] && echo ${d.value}').join('\n'));
  stub('gh', r'''
case "$2" in
  list) echo "${NEWEST:-}" ;;
  download) echo "build $3" >"${@: -1}/Juno.ipa" ;;
esac''');
  stub('xtool', r'''
n=$(($(cat "$JUNO_IOS_DIR/xtool-calls" 2>/dev/null || echo 0) + 1))
echo $n >"$JUNO_IOS_DIR/xtool-calls"
cat "$JUNO_IOS_DIR/clock" >>"$JUNO_IOS_DIR/xtool-at"
echo "Installing to device: Test phone (udid: $4)"
printf '[Connecting]   0%%\r[Connecting] 100%%\n'
[ $n -gt "${FAILURES:-0}" ] && exit 0
echo "Error: ${ERROR:-Device is locked.}" >&2
exit 1''');
  return '${bin.path}:${Platform.environment['PATH']}';
}

/// Runs the service against [dir] on a fake clock for [run], then stops it. The clock
/// starts now, or at local time [startAt] in [tz]; [stampAt] sets last-install to a
/// local time. Each pause moves the clock on instead of waiting. See [_stubs] for the
/// fake phone, GitHub and xtool. Returns what the service told the user.
List<String> _plugIn(
  Directory dir, {
  String newest = '',
  int failures = 0,
  Map<String, String> devices = const {'PHONE': 'iPhone'},
  Duration run = const Duration(minutes: 2),
  String startAt = '',
  String stampAt = '',
  String tz = 'UTC',
  String away = '',
}) {
  final path = _stubs(dir, devices: devices);
  _bash(
    dir,
    r'''
notify() { echo "$1" >>"$JUNO_IOS_DIR/told"; }
now() { cat "$JUNO_IOS_DIR/clock"; }
sleep() { local c=$(($(now) + $1)); echo $c >"$JUNO_IOS_DIR/clock"; [ $c -lt $END ] || exit 0; }
if [ -n "$START_AT" ]; then date -d "$START_AT" +%s; else date +%s; fi >"$JUNO_IOS_DIR/clock"
cp "$JUNO_IOS_DIR/clock" "$JUNO_IOS_DIR/start"
[ -z "$STAMP_AT" ] || date -d "$STAMP_AT" +%s >"$JUNO_IOS_DIR/last-install"
END=$(($(now) + RUN))
main''',
    env: {
      'PATH': path,
      'NEWEST': newest,
      'FAILURES': '$failures',
      'RUN': '${run.inSeconds}',
      'START_AT': startAt,
      'STAMP_AT': stampAt,
      'TZ': tz,
      'AWAY': away,
    },
  );
  return _lines(dir, 'told');
}

/// Seconds between xtool's calls during [_plugIn].
List<int> _gaps(Directory dir) {
  final at = _lines(dir, 'xtool-at').map(int.parse).toList();
  return [for (var i = 1; i < at.length; i++) at[i] - at[i - 1]];
}

/// What the service would say about the signature at local time [now] in Beirut,
/// with Juno last installed at local time [installed].
String _expiry(String installed, String now) => _bash(
  _layout({}),
  r'now() { date -d "$NOW" +%s; }; date -d "$STAMP_AT" +%s >"$JUNO_IOS_DIR/last-install"; expiry_message',
  env: {'NOW': now, 'STAMP_AT': installed, 'TZ': 'Asia/Beirut'},
);

void main() {
  group('installing', () {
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
      expect(told, ['Phone connected, installing the new version…', _locked, 'Done. Juno is good for another 7 days.']);
      expect(_read(dir, 'xtool-calls'), '2');
      expect(_gaps(dir), [60], reason: 'the first retry comes a minute later');
      expect(_read(dir, 'Juno.ipa'), 'build 300');
      expect(_read(dir, 'installed-run-id'), '300');
    });

    test('without any build, the user is told once per plug-in and nothing is installed', () {
      final dir = _layout({});
      expect(_plugIn(dir), ['No app build found to install.']);
      expect(_read(dir, 'xtool-calls'), '');
    });

    test('a build fetched by hand, or one whose install failed, is installed on the next plug-in', () {
      final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '100\n', 'last-install': _now});
      expect(_bash(dir, 'install_reason'), 'update');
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
  });

  group('renewing', () {
    test('the installed build is renewed once it is 3 days old, not before', () {
      // It used to wait 5 days, which left two days' margin for a phone plugged in daily.
      Directory at(Duration ago) =>
          _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n', 'last-install': _secondsAgo(ago)});
      expect(_bash(at(Duration.zero), 'install_reason'), '');
      expect(_bash(at(const Duration(days: 3) - const Duration(minutes: 1)), 'install_reason'), '');
      expect(_bash(at(const Duration(days: 3)), 'install_reason'), 'renew');
      expect(_bash(at(const Duration(days: 6)), 'install_reason'), 'renew');
    });

    test('plugging in a phone whose install is old renews it, with no expiry warning', () {
      final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n'});
      final told = _plugIn(dir, newest: '200', startAt: '2026-12-18 12:00', stampAt: '2026-12-12 12:00');
      expect(told, ['Phone connected, renewing Juno…', 'Done. Juno is good for another 7 days.']);
      expect(_read(dir, 'last-install'), _bash(dir, 'date -d "2026-12-18 12:00" +%s', env: {'TZ': 'UTC'}));
    });

    test('an empty, garbled or future last-install counts as never installed, so the next plug-in renews', () {
      final future = '${int.parse(_now) + 3 * 24 * 3600}';
      for (final stamp in ['', '\n', 'garbage', '12abc', '17 00', '-5', '1e9', '9999999999999', future]) {
        final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n', 'last-install': stamp});
        expect(_bash(dir, 'last_install'), '0', reason: 'stamp ${stamp.trim()}');
        expect(_bash(dir, 'install_reason'), 'renew', reason: 'stamp ${stamp.trim()}');
        expect(_bash(dir, 'expiry_message'), '', reason: 'never installed: nothing to warn about');
      }
      // Padded or zero-led stamps are still read, and not as octal.
      final padded = _layout({'last-install': '  0$_now  \n'});
      expect(_bash(padded, 'last_install'), _now);
      expect(_bash(_layout({}), 'last_install'), '0', reason: 'no stamp at all');
    });

    test('state files are replaced whole, with no temp files left behind', () {
      final dir = _layout({'run-id': '300\n', 'last-install': 'old'});
      _bash(dir, r'now() { echo 1700000000; }; installed && write_state "$WARNED" 2026-12-18');
      expect(_read(dir, 'last-install'), '1700000000');
      expect(_read(dir, 'installed-run-id'), '300');
      expect(_read(dir, 'last-warned'), '2026-12-18');
      expect(dir.listSync().map((f) => f.uri.pathSegments.last).toSet(), {
        'run-id',
        'last-install',
        'installed-run-id',
        'last-warned',
      });
    });
  });

  group('failed installs', () {
    test('back off 1, 2, 5, 10, then every 15 minutes, and say so once per streak', () {
      final dir = _layout({
        'Juno.ipa': 'build 200',
        'run-id': '200\n',
        'installed-run-id': '100\n',
        'last-install': _now,
      });
      final told = _plugIn(dir, newest: '200', failures: 1000, run: const Duration(hours: 1));
      expect(_gaps(dir), [60, 120, 300, 600, 900, 900]);
      expect(told, ['Phone connected, installing the new version…', _locked]);
      // The last two attempts' logs are kept.
      expect(_read(dir, 'last.log'), contains('Error: Device is locked.'));
      expect(_read(dir, 'last.log.1'), contains('Error: Device is locked.'));
    });

    test('the back-off sequence stays at 15 minutes', () {
      expect(_bash(_layout({}), r'for n in 1 2 3 4 5 6 7 50; do backoff_delay $n; done').split('\n'), [
        '60',
        '120',
        '300',
        '600',
        '900',
        '900',
        '900',
        '900',
      ]);
    });

    test('unplugging ends the streak: plugging in again retries straight away and says so', () {
      final dir = _layout({
        'Juno.ipa': 'build 200',
        'run-id': '200\n',
        'installed-run-id': '100\n',
        'last-install': _now,
      });
      final told = _plugIn(dir, newest: '200', failures: 1, away: '20-40');
      expect(told, [
        'Phone connected, installing the new version…',
        _locked,
        'Phone connected, installing the new version…',
        'Done. Juno is good for another 7 days.',
      ]);
      expect(_gaps(dir), [40], reason: 'not held back by the minute of back-off');
    });

    test("the notice quotes xtool's error instead of always blaming a locked phone", () {
      String notice(String log, {int status = 1}) =>
          _bash(_layout({'last.log': log}), 'failure_notice $status').replaceAll(RegExp(r'/\S+/last\.log'), 'LOG');
      const banner =
          'Waiting for device to be connected...\nInstalling to device: Test (udid: X)\n'
          '[Unpacking app] 100%\r[Provisioning]  33%\n\n';
      expect(
        notice('${banner}Error: Could not start service com.apple.mobile.installation_proxy.\n'),
        "Couldn't install: Could not start service com.apple.mobile.installation_proxy. "
        'Retrying while the phone stays plugged in.',
      );
      expect(
        notice('$banner\x1b[1;31merror:\x1b[0m The developer profile is not trusted\n'),
        "Couldn't install: The developer profile is not trusted. Retrying while the phone stays plugged in. "
        'Unlock it, and tap Trust if it asks.',
      );
      expect(
        notice('${banner}Signing failed: the account must accept new terms\nmore detail\n'),
        "Couldn't install: Signing failed: the account must accept new terms. "
        'Retrying while the phone stays plugged in.',
      );
      expect(
        notice(''),
        "Couldn't install: xtool gave no reason (see LOG). Retrying while the phone stays plugged in.",
      );
      expect(
        notice(banner, status: 124),
        "Couldn't install: xtool was still going after 15 minutes. Retrying while the phone stays plugged in.",
      );
      expect(
        notice(
          '${banner}signing server: /v3/get_headers took 9 tries, HTTP 503\n'
          'Error: POST https://ani.sidestore.io/v3/get_headers failed: HTTP 503. Details:\n{"result":"Busy"}\n',
        ),
        "Couldn't install: the signing server is overloaded. Retrying while the phone stays plugged in.",
      );
    });
  });

  group('xtool-patient, when the signing server is busy', () {
    /// Runs xtool-patient against a server that is busy for its first [busy] answers.
    /// The command it runs asks once, as xtool does, and prints what it got.
    Future<(ProcessResult, List<String>)> ask({required int busy, String patience = '20', int exit = 0}) async {
      final asked = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((q) async {
        asked.add('${q.method} ${q.uri.path} ${await utf8.decoder.bind(q).join()}');
        q.response.statusCode = asked.length > busy ? 200 : 503;
        q.response.headers.set('Retry-After', '1');
        q.response.write(asked.length > busy ? 'signed' : 'Busy');
        await q.response.close();
      });
      final r = await Process.run(
        File('scripts/xtool-patient').absolute.path,
        ['bash', '-c', 'curl -s -w " %{http_code}" -d hello "\$XTL_OMNISETTE_URL/v3/get_headers"; exit $exit'],
        environment: {'XTL_OMNISETTE_URL': 'http://127.0.0.1:${server.port}', 'XTOOL_PATIENCE': patience},
      );
      return (r, asked);
    }

    test('asks again until it answers, with the same request', () async {
      final (r, asked) = await ask(busy: 2);
      expect(r.stdout, 'signed 200');
      expect(asked, List.filled(3, 'POST /v3/get_headers hello'));
      expect(r.stderr, isNot(contains('hello')), reason: 'requests hold sign-in details: never logged');
    });

    test('gives up in the end, and passes on the busy answer', () async {
      final (r, asked) = await ask(busy: 99, patience: '3');
      expect(r.stdout, 'Busy 503');
      expect(asked.length, inInclusiveRange(2, 3));
    });

    test("keeps the command's exit status", () async {
      final (r, _) = await ask(busy: 0, exit: 7);
      expect(r.exitCode, 7);
    });
  });

  group('expiry warning', () {
    test('counts the days left from the last install, in calendar days', () {
      const now = '2026-12-18 12:00';
      expect(_expiry('2026-12-13 12:01', now), '', reason: 'under 5 days: no warning yet');
      expect(_expiry('2026-12-13 12:00', now), 'Juno stops opening in 2 days. Plug in the phone to renew it.');
      expect(_expiry('2026-12-12 08:00', now), 'Juno stops opening tomorrow. Plug in the phone to renew it.');
      expect(_expiry('2026-12-11 15:00', now), 'Juno stops opening today. Plug in the phone to renew it.');
      expect(_expiry('2026-12-11 12:00', now), 'Juno no longer opens until you plug in the phone.');
      expect(_expiry('2026-11-01 10:00', now), 'Juno no longer opens until you plug in the phone.');
      // Across Lebanon's clock change (25 October 2026, back an hour at midnight).
      expect(
        _expiry('2026-10-20 09:00', '2026-10-25 10:00'),
        'Juno stops opening in 2 days. Plug in the phone to renew it.',
      );
      expect(
        _expiry('2026-10-20 09:00', '2026-10-27 07:59'),
        'Juno stops opening today. Plug in the phone to renew it.',
      );
      expect(_expiry('2026-10-20 09:00', '2026-10-27 08:00'), 'Juno no longer opens until you plug in the phone.');
    });

    test('shows once a day while no phone is connected, not on every look', () {
      final dir = _layout({'Juno.ipa': 'x', 'run-id': '200\n', 'installed-run-id': '200\n'});
      final told = _plugIn(
        dir,
        devices: {},
        startAt: '2026-12-18 23:57',
        stampAt: '2026-12-13 12:00',
        tz: 'Asia/Beirut',
        run: const Duration(minutes: 6),
      );
      expect(told, [
        'Juno stops opening in 2 days. Plug in the phone to renew it.',
        'Juno stops opening tomorrow. Plug in the phone to renew it.',
      ]);
      expect(_read(dir, 'last-warned'), '2026-12-19');
      expect(_read(dir, 'xtool-calls'), '');
    });

    test('a warning already shown today is not shown again after a restart', () {
      final dir = _layout({'last-warned': '2026-12-18\n'});
      final told = _bash(
        dir,
        r'now() { date -d "2026-12-18 20:00" +%s; }; date -d "2026-12-13 08:00" +%s >"$LAST"; '
        r'notify() { echo "$1"; }; warn_expiry; warn_expiry',
        env: {'TZ': 'Asia/Beirut', 'LAST': '${dir.path}/last-install'},
      );
      expect(told, '');
    });
  });

  group('builds kept', () {
    test('a new build keeps the two before it, and rolling back by hand sticks', () {
      final dir = _layout({
        'Juno.ipa': 'build 200',
        'run-id': '200\n',
        'installed-run-id': '200\n',
        'Juno.ipa.1': 'build 100',
        'run-id.1': '100\n',
        'Juno.ipa.2': 'build 50',
        'last-install': _now,
      });
      final env = {'PATH': _stubs(dir), 'NEWEST': '300'};
      _bash(dir, 'fetch_latest', env: env);
      expect(
        [
          for (final f in ['Juno.ipa', 'Juno.ipa.1', 'Juno.ipa.2']) _read(dir, f),
        ],
        [
          'build 300',
          'build 200',
          'build 100',
        ],
      );
      expect(
        [
          for (final f in ['run-id', 'run-id.1', 'run-id.2']) _read(dir, f),
        ],
        ['300', '200', '100'],
      );
      expect(dir.listSync().where((f) => f.path.contains('.download.')), isEmpty);
      _bash(dir, 'fetch_latest', env: env);
      expect(_read(dir, 'Juno.ipa.2'), 'build 100', reason: 'the same build again changes nothing');

      // The header's roll-back steps: the previous build goes on and isn't replaced by
      // the bad one again until GitHub has something newer.
      _bash(dir, r'cp "$JUNO_IOS_DIR/Juno.ipa.1" "$JUNO_IOS_DIR/Juno.ipa" && rm -f "$JUNO_IOS_DIR/installed-run-id"');
      expect(_plugIn(dir, newest: '300'), [
        'Phone connected, installing the new version…',
        'Done. Juno is good for another 7 days.',
      ]);
      expect(_read(dir, 'Juno.ipa'), 'build 200');
      expect(_bash(dir, 'install_reason'), '');
    });
  });
}
