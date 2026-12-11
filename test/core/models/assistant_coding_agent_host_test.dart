import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/assistant.dart';
import 'package:Cuplivo/core/models/coding_agent_host.dart';

const _relayHost = CodingAgentHost(
  serverId: 'daemon-1',
  daemonPublicKeyB64: 'aGVsbG8td29ybGQtdGhpcyBpcyBhIHRlc3Qta2V5',
  transports: <CodingAgentTransport>[
    RelayCodingAgentTransport(endpoint: 'relay.example:443', useTls: true),
    DirectCodingAgentTransport(url: 'ws://192.168.1.10:6767/ws'),
    TailcatCodingAgentTransport(
      address: 'tc1aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
      port: 6767,
    ),
    LocalCodingAgentTransport(
      listen: '127.0.0.1:6767',
      paseoHome: '/home/u/.paseo',
    ),
  ],
  minimumSecurityMode: 'protected',
  pinnedProtected: true,
  passwordRequired: true,
  lastSeenVersion: '0.20.2',
);

Assistant _host({CodingAgentHost? host}) => Assistant.codingAgentHostAssistant(
  id: 'host',
  name: 'My daemon',
  codingAgentHost: host,
);

void main() {
  group('Assistant.codingAgentHostAssistant', () {
    test('starts unpaired with chat settings cleared and no password', () {
      final assistant = _host();

      expect(assistant.kind, AssistantKind.codingAgentHost);
      expect(assistant.isCodingAgentHost, isTrue);
      expect(assistant.isRemoteAgentHost, isTrue);
      expect(assistant.isDeepSeekHarness, isFalse);
      expect(assistant.codingAgentHost, isNull);
      expect(assistant.temperature, isNull);
      expect(assistant.topP, isNull);
      expect(assistant.limitContextMessages, isFalse);
      expect(assistant.toJson()['kind'], 'codingAgentHost');
      expect(assistant.toJson()['codingAgentHost'], isNull);
    });

    test('a paired host carries its stored facts and predicates', () {
      final assistant = _host(host: _relayHost);

      expect(assistant.isCodingAgentHost, isTrue);
      expect(assistant.isRemoteAgentHost, isTrue);
      expect(assistant.codingAgentHost, _relayHost);
      expect(assistant.codingAgentHost!.requiresProtected, isTrue);
      expect(assistant.codingAgentHost!.hasTransports, isTrue);
    });

    test('requiresProtected follows the minimum or the permanent pin', () {
      const bare = CodingAgentHost(
        serverId: 's',
        transports: <CodingAgentTransport>[],
      );
      expect(bare.requiresProtected, isFalse);
      expect(
        bare.copyWith(minimumSecurityMode: 'protected').requiresProtected,
        isTrue,
      );
      expect(bare.copyWith(pinnedProtected: true).requiresProtected, isTrue);
      expect(
        bare
            .copyWith(minimumSecurityMode: 'protected')
            .copyWith(clearMinimumSecurityMode: true)
            .requiresProtected,
        isFalse,
      );
    });
  });

  group('Assistant JSON round-trip', () {
    test('kind and nested host survive toJson/fromJson', () {
      final json = _host(host: _relayHost).toJson();

      expect(json['kind'], 'codingAgentHost');
      final nested = json['codingAgentHost'] as Map<String, dynamic>;
      expect(nested['serverId'], 'daemon-1');
      expect(nested['pinnedProtected'], isTrue);
      expect(nested['passwordRequired'], isTrue);
      expect((nested['transports'] as List).length, 4);

      final decoded = Assistant.fromJson(json);
      expect(decoded.kind, AssistantKind.codingAgentHost);
      expect(decoded.isCodingAgentHost, isTrue);
      expect(decoded.isRemoteAgentHost, isTrue);
      expect(decoded.codingAgentHost, _relayHost);
    });

    test('the daemon password never appears in the payload (D2)', () {
      // There is no password field anywhere in the host object by
      // construction; assert the serialized shape stays password-free so a
      // future field addition fails here instead of silently syncing it.
      final encoded = jsonEncode(_host(host: _relayHost).toJson());
      expect(encoded.toLowerCase(), isNot(contains('passwordvalue')));
      final nested = _host(host: _relayHost).toJson()['codingAgentHost'] as Map;
      expect(
        nested.keys.where(
          (k) => k.toString().toLowerCase().contains('password'),
        ),
        <dynamic>['passwordRequired'],
      );
    });

    test('tolerant read: garbage degrades to unpaired, never throws', () {
      Assistant decode(Object? host) => Assistant.fromJson(<String, dynamic>{
        'id': 'h',
        'name': 'H',
        'kind': 'codingAgentHost',
        'codingAgentHost': host,
      });

      expect(decode(null).codingAgentHost, isNull);
      expect(decode('nonsense').codingAgentHost, isNull);
      expect(decode(<String, dynamic>{}).codingAgentHost, isNull);
      expect(
        decode(<String, dynamic>{'serverId': '  '}).codingAgentHost,
        isNull,
      );
      // Unknown transport kinds are dropped; known ones survive.
      final mixed = decode(<String, dynamic>{
        'serverId': 'daemon-2',
        'transports': <Object?>[
          <String, dynamic>{'kind': 'carrier-pigeon', 'url': 'x'},
          <String, dynamic>{'kind': 'direct', 'url': 'ws://10.0.0.1:6767/ws'},
          'garbage',
          <String, dynamic>{'kind': 'relay'},
        ],
      });
      expect(mixed.codingAgentHost, isNotNull);
      expect(mixed.codingAgentHost!.serverId, 'daemon-2');
      expect(mixed.codingAgentHost!.transports.length, 1);
      expect(
        mixed.codingAgentHost!.transports.single,
        const DirectCodingAgentTransport(url: 'ws://10.0.0.1:6767/ws'),
      );
      // Kind name mismatch (another case) still resolves by exact name only.
      expect(mixed.kind, AssistantKind.codingAgentHost);
    });

    test(
      'port clamping: out-of-range tailcat ports fall back to the default',
      () {
        final decoded = CodingAgentHost.tryFromJson(<String, dynamic>{
          'serverId': 's',
          'transports': <Object?>[
            <String, dynamic>{
              'kind': 'tailcat',
              'address': 'tc-addr',
              'port': 99999,
            },
            <String, dynamic>{'kind': 'tailcat', 'address': 'tc-addr2'},
          ],
        });
        expect(decoded, isNotNull);
        final ports = decoded!.transports
            .whereType<TailcatCodingAgentTransport>()
            .map((t) => t.port)
            .toList();
        expect(ports, <int>[
          kCodingAgentDefaultDaemonPort,
          kCodingAgentDefaultDaemonPort,
        ]);
      },
    );
  });

  group('Assistant list encoding', () {
    test('a mixed list keeps all three kinds', () {
      final list = <Assistant>[
        const Assistant(id: 'l', name: 'L'),
        Assistant.harness(id: 'h', name: 'H'),
        _host(host: _relayHost),
      ];
      final decoded = Assistant.decodeList(Assistant.encodeList(list));

      expect(decoded.map((a) => a.kind.name).toList(), <String>[
        'local',
        'deepSeekHarness',
        'codingAgentHost',
      ]);
      expect(decoded[2].codingAgentHost, _relayHost);
      expect(decoded.where((a) => a.isRemoteAgentHost).length, 2);
    });
  });

  group('copyWith', () {
    test('unrelated edits preserve the host; clear drops it', () {
      final paired = _host(host: _relayHost);

      expect(paired.copyWith(name: 'Renamed').codingAgentHost, _relayHost);
      expect(
        paired
            .copyWith(
              codingAgentHost: _relayHost.copyWith(passwordRequired: false),
            )
            .codingAgentHost!
            .passwordRequired,
        isFalse,
      );
      expect(
        paired.copyWith(clearCodingAgentHost: true).codingAgentHost,
        isNull,
      );
      expect(
        paired.copyWith(clearCodingAgentHost: true).kind,
        AssistantKind.codingAgentHost,
      );
    });
  });

  group('Kelivo disposition pin (p0-kelivo-disposition)', () {
    test(
      'a Kelivo-era reader (no codingAgentHost kind) degrades the row to local',
      () {
        // The v1.3.8 tree (885be3b2e) has no AssistantKind at all: its
        // fromJson never reads 'kind', so the row arrives as a plain local
        // assistant and the nested host object is simply ignored. Simulate
        // that reader: strip the invented kind, keep every other field, and
        // assert we still get a usable local row carrying no host facts.
        final payload = _host(host: _relayHost).toJson();
        final kelivoView = Map<String, dynamic>.from(payload)..remove('kind');
        final decoded = Assistant.fromJson(kelivoView);

        expect(decoded.kind, AssistantKind.local);
        expect(decoded.isCodingAgentHost, isFalse);
        expect(decoded.isRemoteAgentHost, isFalse);
        // The nested object is present in the payload but inert for a reader
        // that does not know the field: no credential rides it (D2), and the
        // row itself is preserved rather than dropped.
        expect(decoded.id, 'host');
        expect(decoded.name, 'My daemon');
      },
    );

    test(
      'unknown kind strings fall back to local rather than losing the row',
      () {
        // Same tolerance the harness kind relies on, exercised through the
        // exact-name matcher: a future kind name must not throw here either.
        final decoded = Assistant.fromJson(<String, dynamic>{
          'id': 'x',
          'name': 'X',
          'kind': 'codingAgentHostV9',
          'codingAgentHost': _relayHost.toJson(),
        });
        expect(decoded.kind, AssistantKind.local);
        expect(decoded.id, 'x');
      },
    );
  });
}
