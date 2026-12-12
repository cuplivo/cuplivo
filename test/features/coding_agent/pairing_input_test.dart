import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import 'package:Cuplivo/core/models/coding_agent_host.dart';
import 'package:Cuplivo/features/coding_agent/models/pairing_input.dart';

String _offerUrl(Map<String, Object?> offer) =>
    'https://app.paseo.sh/#offer=${base64UrlEncode(utf8.encode(jsonEncode(offer)))}';

const _offer = <String, Object?>{
  'v': 2,
  'serverId': 'srv-1',
  'daemonPublicKeyB64': 'AAAA',
  'relay': <String, Object?>{
    'endpoint': 'relay.example.com:443',
    'useTls': true,
  },
};

void main() {
  group('parseCodingAgentPairingInput', () {
    test('an offer URL maps to a relay candidate carrying the pin facts', () {
      final input = parseCodingAgentPairingInput(_offerUrl(_offer));

      expect(input, isA<RelayPairingInput>());
      final relay = input! as RelayPairingInput;
      expect(relay.serverId, 'srv-1');
      expect(relay.daemonPublicKeyB64, 'AAAA');
      expect(relay.relayEndpoint, 'relay.example.com:443');
      expect(relay.relayUseTls, isTrue);
      expect(relay.minimumSecurityMode, isNull);
      expect(relay.password, isNull);

      final host = relay.toHostCandidate();
      expect(host.serverId, 'srv-1');
      expect(host.daemonPublicKeyB64, 'AAAA');
      expect(host.transports, hasLength(1));
      expect(
        host.transports.single,
        const RelayCodingAgentTransport(
          endpoint: 'relay.example.com:443',
          useTls: true,
        ),
      );
    });

    test('a protected offer carries its minimum security mode', () {
      final input = parseCodingAgentPairingInput(
        _offerUrl(<String, Object?>{
          ..._offer,
          'minimumSecurityMode': 'protected',
        }),
      );

      expect(input, isA<RelayPairingInput>());
      expect((input! as RelayPairingInput).minimumSecurityMode, 'protected');
      expect(
        (input as RelayPairingInput).toHostCandidate().requiresProtected,
        isTrue,
      );
    });

    test('a relay:// URI maps to a relay candidate', () {
      final input = parseCodingAgentPairingInput(
        'relay://relay.example.com:443/srv-1?key=AAAA&ssl=true',
      );

      expect(input, isA<RelayPairingInput>());
      final relay = input! as RelayPairingInput;
      expect(relay.serverId, 'srv-1');
      expect(relay.relayEndpoint, 'relay.example.com:443');
    });

    test('a relay password is lifted out to the input only', () {
      final input = parseCodingAgentPairingInput(
        'relay://relay.example.com:443/srv-1?key=AAAA&password=pw123',
      );

      expect(input, isA<RelayPairingInput>());
      expect((input! as RelayPairingInput).password, 'pw123');
      final host = (input as RelayPairingInput).toHostCandidate();
      expect(jsonEncode(host.toJson()), isNot(contains('pw123')));
    });

    test('a bare host:port maps to a direct candidate', () {
      final input = parseCodingAgentPairingInput('192.168.1.10:6767');

      expect(input, isA<DirectPairingInput>());
      final direct = input! as DirectPairingInput;
      expect(direct.url, 'ws://192.168.1.10:6767/ws');
      expect(direct.socketPath, isNull);
      expect(direct.password, isNull);
      expect(
        direct.toHostCandidate().transports.single,
        const DirectCodingAgentTransport(url: 'ws://192.168.1.10:6767/ws'),
      );
      expect(direct.toHostCandidate().serverId, isEmpty);
    });

    test('a tcp password is lifted out and never stored in the candidate', () {
      final input = parseCodingAgentPairingInput(
        'tcp://192.168.1.10:6767?password=s3cret',
      );

      expect(input, isA<DirectPairingInput>());
      expect((input! as DirectPairingInput).password, 's3cret');
      expect(
        jsonEncode((input as DirectPairingInput).toHostCandidate().toJson()),
        isNot(contains('s3cret')),
      );
    });

    test('a bare tailcat address maps to a tailcat candidate', () {
      const address =
          'tcAPpXUQeEXAMPLEaddressEXAMPLEaddressEXAMPLEaddressEXAMPLE00';
      final input = parseCodingAgentPairingInput(address);

      expect(input, isA<TailcatPairingInput>());
      final tailcat = input! as TailcatPairingInput;
      expect(tailcat.address, address);
      expect(
        tailcat.toHostCandidate().transports.single,
        const TailcatCodingAgentTransport(address: address, port: 13080),
      );
    });

    test('a tailcat forward command keeps the remote port', () {
      const address =
          'tcAPpXUQeEXAMPLEaddressEXAMPLEaddressEXAMPLEaddressEXAMPLE00';
      final input = parseCodingAgentPairingInput(
        'tailcat forward $address 18080:6767',
      );

      expect(input, isA<TailcatPairingInput>());
      expect((input! as TailcatPairingInput).port, 6767);
    });

    test('an ssh target is refused at the pairing layer', () {
      expect(parseCodingAgentPairingInput('ssh://user@example.com'), isNull);
      expect(parseCodingAgentPairingInput('user@example.com'), isNull);
    });

    test('garbage and empty input read as invalid', () {
      expect(parseCodingAgentPairingInput(''), isNull);
      expect(parseCodingAgentPairingInput('   '), isNull);
      expect(parseCodingAgentPairingInput('not a host at all'), isNull);
      expect(
        parseCodingAgentPairingInput('relay://relay.example.com:443/srv-1'),
        isNull,
      );
      expect(
        parseCodingAgentPairingInput('https://app.paseo.sh/#offer=@@@'),
        isNull,
      );
    });

    test('a unix socket path maps to a local direct input', () {
      final input = parseCodingAgentPairingInput('unix:///tmp/paseo.sock');

      expect(input, isA<DirectPairingInput>());
      final direct = input! as DirectPairingInput;
      expect(direct.isLocalSocket, isTrue);
      expect(direct.socketPath, '/tmp/paseo.sock');
      expect(
        direct.toHostCandidate().transports.single,
        const LocalCodingAgentTransport(listen: 'unix:///tmp/paseo.sock'),
      );
    });
  });
}
