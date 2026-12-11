import 'dart:convert';

import 'package:Cuplivo/core/services/paseo_client/transport/daemon_endpoints.dart';
import 'package:Cuplivo/core/services/paseo_client/transport/host_target.dart';
import 'package:flutter_test/flutter_test.dart';

String _offerUrl(Map<String, Object?> offer) =>
    'https://app.paseo.sh/#offer=${base64UrlEncode(utf8.encode(jsonEncode(offer)))}';

void main() {
  group('parseHostTarget — bare endpoints', () {
    final cases = <(String, String, bool, String?)>[
      // (input, expected url, isLocal, localListen)
      ('127.0.0.1:6767', 'ws://127.0.0.1:6767/ws', true, '127.0.0.1:6767'),
      ('localhost:6767', 'ws://localhost:6767/ws', true, 'localhost:6767'),
      (
        'example.com:6767',
        'ws://example.com:6767/ws',
        false,
        'example.com:6767',
      ),
      ('[::1]:6767', 'ws://[::1]:6767/ws', true, '[::1]:6767'),
      ('6767', 'ws://127.0.0.1:6767/ws', true, '127.0.0.1:6767'),
      ('  127.0.0.1:6767  ', 'ws://127.0.0.1:6767/ws', true, '127.0.0.1:6767'),
    ];

    for (final (input, expectedUrl, isLocal, listen) in cases) {
      test('"$input"', () {
        final target = parseHostTarget(input);
        expect(target, isA<SocketHostTarget>());
        final socket = target as SocketHostTarget;
        expect(socket.url, expectedUrl);
        expect(socket.isLocal, isLocal);
        expect(socket.isRelay, isFalse);
        expect(socket.socketPath, isNull);
        expect(socket.offer, isNull);
        expect(socket.password, isNull);
        expect(localListenOfHostTarget(socket), listen);
        expect(socket.description, startsWith('tcp://'));
      });
    }
  });

  group('parseHostTarget — tcp://', () {
    test('plain tcp endpoint', () {
      final target =
          parseHostTarget('tcp://127.0.0.1:6767') as SocketHostTarget;
      expect(target.url, 'ws://127.0.0.1:6767/ws');
      expect(target.description, 'tcp://127.0.0.1:6767');
      expect(target.isLocal, isTrue);
    });

    test('tcp with ssl=true uses wss', () {
      final target =
          parseHostTarget('tcp://example.com:443?ssl=true') as SocketHostTarget;
      expect(target.url, 'wss://example.com:443/ws');
      expect(target.isLocal, isFalse);
    });

    test('tcp password is lifted out and never echoed', () {
      final target =
          parseHostTarget('tcp://example.com:6767?password=s3cret')
              as SocketHostTarget;
      expect(target.password, 's3cret');
      expect(target.url, isNot(contains('s3cret')));
      expect(target.description, isNot(contains('s3cret')));
    });

    test('tcp IPv6 endpoint', () {
      final target = parseHostTarget('tcp://[::1]:6767') as SocketHostTarget;
      expect(target.url, 'ws://[::1]:6767/ws');
      expect(target.isLocal, isTrue);
    });

    test('tcp with a path is rejected', () {
      expect(
        () => parseHostTarget('tcp://127.0.0.1:6767/extra'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });

    test('tcp with a fragment is rejected', () {
      expect(
        () => parseHostTarget('tcp://127.0.0.1:6767#frag'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });

    test('tcp without a port is rejected', () {
      expect(
        () => parseHostTarget('tcp://127.0.0.1'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });
  });

  group('parseHostTarget — ws(s)://', () {
    test('bare origin gets /ws appended', () {
      final target =
          parseHostTarget('ws://127.0.0.1:6767/') as SocketHostTarget;
      expect(target.url, 'ws://127.0.0.1:6767/ws');
      expect(target.description, 'ws://127.0.0.1:6767');
      expect(target.isLocal, isTrue);
    });

    test('existing path is preserved', () {
      final target =
          parseHostTarget('wss://example.com:8443/custom') as SocketHostTarget;
      expect(target.url, 'wss://example.com:8443/custom');
      expect(target.description, 'wss://example.com:8443');
    });

    test('password query is lifted out; description is the origin only', () {
      final target =
          parseHostTarget('ws://example.com:6767/ws?password=hunter2&x=1')
              as SocketHostTarget;
      expect(target.password, 'hunter2');
      expect(target.url, isNot(contains('hunter2')));
      expect(target.description, 'ws://example.com:6767');
    });

    test('userinfo is rejected', () {
      expect(
        () => parseHostTarget('ws://user:pass@example.com/ws'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });

    test('fragment is rejected', () {
      expect(
        () => parseHostTarget('ws://example.com/ws#frag'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });
  });

  group('parseHostTarget — unix / pipe', () {
    test('unix:// path', () {
      final target =
          parseHostTarget('unix:///tmp/paseo.sock') as SocketHostTarget;
      expect(target.socketPath, '/tmp/paseo.sock');
      expect(target.url, 'ws+unix:///tmp/paseo.sock:/ws');
      expect(target.description, 'unix:///tmp/paseo.sock');
      expect(target.isLocal, isTrue);
      expect(localListenOfHostTarget(target), 'unix:///tmp/paseo.sock');
    });

    test('absolute path', () {
      final target = parseHostTarget('/var/run/paseo.sock') as SocketHostTarget;
      expect(target.socketPath, '/var/run/paseo.sock');
      expect(target.url, 'ws+unix:///var/run/paseo.sock:/ws');
      expect(target.isLocal, isTrue);
    });

    test('pipe:// path', () {
      final target =
          parseHostTarget(r'pipe://\\.\pipe\paseo') as SocketHostTarget;
      expect(target.socketPath, r'\\.\pipe\paseo');
      expect(target.url, 'ws://localhost/ws');
      expect(target.description, r'pipe://\\.\pipe\paseo');
      expect(target.isLocal, isTrue);
      expect(localListenOfHostTarget(target), r'pipe://\\.\pipe\paseo');
    });

    test('windows pipe literal', () {
      final target = parseHostTarget(r'\\.\pipe\paseo') as SocketHostTarget;
      expect(target.socketPath, r'\\.\pipe\paseo');
      expect(target.url, 'ws://localhost/ws');
      expect(target.isLocal, isTrue);
    });

    test('empty socket path is rejected', () {
      expect(
        () => parseHostTarget('unix://'),
        throwsA(isA<InvalidHostTargetError>()),
      );
      expect(
        () => parseHostTarget('~'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });
  });

  group('parseHostTarget — relay', () {
    const offer = {
      'v': 2,
      'serverId': 'srv-1',
      'daemonPublicKeyB64': 'AAAA',
      'relay': {'endpoint': 'relay.example.com:443', 'useTls': true},
    };

    test('relay:// uri', () {
      final target =
          parseHostTarget(
                'relay://relay.example.com:443/srv-1?key=AAAA&ssl=true',
              )
              as SocketHostTarget;
      expect(target.isRelay, isTrue);
      expect(target.isLocal, isFalse);
      expect(target.offer, isNotNull);
      expect(target.offer!.serverId, 'srv-1');
      expect(
        target.url,
        'wss://relay.example.com:443/ws?serverId=srv-1&role=client&v=2',
      );
      expect(target.description, 'relay://relay.example.com:443/srv-1');
      expect(localListenOfHostTarget(target), isNull);
    });

    test('relay password is lifted out, not echoed', () {
      final target =
          parseHostTarget(
                'relay://relay.example.com:443/srv-1?key=AAAA&password=pw123',
              )
              as SocketHostTarget;
      expect(target.password, 'pw123');
      expect(target.url, isNot(contains('pw123')));
      expect(target.description, isNot(contains('pw123')));
    });

    test('#connect= wrapped relay uri', () {
      final inner = Uri.encodeComponent(
        'relay://relay.example.com:443/srv-1?key=AAAA&ssl=true',
      );
      final target =
          parseHostTarget('https://app.paseo.sh/#connect=$inner')
              as SocketHostTarget;
      expect(target.isRelay, isTrue);
      expect(target.offer!.serverId, 'srv-1');
    });

    test('pairing offer URL (#offer=)', () {
      final target = parseHostTarget(_offerUrl(offer)) as SocketHostTarget;
      expect(target.isRelay, isTrue);
      expect(target.offer!.serverId, 'srv-1');
      expect(target.offer!.daemonPublicKeyB64, 'AAAA');
      expect(target.offer!.relayEndpoint, 'relay.example.com:443');
      expect(target.offer!.relayUseTls, isTrue);
      expect(
        target.url,
        'wss://relay.example.com:443/ws?serverId=srv-1&role=client&v=2',
      );
    });

    test('protected offer pins protected security', () {
      final target =
          parseHostTarget(
                _offerUrl({...offer, 'minimumSecurityMode': 'protected'}),
              )
              as SocketHostTarget;
      expect(target.offer!.requiresProtected, isTrue);
    });

    test('relay uri without key is rejected', () {
      expect(
        () => parseHostTarget('relay://relay.example.com:443/srv-1'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });

    test('unsupported security mode is rejected', () {
      expect(
        () => parseHostTarget(
          'relay://relay.example.com:443/srv-1?key=AAAA&security=none',
        ),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });

    test('malformed offer payload is rejected', () {
      expect(
        () => parseHostTarget('https://app.paseo.sh/#offer=@@@'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });
  });

  group('parseHostTarget — ssh', () {
    test('bare ssh host', () {
      final target =
          parseHostTarget('ssh://alice@example.com') as SshHostTarget;
      expect(target.ssh.host, 'alice@example.com');
      expect(target.ssh.sshPort, isNull);
      expect(target.ssh.daemonPort, 6767);
      expect(target.description, 'ssh://alice@example.com (daemon port 6767)');
      expect(isLocalHostTarget(target), isFalse);
    });

    test('ssh port and daemonPort', () {
      final target =
          parseHostTarget('ssh://example.com:2222?daemonPort=9999')
              as SshHostTarget;
      expect(target.ssh.sshPort, 2222);
      expect(target.ssh.daemonPort, 9999);
      expect(target.description, 'ssh://example.com:2222 (daemon port 9999)');
    });

    test('ssh daemon password lifted out, not in description', () {
      final target =
          parseHostTarget('ssh://example.com?password=pw') as SshHostTarget;
      expect(target.password, 'pw');
      expect(target.description, isNot(contains('pw')));
    });

    test('ssh path is rejected', () {
      expect(
        () => parseHostTarget('ssh://example.com/path'),
        throwsA(isA<InvalidHostTargetError>()),
      );
    });
  });

  group('parseHostTarget — invalid input', () {
    final invalid = [
      '',
      '   ',
      'not a target',
      'http://example.com:6767',
      '127.0.0.1:99999',
      '127.0.0.1:0',
      ':6767',
      'host:abc',
    ];
    for (final input in invalid) {
      test('rejects "$input"', () {
        expect(
          () => parseHostTarget(input),
          throwsA(isA<InvalidHostTargetError>()),
        );
      });
    }

    test('error message never echoes the input', () {
      const secret = 's3cret-password-value';
      try {
        parseHostTarget('ws://user:$secret@example.com/ws');
        fail('expected InvalidHostTargetError');
      } on InvalidHostTargetError catch (e) {
        expect(e.message, isNot(contains(secret)));
        expect(e.message, contains('Invalid host connection'));
      }
    });
  });

  group('isLocalWebSocketUrl', () {
    final cases = <(String, bool)>[
      ('ws://localhost:6767/ws', true),
      ('ws://127.0.0.1:6767/ws', true),
      ('ws://127.5.0.1:6767/ws', true),
      ('ws://127.255.255.254:6767/ws', true),
      ('ws://sub.localhost:6767/ws', true),
      ('ws://[::1]:6767/ws', true),
      ('ws+unix:///tmp/paseo.sock:/ws', true),
      ('ws://example.com:6767/ws', false),
      ('ws://128.0.0.1:6767/ws', false),
      ('ws://localhost.evil.com:6767/ws', false),
      ('ws://[::2]:6767/ws', false),
      ('not a url', false),
    ];

    for (final (url, expected) in cases) {
      test('$url -> $expected', () {
        expect(isLocalWebSocketUrl(url), expected);
      });
    }
  });

  group('endpoint helpers', () {
    test('normalizeLoopbackToLocalhost', () {
      expect(normalizeLoopbackToLocalhost('127.0.0.1:6767'), 'localhost:6767');
      expect(normalizeLoopbackToLocalhost('[::1]:6767'), 'localhost:6767');
      expect(normalizeLoopbackToLocalhost('0.0.0.0:6767'), 'localhost:6767');
      expect(
        normalizeLoopbackToLocalhost('example.com:6767'),
        'example.com:6767',
      );
    });

    test('extractHostPortFromWebSocketUrl', () {
      expect(
        extractHostPortFromWebSocketUrl('ws://127.0.0.1:6767/ws'),
        '127.0.0.1:6767',
      );
      expect(
        extractHostPortFromWebSocketUrl('wss://example.com/ws'),
        'example.com:443',
      );
      expect(
        extractHostPortFromWebSocketUrl('ws://example.com/ws'),
        'example.com:80',
      );
      expect(
        extractHostPortFromWebSocketUrl('ws://[::1]:6767/ws/'),
        '[::1]:6767',
      );
      expect(
        () => extractHostPortFromWebSocketUrl('ws://127.0.0.1:6767/other'),
        throwsA(isA<FormatException>()),
      );
    });

    test('isRelayClientWebSocketUrl', () {
      expect(
        isRelayClientWebSocketUrl(
          'wss://relay.example.com:443/ws?serverId=s&role=client&v=2',
        ),
        isTrue,
      );
      expect(isRelayClientWebSocketUrl('ws://127.0.0.1:6767/ws'), isFalse);
    });

    test('relay uri round-trip', () {
      const uri =
          'relay://relay.example.com:443/srv-1?key=AAAA&ssl=true&password=pw';
      final parsed = parseRelayConnectionUri(uri);
      final serialized = serializeRelayConnectionUri(
        offer: parsed.offer,
        password: parsed.password,
      );
      final reparsed = parseRelayConnectionUri(serialized);
      expect(reparsed.offer.serverId, parsed.offer.serverId);
      expect(
        reparsed.offer.daemonPublicKeyB64,
        parsed.offer.daemonPublicKeyB64,
      );
      expect(reparsed.offer.relayUseTls, isTrue);
      expect(reparsed.password, 'pw');
    });
  });
}
