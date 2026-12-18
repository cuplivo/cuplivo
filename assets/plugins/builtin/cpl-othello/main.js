// The model-facing tool handler for cpl-othello. The page itself is
// ui/index.html.
//
// The board is the game. `game.json` holds the 64 cells and whose turn it is;
// the score is never stored — it is counted from the cells on every call, and
// the page counts the cells it draws again. So no number in this file can
// disagree with the board on screen.
//
// The line is the model's, not this file's: every call must carry `line`, it is
// stored beside the step it belongs to, and the page reads it back from there.
// A line invented here would be dialogue the model never said.

var SIZE = 8;
var FILES = 'abcdefgh';

// The eight lines through a square, as [file, rank] steps.
var DIRECTIONS = [
  [-1, -1], [-1, 0], [-1, 1],
  [0, -1], [0, 1],
  [1, -1], [1, 0], [1, 1]
];

function other(color) {
  return color === 'black' ? 'white' : 'black';
}

function square(file, rank) {
  return rank * SIZE + file;
}

function nameOf(index) {
  return FILES.charAt(index % SIZE) + String(Math.floor(index / SIZE) + 1);
}

// The standard opening: d4 and e5 white, e4 and d5 black. Black plays first,
// so an untouched game is exactly two pieces each.
function opening() {
  var board = [];
  for (var i = 0; i < SIZE * SIZE; i++) board.push('');
  board[square(3, 3)] = 'white'; // d4
  board[square(4, 4)] = 'white'; // e5
  board[square(4, 3)] = 'black'; // e4
  board[square(3, 4)] = 'black'; // d5
  return board;
}

function scoreOf(board) {
  var black = 0;
  var white = 0;
  for (var i = 0; i < board.length; i++) {
    if (board[i] === 'black') black++;
    else if (board[i] === 'white') white++;
  }
  return { black: black, white: white };
}

// What playing [index] for [color] would flip, or null when the move is not
// legal there. A line only counts when it closes on one of this player's own
// pieces, which is the whole rule.
function flipsFor(board, index, color) {
  if (board[index] !== '') return null;
  var file = index % SIZE;
  var rank = Math.floor(index / SIZE);
  var foe = other(color);
  var flips = [];
  for (var d = 0; d < DIRECTIONS.length; d++) {
    var f = file + DIRECTIONS[d][0];
    var r = rank + DIRECTIONS[d][1];
    var line = [];
    while (f >= 0 && f < SIZE && r >= 0 && r < SIZE) {
      var piece = board[r * SIZE + f];
      if (piece === foe) {
        line.push(r * SIZE + f);
      } else {
        if (piece === color && line.length > 0) flips = flips.concat(line);
        break;
      }
      f += DIRECTIONS[d][0];
      r += DIRECTIONS[d][1];
    }
  }
  return flips.length > 0 ? flips : null;
}

function legalMoves(board, color) {
  var moves = [];
  for (var i = 0; i < board.length; i++) {
    if (flipsFor(board, i, color)) moves.push(nameOf(i));
  }
  return moves;
}

// "d3" in any case, with optional spaces. Null for anything else.
function parseSquare(text) {
  if (typeof text !== 'string') return null;
  var match = /^([a-hA-H])\s*([1-8])$/.exec(text.replace(/^\s+|\s+$/g, ''));
  if (!match) return null;
  return square(FILES.indexOf(match[1].toLowerCase()), Number(match[2]) - 1);
}

function isBoard(board) {
  if (!Array.isArray(board) || board.length !== SIZE * SIZE) return false;
  for (var i = 0; i < board.length; i++) {
    var cell = board[i];
    if (cell !== '' && cell !== 'black' && cell !== 'white') return false;
  }
  return true;
}

// The stored document, or a fresh opening. A file that predates the board
// (0.1.x stored a painted score, `black: 34`) has no cells and is replaced,
// because a game with no board cannot be played.
async function loadGame() {
  var stored = await cuplivo.store('get', 'game.json');
  if (stored && typeof stored === 'object' && isBoard(stored.board) &&
      (stored.turn === 'black' || stored.turn === 'white' || stored.turn === '')) {
    return stored;
  }
  var fresh = {
    version: 2,
    board: opening(),
    turn: 'black',
    last: null,
    skipped: false,
    line: ''
  };
  await cuplivo.store('set', 'game.json', fresh);
  return fresh;
}

var gameReady = null;

// One move: place the stone, flip the bracketed pieces, then decide who moves
// next. A side with no legal move passes; when neither side has one, the game
// is over and `turn` is empty.
function play(game, index, line) {
  var flips = flipsFor(game.board, index, game.turn);
  if (!flips) return null;
  var mover = game.turn;
  var board = game.board.slice();
  board[index] = mover;
  for (var i = 0; i < flips.length; i++) board[flips[i]] = mover;
  var next = other(mover);
  var turn = next;
  var skipped = false;
  if (legalMoves(board, next).length === 0) {
    if (legalMoves(board, mover).length > 0) {
      turn = mover;
      skipped = true;
    } else {
      turn = '';
    }
  }
  return {
    version: 2,
    board: board,
    turn: turn,
    last: { move: nameOf(index), color: mover, flipped: flips.length },
    skipped: skipped,
    line: line
  };
}

// What the model and the page see: the cells themselves, the score counted
// from them, and the moves that are actually available. The line is not here —
// it travels through the store to the page, so the tool result cannot put words
// in the model's mouth.
function viewOf(game) {
  var score = scoreOf(game.board);
  var over = game.turn === '';
  return {
    ok: true,
    board: game.board,
    black: score.black,
    white: score.white,
    turn: game.turn,
    over: over,
    legal: over ? [] : legalMoves(game.board, game.turn),
    last: game.last,
    skipped: !!game.skipped
  };
}

window.cuplivoTool = async function (name, args) {
  if (name !== 'board') {
    return { ok: false, error: 'unknown tool: ' + name };
  }
  args = args || {};
  var line = typeof args.line === 'string' ? args.line.replace(/^\s+|\s+$/g, '') : '';
  if (!line) {
    return {
      ok: false,
      error: '缺少「line」：这一步你要说的一句话（非空字符串）。'
    };
  }
  if (!gameReady) gameReady = loadGame();
  var game = await gameReady;
  var move = args.move;
  if (move === undefined || move === null || move === '') {
    // Looking only: the board does not move, but the line is still this step's.
    game.line = line;
    await cuplivo.store('set', 'game.json', game);
    gameReady = Promise.resolve(game);
    return viewOf(game);
  }
  if (typeof move !== 'string') {
    return { ok: false, error: '「move」要用坐标写法，例如 d3（列 a–h、行 1–8）。' };
  }
  var index = parseSquare(move);
  if (index === null) {
    return {
      ok: false,
      error: '「' + move + '」不是一个格子：列用 a–h，行用 1–8，例如 d3。'
    };
  }
  var score = scoreOf(game.board);
  if (game.turn === '') {
    return {
      ok: false,
      error: '这一局已经结束（黑 ' + score.black + ' : 白 ' + score.white +
        '），不再接受着法。'
    };
  }
  if (game.board[index] !== '') {
    return { ok: false, error: nameOf(index) + ' 上已经有棋子了。' };
  }
  if (!flipsFor(game.board, index, game.turn)) {
    return {
      ok: false,
      error: nameOf(index) + ' 不是合法着法：必须夹住对方至少一子（现在轮到' +
        (game.turn === 'black' ? '黑方' : '白方') + '）。'
    };
  }
  var played = play(game, index, line);
  if (!played) {
    return { ok: false, error: nameOf(index) + ' 不是合法着法。' };
  }
  await cuplivo.store('set', 'game.json', played);
  gameReady = Promise.resolve(played);
  return viewOf(played);
};
