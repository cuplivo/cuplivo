// cpl-abyss: a theme plugin, and nothing else.
//
// It has no page, no panel and no footer. All it does is hand the host one
// theme at load: three roles, twelve fields, deep purple and indigo. The host
// checks every declared background against every declared text at 4.5:1 and
// refuses the submission if it cannot be read — this file is written to pass
// that gate, which is also the cheapest way to test the gate itself.

var THEME = {
  // The assistant's long answers: the darkest surface, so the text can stay
  // bright without glowing.
  assistant: {
    backgroundArgbLight: '#f4f0ff',
    textArgbLight: '#241b45',
    borderArgbLight: '#c8bcf0',
    backgroundArgbDark: '#1e1b33',
    textArgbDark: '#e9e4ff',
    borderArgbDark: '#5b4bd6',
    borderWidth: 0.8,
    borderOpacity: 0.55,
    cornerRadius: 14,
    solidOpacity: 1
  },
  // The user's own words: a shade warmer, so the two sides are distinguishable
  // at a glance even in a long scroll.
  user: {
    backgroundArgbLight: '#ede4ff',
    textArgbLight: '#2a1b4d',
    borderArgbLight: '#b9a6e8',
    backgroundArgbDark: '#2a1f4a',
    textArgbDark: '#f3e8ff',
    borderArgbDark: '#7c5ce0',
    borderWidth: 0.8,
    borderOpacity: 0.5,
    cornerRadius: 18,
    solidOpacity: 1
  },
  // Tool cards and thinking blocks: flatter and dimmer, they are scaffolding.
  tool: {
    backgroundArgbLight: '#f7f4ff',
    textArgbLight: '#2b2b45',
    borderArgbLight: '#d6cdf0',
    backgroundArgbDark: '#1a1b2e',
    textArgbDark: '#d8d6ff',
    borderArgbDark: '#464a7a',
    borderWidth: 0.6,
    borderOpacity: 0.45,
    cornerRadius: 10,
    solidOpacity: 0.92
  }
};

// One submission, at load. `cuplivo` is defined by the host's shim before this
// runs, and the call waits for the bridge on its own.
cuplivo.applyTheme(THEME).catch(function (error) {
  // A refusal carries the measured contrast and the role it happened in; keep
  // it in the host log so an author can see why nothing changed.
  cuplivo.log('cpl-abyss: theme refused: ' + error.message).catch(function () {});
});
