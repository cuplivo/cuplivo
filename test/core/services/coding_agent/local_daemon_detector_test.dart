import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:Cuplivo/core/services/coding_agent/local_daemon_detector.dart';

late Directory _home;

/// 43-char base64url token, the shape the daemon mints.
const _token = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopq';
const _listen = '127.0.0.1:6767';

Future<void> _writeDaemonFiles({
  int pid = 4242,
  String listen = _listen,
  String? token = _token,
}) async {
  await _home.create(recursive: true);
  await File(p.join(_home.path, 'paseo.pid')).writeAsString(
    jsonEncode(<String, Object?>{
      'pid': pid,
      'listen': listen,
      'startedAt': '2026-01-01T00:00:00.000Z',
    }),
  );
  if (token != null) {
    await File(
      p.join(_home.path, 'local-credential'),
    ).writeAsString('$token\n');
  }
}

LocalCodingAgentDaemonDetector _detector({
  Set<String> alive = const <String>{'4242'},
}) => LocalCodingAgentDaemonDetector(
  isPidAlive: (pid) => alive.contains(pid) ? pid : null,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    _home = await Directory.systemTemp.createTemp('paseo_home_test_');
    addTearDown(() async {
      if (await _home.exists()) await _home.delete(recursive: true);
    });
  });

  group('LocalCodingAgentDaemonDetector', () {
    test(
      'a live pid lock plus a valid credential detects the daemon',
      () async {
        await _writeDaemonFiles();

        final daemon = await _detector().detect(paseoHome: _home.path);

        expect(daemon, isNotNull);
        expect(daemon!.listen, _listen);
        expect(daemon.pid, 4242);
        expect(daemon.paseoHome, _home.path);
        expect(daemon.localCredential, _token);
      },
    );

    test('the credential never appears in toString', () async {
      await _writeDaemonFiles();

      final daemon = await _detector().detect(paseoHome: _home.path);

      expect(daemon, isNotNull);
      expect(daemon.toString(), isNot(contains(_token)));
    });

    test('a stale pid lock reads as not running', () async {
      await _writeDaemonFiles();

      final daemon = await _detector(
        alive: const <String>{},
      ).detect(paseoHome: _home.path);

      expect(daemon, isNull);
    });

    test('a missing credential file reads as not running', () async {
      await _writeDaemonFiles(token: null);

      expect(await _detector().detect(paseoHome: _home.path), isNull);
    });

    test('a malformed credential token reads as not running', () async {
      await _writeDaemonFiles(token: 'too-short');

      expect(await _detector().detect(paseoHome: _home.path), isNull);
    });

    test('an absent home reads as not running, never an error', () async {
      expect(await _detector().detect(paseoHome: _home.path), isNull);
    });

    test('a malformed pid lock reads as not running', () async {
      await _home.create(recursive: true);
      await File(p.join(_home.path, 'paseo.pid')).writeAsString('not json');
      await File(
        p.join(_home.path, 'local-credential'),
      ).writeAsString('$_token\n');

      expect(await _detector().detect(paseoHome: _home.path), isNull);
    });

    test('candidateHomes honors PASEO_HOME and expands ~', () {
      final detector = _detector();

      expect(
        detector.candidateHomes(
          environment: const <String, String>{'PASEO_HOME': '/custom/paseo'},
          homeDirectory: '/home/user',
        ),
        <String>['/custom/paseo'],
      );
      expect(
        detector.candidateHomes(
          environment: const <String, String>{'PASEO_HOME': '~/alt'},
          homeDirectory: '/home/user',
        ),
        <String>[p.join('/home/user', 'alt')],
      );
      expect(
        detector.candidateHomes(
          environment: const <String, String>{},
          homeDirectory: '/home/user',
        ),
        <String>[p.join('/home/user', '.paseo')],
      );
      expect(
        detector.candidateHomes(
          environment: const <String, String>{},
          homeDirectory: null,
        ),
        isEmpty,
      );
    });

    test('detect falls back to the default home when none is pinned', () async {
      final defaultHome = Directory(p.join(_home.path, '.paseo'));
      await defaultHome.create(recursive: true);
      await File(p.join(defaultHome.path, 'paseo.pid')).writeAsString(
        jsonEncode(<String, Object?>{
          'pid': 4242,
          'listen': _listen,
          'startedAt': '2026-01-01T00:00:00.000Z',
        }),
      );
      await File(
        p.join(defaultHome.path, 'local-credential'),
      ).writeAsString('$_token\n');

      final daemon = await _detector().detect(
        environment: const <String, String>{},
        homeDirectory: _home.path,
      );

      expect(daemon, isNotNull);
      expect(daemon!.paseoHome, defaultHome.path);
    });

    test('an explicit PASEO_HOME wins over the default home', () async {
      await _writeDaemonFiles();

      final daemon = await _detector().detect(
        environment: <String, String>{
          'PASEO_HOME': _home.path,
          'HOME': '/nonexistent-home-for-this-test',
        },
        homeDirectory: '/nonexistent-home-for-this-test',
      );

      expect(daemon, isNotNull);
      expect(daemon!.paseoHome, _home.path);
    });
  });
}
