import 'dart:collection';

/// Per-plugin log ring: the last [capacity] lines, oldest dropped first.
///
/// Bounded on purpose — a plugin that logs in a loop must not grow the host's
/// memory. `plugin_logs` reads this; so does the plugin detail page.
class PluginLogRing {
  PluginLogRing({this.capacity = 200});

  final int capacity;
  final _lines = Queue<String>();

  void add(String line) {
    if (line.isEmpty) return;
    _lines.addLast(line);
    while (_lines.length > capacity) {
      _lines.removeFirst();
    }
  }

  List<String> get recent => List<String>.unmodifiable(_lines);

  int get length => _lines.length;

  void clear() => _lines.clear();
}
