import 'package:Cuplivo/core/services/plugins/plugin_log_ring.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('keeps the newest lines and drops the oldest', () {
    final ring = PluginLogRing(capacity: 3);
    for (var i = 1; i <= 5; i++) {
      ring.add('line $i');
    }
    expect(ring.recent, ['line 3', 'line 4', 'line 5']);
    expect(ring.length, 3);
  });

  test('ignores empty lines and clears on demand', () {
    final ring = PluginLogRing(capacity: 2);
    ring.add('');
    expect(ring.length, 0);
    ring.add('a');
    ring.add('b');
    ring.add('c');
    expect(ring.recent, ['b', 'c']);
    ring.clear();
    expect(ring.recent, isEmpty);
  });

  test('recent is a snapshot, not a live view', () {
    final ring = PluginLogRing(capacity: 4);
    ring.add('a');
    final snapshot = ring.recent;
    ring.add('b');
    expect(snapshot, ['a']);
  });
}
