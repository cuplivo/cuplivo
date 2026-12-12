import 'package:Cuplivo/core/services/plugins/plugin_theme.dart';
import 'package:Cuplivo/theme/chat_bubble_style.dart';
import 'package:flutter_test/flutter_test.dart';

/// What a plugin may say and what the host still refuses. Round U-Bubble gave
/// the plugin all twelve fields; the contrast floor is the only thing left
/// between a theme and an unreadable chat.
void main() {
  late PluginThemeStore store;

  setUp(() => store = PluginThemeStore());

  Map<String, Object?> readable({String role = 'assistant'}) =>
      <String, Object?>{
        role: <String, Object?>{
          'backgroundArgbLight': '#f3f0ff',
          'textArgbLight': '#241f3d',
          'backgroundArgbDark': '#211c33',
          'textArgbDark': '#e2dcff',
          'cornerRadius': 12,
        },
      };

  test('a theme nobody could read is refused, with the ratio it measured', () {
    final reason = store.apply('cpl-dark', <String, Object?>{
      'assistant': <String, Object?>{
        'backgroundArgbDark': '#000000',
        'textArgbDark': '#333333',
      },
    });

    expect(reason, isNotNull);
    // The number, the floor and where it happened: "too low" alone leaves the
    // author guessing which value to change.
    expect(reason, contains('contrast'));
    expect(
      RegExp(r'contrast \d+\.\d').hasMatch(reason!),
      isTrue,
      reason: reason,
    );
    expect(reason, contains('minimum 4.5'));
    expect(reason, contains('assistant, dark'));
    // Nothing was stored, so the app keeps drawing its own bubbles.
    expect(store.overridesFor(ChatBubbleStyleTarget.assistant), isNull);
  });

  test('a readable theme is accepted and disabling the plugin undoes it', () {
    expect(store.apply('cpl-abyss', readable()), isNull);
    final applied = store.overridesFor(ChatBubbleStyleTarget.assistant);
    expect(applied, isNotNull);
    expect(applied!.cornerRadius, 12);
    expect(applied.textArgbDark, isNotNull);

    // Disabling is the whole undo: nothing is persisted, the next frame asks
    // an empty store.
    store.remove('cpl-abyss');
    expect(store.overridesFor(ChatBubbleStyleTarget.assistant), isNull);
  });

  test('two plugins merge field by field, later over earlier', () {
    // A gives colours and a corner; B only a corner. B must not erase A's
    // colours, which is what "replace the whole object" would do.
    expect(
      store.apply('cpl-a', <String, Object?>{
        'assistant': <String, Object?>{
          'backgroundArgbDark': '#211c33',
          'textArgbDark': '#e2dcff',
          'cornerRadius': 20,
        },
      }),
      isNull,
    );
    expect(
      store.apply('cpl-b', <String, Object?>{
        'assistant': <String, Object?>{'cornerRadius': 4},
      }),
      isNull,
    );

    final merged = store.overridesFor(ChatBubbleStyleTarget.assistant)!;
    expect(merged.cornerRadius, 4, reason: 'the later plugin wins its field');
    expect(
      merged.backgroundArgbDark,
      0xFF211C33,
      reason: 'a field only A set survives',
    );
    expect(merged.textArgbDark, 0xFFE2DCFF);
  });

  test('a role the plugin never named keeps the app default', () {
    expect(store.apply('cpl-abyss', readable()), isNull);

    expect(store.overridesFor(ChatBubbleStyleTarget.assistant), isNotNull);
    // Never borrow the other role's values: the user bubble keeps the app's.
    expect(store.overridesFor(ChatBubbleStyleTarget.user), isNull);
    expect(store.overridesFor(ChatBubbleStyleTarget.thinkingToolCard), isNull);
  });

  test('numbers outside their bounds are refused, not clamped', () {
    final reason = store.apply('cpl-wide', <String, Object?>{
      'assistant': <String, Object?>{'cornerRadius': 400},
    });
    expect(reason, contains('cornerRadius'));
    expect(reason, contains('outside'));
    expect(store.overridesFor(ChatBubbleStyleTarget.assistant), isNull);
  });

  test('a field that does not exist is named in the refusal', () {
    final reason = store.apply('cpl-typo', <String, Object?>{
      'assistant': <String, Object?>{'backgroundColor': '#ffffff'},
    });
    expect(reason, contains('unknown field "backgroundColor"'));
  });
}
