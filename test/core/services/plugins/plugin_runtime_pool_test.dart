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
      create: (id) async {
        final runtime = FakeRuntime(id);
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

  test('disabling one plugin leaves the others running', () async {
    await pool.acquire('cpl-a');
    await pool.acquire('cpl-b');

    await pool.release('cpl-a');

    // I6. The half this pins is the pool's: releasing A disposes A and nothing
    // else. (The half that broke was in the widget layer — keyless siblings
    // rebuilt B's platform view under a runtime still holding the old
    // controller — so both halves get a test.)
    expect(pool.liveIds, contains('cpl-b'));
    expect(
      made.firstWhere((runtime) => runtime.id == 'cpl-a').disposed,
      isTrue,
    );
    expect(
      made.firstWhere((runtime) => runtime.id == 'cpl-b').disposed,
      isFalse,
    );
    expect(await pool.acquire('cpl-b'), isA<FakeRuntime>());
  });

  test('a plugin is created once and reused while it is live', () async {
    final first = await pool.acquire('cpl-a');
    final again = await pool.acquire('cpl-a');
    expect(identical(first, again), isTrue);
    expect(made, hasLength(1));
  });

  test('the oldest unpinned runtime is the one evicted', () async {
    for (final id in ['a', 'b', 'c']) {
      await pool.acquire('cpl-$id');
      // Keep the order of use distinct: `a` is the oldest, and stays so.
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(pool.liveCount, 3);

    await pool.acquire('cpl-d');

    expect(pool.liveIds, {'cpl-b', 'cpl-c', 'cpl-d'});
    expect(made.firstWhere((r) => r.id == 'cpl-a').disposed, isTrue);
  });

  test('an open panel is never evicted', () async {
    await pool.acquire('cpl-a');
    pool.setPanelOpen('cpl-a', true);
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire('cpl-b');
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire('cpl-c');

    // `a` is the oldest but it is pinned by its panel, so `b` goes.
    await pool.acquire('cpl-d');

    expect(pool.liveIds, contains('cpl-a'));
    expect(pool.liveIds, isNot(contains('cpl-b')));
  });

  test('a render in flight is never evicted', () async {
    await pool.acquire('cpl-a');
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire('cpl-b');
    await Future<void>.delayed(const Duration(milliseconds: 2));
    await pool.acquire('cpl-c');

    await pool.during('cpl-a', () async {
      await pool.acquire('cpl-d'); // runs while `a` is mid render
    });

    expect(pool.liveIds, contains('cpl-a'));
    expect(pool.liveIds, isNot(contains('cpl-b')));
  });

  test(
    'when every runtime is pinned the limit is refused, not exceeded',
    () async {
      for (final id in ['a', 'b', 'c']) {
        await pool.acquire('cpl-$id');
        pool.setPanelOpen('cpl-$id', true);
      }

      await expectLater(
        pool.acquire('cpl-d'),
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
    await pool.acquire('cpl-a');
    await pool.acquire('cpl-b');
    expect(pool.liveCount, 2);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(pool.liveCount, 0);
    expect(made.every((runtime) => runtime.disposed), isTrue);
  });

  test('a panel keeps the pool awake', () async {
    pool = build(idle: const Duration(milliseconds: 40));
    await pool.acquire('cpl-a');
    pool.setPanelOpen('cpl-a', true);

    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(pool.liveCount, 1, reason: 'the panel is still open');
  });
}
