import 'package:Cuplivo/core/services/sync/sync_models.dart';
import 'package:Cuplivo/core/services/sync/sync_server.dart';
import 'package:flutter_test/flutter_test.dart';

/// The wire shapes that changed with the tailcat takeover (protocol 12), the
/// held-row split (protocol 13), the second file root (protocol 14), the
/// plugin folder's move onto the file plane (protocol 16), routed models / key
/// groups (protocol 17), and the WebSocket session (protocol 18), and the
/// failure vocabulary that lost its endpoint member.
///
/// Only the connection-layer shapes moved in v12: the hello no longer advertises
/// a listener port or candidate network addresses, and the pairing request
/// carries the initiator's tailcat address instead of its certificate. v13 adds
/// `heldNotOffered` beside `localOnly`: factory rows are withheld from the
/// manifest but still accepted, so they cannot ride the bilateral list. The
/// content bodies (manifests, batches, pages) are unchanged.
void main() {
  group('protocol version', () {
    test('is 18', () {
      // Both ends move together: the hello handler refuses any other value, so
      // this number and the copy that tells the user to update both devices are
      // the same promise. 12 removed the LAN layer; 13 split the held list; 14
      // is master's session-outputs root; 15 carried plugin folders as blobs;
      // 16 moved them onto the file plane, so a 15 peer is refused; 17 carries
      // routed models and key groups in the provider row family
      // (`balanceMode`, `keyGroups`, `apiProtocol`, `keyGroupId`, pricing
      // `schedule`), so a 16 peer is refused too; 18 upgrades hello, push and
      // fetch to a sequenced WebSocket session, so a 17 peer is refused too.
      expect(kSyncProtocolVersion, 18);
    });
  });

  group('SyncHello', () {
    SyncHello hello() => SyncHello(
      protocolVersion: kSyncProtocolVersion,
      schemaVersion: 5,
      deviceId: 'a' * 64,
      deviceName: 'laptop',
      platform: 'windows',
      manifest: SyncManifest(
        const {
          'conv-1': SyncManifestEntry(
            updatedAtUs: 10,
            messageCount: 2,
            digest: 'digest-1',
          ),
        },
        entities: const {
          'mcp_server_rows': {
            'm1': SyncManifestEntry(
              updatedAtUs: 11,
              messageCount: 0,
              digest: 'digest-2',
            ),
          },
        },
        preferences: const {
          'user_name': SyncManifestEntry(
            updatedAtUs: 12,
            messageCount: 0,
            digest: 'digest-3',
          ),
        },
      ),
      clockUs: 1700000000000000,
      unappliedConversations: const ['conv-2'],
      unappliedBusiness: true,
      epoch: 3,
      localOnly: const ['mcp_server_rows\u0000m1'],
      heldNotOffered: const ['provider_rows\u0000DeepSeek'],
      deletedConversations: const {
        'conv-9': SyncAnnouncedDeletion(digest: 'digest-9', updatedAtUs: 9),
      },
    );

    test('the JSON carries no listener port or candidate addresses', () {
      final json = hello().toJson();
      // The tailcat takeover's whole hello change: a v11 peer would read a
      // missing listener as "cannot dial back" and its own candidate list is a
      // set of LAN endpoints this build must not use.
      expect(json.containsKey('listenPort'), isFalse);
      expect(json.containsKey('candidateHosts'), isFalse);
      expect(json.keys.toSet(), {
        'protocolVersion',
        'schemaVersion',
        'deviceId',
        'deviceName',
        'platform',
        'manifest',
        'clockUs',
        'unapplied',
        'unappliedBusiness',
        'deleted',
        'epoch',
        'localOnly',
        'heldNotOffered',
      });
    });

    test('round-trips every field', () {
      final original = hello();
      final json = original.toJson();
      final decoded = SyncHello.fromJson(json);

      expect(decoded.protocolVersion, original.protocolVersion);
      expect(decoded.schemaVersion, original.schemaVersion);
      expect(decoded.deviceId, original.deviceId);
      expect(decoded.deviceName, original.deviceName);
      expect(decoded.platform, original.platform);
      expect(decoded.clockUs, original.clockUs);
      expect(decoded.unappliedConversations, original.unappliedConversations);
      expect(decoded.unappliedBusiness, isTrue);
      expect(decoded.epoch, original.epoch);
      expect(decoded.localOnly, original.localOnly);
      expect(
        decoded.heldNotOffered,
        original.heldNotOffered,
        reason: 'the two held lists stay separate across the wire',
      );
      expect(decoded.deletedConversations, original.deletedConversations);
      expect(decoded.toJson(), json);
      expect(
        decoded.manifest.conversations['conv-1']?.digest,
        'digest-1',
        reason: 'the manifest rides the hello unchanged',
      );
    });

    test('a minimal hello omits the optional keys', () {
      final json = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 1,
        deviceId: 'b' * 64,
        deviceName: 'phone',
        platform: 'android',
        manifest: const SyncManifest({}),
      ).toJson();

      expect(json.keys.toSet(), {
        'protocolVersion',
        'schemaVersion',
        'deviceId',
        'deviceName',
        'platform',
        'manifest',
      });
    });

    test(
      'a legacy hello body still parses, so the refusal is a protocol gate',
      () {
        // A v11 peer's hello would name a listener and candidates. The decoder
        // ignoring them is not acceptance: the handler compares
        // `protocolVersion` before anything else and refuses. What this pins is
        // that the refusal is reasoned rather than a parse crash.
        final decoded = SyncHello.fromJson({
          'protocolVersion': 11,
          'schemaVersion': 5,
          'deviceId': 'c' * 64,
          'deviceName': 'old',
          'platform': 'linux',
          'manifest': const <String, dynamic>{},
          'listenPort': 9527,
          'candidateHosts': ['192.168.1.7'],
        });
        expect(decoded.protocolVersion, 11);
        expect(decoded.deviceName, 'old');
      },
    );
  });

  group('refusals', () {
    test('every refusal reason has a stable wire value and parses back', () {
      for (final reason in SyncRefusalReason.values) {
        expect(SyncRefusalReason.tryParse(reason.wire), reason);
      }
      expect(
        SyncRefusalReason.tryParse('identity_mismatch'),
        SyncRefusalReason.identityMismatch,
      );
      expect(SyncRefusalReason.tryParse('something_else'), isNull);
      expect(SyncRefusalReason.tryParse(null), isNull);
    });

    test('a hello refusal round-trips and falls back to protocol_unknown', () {
      const refusal = SyncHelloRefusal(
        SyncRefusalReason.protocolUnknown,
        'protocol 11 is not 12',
      );
      final decoded = SyncHelloRefusal.fromJson(refusal.toJson());
      expect(decoded.reason, refusal.reason);
      expect(decoded.message, refusal.message);

      final unknown = SyncHelloRefusal.fromJson({
        'reason': 'a_reason_from_the_future',
        'message': '',
      });
      expect(unknown.reason, SyncRefusalReason.protocolUnknown);
    });
  });

  group('failure reasons', () {
    test('the endpoint member is gone', () {
      expect(SyncFailureReason.values, [
        SyncFailureReason.unreachable,
        SyncFailureReason.timeout,
        SyncFailureReason.peerError,
        SyncFailureReason.internal,
      ]);
      // A record always has an address now, so "no endpoint to try" cannot be
      // a failure. Both spellings must be unknown, not silently mapped.
      expect(SyncFailureReason.tryParse('no_endpoint'), isNull);
      expect(SyncFailureReason.tryParse('noEndpoint'), isNull);
    });

    test('every remaining reason round-trips its wire value', () {
      for (final reason in SyncFailureReason.values) {
        expect(SyncFailureReason.tryParse(reason.wire), reason);
      }
      expect(SyncFailureReason.tryParse(null), isNull);
      expect(SyncFailureReason.tryParse('network_failure'), isNull);
    });
  });

  group('pairing bodies', () {
    const address = 'AbCdEf0123456789AbCdEf0123456789';
    final deviceId = 'd' * 64;

    test(
      'a pair request is {pin, deviceId, deviceName, platform, address}',
      () {
        final request = SyncPairRequest.fromJson({
          'pin': '123456',
          'deviceId': deviceId.toUpperCase(),
          'deviceName': 'laptop',
          'platform': 'windows',
          'address': ' $address\n',
        });

        expect(request.pin, '123456');
        expect(
          request.deviceId,
          deviceId,
          reason: 'the identity is stored in the lowercase shape',
        );
        expect(request.deviceName, 'laptop');
        expect(request.platform, 'windows');
        expect(
          request.address,
          address,
          reason: 'a pasted address is normalised before it is stored',
        );
      },
    );

    test('a pair request without an address is not a pair request', () {
      expect(
        () => SyncPairRequest.fromJson({'pin': '123456', 'deviceId': deviceId}),
        throwsA(anything),
      );
    });

    test('a pair answer is {deviceId, deviceName, platform, secret}', () {
      final json = SyncPairAnswer(
        deviceId: deviceId,
        deviceName: 'desktop',
        platform: 'macos',
        secret: 'minted-secret',
      ).toJson();

      expect(json, {
        'deviceId': deviceId,
        'deviceName': 'desktop',
        'platform': 'macos',
        'secret': 'minted-secret',
      });
      // The certificate material the LAN pairing answered with is gone.
      expect(json.containsKey('certPem'), isFalse);
      expect(json.containsKey('listenPort'), isFalse);
    });
  });

  group('session outputs (#1160)', () {
    const stamp = WorkspaceFileStamp(size: 12, mtimeMs: 1766000000000);

    test('a batch carries one session table per file session', () {
      final batch = SyncDeltaBatch(
        const <SyncSubtreePayload>[],
        sessionFiles: const {
          'conv-1': {'outputs/x.txt': stamp},
          'parent-1': <String, WorkspaceFileStamp>{},
        },
      );

      final decoded = SyncDeltaBatch.decodeJson(batch.encodeJson());

      expect(decoded.sessionFiles['conv-1']?['outputs/x.txt'], stamp);
      expect(
        decoded.sessionFiles['parent-1'],
        isEmpty,
        reason: 'a shared root with no files is a statement, not an absence',
      );
      expect(
        decoded.workspaceFiles,
        isEmpty,
        reason: 'the two root kinds keep their own tables',
      );
    });

    test('the hello carries no file table, and the batch is the one reader', () {
      // The table rides the batch, like `workspaceFiles`: the hello plans with
      // manifests, and a copy there would be a second field to keep in step
      // that nothing reads. This is the shape that keeps it that way.
      final hello = SyncHello(
        protocolVersion: kSyncProtocolVersion,
        schemaVersion: 5,
        deviceId: 'a' * 64,
        deviceName: 'laptop',
        platform: 'windows',
        manifest: const SyncManifest({}),
      );
      expect(hello.toJson().containsKey('sessionFiles'), isFalse);
      expect(
        SyncHello.fromJson(hello.toJson()).toJson().containsKey('sessionFiles'),
        isFalse,
      );

      // And the batch does carry it, so "no table on the hello" is not "no
      // table on the wire".
      final batch = SyncDeltaBatch(
        const <SyncSubtreePayload>[],
        sessionFiles: const {
          'conv-1': {'outputs/x.txt': stamp},
        },
      ).toJson();
      expect(batch['sessionFiles'], isA<Map>());
    });

    test('a file request names its kind and root', () {
      const request = SyncFileRequest(
        kind: SyncFileRootKind.sessionOutputs,
        rootId: 'conv-1',
        relPath: 'outputs/x.txt',
        stamp: stamp,
      );

      final decoded = SyncFileRequest.tryParse(request.toJson())!;

      expect(decoded.kind, SyncFileRootKind.sessionOutputs);
      expect(decoded.rootId, 'conv-1');
      expect(decoded.relPath, 'outputs/x.txt');
      expect(decoded.stamp, stamp);
      expect(
        SyncFileRequest.tryParse({
          'kind': 'no-such-kind',
          'root': 'conv-1',
          'path': 'x',
          'stamp': stamp.toJson(),
        }),
        isNull,
        reason: 'no plane here could serve an unknown kind',
      );
    });

    test(
      'a checkpoint keeps the session ledger, and reads a legacy one as empty',
      () {
        final checkpoint = SyncCheckpoint(
          const {},
          sessionFiles: const {
            'conv-1': {'outputs/x.txt': SyncAgreedFile(stamp, stamp)},
          },
        );
        final decoded = SyncCheckpoint.fromJson(checkpoint.toJson());
        expect(decoded.sessionFiles['conv-1']?['outputs/x.txt']?.mine, stamp);

        // A protocol-13 checkpoint has no session table at all: that reads as
        // "nothing was ever agreed", which the plan treats conservatively.
        final legacy = SyncCheckpoint.fromJson(const {'version': 1});
        expect(legacy.sessionFiles, isEmpty);
        expect(legacy.workspaceFiles, isEmpty);
      },
    );

    test('a retired pending blob kind is dropped when the checkpoint is read', () {
      // Protocol 15 carried a plugin folder as a `plugin-dir` blob; protocol 16
      // replaced it with the plugin-folder file root and removed the kind. A
      // pending entry from a 6.5.0 checkpoint can never be served: folding it in
      // re-requested it every session, 404'd, and reported it missing forever.
      final checkpoint = SyncCheckpoint.fromJson(const {
        'version': 1,
        'pendingBlobs': {
          'plugin-dir:cpl-wordbook': {
            'k': 'plugin-dir',
            't': 'cpl-wordbook',
            'h':
                'c9ac7b0624824f844f6c7f3d50fab9741a8914e878467e8daaedca143a34d90b',
            's': 10,
          },
          'file:assets/x.png': {
            'k': 'file',
            't': 'assets/x.png',
            'h':
                '8027abbcb17ff5a4c6bf2a5a8761dbd29e465336b0bfbf9bcd77e0e8a622f2ff',
            's': 4,
          },
        },
      });
      expect(
        checkpoint.pendingBlobs.keys,
        ['file:assets/x.png'],
        reason: 'a kind this build no longer has is not a request it can make',
      );
      // And it does not come back: the next checkpoint is written from what the
      // session wanted, which this entry never entered.
      final rewritten = SyncCheckpoint.fromJson(checkpoint.toJson());
      expect(rewritten.pendingBlobs.keys, ['file:assets/x.png']);
    });
  });
}
