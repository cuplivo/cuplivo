import 'dart:async';

import 'package:Cuplivo/core/services/plugins/plugin_renderer.dart';
import 'package:Cuplivo/core/services/plugins/plugin_runtime_pool.dart';
import 'package:flutter_test/flutter_test.dart';

final class FakeRuntime implements DisposableRuntime {
  FakeRuntime(this.id);
  final String id;
  bool disposed = false;

  @override
  Future<void> dispose() async {
    disposed = true;
  }
}

final class _GatedRuntime implements DisposableRuntime {
  _GatedRuntime(this.gate);

  final Completer<void> gate;

  @override
  Future<void> dispose() => gate.future;
}

PluginRuntimeKey key(String pluginId, [String instance = 'default']) =>
    PluginRuntimeKey(pluginId: pluginId, instanceId: instance);

void main() {
  late List<FakeRuntime> made;
  late PluginRuntimePool pool;

  PluginRuntimePool build({
    int limit = 3,
    Duration idle = const Duration(minutes: 30),
  }) {
    made = <FakeRuntime>[];
    return PluginRuntimePool(
      limit: limit,
      idleRelease: idle,
      create: (key) async {
        final runtime = FakeRuntime(key.id);
        made.add(runtime);
        return runtime;
      },
    );
  }

  setUp(() {
    pool = build();
  });

  tearDown(() async {
    await pool.dispose();
  });

  test('disabling one instance leaves the others running', () async {
    final a = key('cpl-a');
    final b = key('cpl-b');
    await pool.acquire(a);
    await pool.acquire(b);

    await pool.release(a);

    // I6. The half this pins is the pool's: releasing A disposes A and nothing
    // else. (The half that broke was in the widget layer — keyless siblings
    // rebuilt B's platform view under a runtime still holding the old
    // controller — so both halves get a test.)
    expect(pool.liveKeys, contains(b));
    expect(made.firstWhere((runtime) => runtime.id == a.id).disposed, isTrue);
    expect(made.firstWhere((runtime) => runtime.id == b.id).disposed, isFalse);
    expect(await pool.acquire(b), isA<FakeRuntime>());
  });

  test('two pages of one plugin are two runtimes', () async {
    final first = key('cpl-a', 'message:m1');
    final second = key('cpl-a', 'message:m2');
    final firstRuntime = await pool.acquire(first);
    final secondRuntime = await pool.acquire(second);

    expect(identical(firstRuntime, secondRuntime), isFalse);
    expect(pool.liveKeys, {first, second});
    expect(pool.liveCount, 2);

    await pool.release(first);

    // Closing one tab disposes only its page; the sibling still renders and
    // re-acquiring it returns the same runtime.
    expect(pool.liveKeys, {second});
    expect(
      made.firstWhere((runtime) => runtime.id == first.id).disposed,
      isTrue,
    );
    expect(
      made.firstWhere((runtime) => runtime.id == second.id).disposed,
      isFalse,
    );
    expect(await pool.acquire(second), same(secondRuntime));
  });

  test(
    'a plugin default is created once and reused while it is live',
    () async {
      final a = key('cpl-a');
      final first = await pool.acquire(a);
      final again = await pool.acquire(a);
      expect(identical(first, again), isTrue);
      expect(made, hasLength(1));
    },
  );

  test('two concurrent acquires for one key create one runtime', () async {
    final gate = Completer<void>();
    var creates = 0;
    pool = PluginRuntimePool(
      create: (key) async {
        creates++;
        await gate.future;
        return FakeRuntime(key.id);
      },
    );
    final a = key('cpl-a');
    final first = pool.acquire(a);
    final second = pool.acquire(a);

    gate.complete();
    final runtimes = await Future.wait([first, second]);

    // The two surfaces share one runtime, not two: the second acquire joins
    // the in-flight creation instead of loading the same engine again.
    expect(creates, 1);
    expect(identical(runtimes[0], runtimes[1]), isTrue);
    expect(pool.liveCount, 1);
  });

  test('a full pool still coalesces concurrent acquires for one key', () async {
    final gate = Completer<void>();
    final creates = <String, int>{};
    pool = PluginRuntimePool(
      limit: 1,
      create: (key) async {
        creates[key.id] = (creates[key.id] ?? 0) + 1;
        if (key.pluginId == 'cpl-victim') return _GatedRuntime(gate);
        return FakeRuntime(key.id);
      },
    );
    await pool.acquire(key('cpl-victim'));
    final a = key('cpl-a');
    final first = pool.acquire(a);
    final second = pool.acquire(a);

    // The first acquire is blocked in the victim's dispose; the second must
    // have joined it rather than starting its own creation.
    await Future<void>.delayed(Duration.zero);
    expect(creates[a.id] ?? 0, 0, reason: 'the eviction is still disposing');

    gate.complete();
    final runtimes = await Future.wait([first, second]);

    expect(creates[a.id], 1);
    expect(identical(runtimes[0], runtimes[1]), isTrue);
    expect(pool.liveCount, 1);
    expect(pool.liveKeys, {a});
  });

  test('the oldest unpinned runtime is the one evicted', () async {
    for (final id in ['a', 'b', 'c']) {
      await pool.acquire(key('cpl-$id'));
      // Keep the order of use distinct: `a` is the oldest, and stays so.
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(pool.liveCount, 3);

    await pool.acquire(key('cpl-d'));

    expect(pool.liveKeys, {key('cpl-b'), key('cpl-c'), key('cpl-d')});
    expect(made.firstWhere((r) => r.id == key('cpl-a').id).disposed, isTrue);
  });

  test('an open panel is never evicted', () async {
    final a = key('cpl-a');
    final b = key('cpl-b');
    final c = key('cpl-c');
    await pool.acquire(a);
    pool.setPanelOpen(a, true);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire(b);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire(c);

    // `a` is the oldest but it is pinned by its panel, so `b` goes.
    await pool.acquire(key('cpl-d'));

    expect(pool.liveKeys, contains(a));
    expect(pool.liveKeys, isNot(contains(b)));
  });

  test('a render in flight is never evicted', () async {
    final a = key('cpl-a');
    final b = key('cpl-b');
    await pool.acquire(a);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire(b);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire(key('cpl-c'));

    await pool.during(a, () async {
      await pool.acquire(key('cpl-d')); // runs while `a` is mid render
    });

    expect(pool.liveKeys, contains(a));
    expect(pool.liveKeys, isNot(contains(b)));
  });

  test(
    'when every runtime is pinned the limit is refused, not exceeded',
    () async {
      for (final id in ['a', 'b', 'c']) {
        final runtimeKey = key('cpl-$id');
        await pool.acquire(runtimeKey);
        pool.setPanelOpen(runtimeKey, true);
      }

      await expectLater(
        pool.acquire(key('cpl-d')),
        throwsA(
          isA<PluginHostException>().having(
            (error) => error.toString(),
            'message',
            contains('plugin_runtime_limit'),
          ),
        ),
      );
      expect(pool.liveCount, 3);
    },
  );

  test('an empty pool releases everything after the idle window', () async {
    pool = build(idle: const Duration(milliseconds: 40));
    await pool.acquire(key('cpl-a'));
    await pool.acquire(key('cpl-b'));
    expect(pool.liveCount, 2);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(pool.liveCount, 0);
    expect(made.every((runtime) => runtime.disposed), isTrue);
  });

  test('a panel keeps the pool awake', () async {
    pool = build(idle: const Duration(milliseconds: 40));
    final a = key('cpl-a');
    await pool.acquire(a);
    pool.setPanelOpen(a, true);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(pool.liveCount, 1, reason: 'the panel is still open');
  });
}
