import '../../intelligent_ui/catalog/ui_catalog.dart';
import '../../intelligent_ui/protocol/ui_ir.dart';
import '../../intelligent_ui/runtime/ui_surface_controller.dart';
import '../../intelligent_ui/runtime/ui_surface_state.dart';

/// Turns one GenUI source into the one line `plugin_try` answers with.
///
/// The same parser and the same resolved values a slot uses, so what the model
/// reads is what the slot would draw — not a second interpreter that could
/// disagree with the first. A source that does not parse answers with its first
/// diagnostic instead, which is the line the model should fix.
///
/// [maxChars] is a budget, not a style: the tool result is one line in the
/// transcript, and a table that renders fine would otherwise paste thousands of
/// characters into the next request.
String flattenPluginSource(String source, {int maxChars = 200}) {
  final controller = UiSurfaceController(
    owner: const UiSurfaceOwner(revisionId: 'plugin-try', surfaceKey: 'root'),
  );
  try {
    final addedHeader = !source.trimLeft().startsWith('ui ');
    final wired = addedHeader ? '${UiCatalog.header}\n$source' : source;
    controller.updateSource(
      wired,
      closed: true,
      generation: UiGenerationStatus.complete,
    );
    final diagnostic = controller.parsed.program.diagnostics.firstOrNull;
    if (diagnostic != null) {
      // The wired document has the header the host supplies; the author's own
      // line numbers start below it.
      final line = addedHeader
          ? (diagnostic.line - 1).clamp(1, 1 << 30)
          : diagnostic.line;
      final detail = diagnostic.detail.isEmpty ? '' : ' (${diagnostic.detail})';
      return 'line $line: ${diagnostic.code.name}$detail';
    }

    final parts = <String>[];
    final seen = <String>{};
    void visit(String name) {
      if (!seen.add(name)) return;
      final node = controller.nodes[name];
      if (node == null || !node.visible || !node.valid) return;
      final properties = node.properties;
      switch (node.declaration.component) {
        case 'Text':
        case 'Markdown':
          _add(parts, properties['text']);
        case 'Metric':
          final value = _value(properties['value']);
          final label = _value(properties['label']);
          final unit = _value(properties['unit']);
          final amount = unit.isEmpty ? value : '$value $unit';
          _add(parts, label.isEmpty ? amount : '$label $amount');
        case 'Badge':
          _add(parts, properties['text']);
        case 'Callout':
          final before = parts.length;
          _add(parts, properties['title']);
          if (parts.length == before) _add(parts, properties['text']);
        case 'Section':
          _add(parts, properties['title']);
        default:
          break;
      }
      final children = node.declaration.arguments['children'];
      if (children is UiChildRefs) {
        for (final child in children.names) {
          visit(child);
        }
      }
    }

    visit('root');
    if (parts.isEmpty) return '(it drew no text)';
    final line = parts.join(' · ');
    if (line.length <= maxChars) return line;
    return '${line.substring(0, maxChars - 1)}…';
  } finally {
    controller.dispose();
  }
}

void _add(List<String> parts, Object? raw) {
  final text = _value(raw);
  if (text.isEmpty) return;
  if (parts.contains(text)) return;
  parts.add(text);
}

String _value(Object? raw) {
  if (raw == null) return '';
  if (raw is num) {
    if (raw == raw.roundToDouble()) return '${raw.toInt()}';
    return '$raw';
  }
  return raw.toString().trim();
}
