import 'package:Cuplivo/features/plugins/creator/plugin_try_text.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('text and metrics become one readable line, in visual order', () {
    final line = flattenPluginSource('''
root = Column(children=[title,row])
title = Text(text="Today")
row = Row(children=[a,b])
a = Metric(label="tokens", value=1250000)
b = Badge(text="cache 38%")
''');
    expect(line, 'Today · tokens 1250000 · cache 38%');
  });

  test('a source that does not parse returns its first diagnostic', () {
    final line = flattenPluginSource('root = Text(text="hi", colour="red")');
    expect(line, startsWith('line 1: '));
    expect(line, contains('unknownProperty'));
    expect(line, contains('colour'));
  });

  test('a tree with no text says so instead of an empty line', () {
    expect(flattenPluginSource('root = Divider()'), '(it drew no text)');
  });

  test('the line is capped, with an ellipsis', () {
    final long = 'x' * 400;
    final line = flattenPluginSource('root = Text(text="$long")', maxChars: 60);
    expect(line.length, 60);
    expect(line, endsWith('…'));
  });
}
