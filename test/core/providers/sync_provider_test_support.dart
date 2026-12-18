// Shared harness for the sync provider tests.
//
// The one production seam that needs the native tailcat library is
// [SyncListenerService]; everything above it — provider lifecycle, pairing,
// presence, the engine and its HTTP server — is production code here. The
// service is faked over plain loopback sockets, exactly like the sync unit
// tests fake `SyncTransport`, so a provider test exercises the real engine and
// the real router without a tunnel.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:Cuplivo/core/database/app_database.dart';
import 'package:Cuplivo/core/database/business_preferences.dart';
import 'package:Cuplivo/core/database/business_repository.dart';
import 'package:Cuplivo/core/database/chat_database_repository.dart';
import 'package:Cuplivo/core/providers/sync_provider.dart';
import 'package:Cuplivo/core/services/app_exit_flush.dart';
import 'package:Cuplivo/core/services/business_state_reloader.dart';
import 'package:Cuplivo/core/services/chat/chat_service.dart';
import 'package:Cuplivo/core/services/sync/sync_service.dart';
import 'package:Cuplivo/core/services/sync/sync_store.dart';
import 'package:drift/native.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import '../services/sync/sync_test_support.dart';

/// `ChatService.init` and the workspace/skill roots ask the platform for
/// directories, and the test host has no plugin to answer with.
class FakeSyncPathProvider extends PathProviderPlatform {
  FakeSyncPathProvider(this.path);

  final String path;

  @override
  Future<String?> getApplicationSupportPath() async => path;

  @override
  Future<String?> getApplicationDocumentsPath() async => path;

  @override
  Future<String?> getApplicationCachePath() async => '$path/cache';

  @override
  Future<String?> getTemporaryPath() async => '$path/tmp';
}

/// A tailcat listener whose tunnel is a plain loopback socket.
///
/// It owns a [LoopbackTailcatTransport], so the provider's engine dials peers
/// through the same transport the test registers them on. Each start binds a
/// fresh loopback listener and publishes a fresh address (a reset key genuinely
/// changes the address); [stop] closes the listener so a "stopped" provider is
/// observable from the outside.
class FakeSyncListenerService implements SyncListenerService {
  FakeSyncListenerService({
    required this.directory,
    this.tag = 'self',
    this.hasKeys = false,
  });

  final Directory directory;

  /// Distinguishes this device's addresses from a peer's in a two-sided test.
  final String tag;

  /// What [hasIdentity] answers: whether this device ever started tailcat.
  bool hasKeys;

  /// How many times each lifecycle call was made, so a test can assert "the
  /// launch did not touch the service" and "the repair did".
  int startCalls = 0;
  int stopCalls = 0;
  int resetKeysCalls = 0;
  int hasIdentityCalls = 0;

  /// When set, [start] fails with this reason instead of binding — the shape of
  /// a relay that is unreachable at launch.
  String? failStartReason;

  /// When set, [resetKeys] waits on this after stopping and before starting —
  /// the window a stop or dispose can land in.
  Completer<void>? resetGate;

  @override
  final LoopbackTailcatTransport transport = LoopbackTailcatTransport();

  bool _starting = false;
  bool _running = false;
  String? _startError;
  String? _address;
  ServerSocket? _listener;
  int _generation = 0;
  int _rotation = 0;

  /// The port of the current listener, or null while stopped.
  int? get port => _listener?.port;

  /// Registers [address] at [port] on this device's end of the tunnel, the way
  /// a paired peer becomes reachable.
  void reach(String address, int peerPort) =>
      transport.register(address, peerPort);

  @override
  bool get isStarting => _starting;

  @override
  bool get isRunning => _running;

  @override
  String? get address => _running ? _address : null;

  @override
  String? get startError => _startError;

  @override
  Future<bool> hasIdentity() async {
    hasIdentityCalls++;
    return hasKeys;
  }

  @override
  Future<void> start() async {
    startCalls++;
    if (_running || _starting) return;
    final reason = failStartReason;
    if (reason != null) {
      _startError = reason;
      throw StateError(reason);
    }
    _starting = true;
    final generation = ++_generation;
    try {
      final listener = await bindTestListener();
      if (generation != _generation) {
        await listener.close();
        return;
      }
      _address = testTailcatAddress('$tag-${_rotation++}');
      _listener = listener;
      transport.registerListener(_address!, listener);
      _running = true;
      _startError = null;
    } finally {
      _starting = false;
    }
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    _generation++;
    _starting = false;
    _running = false;
    _startError = null;
    _address = null;
    final listener = _listener;
    _listener = null;
    if (listener != null) await listener.close();
  }

  @override
  Future<ServerSocket> listen() async {
    final listener = _listener;
    if (listener == null) {
      throw StateError('the fake listener is not running');
    }
    return listener;
  }

  @override
  Future<void> resetKeys() async {
    resetKeysCalls++;
    hasKeys = true;
    await stop();
    final gate = resetGate;
    if (gate != null) await gate.future;
    await start();
  }
}

/// Whether a plain HTTP request reaches the listener on [port].
///
/// The sync server answers an unauthenticated `/sync/*` request with 401, so a
/// status line is proof the socket is served. A bare TCP connect would prove
/// less (a closed socket can still be accepted) and leaves a half-open
/// connection for the server to read as a malformed request.
Future<bool> listenerAnswers(int port) async {
  final client = HttpClient();
  try {
    final request = await client.getUrl(
      Uri.parse('http://127.0.0.1:$port/sync/ping'),
    );
    final response = await request.close();
    await response.drain<void>();
    return response.statusCode == HttpStatus.unauthorized;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// One provider over a throwaway database and sync directory.
class SyncProviderHarness {
  SyncProviderHarness({
    required this.root,
    required this.label,
    this.hasKeys = false,
    this.autoStart = true,
    this.syncDirectory,
    this.storeFactory,
  });

  final Directory root;
  final String label;
  final bool hasKeys;

  /// Whether [setUp] starts the provider. A test that needs to seed store
  /// records first can pass false and call [start] itself.
  final bool autoStart;

  /// Replaces the directory future for the start-concurrency tests, which have
  /// to hold the first resolution open.
  final Future<Directory> Function()? syncDirectory;

  /// Replaces the store, for the one case the filesystem cannot produce: a
  /// store whose peer reads fail after a first successful refresh.
  final SyncStore Function(Directory directory)? storeFactory;

  /// This harness's wall clock. The provider ages the path chip by it, so a test
  /// can move time instead of waiting `kSyncPathReadingTtl` out; the read is late
  /// enough that a test may replace it after `setUp`.
  DateTime Function() now = DateTime.now;

  late final Directory dir;
  late final AppDatabase database;
  late final ChatDatabaseRepository repository;
  late final ChatService chatService;
  late final BusinessRepository businessRepository;
  late final BusinessPreferences businessPreferences;
  late final FakeSyncListenerService service;
  late final SyncProvider provider;
  SyncStore? _seedStore;

  String get deviceId => provider.deviceId!;

  Future<void> setUp() async {
    dir = Directory('${root.path}${Platform.pathSeparator}$label');
    await dir.create(recursive: true);
    database = AppDatabase(NativeDatabase.memory());
    repository = ChatDatabaseRepository(database);
    await repository.ensureReady();
    businessRepository = BusinessRepository(database);
    businessPreferences = BusinessPreferences(businessRepository);
    await businessPreferences.load();
    chatService = ChatService(existingRepository: repository);
    await chatService.init();
    service = FakeSyncListenerService(
      directory: dir,
      tag: label,
      hasKeys: hasKeys,
    );
    provider = SyncProvider(
      chatService: chatService,
      repository: repository,
      businessRepository: businessRepository,
      businessPreferences: businessPreferences,
      reloader: BusinessStateReloader(businessPreferences),
      syncDirectory: syncDirectory ?? () async => dir,
      storeFactory: storeFactory,
      serviceFactory: (_) => service,
      now: () => now(),
    );
    if (autoStart) await start();
  }

  Future<void> start() => provider.start();

  /// Writes a peer record the provider has not paired with, so presence and
  /// unpair tests can start from a known peer without a pairing ceremony.
  Future<void> seedPeer(SyncPeerRecord record) async {
    final store = _seedStore ??= SyncStore(dir);
    await store.savePeer(record);
    await provider.refreshPeers();
  }

  /// Makes [other] reachable from this device's end of the tunnel and this
  /// device reachable from [other]'s.
  void connect(SyncProviderHarness other) {
    final mine = service.address;
    final theirs = other.service.address;
    if (mine == null || theirs == null) {
      throw StateError('both providers must be listening to connect them');
    }
    service.reach(theirs, other.service.port!);
    other.service.reach(mine, service.port!);
  }

  Future<void> dispose() async {
    await provider.stop();
    provider.dispose();
    await chatService.close();
    await repository.close();
    AppShutdown.debugReset();
    AppExitFlush.debugReset();
  }
}

/// A bare loopback HTTP peer, for the probes a real engine does not need to
/// answer: the ping (status only) and a scripted failure.
class LoopbackPeerServer {
  LoopbackPeerServer._(this._server);

  final HttpServer _server;

  int get port => _server.port;

  /// What the next request is answered with. Null means "204 No Content" — an
  /// authenticated ping that reached the peer.
  Future<void> Function(HttpRequest request)? onRequest;

  static Future<LoopbackPeerServer> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final peer = LoopbackPeerServer._(server);
    server.listen((request) async {
      await request.drain<void>();
      final handler = peer.onRequest;
      if (handler != null) {
        await handler(request);
        return;
      }
      request.response.statusCode = HttpStatus.noContent;
      await request.response.close();
    });
    return peer;
  }

  /// Answers every request with [statusCode] and a JSON error body.
  static Future<void> Function(HttpRequest) jsonError(
    int statusCode,
    String code,
  ) {
    return (request) async {
      request.response.statusCode = statusCode;
      request.response.headers.contentType = ContentType.json;
      request.response.write(jsonEncode({'error': code}));
      await request.response.close();
    };
  }

  Future<void> close() => _server.close(force: true);
}
