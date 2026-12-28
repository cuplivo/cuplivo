import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:libtailcat/libtailcat.dart';

import 'sync_transport.dart';

/// The listener lifecycle the sync provider drives, as an interface so a test
/// can hand in a loopback stand-in without the native library.
///
/// Production is [TailcatSyncService]. Everything that is not the tunnel —
/// HTTP routing, auth, protocol, pairing — is the same production code on both
/// sides of this seam.
abstract interface class SyncListenerService {
  /// The client half of the tunnel. Valid from [start] until [stop].
  SyncTransport get transport;

  bool get isStarting;

  bool get isRunning;

  /// The address peers dial, or null while stopped. Secret: reveal it only into
  /// the pairing dialog.
  String? get address;

  /// Why the last start attempt failed, or null.
  String? get startError;

  /// Whether this device has ever started sync (its fixed keys exist).
  ///
  /// A device that has been paired carries them and is reachable from launch;
  /// a device that never did should not register with a relay just because the
  /// app opened.
  Future<bool> hasIdentity();

  /// Starts the server and its tunnel listener. Idempotent; concurrent callers
  /// share one attempt.
  Future<void> start();

  /// Stops the server, its listener and every outbound tunnel. Idempotent.
  Future<void> stop();

  /// The listener to hand to the sync HTTP server. Only valid while running.
  Future<ServerSocket> listen();

  /// Replaces this device's keys; its address changes. The caller owns what
  /// that means to peers (every pairing has to be redone).
  Future<void> resetKeys();
}

/// The tailcat runtime behind sync (ADR-0022).
///
/// One [TailcatServer] is this device's address; its listener carries the sync
/// HTTP server itself. The client half dials peers' addresses and measures the
/// path. The service owns the fixed key file, the server and the transport;
/// nothing above it knows tailcat exists.
///
/// A session is reachable only while this service runs. It starts with the app
/// when keys exist, and on demand when the sync panel or the pairing dialog is
/// opened for the first time.
class TailcatSyncService implements SyncListenerService {
  TailcatSyncService({required this.directory});

  /// The sync directory the fixed key file lives in.
  ///
  /// Deliberately the same directory as the device identity: both are
  /// device-local secrets that must not leave through a backup, and the sync
  /// directory is already excluded from backups.
  final Directory directory;

  TailcatServer? _server;
  TailcatServerSocket? _listener;
  TailcatTransport? _transport;
  String? _address;
  bool _starting = false;
  String? _startError;
  Future<void>? _startFuture;

  /// Set by [stop]. A start that is already awaiting a relay round trip when
  /// the service stops must not resurrect the listener afterwards: the checks
  /// after each await close whatever it managed to open.
  bool _stopped = false;

  @override
  bool get isStarting => _starting;

  @override
  bool get isRunning => _server != null && _address != null;

  @override
  String? get address => isRunning ? _address : null;

  @override
  String? get startError => _startError;

  @override
  SyncTransport get transport {
    final transport = _transport;
    if (transport == null) {
      throw StateError('tailcat transport is not running');
    }
    return transport;
  }

  File get _identityFile =>
      File('${directory.path}${Platform.pathSeparator}tailcat-identity.json');

  @override
  Future<bool> hasIdentity() => _identityFile.exists();

  @override
  Future<void> start() {
    final pending = _startFuture;
    if (pending != null) return pending;
    final future = _start();
    _startFuture = future;
    return future.whenComplete(() {
      if (identical(_startFuture, future)) _startFuture = null;
    });
  }

  Future<void> _start() async {
    if (isRunning) return;
    _starting = true;
    _startError = null;
    _stopped = false;
    _TailcatIdentity? identity;
    try {
      identity = await _loadOrCreateIdentity();
      if (_stopped) return;
      // The identity's 256-bit WireGuard pre-shared key is mixed into the
      // handshake (Noise IKpsk2): that address-PSK layer is sync's
      // post-quantum confidentiality (ADR-0022). `_loadOrCreateIdentity` fails
      // closed on an unreadable file or an empty PSK (a missing file mints a
      // new identity), so there is no separate check to make here.
      final server = await TailcatServer.start(
        TailcatServerConfig(
          privateKey: TailcatPrivateKey(identity.privateKey),
          presharedKey: TailcatPresharedKey(identity.presharedKey),
        ),
      );
      // Published before the listener: a `listen` failure must still close the
      // server this attempt created, and `_closeResources` can only see fields.
      _server = server;
      if (_stopped) {
        await server.close(drain: false);
        _server = null;
        return;
      }
      final listener = await server.listen(port: kSyncTunnelPort);
      _listener = listener;
      if (_stopped) {
        await listener.close();
        await server.close(drain: false);
        _listener = null;
        _server = null;
        return;
      }
      _address = server.address.reveal();
      _transport = TailcatTransport();
      debugPrint('sync: tailcat listener is up');
    } catch (error) {
      final reason = _scrubError(error, identity);
      _startError = reason;
      debugPrint('sync: tailcat start failed: $reason');
      await _closeResources();
      // The original exception can carry a key it tried to parse; the caller
      // and the panel get the scrubbed reason instead.
      throw StateError(reason);
    } finally {
      _starting = false;
    }
  }

  /// One-line failure reason that cannot carry a secret.
  ///
  /// `startError` is rendered by the panel, and an exception may echo the key
  /// or address it rejected. The device's own secrets are replaced with a
  /// placeholder; the type is kept so a bug report still says what kind of
  /// failure it was.
  String _scrubError(Object error, _TailcatIdentity? identity) {
    var text = redactSyncText(
      error is StateError ? error.message.toString() : error.toString(),
    );
    for (final secret in [
      identity?.privateKey,
      identity?.presharedKey,
      _address,
    ]) {
      if (secret != null && secret.isNotEmpty) {
        text = text.replaceAll(secret, '<redacted>');
      }
    }
    return text;
  }

  @override
  Future<ServerSocket> listen() async {
    final listener = _listener;
    if (listener == null) {
      throw StateError('tailcat listener is not running');
    }
    return listener;
  }

  @override
  Future<void> stop() async {
    _stopped = true;
    await _closeResources();
  }

  Future<void> _closeResources() async {
    final listener = _listener;
    final server = _server;
    final transport = _transport;
    _listener = null;
    _server = null;
    _transport = null;
    _address = null;
    if (listener != null) {
      try {
        await listener.close();
      } catch (error) {
        debugPrint(
          'sync: tailcat listener close failed: '
          '${redactSyncText('$error')}',
        );
      }
    }
    await transport?.close();
    if (server != null) {
      try {
        await server.close(drain: false);
      } catch (error) {
        debugPrint(
          'sync: tailcat server close failed: '
          '${redactSyncText('$error')}',
        );
      }
    }
  }

  /// Replaces the fixed keys; the address changes.
  ///
  /// A reset is the documented revocation path, so it fails loudly instead of
  /// falling back to the old identity: if the key file cannot be removed, or
  /// the minted address is not different, the old address is still live and
  /// reporting success would tell the user a leaked capability was revoked when
  /// it was not. [startError] carries the scrubbed reason for the panel; the
  /// thrown error is what the provider turns into a failure.
  @override
  Future<void> resetKeys() async {
    final previousAddress = _address;
    await stop();
    final file = _identityFile;
    var removed = false;
    try {
      if (await file.exists()) await file.delete();
      removed = !await file.exists();
    } catch (error) {
      debugPrint(
        'sync: unable to delete tailcat identity: '
        '${redactSyncText('$error')}',
      );
    }
    if (!removed) {
      _startError = 'could not remove the tailcat identity';
      throw StateError(_startError!);
    }
    await start();
    final address = _address;
    if (address == null || address == previousAddress) {
      _startError = address == null
          ? 'sync could not start'
          : 'the tailcat address did not change';
      // Fail closed: a listener that came back on the old identity must not
      // keep answering while the user believes the address was replaced.
      await stop();
      throw StateError(_startError!);
    }
  }

  /// Loads the fixed keys, or mints them on a first run.
  ///
  /// A malformed file is not replaced: minting a new key is a new address, and
  /// every peer record still names the old one. Reset key is the path that
  /// rotates the identity and unpairs; this path fails closed so a corrupt file
  /// cannot silently orphan every pairing.
  Future<_TailcatIdentity> _loadOrCreateIdentity() async {
    final file = _identityFile;
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          final privateKey = decoded['privateKey'];
          final presharedKey = decoded['presharedKey'];
          if (privateKey is String &&
              privateKey.isNotEmpty &&
              presharedKey is String &&
              presharedKey.isNotEmpty) {
            return _TailcatIdentity(
              privateKey: privateKey,
              presharedKey: presharedKey,
            );
          }
        }
      } catch (_) {
        // Deliberately not the exception: a `FormatException` from
        // `jsonDecode` carries the file text — the private key — as its source,
        // and this log is not the place for it.
      }
      // A malformed identity cannot be repaired into the old address: the keys
      // *are* the address. Minting a new one here would rotate the device
      // silently while every peer record still names the old address, so the
      // user would see pairings that can never be reached. Reset key is the
      // explicit path, and it also unpairs.
      throw StateError(
        'the tailcat identity is unreadable; use Reset key to pair again',
      );
    }
    final keys = TailcatKeys.generate();
    final identity = _TailcatIdentity(
      privateKey: keys.privateKey.reveal(),
      presharedKey: keys.presharedKey.reveal(),
    );
    await directory.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      jsonEncode({
        'privateKey': identity.privateKey,
        'presharedKey': identity.presharedKey,
      }),
      flush: true,
    );
    await temporary.rename(file.path);
    return identity;
  }
}

class _TailcatIdentity {
  const _TailcatIdentity({
    required this.privateKey,
    required this.presharedKey,
  });

  final String privateKey;
  final String presharedKey;
}
