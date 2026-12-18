// The model-facing tool handler for cpl-othello. The page itself is
// ui/index.html; this file only seeds a real local board state and answers the
// `board` call with the stored JSON. No score or line is returned from a
// literal here after the first seed.
var gameReady = null;

async function loadGame() {
  var stored = await cuplivo.store('get', 'game.json');
  if (stored && typeof stored === 'object' &&
      isFinite(Number(stored.black)) && isFinite(Number(stored.white))) {
    return stored;
  }
  var seeded = {
    black: 34,
    white: 30,
    turn: 'black',
    line: '这步我压住了你的右翼。'
  };
  await cuplivo.store('set', 'game.json', seeded);
  return seeded;
}

window.cuplivoTool = async function (name) {
  if (name !== 'board') {
    return { error: 'unknown tool: ' + name };
  }
  if (!gameReady) gameReady = loadGame();
  var game = await gameReady;
  return {
    black: Number(game.black),
    white: Number(game.white),
    turn: String(game.turn),
    line: String(game.line)
  };
};
